//! What OpenScreening does on every system: it locks films, writes their pages, keeps track of them, and decides what to send.
//!
//! The engine never touches the network, and never decodes a film. A system does these best itself: on a Mac that is the app,
//! elsewhere the command line in `screening/`.

pub mod captions;
pub mod ffi;
pub mod film;
pub mod ladder;
pub mod library;
pub mod mp4;
pub mod notes;
pub mod relay;
pub mod storage;
pub mod system;
pub mod vault;
pub mod version;

use std::fmt;

/// Everything that can go wrong here. The apps show the text, and know the kind by its code.
#[derive(Debug, Clone, PartialEq)]
pub enum Error {
    BadKey,
    WrongPassword,
    Encryption,
    BadRange,
    NoStorage,
    NotCaptions,
    Unknown,
    Broken(String),
    File(String),
}

pub type Result<T> = std::result::Result<T, Error>;

impl Error {
    pub fn code(&self) -> &'static str {
        match self {
            Self::BadKey => "badKey",
            Self::WrongPassword => "wrongPassword",
            Self::Encryption => "encryption",
            Self::BadRange => "badRange",
            Self::NoStorage => "noStorage",
            Self::NotCaptions => "notCaptions",
            Self::Unknown => "unknown",
            Self::Broken(_) => "broken",
            Self::File(_) => "file",
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str(match self {
            Self::BadKey => "The key has the wrong length.",
            Self::WrongPassword => "That password does not open this film.",
            Self::Encryption => "Encryption failed.",
            Self::BadRange => "This part of the file can't be read.",
            Self::NoStorage => "Connect the storage of this film first.",
            Self::NotCaptions => "This is not an SRT or WebVTT file.",
            Self::Unknown => "This film is not in the library.",
            Self::Broken(what) | Self::File(what) => what,
        })
    }
}

impl std::error::Error for Error {}
impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Self::File(e.to_string())
    }
}
impl From<serde_json::Error> for Error {
    fn from(e: serde_json::Error) -> Self {
        Self::Broken(e.to_string())
    }
}

/// Bytes in JSON, as base64. Swift writes them the same way.
pub(crate) mod bytes {
    use base64::{Engine, engine::general_purpose::STANDARD};
    use serde::{Deserialize, Deserializer, Serializer, de::Error};

    pub fn serialize<S: Serializer>(data: &[u8], s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&STANDARD.encode(data))
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
        STANDARD.decode(String::deserialize(d)?).map_err(D::Error::custom)
    }
}

/// Bytes in an address: without the characters that mean something there.
pub fn base64_url(data: &[u8]) -> String {
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    URL_SAFE_NO_PAD.encode(data)
}

pub fn from_base64_url(text: &str) -> Option<Vec<u8>> {
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    URL_SAFE_NO_PAD.decode(text).ok()
}
