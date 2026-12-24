//! The secrets of a film, all derived from one random 32-byte master key.

use crate::system::{derive, random, system};
use crate::{Error, Result, bytes};
use serde::{Deserialize, Serialize};
use unicode_normalization::UnicodeNormalization;

/// Video pieces use AES-128-CBC because that is what HLS players can decrypt. Everything else (title, poster, captions, list of
/// pieces, downloads) uses AES-256-GCM, which also detects tampering.
#[derive(Clone)]
pub struct Vault {
    pub master: [u8; 32],
    video: [u8; 16],
    details: [u8; 32],
    downloads: [u8; 32],
}

impl Default for Vault {
    fn default() -> Self {
        Self::from(random())
    }
}

impl From<[u8; 32]> for Vault {
    fn from(master: [u8; 32]) -> Self {
        Self {
            master,
            video: derive(&master, "openscreening video v1")[..16].try_into().unwrap(),
            details: derive(&master, "openscreening details v1"),
            downloads: derive(&master, "openscreening downloads v1"),
        }
    }
}

impl Vault {
    pub fn new(master: &[u8]) -> Result<Self> {
        Ok(Self::from(<[u8; 32]>::try_from(master).map_err(|_| Error::BadKey)?))
    }

    /// Every piece of every quality gets its own start value, so equal pieces never look equal.
    pub fn seal_piece(&self, data: &[u8], rendition: u32, piece: u32) -> Result<Vec<u8>> {
        let mut iv = [0; 16];
        iv[8..12].copy_from_slice(&rendition.to_be_bytes());
        iv[12..].copy_from_slice(&piece.to_be_bytes());
        system().cbc_seal(&self.video, &iv, data).ok_or(Error::Encryption)
    }

    pub fn seal_details(&self, data: &[u8]) -> Result<Vec<u8>> {
        seal(&self.details, data, b"")
    }

    pub fn open_details(&self, sealed: &[u8]) -> Result<Vec<u8>> {
        open(&self.details, sealed, b"").ok_or(Error::Encryption)
    }

    /// Each chunk is tied to its file and its place, so that nobody can swap them.
    pub fn seal_chunk(&self, data: &[u8], file: &str, index: u64) -> Result<Vec<u8>> {
        seal(&self.downloads, data, format!("{file} {index}").as_bytes())
    }

    pub fn open_chunk(&self, sealed: &[u8], file: &str, index: u64) -> Result<Vec<u8>> {
        open(&self.downloads, sealed, format!("{file} {index}").as_bytes()).ok_or(Error::Encryption)
    }
}

/// Nonce, then ciphertext, then tag: the order WebCrypto expects after the nonce.
fn seal(key: &[u8; 32], data: &[u8], about: &[u8]) -> Result<Vec<u8>> {
    let nonce: [u8; 12] = random();
    let sealed = system().gcm_seal(key, &nonce, data, about).ok_or(Error::Encryption)?;
    Ok([&nonce[..], &sealed].concat())
}

fn open(key: &[u8; 32], sealed: &[u8], about: &[u8]) -> Option<Vec<u8>> {
    let (nonce, rest) = sealed.split_at_checked(12)?;
    system().gcm_open(key, nonce.try_into().unwrap(), rest, about)
}

/// The master key, locked with a password. Safe to store next to the film.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Lock {
    pub rounds: u32,
    #[serde(with = "bytes")]
    pub salt: Vec<u8>,
    #[serde(with = "bytes")]
    pub sealed: Vec<u8>,
}

impl Lock {
    pub const ROUNDS: u32 = 600_000;

    pub fn new(master: &[u8; 32], password: &str, rounds: u32) -> Result<Self> {
        let salt: [u8; 16] = random();
        Ok(Self { rounds, salt: salt.to_vec(), sealed: seal(&Self::key(password, &salt, rounds), master, b"")? })
    }

    pub fn open(&self, password: &str) -> Result<Vec<u8>> {
        open(&Self::key(password, &self.salt, self.rounds), &self.sealed, b"").ok_or(Error::WrongPassword)
    }

    /// The same letters give the same key, whichever keyboard typed them.
    pub fn key(password: &str, salt: &[u8], rounds: u32) -> [u8; 32] {
        system().stretch(password.nfkc().collect::<String>().as_bytes(), salt, rounds)
    }
}
