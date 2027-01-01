//! Cuts a film's own picture into pieces that stand alone, without converting it.
//!
//! Most HEVC films, and some others, have pictures that show just before a key picture, but need it: they come after it in the
//! file, and need those before it too. Whoever starts at that key picture can't decode them, and browsers leave a hole there. So
//! they go to the end of the piece before, after a second copy of the key picture that is on for no time. The next piece starts
//! with the key picture itself, which says that nothing before it matters.

use crate::film::{Piece, Rendition};
use crate::movie::{atom, full};
use crate::mp4::{boxed, inside, number};
use crate::original::LONGEST;
use crate::vault::Vault;
use crate::{Error, Result};
use std::fs::File;
use std::io::Write;
use std::path::Path;

/// The kind of picture in H.264 that forgets everything before it, and two kinds in HEVC.
const IDR: u8 = 5;
const CRA: u8 = 21;
const BLA_N_LP: u8 = 18;

/// Fine enough that one tick is nothing.
const FINE: u32 = 10_000;

#[derive(Clone)]
struct Sample {
    data: Vec<u8>,
    /// When it shows, in ticks, and for how long.
    time: i64,
    length: i64,
    is_key: bool,
}

/// A file with the film's own picture, which grows while the system reads the film.
pub struct Splicer {
    vault: Vault,
    out: File,
    made: Rendition,
    length: f64,
    /// Where the pieces of another quality end, if this one has to be cut like it. Seconds.
    ends: Option<Vec<f64>>,
    /// Ticks to take off every time, once the first picture has said how many.
    early: Option<Option<i64>>,
    rest: Vec<u8>,
    track: Option<Track>,
    /// The next piece, and the pictures since the last key picture.
    piece: Vec<Sample>,
    group: Vec<Sample>,
}

struct Track {
    id: u32,
    scale: u32,
    /// Ticks that one tick of the source has here.
    factor: i64,
    /// Ticks of the source between its clock and the film's.
    shift: i64,
    /// Length, size and flags of samples that don't say theirs.
    usual: [u32; 3],
    is_hevc: bool,
    /// Bytes of the number before each part of a picture.
    prefix: usize,
}

impl Splicer {
    pub fn new(file: &Path, size: (u32, u32), length: f64, number: u32, is_hdr: bool, vault: Vault) -> Result<Self> {
        let name = file.file_name().unwrap_or_default().to_string_lossy().into_owned();
        let made = Rendition { number: Some(number), original: true, hdr: is_hdr, ..Rendition::new(name, size.0, size.1, vec![], false, vec![]) };
        Ok(Self { vault, out: File::create(file)?, made, length, ends: None, early: None, rest: vec![], track: None, piece: vec![], group: vec![] })
    }

    /// For a converted picture that joins a film with its own: browsers change between the two only where both are cut.
    pub fn like(mut self, ends: Vec<f64>) -> Self {
        (self.ends, self.made.original) = (Some(ends), false);
        self
    }

    /// The film starts with its first picture. Apple's writer gives that one another time, and doesn't say which.
    pub fn from_zero(self) -> Self {
        Self { early: Some(None), ..self }
    }

    /// Takes the next bytes of an MP4 file in fragments with nothing but the picture, however they are cut.
    pub fn push(&mut self, data: &[u8]) -> Result<()> {
        self.rest.extend_from_slice(data);
        let rest = std::mem::take(&mut self.rest);
        let (mut at, mut fragment) = (0, None);
        while let Some((kind, size)) = boxed(&rest[at..]).filter(|(_, size)| at + size <= rest.len()) {
            let whole = &rest[at..at + size];
            match kind {
                b"ftyp" => self.made.header = whole.to_vec(),
                b"moov" => {
                    let (track, moov) = Track::new(whole).ok_or_else(broken)?;
                    self.made.header.extend(moov);
                    self.track = Some(track);
                }
                b"moof" => {
                    fragment = Some(at);
                    at += size;
                    continue;
                }
                b"mdat" => {
                    if let Some(start) = fragment.take() {
                        let samples = self.track.as_ref().and_then(|track| track.samples(&rest[start..at + size])).ok_or_else(broken)?;
                        samples.into_iter().try_for_each(|sample| self.add(sample))?;
                    }
                }
                _ => {}
            }
            at += size;
        }
        self.rest = rest[fragment.unwrap_or(at)..].to_vec();
        Ok(())
    }

    pub fn finish(mut self) -> Result<Rendition> {
        self.close_group()?;
        let end = self.piece.iter().map(|s| s.time + s.length).max().unwrap_or(0);
        self.cut(end)?;
        let Rendition { file, width, height, header, pieces, number, original, hdr, .. } = self.made;
        if pieces.is_empty() {
            return Err(Error::Broken("No video came out.".into()));
        }
        Ok(Rendition { number, original, hdr, ..Rendition::new(file, width, height, header, false, pieces) })
    }

    fn add(&mut self, mut sample: Sample) -> Result<()> {
        if let Some(early) = &mut self.early {
            sample.time -= *early.get_or_insert(sample.time);
        }
        if sample.is_key {
            self.close_group()?;
        }
        // Nothing can be shown before the first key picture.
        if sample.is_key || !self.group.is_empty() {
            self.group.push(sample);
        }
        Ok(())
    }

    fn seconds(&self, ticks: i64) -> f64 {
        ticks as f64 / self.track.as_ref().map_or(1., |track| track.scale as f64)
    }

    /// All pictures up to the next key picture are here: now it is known which of them show before their own.
    fn close_group(&mut self) -> Result<()> {
        let Some(track) = &self.track else { return Ok(()) };
        let mut group = std::mem::take(&mut self.group).into_iter();
        let Some(mut key) = group.next() else { return Ok(()) };
        let (early, late): (Vec<_>, Vec<_>) = group.partition(|sample| sample.time < key.time);
        let (is_hevc, prefix) = (track.is_hevc, track.prefix);
        // In H.264, pictures after a key picture of the lesser kind may still name some from before it.
        let is_start = is_hevc || parts(&key.data, prefix).any(|(head, _)| head & 0x1F == IDR);
        if let Some(first) = self.piece.first() {
            let length = self.length / if self.made.pieces.len() < 4 { 2. } else { 1. };
            let is_due = match &self.ends {
                Some(ends) => ends.get(self.made.pieces.len()).is_some_and(|end| self.seconds(key.time) + 0.03 >= *end),
                None => self.seconds(key.time - first.time) + 0.01 >= length,
            };
            if !is_due || !is_start || !(early.is_empty() || is_hevc) {
                key.is_key = is_start && early.is_empty();
                self.piece.push(key);
                self.piece.extend(early);
                self.piece.extend(late);
                // No need to keep what will not be used.
                let length = self.piece.iter().map(|s| s.time + s.length).max().unwrap_or(0) - self.piece[0].time;
                if self.seconds(length) > 3. * LONGEST {
                    self.piece.iter_mut().for_each(|sample| sample.data = vec![]);
                }
                return Ok(());
            }
            if !early.is_empty() {
                self.piece.push(Sample { time: key.time - 1, is_key: false, ..key.clone() });
                self.piece.extend(early);
            }
            self.cut(key.time)?;
        }
        if is_hevc {
            stand_alone(&mut key.data, prefix);
        }
        self.piece = vec![key];
        self.piece.extend(late);
        Ok(())
    }

    /// Locks what is there as one piece that lasts until `end`, and writes it.
    fn cut(&mut self, end: i64) -> Result<()> {
        let mut samples = std::mem::take(&mut self.piece);
        let Some(track) = self.track.as_ref().filter(|_| !samples.is_empty()) else { return Ok(()) };
        // Each picture stays on until the next one comes.
        let mut order: Vec<_> = (0..samples.len()).collect();
        order.sort_by_key(|i| samples[*i].time);
        for two in order.windows(2) {
            samples[two[0]].length = samples[two[1]].time - samples[two[0]].time;
        }
        let (start, last) = (samples[order[0]].time.max(0), order[order.len() - 1]);
        samples[last].length = (end - samples[last].time).max(1);

        let mut turn = start;
        let list = samples.iter().flat_map(|s| {
            let flags = if s.is_key { 0x0200_0000u32 } else { 0x0101_0000 };
            let row = [s.length as u32, s.data.len() as u32, flags, (s.time - turn) as i32 as u32];
            turn += s.length;
            row.map(u32::to_be_bytes)
        });
        let list = list.collect::<Vec<_>>().concat();
        let index = self.made.pieces.len() as u32;
        let moof = |place: u32| {
            let run = full(b"trun", 1, 0xF01, &[&(samples.len() as u32).to_be_bytes(), &place.to_be_bytes(), &list]);
            let head = [full(b"tfhd", 0, 0x20000, &[&track.id.to_be_bytes()]), full(b"tfdt", 1, 0, &[&(start as u64).to_be_bytes()])].concat();
            atom(b"moof", &[&full(b"mfhd", 0, 0, &[&(index + 1).to_be_bytes()]), &atom(b"traf", &[&head, &run])])
        };
        let size = moof(0).len() as u32;
        let data: Vec<_> = samples.iter().map(|s| &s.data[..]).collect();
        let sealed = self.vault.seal_piece(&[moof(size + 8), atom(b"mdat", &data)].concat(), self.made.number.unwrap_or(0), index)?;
        self.out.write_all(&sealed)?;
        let offset = self.made.pieces.last().map_or(0, |p| p.offset + p.length);
        self.made.pieces.push(Piece { offset, length: sealed.len() as u64, duration: self.seconds(end - start) });
        Ok(())
    }
}

fn broken() -> Error {
    Error::Broken("The picture of this film could not be cut.".into())
}

/// The first byte of each part of a picture, and where it is.
fn parts(data: &[u8], prefix: usize) -> impl Iterator<Item = (u8, usize)> {
    let mut at = 0;
    std::iter::from_fn(move || {
        let size = data.get(at..at + prefix)?.iter().fold(0, |all, b| all << 8 | *b as usize);
        let place = at + prefix;
        at = place + size;
        Some((*data.get(place)?, place))
    })
}

/// A key picture that may have needy ones after it becomes one that has none.
fn stand_alone(data: &mut [u8], prefix: usize) {
    let found: Vec<_> = parts(data, prefix).filter(|(head, _)| head >> 1 & 0x3F == CRA).collect();
    for (head, place) in found {
        data[place] = head & 0x81 | BLA_N_LP << 1;
    }
}

impl Track {
    /// Also gives the film's head as the player gets it: on the film's own clock, and with the name that Apple's devices want.
    fn new(moov: &[u8]) -> Option<(Self, Vec<u8>)> {
        let parts = &moov[8..];
        let trak = inside(parts, b"trak").next()?;
        let (tkhd, mdia, mvhd) = (inside(trak, b"tkhd").next()?, inside(trak, b"mdia").next()?, inside(parts, b"mvhd").next()?);
        let mdhd = inside(mdia, b"mdhd").next()?;
        // Version 1 has longer dates in front.
        let long = |b: &[u8]| if b[0] == 1 { 8 } else { 0 };
        let (id, scale, whole) = (number(tkhd, 12 + long(tkhd))?, number(mdhd, 12 + long(mdhd))?.max(1), number(mvhd, 12 + long(mvhd))?.max(1));
        let factor = FINE.div_ceil(scale);

        let mut shift = 0;
        if let Some(elst) = inside(trak, b"edts").next().and_then(|edts| inside(edts, b"elst").next()) {
            for edit in elst.get(8..)?.chunks_exact(if elst[0] == 1 { 20 } else { 12 }) {
                let (length, from) = match elst[0] {
                    1 => (i64::from_be_bytes(edit[..8].try_into().ok()?), i64::from_be_bytes(edit[8..16].try_into().ok()?)),
                    _ => (number(edit, 0)? as i64, number(edit, 4)? as i32 as i64),
                };
                if from >= 0 {
                    shift -= from;
                    break;
                }
                shift += length * scale as i64 / whole as i64;
            }
        }
        let trex = inside(parts, b"mvex").flat_map(|mvex| inside(mvex, b"trex").collect::<Vec<_>>()).find(|t| number(t, 4) == Some(id));
        let usual = [12, 16, 20].map(|at| trex.and_then(|t| number(t, at)).unwrap_or(0));

        let mut new = rebuilt(parts, scale * factor);
        let find = |data: &[u8], name: &[u8; 4]| data.windows(4).position(|w| w == name);
        let (hevc, avc) = (find(&new, b"hvcC"), find(&new, b"avcC"));
        let last = hevc.map_or_else(|| avc.and_then(|at| new.get(at + 8)), |at| new.get(at + 25));
        let prefix = (last? & 3) as usize + 1;
        if let Some(at) = find(&new, b"hev1") {
            new[at..at + 4].copy_from_slice(b"hvc1");
        }
        let track = Self { id, scale: scale * factor, factor: factor as i64, shift, usual, is_hevc: hevc.is_some(), prefix };
        Some((track, atom(b"moov", &[&new])))
    }

    /// `data` is a fragment: its list, and the samples.
    fn samples(&self, data: &[u8]) -> Option<Vec<Sample>> {
        let moof = boxed(data)?.1;
        let mut samples = vec![];
        for traf in inside(&data[8..moof], b"traf") {
            let Some(tfhd) = inside(traf, b"tfhd").next().filter(|b| number(b, 4) == Some(self.id)) else { continue };
            let (flags, mut at, mut usual) = (number(tfhd, 0)?, 8, self.usual);
            at += if flags & 0x1 != 0 { 8 } else { 0 } + if flags & 0x2 != 0 { 4 } else { 0 };
            for (value, flag) in usual.iter_mut().zip([0x8, 0x10, 0x20]) {
                if flags & flag != 0 {
                    *value = number(tfhd, at)?;
                    at += 4;
                }
            }
            let tfdt = inside(traf, b"tfdt").next()?;
            let mut turn = if tfdt[0] == 1 { i64::from_be_bytes(tfdt.get(4..12)?.try_into().ok()?) } else { number(tfdt, 4)? as i64 };
            let mut place = moof + 8;
            for trun in inside(traf, b"trun") {
                let (flags, count, mut at) = (number(trun, 0)?, number(trun, 4)?, 8);
                let mut next = |is_there: bool| -> Option<Option<u32>> {
                    if !is_there {
                        return Some(None);
                    }
                    at += 4;
                    number(trun, at - 4).map(Some)
                };
                if let Some(offset) = next(flags & 0x1 != 0)? {
                    place = offset as usize;
                }
                let first = next(flags & 0x4 != 0)?;
                for i in 0..count {
                    let length = next(flags & 0x100 != 0)?.unwrap_or(usual[0]) as i64;
                    let size = next(flags & 0x200 != 0)?.unwrap_or(usual[1]) as usize;
                    let own = next(flags & 0x400 != 0)?;
                    let about = own.or(first.filter(|_| i == 0)).unwrap_or(usual[2]);
                    let late = next(flags & 0x800 != 0)?.unwrap_or(0) as i32 as i64;
                    let (time, data) = ((turn + late + self.shift) * self.factor, data.get(place..place + size)?.to_vec());
                    samples.push(Sample { data, time, length: length * self.factor, is_key: about & 0x10000 == 0 });
                    turn += length;
                    place += size;
                }
            }
        }
        Some(samples)
    }
}

/// The same boxes without edits, and with another number of ticks per second.
fn rebuilt(data: &[u8], scale: u32) -> Vec<u8> {
    let (mut new, mut at) = (vec![], 0);
    while let Some((kind, size)) = boxed(&data[at..]).filter(|(_, size)| at + size <= data.len()) {
        let whole = &data[at..at + size];
        match kind {
            b"edts" => {}
            b"trak" | b"mdia" => new.extend(atom(kind, &[&rebuilt(&whole[8..], scale)])),
            b"mdhd" => {
                let place = new.len() + 8 + if whole[8] == 1 { 20 } else { 12 };
                new.extend_from_slice(whole);
                new[place..place + 4].copy_from_slice(&scale.to_be_bytes());
            }
            _ => new.extend_from_slice(whole),
        }
        at += size;
    }
    new
}
