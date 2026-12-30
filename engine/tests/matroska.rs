//! Films in MKV files, put together here by hand: programs that write them do it in many ways.

use openscreening::matroska::{self, Contents};
use openscreening::{Error, tracks::Chapter};
use std::path::PathBuf;

/// An element, with a size of eight bytes, or an open end.
fn element(id: u32, data: &[u8]) -> Vec<u8> {
    let id: Vec<u8> = id.to_be_bytes().into_iter().skip_while(|b| *b == 0).collect();
    [&id[..], &(data.len() as u64 | 1 << 56).to_be_bytes(), data].concat()
}

fn endless(id: u32, data: &[u8]) -> Vec<u8> {
    [&id.to_be_bytes()[..], &[0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], data].concat()
}

fn number(id: u32, value: u32) -> Vec<u8> {
    element(id, &value.to_be_bytes())
}

fn track(number_: u32, kind: u32, codec: &str, private: &[u8], more: &[Vec<u8>]) -> Vec<u8> {
    element(
        0xAE,
        &[number(0xD7, number_), number(0x83, kind), element(0x86, codec.as_bytes()), element(0x63A2, private), more.concat()].concat(),
    )
}

fn block(track: u8, time: i16, flags: u8, data: &[u8]) -> Vec<u8> {
    [&[0x80 | track][..], &time.to_be_bytes(), &[flags], data].concat()
}

fn simple(track: u8, time: i16, is_key: bool, data: &[u8]) -> Vec<u8> {
    element(0xA3, &block(track, time, if is_key { 0x80 } else { 0 }, data))
}

fn caption(track: u8, time: i16, length: u32, data: &[u8]) -> Vec<u8> {
    element(0xA0, &[element(0xA1, &block(track, time, 0, data)), number(0x9B, length)].concat())
}

fn cluster(time: u32, blocks: &[Vec<u8>]) -> Vec<u8> {
    element(0x1F43B675, &[number(0xE7, time), blocks.concat()].concat())
}

fn film(parts: &[Vec<u8>]) -> Vec<u8> {
    [element(0x1A45DFA3, &element(0x4282, b"matroska")), endless(0x18538067, &parts.concat())].concat()
}

fn picture(more: &[Vec<u8>]) -> Vec<u8> {
    track(1, 1, "V_MPEG4/ISO/AVC", &[1, 100, 0, 31], &[&[element(0xE0, &[number(0xB0, 640), number(0xBA, 360)].concat())], more].concat())
}

struct Movie {
    mkv: Vec<u8>,
    movie: Vec<u8>,
    contents: Contents,
}

fn open(name: &str, mkv: Vec<u8>) -> openscreening::Result<Movie> {
    let folder = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    let (file, into) = (folder.join(format!("{name} #1.mkv")), folder.join(format!("{name}.mov")));
    std::fs::write(&file, &mkv).unwrap();
    let contents = matroska::open(&file, &into)?.expect("an MKV");
    Ok(Movie { mkv, movie: std::fs::read(into).unwrap(), contents })
}

fn boxes<'a>(data: &'a [u8], path: &[&[u8; 4]]) -> Vec<&'a [u8]> {
    let (mut found, mut rest) = (vec![], data);
    while rest.len() >= 8 {
        let (mut size, mut head) = (u32::from_be_bytes(rest[..4].try_into().unwrap()) as usize, 8);
        if size == 1 {
            (size, head) = (u64::from_be_bytes(rest[8..16].try_into().unwrap()) as usize, 16);
        }
        if &rest[4..8] == path[0] {
            let inside = &rest[head..size];
            if path.len() == 1 { found.push(inside) } else { found.extend(boxes(inside, &path[1..])) }
        }
        rest = &rest[size..];
    }
    found
}

fn numbers(data: &[u8]) -> Vec<u32> {
    data.as_chunks::<4>().0.iter().map(|four| u32::from_be_bytes(*four)).collect()
}

impl Movie {
    fn table(&self, track: usize, name: &[u8; 4]) -> Vec<u32> {
        let tracks = boxes(&self.movie, &[b"moov", b"trak"]);
        boxes(tracks[track], &[b"mdia", b"minf", b"stbl", name]).first().map(|b| numbers(b)[1..].to_vec()).unwrap_or_default()
    }

    /// Every sample of a track, from wherever it is.
    fn samples(&self, track: usize) -> Vec<&[u8]> {
        let tracks = boxes(&self.movie, &[b"moov", b"trak"]);
        let place = &boxes(tracks[track], &[b"mdia", b"minf", b"dinf", b"dref"])[0][8..];
        let is_own = place[11] == 1;
        assert!(is_own || place[12..].ends_with(b"%20%231.mkv\0"));
        let file = if is_own { &self.movie } else { &self.mkv };
        let (sizes, places) = (self.table(track, b"stsz"), self.table(track, b"co64"));
        sizes[2..].iter().zip(places[1..].chunks(2)).map(|(size, at)| &file[at[1] as usize..][..*size as usize]).collect()
    }

    /// Where the parts of a track are in time: how long, from where in the track, or nothing (-1).
    fn edits(&self, track: usize) -> Vec<(u32, i32)> {
        let tracks = boxes(&self.movie, &[b"moov", b"trak"]);
        numbers(&boxes(tracks[track], &[b"edts", b"elst"])[0][8..]).chunks(5).map(|e| (e[1], e[3] as i32)).collect()
    }

    fn scale(&self, track: usize) -> u32 {
        let tracks = boxes(&self.movie, &[b"moov", b"trak"]);
        numbers(boxes(tracks[track], &[b"mdia", b"mdhd"])[0])[5]
    }
}

#[test]
fn pictures_stay_in_their_order_and_get_their_true_times() {
    // 23.976 pictures per second, rounded to milliseconds, in the order for the decoder: 0 3 1 2 6 4 5.
    let time = |n: i64| (n as f64 * 1001. / 24.).round() as i16;
    let blocks: Vec<_> = [0, 3, 1, 2, 6, 4, 5].iter().map(|n| simple(1, time(*n), *n == 0, format!("picture {n}").as_bytes())).collect();
    let movie = open("order", film(&[element(0x1654AE6B, &picture(&[])), cluster(0, &blocks)])).unwrap();
    assert_eq!(movie.scale(0), 24_000);
    assert_eq!(movie.table(0, b"stts"), [1, 7, 1001]);
    // How long after its turn each picture shows, and that much is cut off at the start.
    assert_eq!(movie.table(0, b"ctts"), [5, 1, 1001, 1, 3003, 2, 0, 1, 3003, 2, 0]);
    assert_eq!(movie.edits(0), [(26_276, 1001)]);
    assert_eq!(movie.table(0, b"stss"), [1, 1]);
    assert_eq!(movie.samples(0)[1], b"picture 3");
}

#[test]
fn pictures_from_before_a_cut_are_left_out() {
    let blocks: Vec<_> = [(80, true), (0, false), (40, false), (160, false), (120, false)]
        .iter()
        .map(|(time, key)| simple(1, *time, *key, format!("at {time}").as_bytes()))
        .collect();
    let movie = open("before", film(&[element(0x1654AE6B, &picture(&[])), cluster(0, &blocks)])).unwrap();
    assert_eq!(movie.samples(0), [&b"at 80"[..], b"at 160", b"at 120"]);
    assert_eq!(movie.table(0, b"stts"), [1, 3, 1000]);
}

#[test]
fn sounds_come_out_of_every_kind_of_block() {
    let aac = |number_, more: &[Vec<u8>]| {
        track(
            number_,
            2,
            "A_AAC",
            &[0x11, 0x90],
            &[&[element(0xE1, &[element(0xB5, &48_000f32.to_be_bytes()), number(0x9F, 2)].concat())], more].concat(),
        )
    };
    let names = |language: &str, is_on| vec![element(0x22B59C, language.as_bytes()), number(0x88, is_on)];
    // Blocks of the third track lack the two bytes that all of them start with.
    let short = element(0x6D80, &element(0x6240, &element(0x5034, &[number(0x4254, 3), element(0x4255, b"\xFF\xF1")].concat())));
    let tracks =
        [picture(&[]), aac(2, &names("fre", 1)), aac(3, &[names("eng", 0), vec![short]].concat()), track(4, 2, "A_DTS", b"", &names("eng", 0))]
            .concat();
    let xiph = [&[2, 3, 255, 1][..], b"one", &[b'2'; 256], b"three"].concat();
    // 4, then 1 more, and the rest.
    let ebml = [&[2, 0x84, 0xC0][..], b"four", b"fives", b"sixsix"].concat();
    let blocks = [
        simple(1, 0, true, b"picture"),
        element(0xA3, &block(2, 0, 0x82, &xiph)),
        element(0xA3, &block(2, 64, 0x86, &ebml)),
        element(0xA3, &block(2, 128, 0x84, b"\x01evenEVEN")),
        // A hole of about a second.
        simple(2, 1171, true, b"late"),
        simple(3, 500, true, b"sound"),
        simple(4, 0, true, b"dts"),
        simple(1, 40, false, b"picture 2"),
    ];
    let movie = open("sounds", film(&[element(0x1654AE6B, &tracks), cluster(0, &blocks)])).unwrap();
    let sizes: Vec<_> = movie.samples(1).iter().map(|s| s.len()).collect();
    assert_eq!(sizes, [3, 256, 5, 4, 5, 6, 4, 4, 4]);
    assert_eq!(movie.samples(1)[7..], [&b"EVEN"[..], b"late"]);
    // The sound before the hole lasts until 1171 ms.
    assert_eq!(movie.table(1, b"stts"), [3, 7, 1024, 1, 56_208 - 7 * 1024, 1, 1024]);
    assert_eq!(movie.samples(2), [b"\xFF\xF1sound"]);
    // Half a second of nothing comes first.
    assert_eq!(movie.edits(2), [(45_000, -1), (1920, 0)]);
    let labels: Vec<_> = movie.contents.sounds.iter().map(|m| (m.label.as_str(), &m.tracks[..])).collect();
    assert_eq!(labels, [("French", &[0][..]), ("English", &[1])]);
    assert_eq!(movie.contents.missing, ["DTS"]);
}

#[test]
fn captions_and_chapters_come_along() {
    let zipped = element(0x6D80, &element(0x6240, &element(0x5034, &number(0x4254, 0))));
    let zip = |text: &str| {
        let mut out = flate2::write::ZlibEncoder::new(vec![], flate2::Compression::default());
        std::io::Write::write_all(&mut out, text.as_bytes()).unwrap();
        out.finish().unwrap()
    };
    let tracks = [
        picture(&[]),
        track(2, 17, "S_TEXT/UTF8", b"", &[element(0x22B59C, b"fre"), element(0x22B59D, b"fr-CA")]),
        track(3, 17, "S_TEXT/ASS", b"", &[element(0x22B59C, b"ger"), number(0x55AA, 1), zipped]),
        track(4, 17, "S_HDMV/PGS", b"", &[]),
    ];
    let blocks = [
        simple(1, 0, true, b"picture"),
        caption(2, 1000, 1500, "<i>Bonjour</i> & <font color=\"red\">voilà</font>, 1 < 2".as_bytes()),
        caption(3, 2000, 500, &zip("0,0,Default,,0,0,0,,{\\an8}Hallo,\\Nihr {\\i1}zwei")),
        caption(4, 0, 100, b"a picture"),
        simple(1, 10_000, true, b"picture 2"),
    ];
    let chapter =
        |time: u64, title: &str| element(0xB6, &[element(0x91, &time.to_be_bytes()), element(0x80, &element(0x85, title.as_bytes()))].concat());
    let chapters = element(0x1043A770, &element(0x45B9, &[chapter(0, "The start"), chapter(5_000_000_000, "The end")].concat()));
    let movie = open("captions", film(&[element(0x1654AE6B, &tracks.concat()), cluster(0, &blocks), chapters])).unwrap();
    let captions: Vec<_> = movie.contents.captions.iter().map(|c| (c.label.as_str(), c.language.as_str(), c.vtt.as_str())).collect();
    assert_eq!(
        captions,
        [
            ("French (CA)", "fr-CA", "WEBVTT\n\n00:00:01.000 --> 00:00:02.500\nBonjour &amp; voilà, 1 &lt; 2\n"),
            ("German (forced)", "de", "WEBVTT\n\n00:00:02.000 --> 00:00:02.500\nHallo,\nihr zwei\n"),
        ]
    );
    assert_eq!(movie.contents.chapters, [Chapter { time: 0., title: "The start".into() }, Chapter { time: 5., title: "The end".into() }]);
}

#[test]
fn a_recording_that_was_cut_off_opens() {
    // Programs that record live don't know how long a cluster will be. The last block is half there.
    let open_cluster = |time, blocks: &[Vec<u8>]| endless(0x1F43B675, &[number(0xE7, time), blocks.concat()].concat());
    let mut file = film(&[
        element(0x1654AE6B, &picture(&[])),
        open_cluster(1000, &[simple(1, 0, true, b"one"), simple(1, 40, false, b"two")]),
        open_cluster(1080, &[simple(1, 0, true, b"three"), simple(1, 40, false, b"four")]),
    ]);
    file.truncate(file.len() - 2);
    let movie = open("cut", file).unwrap();
    assert_eq!(movie.samples(0), [&b"one"[..], b"two", b"three"]);
    assert_eq!((movie.scale(0), movie.table(0, b"stts")), (25_000, vec![1, 3, 1000]));
}

#[test]
fn a_damaged_place_is_skipped() {
    let picture_at = |time| cluster(time, &[simple(1, 0, true, format!("at {time}").as_bytes())]);
    let bad = element(0x1F43B675, &[number(0xE7, 80), vec![0xA3, 0x10, 0xFF, 0xFF, 0xFF], b"noise".to_vec()].concat());
    let parts =
        [vec![b'\n'; 9], element(0x1654AE6B, &picture(&[])), picture_at(0), element(0x4DBB, b"unknown"), picture_at(40), bad, picture_at(120)];
    let movie = open("damaged", film(&parts)).unwrap();
    assert_eq!(movie.samples(0), [&b"at 0"[..], b"at 40", b"at 120"]);
}

#[test]
fn damaged_and_strange_files_are_refused() {
    let folder = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    std::fs::write(folder.join("other.mkv"), b"\0\0\0\x18ftypmp42").unwrap();
    assert!(matroska::open(&folder.join("other.mkv"), &folder.join("other.mov")).unwrap().is_none());
    let old = element(0xAE, &[number(0xD7, 1), number(0x83, 1), element(0x86, b"V_MPEG2")].concat());
    let Err(Error::Broken(why)) = open("old", film(&[element(0x1654AE6B, &old), cluster(0, &[simple(1, 0, true, b"x")])])) else { panic!() };
    assert_eq!(why, "The picture in this file is MPEG-2, which macOS can't read.");
    // Whatever is in there, it never breaks down.
    let good = film(&[
        element(0x1654AE6B, &[picture(&[]), track(2, 2, "A_OPUS", &[1; 19], &[])].concat()),
        cluster(0, &[simple(1, 0, true, b"one"), element(0xA3, &block(2, 0, 0x86, b"\x02\x81\x81abc"))]),
    ]);
    let attempt = |file: &[u8]| {
        std::fs::write(folder.join("bad.mkv"), file).unwrap();
        _ = matroska::open(&folder.join("bad.mkv"), &folder.join("bad.mov"));
    };
    for at in 0..good.len() {
        for value in [0, 1, 0x7F, 0x80, 0xFF] {
            let mut bad = good.clone();
            bad[at] = value;
            attempt(&bad);
        }
        attempt(&good[..at]);
    }
}

#[test]
fn dolby_with_an_older_part_first_is_described_right() {
    // As on Blu-rays: 1792 bytes of AC-3 with 5.1, then 1280 bytes of E-AC-3 with the two channels in the back.
    let (first, second) = (b"\x0b\x77\x21\x66\x1e\x30\xe1\xdf\xfc\xf4", b"\x0b\x77\x42\x7f\x3a\x86\xff\xf1\xa0\x0d");
    let sound = [&first[..], &[0; 1782], second, &[0; 1270]].concat();
    let about = element(0xE1, &[element(0xB5, &48_000f32.to_be_bytes()), number(0x9F, 8)].concat());
    let tracks = [picture(&[]), track(2, 2, "A_EAC3", b"", &[about])].concat();
    let blocks = [simple(1, 0, true, b"picture"), simple(2, 0, true, &sound), simple(2, 32, true, &sound)];
    let movie = open("dolby", film(&[element(0x1654AE6B, &tracks), cluster(0, &blocks)])).unwrap();
    assert_eq!(movie.table(1, b"stts"), [1, 2, 1536]);
    // 768 kbit/s, version 6, 5.1, and one more part with the back channels.
    let place = movie.movie.windows(4).position(|w| w == b"dec3").unwrap();
    assert_eq!(movie.movie[place + 4..place + 10], [0x18, 0x00, 0x0C, 0x0F, 0x02, 0x02]);
}
