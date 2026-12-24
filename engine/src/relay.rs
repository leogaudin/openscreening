//! What a computer says to a relay. The connection itself is the app's.

use crate::Error;
use serde::{Deserialize, Serialize};
use std::ops::Range;

/// The most that one answer carries.
pub const MOST: u64 = 32 << 20;

/// Who answers for a computer that has no account yet: 43 characters that nobody can guess.
pub fn new_secret() -> String {
    crate::base64_url(&crate::system::random::<32>())
}

pub fn is_secret(text: &str) -> bool {
    text.len() == 43 && text.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// What a viewer needs, as the relay asks for it on the open line.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Question {
    pub id: String,
    pub film: String,
    pub file: String,
    pub range: Option<String>,
}

impl Question {
    /// Which bytes to send, and how to describe them when it is a part of the file.
    pub fn answer(&self, size: u64) -> Option<(Range<u64>, Option<String>)> {
        let part = range(self.range.as_deref(), size)?;
        let about = self.range.as_ref().map(|_| format!("bytes {}-{}/{size}", part.start, part.end - 1));
        Some((part, about))
    }
}

/// `bytes=0-99`, or `bytes=100-` for the rest. Whole files only when they are small.
pub fn range(text: Option<&str>, size: u64) -> Option<Range<u64>> {
    let Some(text) = text else { return (size <= MOST).then_some(0..size) };
    let (first, last) = text.strip_prefix("bytes=")?.split_once('-')?;
    let number = |t: &str| t.bytes().all(|b| b.is_ascii_digit()).then(|| t.parse::<u64>().ok()).flatten();
    let first = number(first)?;
    let end = if last.is_empty() { size } else { number(last)?.saturating_add(1).min(size) }.min(first.saturating_add(MOST));
    (first < end).then_some(first..end)
}

/// What the relay means when it says no.
pub fn trouble(status: u16, code: &str) -> Error {
    Error::Broken(match code {
        "key" => "The relay did not accept this key.".into(),
        "setup" => "This relay has no key yet. Set ACCESS_KEY there first.".into(),
        "signature" | "app" | "product" | "account" => "The relay did not accept this purchase.".into(),
        "refunded" => "This purchase was refunded.".into(),
        "blocked" => "The relay has blocked this account.".into(),
        "" => format!("There is no relay at this address ({status})."),
        _ => format!("The relay answered with an error ({status}, {code})."),
    })
}
