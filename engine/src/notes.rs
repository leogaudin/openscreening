//! What viewers wrote about moments of a film. Notes travel as plain text, in any message.

use crate::system::random;
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Note {
    pub id: String,
    /// Seconds.
    pub time: f64,
    pub text: String,
    #[serde(default)]
    pub author: String,
}

impl Note {
    pub fn new(time: f64, text: &str, author: &str) -> Self {
        Self { id: uuid(), time, text: text.to_owned(), author: author.to_owned() }
    }
}

pub(crate) fn uuid() -> String {
    let mut b: [u8; 16] = random();
    b[6] = b[6] & 0x0F | 0x40;
    b[8] = b[8] & 0x3F | 0x80;
    let hex = crate::system::hex(&b).to_uppercase();
    [&hex[..8], &hex[8..12], &hex[12..16], &hex[16..20], &hex[20..]].join("-")
}

/// Finds the notes in a message: lines that start with a time, as the player writes them or as people type them.
/// A line without a time continues the note above it, and `— Name` signs the notes before it.
pub fn parse(message: &str) -> Vec<Note> {
    let (mut notes, mut unsigned) = (Vec::<Note>::new(), 0);
    for line in message.lines() {
        // Mail programs put quote marks in front, people put bullets.
        let mut line = line.trim();
        while let Some(rest) =
            line.strip_prefix(['>', '*', '•']).or_else(|| line.strip_prefix('-').filter(|rest| rest.starts_with(char::is_whitespace)))
        {
            line = rest.trim_start();
        }
        if let Some((time, text)) = timed(line) {
            notes.push(Note::new(time, text, ""));
        } else if let Some(name) = ["—", "–", "--"].iter().find_map(|dash| line.strip_prefix(dash)).map(str::trim).filter(|name| !name.is_empty())
        {
            notes[unsigned..].iter_mut().for_each(|note| note.author = name.to_owned());
            unsigned = notes.len();
        } else if !line.is_empty() && notes.len() > unsigned {
            let last = notes.last_mut().unwrap();
            last.text = format!("{} {line}", last.text);
        }
    }
    notes
}

/// `1:02:03.5 - text`: the time in seconds, and the text.
fn timed(line: &str) -> Option<(f64, &str)> {
    let end = line.find(|c: char| !(c.is_ascii_digit() || matches!(c, ':' | '.' | ','))).unwrap_or(line.len());
    let clock = line[..end].trim_end_matches(':');
    let rest = &line[clock.len()..];
    let parts: Vec<&str> = clock.split(':').collect();
    let (hours, minutes, seconds) = match parts[..] {
        [m, s] => ("0", m, s),
        [h, m, s] => (h, m, s),
        _ => return None,
    };
    let whole = seconds.split(['.', ',']).next()?;
    if !(1..=2).contains(&minutes.len()) || whole.len() != 2 || seconds.ends_with(['.', ',']) {
        return None;
    }
    let number = |text: &str| text.replace(',', ".").parse::<f64>().ok();
    let (hours, minutes, seconds) = (number(hours)?, number(minutes)?, number(seconds)?);
    let rest = rest.trim_start().strip_prefix(['-', '–', '—', ':']).filter(|text| text.starts_with(char::is_whitespace)).unwrap_or(rest);
    let text = rest.trim();
    (seconds < 60. && !text.is_empty() && rest.starts_with(char::is_whitespace)).then_some((hours * 3600. + minutes * 60. + seconds, text))
}

// ---- For editing apps

/// `01:00:14:07` for a timeline that starts at one hour, as they usually do. Counts without dropped frames.
pub fn timecode(time: f64, rate: f64, start: u64) -> String {
    let base = rate.round().max(1.) as u64;
    let frame = (time * rate).round() as u64 + start * 3600 * base;
    format!("{:02}:{:02}:{:02}:{:02}", frame / base / 3600, frame / base / 60 % 60, frame / base % 60, frame % base)
}

fn in_order(notes: &[Note]) -> Vec<&Note> {
    let mut notes: Vec<_> = notes.iter().collect();
    notes.sort_by(|a, b| a.time.total_cmp(&b.time));
    notes
}

/// The marker list that DaVinci Resolve imports: Timelines > Import > Timeline Markers from EDL.
pub fn resolve(notes: &[Note], title: &str, rate: f64, start: u64) -> String {
    let mut out = format!("TITLE: {}\nFCM: NON-DROP FRAME\n", title.lines().collect::<Vec<_>>().join(" "));
    for (i, note) in in_order(notes).into_iter().enumerate() {
        let (from, to) = (timecode(note.time, rate, start), timecode(note.time + 1. / rate, rate, start));
        let text = [&note.author, &note.text]
            .into_iter()
            .filter(|t| !t.is_empty())
            .map(String::as_str)
            .collect::<Vec<_>>()
            .join(": ")
            .replace('|', "/");
        out += &format!("\n{:03}  001      V     C        {from} {to} {from} {to}  \n |C:ResolveColorYellow |M:{text} |D:1\n", i + 1);
    }
    out.replace('\n', "\r\n") // As Resolve writes them.
}

/// For spreadsheets.
pub fn csv(notes: &[Note], rate: f64, start: u64) -> String {
    let cell = |s: &str| {
        // A leading = + - @ would run as a formula in a spreadsheet, and notes come from outside.
        let quote = if s.starts_with(['=', '+', '-', '@', '\t']) { "'" } else { "" };
        format!("\"{quote}{}\"", s.replace('"', "\"\""))
    };
    let rows = in_order(notes)
        .into_iter()
        .map(|n| format!("{},{:.2},{},{}\n", timecode(n.time, rate, start), n.time, cell(&n.text), cell(&n.author)));
    format!("Timecode,Seconds,Note,From\n{}", rows.collect::<String>())
}
