//! Which films browsers can play as they are. Their picture stays untouched: converting takes long, and the picture never gets
//! better by it.

use crate::ladder::{self, FilmInfo, Output};
use crate::matroska::Bits;
use serde::{Deserialize, Serialize};

/// More than this stutters on many connections.
pub const HEAVY: u64 = 20_000_000;

/// A player shows nothing before it has a whole piece, and a piece can only start with a whole picture. Seconds.
pub const LONGEST: f64 = 20.;

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Codec {
    /// Every browser plays it.
    H264,
    /// Only devices of the last years play it.
    Hevc,
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Way {
    Keep,
    /// Browsers could play it, but it needs a fast connection.
    Heavy,
    Convert,
}

/// What has to be known about the picture of a film.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Picture {
    pub codec: Codec,
    /// For each colour.
    pub depth: u32,
    /// Colours have half the picture's width and height, as browsers want it.
    pub is_usual: bool,
    pub is_interlaced: bool,
    /// Neither turned nor stretched.
    pub is_plain: bool,
    /// Bits per second.
    pub bitrate: u64,
}

impl Picture {
    /// Reads the box for the decoder: `avcC` or `hvcC`, without its head.
    pub fn new(codec: Codec, config: &[u8], is_plain: bool, bitrate: u64) -> Self {
        let found = match codec {
            Codec::H264 => avc(config),
            Codec::Hevc => hevc(config),
            Codec::Other => None,
        };
        let codec = if found.is_some() { codec } else { Codec::Other };
        let (depth, is_usual, is_interlaced) = found.unwrap_or((8, false, false));
        Self { codec, depth, is_usual, is_interlaced, is_plain, bitrate }
    }

    pub fn way(&self, film: &FilmInfo) -> Way {
        let deepest = match self.codec {
            Codec::H264 => 8,
            Codec::Hevc => 10,
            Codec::Other => return Way::Convert,
        };
        let plays = self.depth <= deepest && self.is_usual && !self.is_interlaced && self.is_plain && ladder::size(film.width, film.height) <= 2160;
        match plays {
            false => Way::Convert,
            true if self.bitrate > HEAVY => Way::Heavy,
            true => Way::Keep,
        }
    }
}

/// What to make besides the film's own picture: for slow connections, and for browsers that can't play it.
pub fn beside(film: &FilmInfo, codec: Codec, bitrate: u64) -> Vec<Output> {
    let own = ladder::size(film.width, film.height) as f64;
    let mut outputs = ladder::outputs(film, false);
    if codec == Codec::H264 {
        outputs.retain(|o| o.bitrate as u64 * 5 <= bitrate * 3);
        return outputs;
    }
    for o in &mut outputs {
        // H.264 needs about twice as much for the same picture. Even more would not bring back what isn't there.
        o.bitrate = o.bitrate.min((2. * bitrate as f64 * (o.size as f64 / own).powf(1.5)) as u32);
    }
    outputs
}

fn hevc(config: &[u8]) -> Option<(u32, bool, bool)> {
    let (flags, colours, depth) = (config.get(6)?, config.get(16)? & 3, config.get(17)? & 7);
    Some((depth as u32 + 8, colours == 1, flags & 0xC0 == 0x40))
}

fn avc(config: &[u8]) -> Option<(u32, bool, bool)> {
    let length = u16::from_be_bytes([*config.get(6)?, *config.get(7)?]) as usize;
    // After two zeros comes a 3 that means nothing.
    let mut sps: Vec<u8> = vec![];
    for byte in config.get(8..8 + length)? {
        if *byte != 3 || !sps.ends_with(&[0, 0]) {
            sps.push(*byte);
        }
    }
    let mut b = Bits(&sps, 8);
    let profile = b.take(8)?;
    b.take(16)?;
    b.exp()?;
    let (mut colours, mut depth) = (1, 8);
    if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(&profile) {
        colours = b.exp()?;
        if colours == 3 {
            b.take(1)?;
        }
        depth = 8 + b.exp()?.max(b.exp()?);
        b.take(1)?;
        if b.take(1)? == 1 {
            for list in 0..if colours == 3 { 12 } else { 8 } {
                if b.take(1)? == 1 {
                    scaling(&mut b, if list < 6 { 16 } else { 64 })?;
                }
            }
        }
    }
    b.exp()?;
    match b.exp()? {
        0 => b.exp().map(|_| ())?,
        1 => {
            b.take(1)?;
            b.exp()?;
            b.exp()?;
            for _ in 0..b.exp()? {
                b.exp()?;
            }
        }
        _ => {}
    }
    b.exp()?;
    b.take(1)?;
    b.exp()?;
    b.exp()?;
    Some((depth, colours == 1, b.take(1)? == 0))
}

fn scaling(b: &mut Bits, count: usize) -> Option<()> {
    let (mut last, mut next) = (8, 8);
    for _ in 0..count {
        if next != 0 {
            let code = b.exp()? as i32;
            next = (last + if code % 2 == 1 { (code + 1) / 2 } else { -code / 2 }) & 0xFF;
        }
        last = if next == 0 { last } else { next };
    }
    Some(())
}
