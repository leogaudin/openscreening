use crate::film::Download;
use crate::tracks::language;
use crate::{Error, Result};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Captions {
    pub label: String,
    pub language: String,
    /// The text, until it is locked into a file of its own. Films from before 26 December 2026 have it here.
    #[serde(default)]
    pub vtt: String,
    /// A film can have forty of them. So viewers get the one they choose, and only then.
    #[serde(default)]
    pub file: Option<Download>,
}

impl Captions {
    /// Reads .vtt or .srt. `film.fr.srt` gives French; without a language in the name it is English.
    pub fn new(file_name: &str, file: &[u8]) -> Result<Self> {
        let code = file_name.rsplit('.').nth(1).filter(|_| file_name.matches('.').count() > 1).unwrap_or("");
        let (language, label) = language(code).unwrap_or(("en".into(), "English".into()));
        Ok(Self { label, language, vtt: web_vtt(&text(file))?, file: None })
    }
}

/// Old subtitle files are often in the letters of old Windows, and some are in UTF-16.
pub fn text(file: &[u8]) -> String {
    let wide = |read: fn([u8; 2]) -> u16| String::from_utf16_lossy(&file[2..].as_chunks::<2>().0.iter().map(|two| read(*two)).collect::<Vec<_>>());
    match file {
        [0xFF, 0xFE, ..] => wide(u16::from_le_bytes),
        [0xFE, 0xFF, ..] => wide(u16::from_be_bytes),
        _ => match std::str::from_utf8(file) {
            Ok(text) => text.to_owned(),
            Err(_) => file.iter().map(|b| if (0x80..0xA0).contains(b) { WINDOWS[*b as usize - 0x80] } else { *b as char }).collect(),
        },
    }
}

/// What Windows-1252 has where Latin-1 has nothing to show.
const WINDOWS: [char; 32] = [
    '€', '\u{81}', '‚', 'ƒ', '„', '…', '†', '‡', 'ˆ', '‰', 'Š', '‹', 'Œ', '\u{8D}', 'Ž', '\u{8F}', '\u{90}', '‘', '’', '“', '”', '•', '–', '—', '˜',
    '™', 'š', '›', 'œ', '\u{9D}', 'ž', 'Ÿ',
];

pub fn web_vtt(text: &str) -> Result<String> {
    let text = text.replace('\u{FEFF}', "").replace("\r\n", "\n").replace('\r', "\n");
    if text.starts_with("WEBVTT") {
        return Ok(text);
    }
    if !text.contains("-->") {
        return Err(Error::NotCaptions);
    }
    // SRT differs in the header, in the comma before the milliseconds, and in marks like {\an8}, which browsers would show.
    let lines = text.split('\n').map(|line| if line.contains("-->") { line.replace(',', ".") } else { without_marks(line) });
    Ok(format!("WEBVTT\n\n{}", lines.collect::<Vec<_>>().join("\n")))
}

fn without_marks(line: &str) -> String {
    let (mut out, mut rest) = (String::new(), line);
    while let Some((before, mark)) = rest.split_once("{\\") {
        let Some((_, after)) = mark.split_once('}') else { break };
        out += before;
        rest = after;
    }
    out + rest
}

/// Text that WebVTT must not read as tags.
pub fn plain(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}
