//! Writes a film file whose pictures and sounds stay in another file: only the list of where they are.

use std::path::Path;

/// Clock ticks per second in the parts that are about the whole film.
const SCALE: u64 = 90_000;

pub struct Track {
    /// Width and height, or a sound.
    pub picture: Option<(u32, u32)>,
    /// The codec's box, with everything a decoder has to know.
    pub entry: Vec<u8>,
    /// Clock ticks per second in this track.
    pub scale: u32,
    /// Place and size of each sample, in the order for the decoder.
    pub places: Vec<(u64, u32)>,
    /// How long each sample lasts, in ticks.
    pub lengths: Vec<u32>,
    /// How long after its turn at the decoder each picture shows. Empty when the order is the same.
    pub shifts: Vec<u32>,
    /// Pictures where playing can start, from 1. Empty when all can.
    pub keys: Vec<u32>,
    /// Ticks at the start that are not played.
    pub skip: u64,
    /// Every sample needs the one before it, and says so. Otherwise Apple's frameworks cut off more of the start than `skip`.
    pub is_chained: bool,
    /// Nanoseconds before the track starts.
    pub wait: u64,
    /// The samples are in this file, and not in the other one.
    pub is_own: bool,
}

/// The start of the file. What comes next is `count` bytes of samples that had to be copied.
/// Apple's frameworks know MP3 only in QuickTime files, and Opus and FLAC only in MP4 files.
pub fn opening(is_quicktime: bool, count: u64) -> Vec<u8> {
    let brand = if is_quicktime { b"qt  " } else { b"isom" };
    [&atom(b"ftyp", &[brand, &512u32.to_be_bytes(), brand])[..], &1u32.to_be_bytes(), b"mdat", &(count + 16).to_be_bytes()].concat()
}

/// The end of the file.
pub fn index(tracks: &[Track], other: &Path) -> Vec<u8> {
    let length = |track: &Track| {
        let ticks: u64 = track.lengths.iter().map(|l| *l as u64).sum();
        let played = if track.picture.is_some() { ticks } else { ticks.saturating_sub(track.skip) };
        (ticks, (played as u128 * SCALE as u128 / track.scale as u128) as u64)
    };
    let wait = |track: &Track| (track.wait as u128 * SCALE as u128 / 1_000_000_000) as u64;
    let whole = tracks.iter().map(|t| length(t).1 + wait(t)).max().unwrap_or(0);

    let head =
        [&[0u8; 16][..], &(SCALE as u32).to_be_bytes(), &whole.to_be_bytes(), &0x10000u32.to_be_bytes(), &[1, 0], &[0; 10], &UPRIGHT, &[0; 24]];
    let mut parts = vec![full(b"mvhd", 1, 0, &[&head.concat(), &(tracks.len() as u32 + 1).to_be_bytes()])];
    for (i, track) in tracks.iter().enumerate() {
        let (ticks, played) = length(track);
        let is_picture = track.picture.is_some();
        // Of several sounds, players start with the first one.
        let is_on = is_picture || !tracks[..i].iter().any(|t| t.picture.is_none());
        let (width, height) = track.picture.unwrap_or_default();
        let head = full(
            b"tkhd",
            1,
            if is_on { 3 } else { 2 },
            &[
                &[0; 16],
                &(i as u32 + 1).to_be_bytes(),
                &[0; 4],
                &(played + wait(track)).to_be_bytes(),
                &[0; 8],
                &[0, 0],
                &[0, !is_picture as u8],
                &[!is_picture as u8, 0],
                &[0, 0],
                &UPRIGHT,
                &(width << 16).to_be_bytes(),
                &(height << 16).to_be_bytes(),
            ],
        );
        let mut edits = vec![];
        if wait(track) > 0 {
            edits.push([&wait(track).to_be_bytes()[..], &(-1i64).to_be_bytes(), &0x10000u32.to_be_bytes()].concat());
        }
        edits.push([&played.to_be_bytes()[..], &track.skip.to_be_bytes(), &0x10000u32.to_be_bytes()].concat());
        let edits = atom(b"edts", &[&full(b"elst", 1, 0, &[&(edits.len() as u32).to_be_bytes(), &edits.concat()])]);

        let (kind, name): (&[u8; 4], &[u8]) = if is_picture { (b"vide", b"Picture\0") } else { (b"soun", b"Sound\0") };
        // 0x55C4 is "und" in three times five bits.
        let clock = full(b"mdhd", 1, 0, &[&[0; 16], &track.scale.to_be_bytes(), &ticks.to_be_bytes(), &[0x55, 0xC4, 0, 0]]);
        let handler = full(b"hdlr", 0, 0, &[&[0; 4], kind, &[0; 12], name]);
        let media = if is_picture { full(b"vmhd", 0, 1, &[&[0; 8]]) } else { full(b"smhd", 0, 0, &[&[0; 4]]) };
        let place = if track.is_own { full(b"url ", 0, 1, &[]) } else { full(b"url ", 0, 0, &[address(other).as_bytes(), &[0]]) };
        let place = atom(b"dinf", &[&full(b"dref", 0, 0, &[&1u32.to_be_bytes(), &place])]);
        let samples = atom(
            b"stbl",
            &[
                &full(b"stsd", 0, 0, &[&1u32.to_be_bytes(), &track.entry]),
                &runs(b"stts", &track.lengths),
                &if track.shifts.is_empty() { vec![] } else { runs(b"ctts", &track.shifts) },
                &if track.keys.is_empty() { vec![] } else { list(b"stss", track.keys.iter().map(|k| k.to_be_bytes())) },
                &full(b"stsc", 0, 0, &[&[1u32, 1, 1, 1].map(u32::to_be_bytes).concat()]),
                &full(
                    b"stsz",
                    0,
                    0,
                    &[
                        &[0; 4],
                        &(track.places.len() as u32).to_be_bytes(),
                        &track.places.iter().flat_map(|(_, size)| size.to_be_bytes()).collect::<Vec<_>>(),
                    ],
                ),
                &list(b"co64", track.places.iter().map(|(at, _)| at.to_be_bytes())),
                &if track.is_chained { chain(track.places.len() as u32) } else { vec![] },
            ],
        );
        let media = atom(b"mdia", &[&clock, &handler, &atom(b"minf", &[&media, &place, &samples])]);
        parts.push(atom(b"trak", &[&head, &edits, &media]));
    }
    atom(b"moov", &parts.iter().map(Vec::as_slice).collect::<Vec<_>>())
}

/// What the decoder of a picture gets.
pub fn picture(kind: &[u8; 4], (width, height): (u32, u32), more: &[&[u8]]) -> Vec<u8> {
    let size = [(width as u16).to_be_bytes(), (height as u16).to_be_bytes()].concat();
    let head = [&[0; 6][..], &[0, 1], &[0; 16], &size, &[0, 72, 0, 0, 0, 72, 0, 0], &[0; 4], &[0, 1], &[0; 32], &[0, 24, 0xFF, 0xFF]].concat();
    atom(kind, &[&head, &more.concat()])
}

/// What the decoder of a sound gets.
pub fn sound(kind: &[u8; 4], channels: u16, rate: u32, more: &[u8]) -> Vec<u8> {
    let rate = if rate > 0xFFFF { 0 } else { rate << 16 };
    atom(kind, &[&[0; 6], &[0, 1], &[0; 8], &channels.to_be_bytes(), &[0, 16], &[0; 4], &rate.to_be_bytes(), more])
}

/// MP3 has a form of its own, from QuickTime.
pub fn mp3(channels: u16, rate: u32, step: u32) -> Vec<u8> {
    let sizes = [step, 0, 0, 2].map(u32::to_be_bytes).concat();
    atom(
        b".mp3",
        &[&[0; 6], &[0, 1], &[0, 1], &[0; 6], &channels.to_be_bytes(), &[0, 16, 0xFF, 0xFE, 0, 0], &(rate << 16).to_be_bytes(), &sizes],
    )
}

/// What the decoder of AAC gets in a QuickTime file.
pub fn aac(channels: u16, rate: u32, step: u32, description: &[u8]) -> Vec<u8> {
    let sizes = [step, 0, 0, 2].map(u32::to_be_bytes).concat();
    let wave = atom(b"wave", &[&atom(b"frma", &[b"mp4a"]), &atom(b"mp4a", &[&[0; 4]]), description, &atom(&[0; 4], &[])]);
    atom(
        b"mp4a",
        &[&[0; 6], &[0, 1], &[0, 1], &[0; 6], &channels.to_be_bytes(), &[0, 16, 0xFF, 0xFE, 0, 0], &(rate << 16).to_be_bytes(), &sizes, &wave],
    )
}

/// All samples belong to one group, which starts decoding one sample early.
fn chain(count: u32) -> Vec<u8> {
    let group = full(b"sgpd", 1, 0, &[b"roll", &2u32.to_be_bytes(), &1u32.to_be_bytes(), &(-1i16).to_be_bytes()]);
    [group, full(b"sbgp", 0, 0, &[b"roll", &1u32.to_be_bytes(), &count.to_be_bytes(), &1u32.to_be_bytes()])].concat()
}

pub fn atom(kind: &[u8; 4], parts: &[&[u8]]) -> Vec<u8> {
    let size = 8 + parts.iter().map(|p| p.len()).sum::<usize>();
    let mut all = Vec::with_capacity(size);
    all.extend((size as u32).to_be_bytes());
    all.extend(kind);
    parts.iter().for_each(|p| all.extend(*p));
    all
}

pub fn full(kind: &[u8; 4], version: u8, flags: u32, parts: &[&[u8]]) -> Vec<u8> {
    let head = (flags | (version as u32) << 24).to_be_bytes();
    atom(kind, &[&[&head[..]], parts].concat())
}

fn list<const N: usize>(kind: &[u8; 4], values: impl ExactSizeIterator<Item = [u8; N]>) -> Vec<u8> {
    full(kind, 0, 0, &[&(values.len() as u32).to_be_bytes(), &values.flatten().collect::<Vec<_>>()])
}

/// Equal values in a row are written once, with their number.
fn runs(kind: &[u8; 4], values: &[u32]) -> Vec<u8> {
    let runs: Vec<_> = values.chunk_by(|a, b| a == b).map(|run| [(run.len() as u32).to_be_bytes(), run[0].to_be_bytes()].concat()).collect();
    full(kind, 0, 0, &[&(runs.len() as u32).to_be_bytes(), &runs.concat()])
}

fn address(file: &Path) -> String {
    let safe = |b: u8| b.is_ascii_alphanumeric() || b"/-._~".contains(&b);
    let path = file.as_os_str().as_encoded_bytes().iter().map(|b| if safe(*b) { (*b as char).to_string() } else { format!("%{b:02X}") });
    format!("file://{}", path.collect::<String>())
}

/// The picture is neither turned nor stretched.
const UPRIGHT: [u8; 36] = {
    let mut matrix = [0; 36];
    (matrix[1], matrix[17], matrix[32]) = (1, 1, 0x40);
    matrix
};
