//! A film that is ready to be shown, and its page.

use crate::captions::Captions;
use crate::storage::Step;
use crate::system::random;
use crate::tracks::Chapter;
use crate::vault::{Lock, Vault};
use crate::{Error, Result, bytes};
use serde::{Deserialize, Serialize};
use std::fs::File;
use std::io::Write;
use std::path::{Path, PathBuf};

/// Who can watch.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Access {
    /// The key is in the page: anyone who finds the page can watch.
    Open,
    /// The key is only in the link, after the `#`. Browsers never send that part anywhere.
    Link,
    /// The key is in the page, locked with a password.
    Password(String),
}

/// How the key of a film travels: what is left of `Access` once the password has done its work.
#[derive(Clone, Debug, PartialEq)]
pub enum Door {
    Open,
    Link,
    Lock(Lock),
}

impl Door {
    pub fn new(access: &Access, vault: &Vault) -> Result<Self> {
        Ok(match access {
            Access::Open => Self::Open,
            Access::Link => Self::Link,
            Access::Password(password) => Self::Lock(Lock::new(&vault.master, password, Lock::ROUNDS)?),
        })
    }
}

/// Sound with a file of its own.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Sound {
    pub label: String,
    pub language: String,
    /// Without a picture: its width and height are 0.
    pub rendition: Rendition,
}

/// One quality of the film: a single file, and where each piece of a few seconds sits in it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Rendition {
    pub file: String,
    pub width: u32,
    pub height: u32,
    pub codecs: String,
    /// Bits per second: the highest piece, and the average.
    pub peak: u64,
    pub average: u64,
    /// The start of the MP4 file. Players need it before any piece, so it travels with the details.
    #[serde(with = "bytes")]
    pub header: Vec<u8>,
    pub pieces: Vec<Piece>,
    /// Its pieces are locked with this number. Until January 2027 it was the place among all qualities and sounds.
    #[serde(default)]
    pub number: Option<u32>,
    /// The film's own picture, and not a converted one.
    #[serde(default)]
    pub original: bool,
    #[serde(default)]
    pub hdr: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Piece {
    pub offset: u64,
    pub length: u64,
    /// Seconds.
    pub duration: f64,
}

impl Rendition {
    pub fn new(file: String, width: u32, height: u32, header: Vec<u8>, audio: bool, pieces: Vec<Piece>) -> Self {
        let (size, time) = pieces.iter().fold((0, 0.), |(s, t), p| (s + p.length, t + p.duration));
        Self {
            file,
            width,
            height,
            codecs: crate::mp4::codecs(&header, width > 0, audio),
            peak: pieces.iter().map(|p| ((p.length * 8) as f64 / p.duration) as u64).max().unwrap_or(0),
            average: if time > 0. { ((size * 8) as f64 / time) as u64 } else { 0 },
            header,
            pieces,
            number: None,
            original: false,
            hdr: false,
        }
    }

    pub fn bytes(&self) -> u64 {
        self.pieces.last().map_or(0, |p| p.offset + p.length)
    }
}

/// A file that viewers can save, or captions. It is locked in chunks, so that the browser can open it piece by piece.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Download {
    /// Also the file's name next to the video.
    pub id: String,
    pub name: String,
    pub size: u64,
}

impl Download {
    /// Must match player.js. A nonce and a tag come with every chunk.
    pub const CHUNK: u64 = 4 << 20;
    pub const SEALED: u64 = Self::CHUNK + 28;
    pub const PREFIX: &str = "d-";

    pub fn sealed_size(size: u64) -> u64 {
        size + size.div_ceil(Self::CHUNK) * (Self::SEALED - Self::CHUNK)
    }
}

/// Everything the player needs to know. Locked before it leaves the computer.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Details {
    pub title: String,
    pub by: String,
    pub note: String,
    pub duration: f64,
    pub width: u32,
    pub height: u32,
    pub frame_rate: f64,
    /// Viewers can write notes about moments of the film.
    pub asks_for_notes: bool,
    /// JPEG.
    #[serde(with = "bytes")]
    pub poster: Vec<u8>,
    pub captions: Vec<Captions>,
    pub renditions: Vec<Rendition>,
    /// With the usual one first. A single sound travels with the picture, which starts sooner, unless the picture is the original.
    #[serde(default)]
    pub sounds: Vec<Sound>,
    #[serde(default)]
    pub chapters: Vec<Chapter>,
    #[serde(default)]
    pub downloads: Vec<Download>,
    /// More qualities are being made, and will join.
    #[serde(default)]
    pub growing: bool,
}

impl Details {
    /// Every file with video, sound or captions, and its size.
    pub fn files(&self) -> impl Iterator<Item = (&str, u64)> {
        let films = self.renditions.iter().chain(self.sounds.iter().map(|s| &s.rendition));
        let captions = self.captions.iter().filter_map(|c| c.file.as_ref());
        films.map(|r| (r.file.as_str(), r.bytes())).chain(captions.map(|c| (c.id.as_str(), Download::sealed_size(c.size))))
    }

    /// Moves the captions into locked files in `folder`.
    pub fn lock_captions(&mut self, vault: &Vault, folder: &Path) -> Result<()> {
        for (i, captions) in self.captions.iter_mut().enumerate().filter(|(_, c)| c.file.is_none()) {
            let (text, id) = (std::mem::take(&mut captions.vtt), format!("captions-{}.bin", i + 1));
            let mut file = File::create(folder.join(&id))?;
            for (chunk, index) in text.as_bytes().chunks(Download::CHUNK as usize).zip(0..) {
                file.write_all(&vault.seal_chunk(chunk, &id, index)?)?;
            }
            captions.file = Some(Download { id, name: String::new(), size: text.len() as u64 });
        }
        Ok(())
    }
}

/// What the page says in the clear.
#[derive(Serialize)]
struct Envelope<'a> {
    #[serde(with = "bytes")]
    details: Vec<u8>,
    /// Folder of the video files, next to the page.
    files: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    key: Option<Key<'a>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    lock: Option<&'a Lock>,
    /// Only next to an open key: the relay writes them into the page for previews and search.
    #[serde(skip_serializing_if = "Option::is_none")]
    note: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    title: Option<&'a str>,
    v: u32,
}

#[derive(Serialize)]
#[serde(transparent)]
struct Key<'a>(#[serde(with = "bytes")] &'a [u8]);

/// A converted film.
#[derive(Clone)]
pub struct Prepared {
    /// Name of the page and of the folder with the video.
    pub slug: String,
    /// Where the video files are now.
    pub folder: PathBuf,
    pub vault: Vault,
    pub details: Details,
}

pub const COVER: &str = "cover.jpg";

impl Prepared {
    pub fn bytes(&self) -> u64 {
        self.details.files().map(|(_, size)| size).sum()
    }

    /// The film's part of the page, as JSON.
    pub fn sealed(&self, door: &Door) -> Result<String> {
        let open = *door == Door::Open;
        let envelope = Envelope {
            details: self.vault.seal_details(&serde_json::to_vec(&self.details)?)?,
            files: format!("{}.files", self.slug),
            key: open.then_some(Key(&self.vault.master)),
            lock: if let Door::Lock(lock) = door { Some(lock) } else { None },
            note: open.then_some(&self.details.note),
            title: open.then_some(&self.details.title),
            v: 1,
        };
        // It stands inside a script element, which a title must not end.
        Ok(serde_json::to_string(&envelope)?.replace('<', "\\u003c"))
    }

    /// The whole page. `address` is where it will be, for link previews.
    pub fn page(&self, door: &Door, address: Option<&str>) -> Result<String> {
        let (start, rest) = PLAYER.split_once("%HEAD%").ok_or(Error::Encryption)?;
        let (middle, end) = rest.split_once("%FILM%").ok_or(Error::Encryption)?;
        Ok([start, &self.head(door, address), middle, &self.sealed(door)?, end].concat())
    }

    /// Only an open film shows its name and cover to search engines and chat apps.
    fn head(&self, door: &Door, address: Option<&str>) -> String {
        if *door != Door::Open {
            return "<title>Private screening</title>\n<meta name=\"robots\" content=\"noindex\">".to_owned();
        }
        let title = escape(&self.details.title);
        let mut head =
            format!("<title>{title}</title>\n<meta property=\"og:title\" content=\"{title}\">\n<meta property=\"og:type\" content=\"video.other\">");
        if !self.details.note.is_empty() {
            head += &format!("\n<meta property=\"og:description\" content=\"{}\">", escape(&self.details.note));
        }
        if let Some(address) = address {
            let cover = format!("{}.files/{COVER}", escape(address));
            head += &format!("\n<meta property=\"og:image\" content=\"{cover}\">\n<meta name=\"twitter:card\" content=\"summary_large_image\">");
        }
        head
    }

    /// What puts the page into a storage, or replaces it. The cover is a file of its own only while everyone may watch.
    pub fn publish(&self, door: &Door, address: &str) -> Result<Vec<Step>> {
        let cover = format!("{}.files/{COVER}", self.slug);
        let page = Step::put(&self.slug, "text/html; charset=utf-8", gzip(self.page(door, Some(address))?.as_bytes())?, true);
        Ok(match door {
            Door::Open => vec![Step::put(&cover, "image/jpeg", self.details.poster.clone(), false), page],
            _ => vec![page, Step::Delete { key: cover }],
        })
    }

    /// What puts a new film into a storage. The page goes last: a link never leads to a film that is still on its way.
    pub fn upload(&self, door: &Door, address: &str) -> Result<Vec<Step>> {
        let files = self
            .details
            .files()
            .map(|(file, size)| Step::put_file(format!("{}.files/{file}", self.slug), self.folder.join(file), size, false));
        Ok(files.chain(self.publish(door, address)?).collect())
    }
}

const PLAYER: &str = include_str!("player.html");

/// A readable name with enough randomness that nobody finds the film by guessing.
pub fn slug(title: &str) -> String {
    let plain = any_ascii::any_ascii(title).to_lowercase();
    let words: Vec<_> = plain.split(|c: char| !c.is_ascii_alphanumeric()).filter(|w| !w.is_empty()).take(6).chain([]).collect();
    if words.is_empty() { tail() } else { format!("{}-{}", words.join("-"), tail()) }
}

/// Twelve characters that can't be mistaken for each other.
pub fn tail() -> String {
    const ALPHABET: &[u8; 31] = b"abcdefghjkmnpqrstuvwxyz23456789";
    let fair = std::iter::repeat_with(random::<32>).flatten().filter(|b| *b < 248);
    fair.take(12).map(|b| ALPHABET[b as usize % 31] as char).collect()
}

fn escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

pub fn gzip(data: &[u8]) -> Result<Vec<u8>> {
    let mut out = flate2::write::GzEncoder::new(vec![], flate2::Compression::default());
    out.write_all(data)?;
    Ok(out.finish()?)
}

/// How good a frame is as a cover: bright enough, with contrast and colour. Title cards and fades score low.
/// The picture has four bytes for each pixel: red, green, blue, and one that doesn't matter.
pub fn appeal(picture: &[u8]) -> f64 {
    let (mut sum, mut squares, mut colour, mut lit) = (0., 0., 0., 0.);
    for px in picture.as_chunks::<4>().0 {
        let [r, g, b] = [px[0], px[1], px[2]].map(|v| v as f64 / 255.);
        let y = 0.21 * r + 0.72 * g + 0.07 * b;
        sum += y;
        squares += y * y;
        colour += r.max(g).max(b) - r.min(g).min(b);
        lit += if y > 0.08 { 1. } else { 0. };
    }
    let n = (picture.len() / 4).max(1) as f64;
    let mean = sum / n;
    let contrast = (squares / n - mean * mean).max(0.).sqrt();
    // White text on black has contrast too, but leaves most of the picture unlit.
    (contrast + 0.7 * colour / n) * (lit / n) * if mean < 0.85 { 1. } else { 0.3 }
}

/// When to look for a cover.
pub fn cover_times(duration: f64) -> Vec<f64> {
    (1..=16).map(|i| duration * i as f64 / 18.).collect()
}
