//! Opens MKV and WebM films for systems that can't. Apple's frameworks read neither, but know most of what is inside. So this
//! writes a small film next to it, which says where every picture and every sound is in the MKV. Nothing is converted or copied.

use crate::captions::Captions;
use crate::movie::{self, atom, full};
use crate::tracks::{self, Chapter, Cue, Mix};
use crate::{Error, Result};
use serde::Serialize;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

/// What a film has besides the picture.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Contents {
    pub sounds: Vec<Mix>,
    pub captions: Vec<Captions>,
    pub chapters: Vec<Chapter>,
    /// The kinds of sound that stay out, because Apple's frameworks don't know them.
    pub missing: Vec<String>,
}

/// Writes the small film. Gives nothing if `film` is of another kind.
pub fn open(film: &Path, into: &Path) -> Result<Option<Contents>> {
    let mut file = Source::new(File::open(film)?)?;
    let Some(start) = file.element(0)?.filter(|e| e.id == EBML) else { return Ok(None) };
    let Some(segment) = file.element(start.end().unwrap_or(0))?.filter(|e| e.id == SEGMENT) else { return Err(broken()) };
    let mut out = File::create(into)?;
    out.write_all(&movie::opening(false, 0))?;
    let opening = movie::opening(false, 0).len() as u64;

    let end = segment.end().unwrap_or(file.length).min(file.length);
    let mut reader = Reader { file, out, copied: opening, streams: vec![], scale: 1_000_000, time: 0, length: 0., chapters: vec![] };
    reader.read(segment.data, end)?;

    let kept: Vec<_> = reader.streams.iter().filter(|s| s.kind != CAPTIONS && !s.blocks.is_empty()).collect();
    let Some(picture) = kept.iter().find(|s| s.kind == PICTURE) else { return Err(Error::Broken("This file has no video.".into())) };
    // Sounds often start a moment before the picture. That moment is cut off, or the film would start in black.
    let (first, seen) = (kept.iter().map(|s| s.start()).min().unwrap_or(0), picture.start());
    let zero = if seen - first < 500_000_000 { seen } else { first };
    let mut tracks = vec![picture.picture(zero, reader.scale)?];
    let (mut heard, mut missing) = (vec![], vec![]);
    let is_quicktime = kept.iter().any(|s| s.codec == MP3);
    for stream in kept.iter().filter(|s| s.kind == SOUND) {
        match stream.sound(zero, is_quicktime) {
            Some(track) => {
                tracks.push(track);
                heard.push(stream.about.clone());
            }
            None => missing.push(stream.format()),
        }
    }
    missing.dedup();
    reader.out.write_all(&movie::index(&tracks, &std::path::absolute(film)?))?;
    reader.out.rewind()?;
    reader.out.write_all(&movie::opening(is_quicktime, reader.copied - opening))?;

    let last = reader.streams.iter().flat_map(|s| s.blocks.last()).map(|b| seconds(b.time - zero));
    let last = last.fold(reader.length * reader.scale as f64 / 1e9, f64::max);
    let (mut captions, mut labels) = (vec![], vec![]);
    for stream in reader.streams.iter_mut().filter(|s| !s.cues.is_empty()) {
        stream.cues.sort_by(|a, b| a.start.total_cmp(&b.start));
        stream.cues.iter_mut().for_each(|cue| (cue.start, cue.end) = (cue.start - seconds(zero), cue.end - seconds(zero)));
        captions.push(tracks::captions(&stream.about, tracks::web_vtt(&stream.cues), &mut labels));
    }
    if zero >= 500_000_000 {
        reader.chapters.iter_mut().for_each(|c| c.time = (c.time - seconds(zero)).max(0.));
    }
    Ok(Some(Contents { sounds: tracks::mixes(&heard), captions, chapters: tracks::chapters(reader.chapters, last), missing }))
}

const EBML: u32 = 0x1A45DFA3;
const SEGMENT: u32 = 0x18538067;
const INFO: u32 = 0x1549A966;
const TRACKS: u32 = 0x1654AE6B;
const CHAPTERS: u32 = 0x1043A770;
const CLUSTER: u32 = 0x1F43B675;
const TIME: u32 = 0xE7;
const SIMPLE_BLOCK: u32 = 0xA3;
const BLOCK_GROUP: u32 = 0xA0;

const PICTURE: u64 = 1;
const SOUND: u64 = 2;
const CAPTIONS: u64 = 17;

const MP3: &str = "A_MPEG/L3";

fn broken() -> Error {
    Error::Broken("This MKV file is damaged.".into())
}

fn seconds(nanos: i64) -> f64 {
    nanos as f64 / 1e9
}

// MARK: Reading

struct Element {
    id: u32,
    data: u64,
    /// Live recordings don't know it for their largest parts.
    size: Option<u64>,
}

impl Element {
    fn end(&self) -> Option<u64> {
        self.size.map(|size| self.data.saturating_add(size))
    }
}

/// The file, of which it reads only what it needs.
struct Source {
    file: File,
    length: u64,
    window: Vec<u8>,
    start: u64,
}

impl Source {
    fn new(file: File) -> Result<Self> {
        let length = file.metadata()?.len();
        Ok(Self { file, length, window: vec![], start: 0 })
    }

    /// Up to `count` bytes, fewer only at the end of the file.
    fn read(&mut self, at: u64, count: usize) -> Result<&[u8]> {
        let has = self.start + self.window.len() as u64;
        if at < self.start || (at + count as u64).min(self.length) > has {
            self.window.clear();
            self.start = at;
            self.file.seek(SeekFrom::Start(at))?;
            (&mut self.file).take(count.max(4096) as u64).read_to_end(&mut self.window)?;
        }
        let from = ((at - self.start) as usize).min(self.window.len());
        Ok(&self.window[from..(from + count).min(self.window.len())])
    }

    fn element(&mut self, at: u64) -> Result<Option<Element>> {
        let head = self.read(at, 12)?;
        let Some((id, first)) = length(head, true) else { return Ok(None) };
        let Some((size, second)) = head.get(first..).and_then(|rest| length(rest, false)) else { return Ok(None) };
        let is_open = size == (1 << (7 * second)) - 1;
        Ok(Some(Element { id: id as u32, data: at + (first + second) as u64, size: (!is_open).then_some(size) }))
    }

    /// The next place where one of the large parts starts.
    fn next_part(&mut self, mut at: u64) -> Result<Option<u64>> {
        while at + 4 <= self.length {
            let here = self.read(at, 1 << 16)?;
            let starts = |four: &[u8]| [INFO, TRACKS, CHAPTERS, CLUSTER].contains(&(number(four) as u32));
            if let Some(found) = here.windows(4).position(starts) {
                return Ok(Some(at + found as u64));
            }
            at += here.len() as u64 - 3;
        }
        Ok(None)
    }

    /// Everything in an element. Those that hold no film are small.
    fn part(&mut self, element: &Element) -> Result<&[u8]> {
        let size = element.size.filter(|size| *size < 1 << 28).ok_or_else(broken)?;
        self.read(element.data, size as usize)
    }
}

/// A number that says itself how long it is, and that length. The mark for the length belongs to an id.
fn length(data: &[u8], is_id: bool) -> Option<(u64, usize)> {
    let count = data.first()?.leading_zeros() as usize + 1;
    if count > if is_id { 4 } else { 8 } || data.len() < count {
        return None;
    }
    let all = number(&data[..count]);
    Some((if is_id { all } else { all & ((1 << (7 * count)) - 1) }, count))
}

fn number(data: &[u8]) -> u64 {
    data.iter().take(8).fold(0, |all, b| all << 8 | *b as u64)
}

fn float(data: &[u8]) -> f64 {
    match *data {
        [a, b, c, d] => f32::from_be_bytes([a, b, c, d]) as f64,
        [a, b, c, d, e, f, g, h] => f64::from_be_bytes([a, b, c, d, e, f, g, h]),
        _ => 0.,
    }
}

fn text(data: &[u8]) -> String {
    String::from_utf8_lossy(data).trim_end_matches('\0').to_owned()
}

/// The elements in a small one.
struct Children<'a>(&'a [u8]);

impl<'a> Iterator for Children<'a> {
    type Item = (u32, &'a [u8]);
    fn next(&mut self) -> Option<Self::Item> {
        let (id, first) = length(self.0, true)?;
        let (size, second) = length(self.0.get(first..)?, false)?;
        let data = self.0.get(first + second..)?;
        let (inside, rest) = data.split_at((size as usize).min(data.len()));
        self.0 = rest;
        Some((id as u32, inside))
    }
}

fn child(data: &[u8], id: u32) -> Option<&[u8]> {
    Children(data).find(|(found, _)| *found == id).map(|(_, data)| data)
}

/// The film's usual chapters.
fn edition(data: &[u8]) -> Vec<Chapter> {
    let mut editions: Vec<_> = Children(data).filter(|(id, _)| *id == 0x45B9).map(|(_, edition)| edition).collect();
    editions.sort_by_key(|e| child(e, 0x45DB).map_or(0, number) == 0);
    let atoms = editions.first().map(|e| Children(e).filter(|(id, _)| *id == 0xB6)).into_iter().flatten();
    let shown = atoms.filter(|(_, a)| child(a, 0x98).map_or(0, number) == 0 && child(a, 0x4598).map_or(1, number) == 1);
    shown
        .map(|(_, a)| Chapter {
            time: number(child(a, 0x91).unwrap_or(&[])) as f64 / 1e9,
            title: child(a, 0x80).and_then(|d| child(d, 0x85)).map(text).unwrap_or_default(),
        })
        .collect()
}

// MARK: Tracks

struct Block {
    at: u64,
    size: u32,
    /// Nanoseconds. Of sounds that were put into one block, only the first knows it.
    time: i64,
    is_key: bool,
    is_first: bool,
}

struct Stream {
    number: u64,
    kind: u64,
    codec: String,
    private: Vec<u8>,
    about: tracks::Track,
    size: (u32, u32),
    /// Boxes about the shape of the pixels and the colours.
    look: Vec<u8>,
    rate: u32,
    channels: u16,
    /// Nanoseconds of sound at the start that only warm up the decoder.
    warm_up: i64,
    /// Every block lacks these bytes at its start.
    prefix: Vec<u8>,
    is_zipped: bool,
    is_locked: bool,
    blocks: Vec<Block>,
    cues: Vec<Cue>,
    /// The start of the first sample, to learn about the sound.
    sample: Vec<u8>,
}

impl Stream {
    fn new(data: &[u8]) -> Self {
        let get = |id| child(data, id);
        let of = |parent: u32, id, usual| child(data, parent).and_then(|p| child(p, id)).map_or(usual, number);
        let flag = |id, usual| get(id).map_or(usual, number) == 1;
        let packed = get(0x6D80).and_then(|e| child(e, 0x6240)).map(|e| (child(e, 0x5034).unwrap_or(&[]), child(e, 0x5035).is_some()));
        let method = packed.map(|(how, _)| child(how, 0x4254).map_or(0, number));
        let size = (of(0xE0, 0xB0, 0) as u32, of(0xE0, 0xBA, 0) as u32);
        let mut look = vec![];
        // Unit 0 is pixels, and 3 is the shape of the picture. Both say how wide a pixel is.
        let shown = (of(0xE0, 0x54B0, size.0 as u64), of(0xE0, 0x54BA, size.1 as u64));
        let (across, down) = (shown.0 * size.1 as u64, shown.1 * size.0 as u64);
        if across.abs_diff(down) > down / 200 && across > 0 && down > 0 && across.max(down) < 1 << 32 {
            look.extend(atom(b"pasp", &[&(across as u32).to_be_bytes(), &(down as u32).to_be_bytes()]));
        }
        if let Some(colour) = child(data, 0xE0).and_then(|v| child(v, 0x55B0)) {
            let of = |id, usual| child(colour, id).map_or(usual, number) as u16;
            let (primaries, curve, matrix) = (of(0x55BB, 2), of(0x55BA, 2), of(0x55B1, 2));
            if primaries != 2 && curve != 2 && matrix != 2 {
                look.extend(atom(
                    b"colr",
                    &[b"nclx", &primaries.to_be_bytes(), &curve.to_be_bytes(), &matrix.to_be_bytes(), &[if of(0x55B9, 0) == 2 { 0x80 } else { 0 }]],
                ));
            }
        }
        // Dolby Vision with colours that only Dolby's decoders know: without this, they look wrong. The other kinds work without.
        let dolby = Children(data)
            .filter(|(id, _)| *id == 0x41E4)
            .map(|(_, e)| e)
            .filter(|e| child(e, 0x41E7).map(number) == Some(u32::from_be_bytes(*b"dvcC") as u64));
        if let Some(about) = dolby.filter_map(|e| child(e, 0x41ED)).find(|about| about.get(4).is_some_and(|b| b >> 4 == 0)) {
            look.extend(atom(b"dvcC", &[about]));
        }
        Self {
            number: get(0xD7).map_or(0, number),
            kind: get(0x83).map_or(0, number),
            codec: get(0x86).map(text).unwrap_or_default(),
            private: get(0x63A2).unwrap_or(&[]).to_vec(),
            about: tracks::Track {
                language: get(0x22B59D).or(get(0x22B59C)).map_or("eng".into(), text),
                title: get(0x536E).map(text).unwrap_or_default(),
                is_on: flag(0x88, 1),
                is_forced: flag(0x55AA, 0),
                is_for_deaf: flag(0x55AB, 0),
            },
            size,
            look,
            rate: child(data, 0xE1).and_then(|a| child(a, 0xB5)).map_or(8000., float) as u32,
            channels: of(0xE1, 0x9F, 1) as u16,
            warm_up: get(0x56AA).map_or(0, number) as i64,
            prefix: if method == Some(3) { packed.and_then(|(how, _)| child(how, 0x4255)).unwrap_or(&[]).to_vec() } else { vec![] },
            is_zipped: method == Some(0),
            is_locked: packed.is_some_and(|(_, is_locked)| is_locked) || method.is_some_and(|m| m != 0 && m != 3),
            blocks: vec![],
            cues: vec![],
            sample: vec![],
        }
    }

    /// Nanoseconds from the start of the file to the first picture or sound that counts.
    fn start(&self) -> i64 {
        self.blocks.iter().take(64).map(|b| b.time).min().unwrap_or(0) - self.warm_up
    }

    fn format(&self) -> String {
        let known = [
            ("A_DTS", "DTS"),
            ("A_TRUEHD", "Dolby TrueHD"),
            ("A_VORBIS", "Vorbis"),
            ("A_PCM", "PCM"),
            ("V_MPEG2", "MPEG-2"),
            ("V_MPEG1", "MPEG-1"),
            ("V_MPEG4/ISO/A", "MPEG-4 (DivX)"),
            ("V_MS", "an old format"),
            ("V_VP8", "VP8"),
            ("V_THEORA", "Theora"),
        ];
        let name = known.iter().find(|(start, _)| self.codec.starts_with(start)).map(|(_, name)| name.to_string());
        if self.is_locked {
            "copy protection".into()
        } else {
            name.unwrap_or_else(|| self.codec.split_once('_').map_or(&*self.codec, |(_, name)| name).to_owned())
        }
    }

    fn places(&self) -> Vec<(u64, u32)> {
        self.blocks.iter().map(|b| (b.at, b.size)).collect()
    }

    fn picture(&self, zero: i64, scale: i64) -> Result<movie::Track> {
        let (kind, head): (&[u8; 4], Vec<u8>) = match self.codec.as_str() {
            "V_MPEG4/ISO/AVC" => (b"avc1", atom(b"avcC", &[&self.private])),
            "V_MPEGH/ISO/HEVC" => (b"hvc1", atom(b"hvcC", &[&self.private])),
            "V_AV1" => (b"av01", atom(b"av1C", &[&self.private])),
            "V_VP9" => (b"vp09", full(b"vpcC", 1, 0, &[&self.vp9()])),
            _ => (b"none", vec![]),
        };
        if kind == b"none" || self.is_locked || (self.private.is_empty() && kind != b"vp09") {
            return Err(Error::Broken(format!("The picture in this file is {}, which macOS can't read.", self.format())));
        }
        // After a cut, pictures from before the first whole one can follow it. They need others that are gone, and Apple's
        // reader would wait for them forever.
        let first = self.blocks.iter().position(|b| b.is_key).unwrap_or(0);
        let start = self.blocks[first].time;
        let blocks: Vec<_> = self.blocks[first..].iter().filter(|b| b.time >= start).collect();
        let times: Vec<_> = blocks.iter().map(|b| b.time - start).collect();
        let mut sorted = times.clone();
        sorted.sort();
        let (rate, times) = steady(&sorted, &times, scale);
        let mut sorted = times.clone();
        sorted.sort();
        // A picture can't show before its turn at the decoder. So all of them show a little later, and the start is cut off.
        let late = sorted.iter().zip(&times).map(|(turn, shown)| turn - shown).max().unwrap_or(0);
        let mut lengths: Vec<_> = sorted.windows(2).map(|two| (two[1] - two[0]) as u32).collect();
        lengths.push(lengths.last().copied().unwrap_or(rate / 25));
        let shifts: Vec<_> = sorted.iter().zip(&times).map(|(turn, shown)| (shown + late - turn) as u32).collect();
        let keys: Vec<_> = blocks.iter().enumerate().filter(|(_, b)| b.is_key).map(|(i, _)| i as u32 + 1).collect();
        Ok(movie::Track {
            picture: Some(self.size),
            entry: movie::picture(kind, self.size, &[&head, &self.look]),
            scale: rate,
            places: blocks.iter().map(|b| (b.at, b.size)).collect(),
            lengths,
            shifts: if late == 0 { vec![] } else { shifts },
            keys: if keys.len() == blocks.len() { vec![] } else { keys },
            skip: late as u64,
            is_chained: false,
            wait: (start - zero).max(0) as u64,
            is_own: !self.prefix.is_empty(),
        })
    }

    /// Profile, level, depth and colours. WebM files say the first ones, or nothing.
    fn vp9(&self) -> [u8; 8] {
        let mut about = [0, 0, 31, 8, 1];
        for three in self.private.as_chunks::<3>().0 {
            if let [id @ 1..=4, 1, value] = three {
                about[*id as usize] = *value;
            }
        }
        [about[1], about[2], about[3] << 4 | about[4] << 1, 2, 2, 2, 0, 0]
    }

    /// How many ticks of sound a sample has, as the times say. Holes don't count.
    fn typical_step(&self) -> f64 {
        let firsts: Vec<_> = self.blocks.iter().take(500).enumerate().filter(|(_, b)| b.is_first).map(|(i, b)| (i, b.time)).collect();
        let mut steps: Vec<_> = firsts.windows(2).map(|two| (two[1].1 - two[0].1) / (two[1].0 - two[0].0) as i64).collect();
        steps.sort();
        steps.get(steps.len() / 2).map_or(0., |step| seconds(*step) * self.rate as f64)
    }

    /// Nothing if Apple's frameworks don't know this kind of sound.
    fn sound(&self, zero: i64, is_quicktime: bool) -> Option<movie::Track> {
        if self.is_locked || self.is_zipped || is_quicktime && !["A_AAC", "A_AC3", MP3].contains(&&*self.codec) {
            return None;
        }
        let entry = |kind, head: &[u8]| movie::sound(kind, self.channels, self.rate, head);
        let (entry, rate, step) = match self.codec.as_str() {
            "A_AAC" if !self.private.is_empty() => {
                let (step, about) = (if self.typical_step() > 1536. { 2048 } else { 1024 }, description(&self.private));
                (if is_quicktime { movie::aac(self.channels, self.rate, step, &about) } else { entry(b"mp4a", &about) }, self.rate, step)
            }
            MP3 => {
                let step = if self.rate < 32_000 { 576 } else { 1152 };
                (movie::mp3(self.channels, self.rate, step), self.rate, step)
            }
            "A_AC3" => (entry(b"ac-3", &atom(b"dac3", &[&ac3(&self.sample)?])), self.rate, 1536),
            "A_EAC3" => {
                let (head, step) = eac3(&self.sample)?;
                (entry(b"ec-3", &atom(b"dec3", &[&head])), self.rate, step)
            }
            "A_FLAC" => {
                let blocks = self.private.strip_prefix(b"fLaC").filter(|b| b.len() >= 38)?;
                (entry(b"fLaC", &full(b"dfLa", 0, 0, &[blocks])), self.rate, u16::from_be_bytes([blocks[6], blocks[7]]) as u32)
            }
            "A_OPUS" if self.private.len() >= 19 => {
                let p = &self.private;
                let head = [&[0, p[9], p[11], p[10], p[15], p[14], p[13], p[12], p[17], p[16]], &p[18..]].concat();
                (entry(b"Opus", &atom(b"dOps", &[&head])), 48_000, opus(&self.sample)?)
            }
            _ => return None,
        };
        // Recordings can have holes. The sound before one lasts longer then, and what follows is at its place.
        let ticks = |time: i64| (time as i128 * rate as i128 / 1_000_000_000) as i64;
        let (mut lengths, mut now): (Vec<u32>, i64) = (Vec::with_capacity(self.blocks.len()), 0);
        for block in &self.blocks {
            let hole = ticks(block.time - self.blocks[0].time) - now;
            if block.is_first
                && hole > rate as i64 / 10
                && let Some(last) = lengths.last_mut()
            {
                *last += hole as u32;
                now += hole;
            }
            lengths.push(step);
            now += step as i64;
        }
        let start = self.blocks[0].time - self.warm_up - zero;
        Some(movie::Track {
            picture: None,
            entry,
            scale: rate,
            places: self.places(),
            lengths,
            shifts: vec![],
            keys: vec![],
            skip: ticks((-start).max(0)) as u64,
            is_chained: self.codec == "A_AAC",
            wait: start.max(0) as u64,
            is_own: !self.prefix.is_empty(),
        })
    }
}

/// MKV rounds times to milliseconds. Without the true ones, a film at 23.976 pictures per second would stutter.
/// Gives the ticks per second, and the times in ticks.
fn steady(sorted: &[i64], times: &[i64], scale: i64) -> (u32, Vec<i64>) {
    let count = sorted.len() as f64 - 1.;
    let step = if count > 0. { *sorted.last().unwrap() as f64 / count } else { 0. };
    for (rate, length) in
        [(24_000, 1001), (24, 1), (25, 1), (30_000, 1001), (30, 1), (48, 1), (50, 1), (60_000, 1001), (60, 1), (120_000, 1001), (120, 1)]
    {
        let nanos = 1e9 * length as f64 / rate as f64;
        let turn = |time: i64| (time as f64 / nanos).round();
        // Pictures may be missing, but the others have to fit.
        let fits = |time: &i64| (turn(*time) * nanos - *time as f64).abs() <= 1.1 * scale as f64;
        if step > 0.9 * nanos && sorted.iter().all(fits) && sorted.windows(2).all(|two| turn(two[0]) < turn(two[1])) {
            let (rate, length) = if length == 1 { (rate * 1000, 1000) } else { (rate, length) };
            return (rate, times.iter().map(|t| turn(*t) as i64 * length).collect());
        }
    }
    (90_000, times.iter().map(|t| (*t as i128 * 90_000 / 1_000_000_000) as i64).collect())
}

// MARK: Blocks

/// What was found so far.
struct Reader {
    file: Source,
    /// The small film. Samples go there if they are not in one piece in the MKV.
    out: File,
    copied: u64,
    streams: Vec<Stream>,
    /// Nanoseconds in a tick.
    scale: i64,
    /// Where the blocks that come next are, in ticks.
    time: u64,
    length: f64,
    chapters: Vec<Chapter>,
}

impl Reader {
    fn read(&mut self, start: u64, end: u64) -> Result<()> {
        let (mut at, mut limit) = (start, end);
        while at < end {
            if at >= limit {
                limit = end;
            }
            let good = self.file.element(at)?.filter(|e| e.id == CLUSTER || e.end().is_some_and(|end| end <= limit));
            let Some(element) = good else {
                // Damaged, or cut off because nobody finished the recording. There may be more further on.
                let Some(next) = self.file.next_part(at + 1)? else { break };
                (at, limit) = (next, end);
                continue;
            };
            at = element.end().unwrap_or(end);
            match element.id {
                // Its blocks are the next elements.
                CLUSTER => (at, limit) = (element.data, at.min(end)),
                TIME => self.time = number(self.file.part(&element)?),
                SIMPLE_BLOCK => self.block(&element, None)?,
                BLOCK_GROUP => self.group(&element)?,
                INFO => {
                    for (id, data) in Children(self.file.part(&element)?) {
                        match id {
                            0x2AD7B1 => self.scale = number(data).clamp(1, 1_000_000_000) as i64,
                            0x4489 => self.length = float(data),
                            _ => {}
                        }
                    }
                }
                TRACKS if self.streams.is_empty() => {
                    let tracks = Children(self.file.part(&element)?).filter(|(id, _)| *id == 0xAE);
                    self.streams = tracks.map(|(_, data)| Stream::new(data)).collect();
                }
                CHAPTERS if self.chapters.is_empty() => self.chapters = edition(self.file.part(&element)?),
                _ => {}
            }
        }
        Ok(())
    }

    /// A block with more about it: how long it lasts, and whether it needs others.
    fn group(&mut self, group: &Element) -> Result<()> {
        let (mut found, mut length, mut is_key, mut at) = (None, None, true, group.data);
        let end = group.end().unwrap_or(0);
        while at < end
            && let Some(element) = self.file.element(at)?
        {
            match element.id {
                0x9B => length = Some(number(self.file.part(&element)?)),
                0xFB => is_key = false,
                _ => {}
            }
            at = element.end().ok_or_else(broken)?;
            if element.id == 0xA1 && at <= end {
                found = Some(element);
            }
        }
        found.map_or(Ok(()), |found| self.block(&found, Some((length, is_key))))
    }

    fn block(&mut self, block: &Element, more: Option<(Option<u64>, bool)>) -> Result<()> {
        let size = block.size.unwrap_or(0);
        let head = self.file.read(block.data, (size as usize).min(1024))?;
        let Some((number, first)) = length(head, false).filter(|(_, first)| head.len() >= first + 3) else { return Ok(()) };
        let Some(stream) = self.streams.iter_mut().find(|s| s.number == number) else { return Ok(()) };
        let flags = head[first + 2];
        let time = (self.time as i64)
            .saturating_add(i16::from_be_bytes([head[first], head[first + 1]]) as i64)
            .saturating_mul(self.scale)
            .clamp(0, 1 << 60);
        let is_key = more.map_or(flags & 0x80 != 0, |(_, is_key)| is_key);
        let Some((sizes, begin)) = laced(&head[first + 3..], flags >> 1 & 3, size - first as u64 - 3) else { return Ok(()) };
        let mut at = block.data + first as u64 + 3 + begin as u64;

        if stream.kind == CAPTIONS {
            let words = self.file.read(at, (size as usize - first - 3).min(1 << 20))?;
            let words = if stream.is_zipped { unzipped(words) } else { [&stream.prefix, words].concat() };
            let length = more.and_then(|(length, _)| length).map(|length| (length as i64).saturating_mul(self.scale));
            if let (Some(text), Some(length)) = (caption(&stream.codec, &words), length) {
                stream.cues.push(Cue { start: seconds(time), end: seconds(time.saturating_add(length)), text });
            }
            return Ok(());
        }
        if stream.kind != PICTURE && stream.kind != SOUND {
            return Ok(());
        }
        if stream.blocks.is_empty() && stream.kind == SOUND {
            stream.sample = [&stream.prefix, self.file.read(at, (sizes[0] as usize).min(16_384))?].concat();
        }
        for (i, size) in sizes.into_iter().enumerate() {
            let mut place = (at, size);
            if !stream.prefix.is_empty() {
                let whole = [&stream.prefix, self.file.read(at, size as usize)?].concat();
                self.out.write_all(&whole)?;
                place = (self.copied, whole.len() as u32);
                self.copied += whole.len() as u64;
            }
            stream.blocks.push(Block { at: place.0, size: place.1, time, is_key, is_first: i == 0 });
            at += size as u64;
        }
        Ok(())
    }
}

/// Several sounds can share a block. Gives their sizes, and where the first one starts.
fn laced(data: &[u8], how: u8, size: u64) -> Option<(Vec<u32>, usize)> {
    if how == 0 {
        return Some((vec![size as u32], 0));
    }
    let (count, mut at) = (*data.first()? as usize, 1);
    let mut sizes: Vec<i64> = vec![];
    match how {
        1 => {
            for _ in 0..count {
                let mut size = 0;
                loop {
                    let b = *data.get(at)?;
                    (size, at) = (size + b as i64, at + 1);
                    if b != 255 {
                        break;
                    }
                }
                sizes.push(size);
            }
        }
        3 => {
            for i in 0..count {
                let (value, used) = length(data.get(at..)?, false)?;
                // The first is a size, and the others say how much they differ from the one before.
                let half = (1i64 << (7 * used - 1)) - 1;
                sizes.push(if i == 0 { value as i64 } else { sizes[i - 1] + value as i64 - half });
                at += used;
            }
        }
        _ => sizes = vec![(size as i64 - 1) / (count as i64 + 1); count],
    }
    sizes.push(size as i64 - at as i64 - sizes.iter().sum::<i64>());
    sizes.iter().all(|s| *s >= 0).then(|| (sizes.iter().map(|s| *s as u32).collect(), at))
}

fn unzipped(data: &[u8]) -> Vec<u8> {
    let mut out = vec![];
    _ = flate2::read::ZlibDecoder::new(data).take(1 << 20).read_to_end(&mut out);
    out
}

/// The words of a caption, without what says how they look. Captions that are pictures, as on discs, have none.
fn caption(codec: &str, data: &[u8]) -> Option<String> {
    let all = text(data);
    let words = match codec {
        "S_TEXT/UTF8" | "S_TEXT/ASCII" | "S_TEXT/WEBVTT" | "D_WEBVTT/SUBTITLES" | "D_WEBVTT/CAPTIONS" => all,
        "S_TEXT/ASS" | "S_TEXT/SSA" | "S_ASS" | "S_SSA" => all.splitn(9, ',').nth(8)?.replace("\\N", "\n").replace("\\n", "\n").replace("\\h", " "),
        _ => return None,
    };
    Some(without(&without(&words, "{\\", '}'), "<", '>'))
}

fn without(text: &str, open: &str, close: char) -> String {
    let (mut out, mut rest) = (String::new(), text);
    while let Some((before, mark)) = rest.split_once(open) {
        // "a < b" is no mark.
        let Some((_, after)) = mark.split_once(close).filter(|_| open != "<" || mark.starts_with(|c: char| c == '/' || c.is_alphabetic())) else {
            break;
        };
        out += before;
        rest = after;
    }
    out + rest
}

// MARK: Sounds

/// The box that says how to decode AAC.
fn description(private: &[u8]) -> Vec<u8> {
    let part = |tag: u8, data: &[u8]| {
        [&[tag, 0x80 | (data.len() >> 21) as u8, 0x80 | (data.len() >> 14) as u8, 0x80 | (data.len() >> 7) as u8, data.len() as u8 & 0x7F], data]
            .concat()
    };
    let decoder = part(4, &[&[0x40, 0x15], &[0; 11][..], &part(5, private)].concat());
    full(b"esds", 0, 0, &[&part(3, &[&[0, 1, 0], &decoder[..], &part(6, &[2])].concat())])
}

pub(crate) struct Bits<'a>(pub &'a [u8], pub usize);

impl Bits<'_> {
    pub fn take(&mut self, count: usize) -> Option<u32> {
        let bit = |i: usize| Some((*self.0.get(i / 8)? >> (7 - i % 8) & 1) as u32);
        let value = (self.1..self.1 + count).try_fold(0, |all, i| Some(all << 1 | bit(i)?));
        self.1 += count;
        value
    }

    /// A number that says with zeros in front how long it is.
    pub fn exp(&mut self) -> Option<u32> {
        let mut zeros = 0;
        while self.take(1)? == 0 {
            zeros += 1;
        }
        (zeros < 32).then_some(())?;
        Some(((1u64 << zeros) - 1) as u32 + self.take(zeros)?)
    }
}

/// Puts numbers next to each other, each with so many bits.
fn packed(values: &[(u32, u32)]) -> Vec<u8> {
    let (all, count) = values.iter().fold((0u64, 0), |(all, count), (value, bits)| (all << bits | *value as u64, count + bits));
    (all << (64 - count)).to_be_bytes()[..count.div_ceil(8) as usize].to_vec()
}

/// The start of an AC-3 block: rate, size, version, mode, layout and bass.
fn ac3_head(sample: &[u8]) -> Option<[u32; 6]> {
    let mut b = Bits(sample.strip_prefix(&[0x0B, 0x77])?, 16);
    let (rate, size, id, mode, layout) = (b.take(2)?, b.take(6)?, b.take(5)?, b.take(3)?, b.take(3)?);
    // Levels for mixing come first, for some layouts.
    b.take(if layout & 1 == 1 && layout != 1 { 2 } else { 0 } + if layout & 4 == 4 { 2 } else { 0 } + if layout == 2 { 2 } else { 0 })?;
    Some([rate, size, id, mode, layout, b.take(1)?])
}

fn ac3(sample: &[u8]) -> Option<Vec<u8>> {
    let [rate, size, id, mode, layout, bass] = ac3_head(sample)?;
    Some(packed(&[(rate, 2), (id, 5), (mode, 3), (layout, 3), (bass, 1), (size >> 1, 5), (0, 5)]))
}

/// Also gives how many samples a block of sound has.
fn eac3(sample: &[u8]) -> Option<(Vec<u8>, u32)> {
    const AC3_SPEEDS: [u32; 19] = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640];
    // 7.1 from a Blu-ray starts with a part in the older AC-3. Both have their version at the same place.
    let (size, rate, blocks, layout, bass, id) = if sample.get(5)? >> 3 <= 10 {
        let [rate, size, id, _, layout, bass] = ac3_head(sample)?;
        let speed = *AC3_SPEEDS.get(size as usize / 2)?;
        let bytes = [speed * 4, (speed * 96_000 / 44_100 + size % 2) * 2, speed * 6];
        (*bytes.get(rate as usize)?, rate, 6, layout, bass, id)
    } else {
        let mut b = Bits(sample.strip_prefix(&[0x0B, 0x77])?, 5);
        let (size, rate, blocks) = ((b.take(11)? + 1) * 2, b.take(2)?, [1, 2, 3, 6][b.take(2)? as usize]);
        (size, rate, blocks, b.take(3)?, b.take(1)?, b.take(5)?)
    };
    // More channels than 5.1 are in a second part.
    let more = sample.get(size as usize..).is_some_and(|rest| rest.starts_with(&[0x0B, 0x77]) && rest.len() > 2 && rest[2] >> 6 == 1);
    let speed = [48_000, 44_100, 32_000, 48_000][rate as usize];
    let bits = (sample.len() as u32).max(size) * 8 / (blocks * 256) * speed / 1000;
    let head = [(bits.min(8191), 13), (0, 3), (rate, 2), (id, 5), (0, 2), (0, 3), (layout, 3), (bass, 1), (0, 3), (more as u32, 4)];
    let head = [&head[..], if more { &[(2, 9)] } else { &[(0, 1)] }].concat();
    Some((packed(&head), blocks * 256))
}

/// How many samples a packet has, from its first byte.
fn opus(sample: &[u8]) -> Option<u32> {
    let first = *sample.first()?;
    let (config, shift) = (first >> 3, first as u32 >> 3 & 3);
    let frame = match config {
        0..12 => [480, 960, 1920, 2880][shift as usize],
        12..16 => 480 << (shift & 1),
        _ => 120 << shift,
    };
    let count = match first & 3 {
        0 => 1,
        1 | 2 => 2,
        _ => *sample.get(1)? as u32 & 63,
    };
    Some(frame * count)
}
