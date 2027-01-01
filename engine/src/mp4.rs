//! The little that has to be known about MP4 files.

use crate::film::Piece;

/// Names the codecs for the player. The profile and level sit right after the version byte of the `avcC` or `hvcC` box.
pub fn codecs(header: &[u8], video: bool, audio: bool) -> String {
    let after = |name: &[u8; 4], count| header.windows(4).position(|w| w == name).and_then(|i| header.get(i + 5..i + 5 + count));
    let avc = || after(b"avcC", 3).map_or("avc1.640028".to_owned(), |b| format!("avc1.{:02x}{:02x}{:02x}", b[0], b[1], b[2]));
    let picture = after(b"hvcC", 12).map_or_else(avc, hevc);
    let names = [video.then_some(picture), audio.then(|| "mp4a.40.2".to_owned())];
    names.into_iter().flatten().collect::<Vec<_>>().join(",")
}

/// Profile, the profiles that it is compatible with, level, and what else the film promises.
fn hevc(b: &[u8]) -> String {
    let space = ["", "A", "B", "C"][b[0] as usize >> 6];
    let compatible = u32::from_be_bytes([b[1], b[2], b[3], b[4]]).reverse_bits();
    let tier = if b[0] & 0x20 == 0 { 'L' } else { 'H' };
    let mut promises = &b[5..11];
    while let [rest @ .., 0] = promises {
        promises = rest;
    }
    let promises: String = promises.iter().map(|p| format!(".{p:X}")).collect();
    format!("hvc1.{space}{}.{compatible:X}.{tier}{}{promises}", b[0] & 0x1F, b[11])
}

/// Cuts a stream of fragments, as ffmpeg writes it, into the file's header and pieces of a few seconds.
/// Every fragment has to start with a key frame, and to hold everything that the file has: picture and sound, or one of them.
/// The first four pieces are half as long: a player shows nothing before it has a whole one, and then needs a reserve soon.
pub struct Cutter {
    length: f64,
    /// When each piece has to end, if another quality says so. Seconds.
    ends: Vec<f64>,
    clock: f64,
    count: u32,
    rest: Vec<u8>,
    pub header: Vec<u8>,
    /// The picture, or else the sound: its length counts.
    main: Option<Track>,
    piece: Vec<u8>,
    seconds: f64,
}

#[derive(Clone, Copy)]
struct Track {
    id: u32,
    scale: u32,
    /// How long a frame lasts when the fragment doesn't say.
    frame: u32,
}

impl Cutter {
    pub fn new(length: f64) -> Self {
        Self { length, ends: vec![], clock: 0., count: 0, rest: vec![], header: vec![], main: None, piece: vec![], seconds: 0. }
    }

    /// Cuts where the pieces of another quality end: browsers change between qualities only there without trouble.
    pub fn like(pieces: &[Piece]) -> Self {
        Self { ends: ends(pieces), ..Self::new(0.) }
    }

    /// Takes the next bytes, and gives the pieces that are complete, with their length in seconds.
    pub fn push(&mut self, data: &[u8]) -> Vec<(Vec<u8>, f64)> {
        self.rest.extend_from_slice(data);
        let (mut done, mut at) = (vec![], 0);
        while let Some((kind, size)) = boxed(&self.rest[at..]).filter(|(_, size)| at + size <= self.rest.len()) {
            let whole = &self.rest[at..at + size];
            match kind {
                b"ftyp" | b"moov" => {
                    self.header.extend_from_slice(whole);
                    self.main = self.main.or_else(|| track(whole, b"vide").or_else(|| track(whole, b"soun")));
                }
                b"moof" => {
                    let length = if self.count < 4 { self.length / 2. } else { self.length };
                    let is_due = match self.ends.get(self.count as usize) {
                        Some(end) => self.clock + 0.03 >= *end,
                        None => self.ends.is_empty() && self.seconds + 0.01 >= length,
                    };
                    if self.seconds > 0. && is_due {
                        self.count += 1;
                        done.push((std::mem::take(&mut self.piece), std::mem::take(&mut self.seconds)));
                    }
                    let more = self.main.map_or(0., |track| seconds(whole, track));
                    self.seconds += more;
                    self.clock += more;
                    self.piece.extend_from_slice(whole);
                }
                b"mdat" => self.piece.extend_from_slice(whole),
                _ => {}
            }
            at += size;
        }
        self.rest.drain(..at);
        done
    }

    pub fn finish(&mut self) -> Option<(Vec<u8>, f64)> {
        (self.seconds > 0.).then(|| (std::mem::take(&mut self.piece), std::mem::take(&mut self.seconds)))
    }
}

/// When each piece ends, but for the last one.
pub fn ends(pieces: &[Piece]) -> Vec<f64> {
    let mut clock = 0.;
    let ends = pieces.iter().map(|piece| {
        clock += piece.duration;
        clock
    });
    ends.take(pieces.len().saturating_sub(1)).collect()
}

/// The kind of the box at the start, and its size.
pub(crate) fn boxed(data: &[u8]) -> Option<(&[u8; 4], usize)> {
    let (size, rest) = data.split_first_chunk::<4>()?;
    let (kind, rest) = rest.split_first_chunk::<4>()?;
    let size = match u32::from_be_bytes(*size) {
        1 => u64::from_be_bytes(*rest.first_chunk()?) as usize,
        size => size as usize,
    };
    (size >= 8).then_some((kind, size))
}

pub(crate) fn inside<'a>(data: &'a [u8], kind: &'a [u8; 4]) -> impl Iterator<Item = &'a [u8]> {
    let mut data = data;
    std::iter::from_fn(move || {
        let (found, size) = boxed(data)?;
        let whole = data.get(8..size)?;
        data = &data[size..];
        Some((found, whole))
    })
    .filter(move |(found, _)| *found == kind)
    .map(|(_, whole)| whole)
}

pub(crate) fn number(data: &[u8], at: usize) -> Option<u32> {
    data.get(at..at + 4).map(|b| u32::from_be_bytes(b.try_into().unwrap()))
}

fn track(moov: &[u8], kind: &[u8]) -> Option<Track> {
    let moov = &moov[8..];
    let id_and_scale = inside(moov, b"trak").find_map(|trak| {
        let mdia = inside(trak, b"mdia").next()?;
        (inside(mdia, b"hdlr").next()?.get(8..12)? == kind).then_some(())?;
        let (tkhd, mdhd) = (inside(trak, b"tkhd").next()?, inside(mdia, b"mdhd").next()?);
        // Version 1 has longer dates in front.
        let long = |b: &[u8]| if b[0] == 1 { 8 } else { 0 };
        Some((number(tkhd, 12 + long(tkhd))?, number(mdhd, 12 + long(mdhd))?))
    })?;
    let mut defaults = inside(moov, b"mvex").flat_map(|mvex| inside(mvex, b"trex").collect::<Vec<_>>());
    let frame = defaults.find(|trex| number(trex, 4) == Some(id_and_scale.0)).and_then(|trex| number(trex, 12)).unwrap_or(0);
    Some(Track { id: id_and_scale.0, scale: id_and_scale.1.max(1), frame })
}

/// How long the track lasts in a fragment.
fn seconds(moof: &[u8], track: Track) -> f64 {
    let mut total = 0;
    for traf in inside(&moof[8..], b"traf") {
        let Some(tfhd) = inside(traf, b"tfhd").next().filter(|b| number(b, 4) == Some(track.id)) else { continue };
        let flags = number(tfhd, 0).unwrap_or(0);
        let before = [(0x1, 8), (0x2, 4)].iter().filter(|(flag, _)| flags & flag != 0).map(|(_, size)| size).sum::<usize>();
        let frame = if flags & 0x8 != 0 { number(tfhd, 8 + before).unwrap_or(track.frame) } else { track.frame };
        for trun in inside(traf, b"trun") {
            let (flags, count) = (number(trun, 0).unwrap_or(0), number(trun, 4).unwrap_or(0) as usize);
            if flags & 0x100 == 0 {
                total += count as u64 * frame as u64;
                continue;
            }
            let start = 8 + 4 * [0x1, 0x4].iter().filter(|flag| flags & **flag != 0).count();
            let each = 4 * [0x100, 0x200, 0x400, 0x800].iter().filter(|flag| flags & **flag != 0).count();
            total += (0..count).filter_map(|i| number(trun, start + i * each)).map(u64::from).sum::<u64>();
        }
    }
    total as f64 / track.scale as f64
}
