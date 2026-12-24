//! What the engine borrows from the system it runs on: encryption and random numbers.
//!
//! Apple's systems lend theirs, so that the app contains no encryption of its own, which would need papers for the App Store.
//! Everywhere else the engine brings well-known libraries.

use std::sync::OnceLock;

pub trait System: Send + Sync {
    fn random(&self, out: &mut [u8]);
    fn sha256(&self, data: &[u8]) -> [u8; 32];
    fn hmac(&self, key: &[u8], data: &[u8]) -> [u8; 32];
    /// PBKDF2 with HMAC-SHA-256.
    fn stretch(&self, password: &[u8], salt: &[u8], rounds: u32) -> [u8; 32];
    /// AES-128-CBC with PKCS #7 padding.
    fn cbc_seal(&self, key: &[u8; 16], iv: &[u8; 16], data: &[u8]) -> Option<Vec<u8>>;
    /// AES-256-GCM: the result is the ciphertext, then the tag.
    fn gcm_seal(&self, key: &[u8; 32], nonce: &[u8; 12], data: &[u8], about: &[u8]) -> Option<Vec<u8>>;
    fn gcm_open(&self, key: &[u8; 32], nonce: &[u8; 12], sealed: &[u8], about: &[u8]) -> Option<Vec<u8>>;
}

static SYSTEM: OnceLock<Box<dyn System>> = OnceLock::new();

/// Lends the engine the encryption of the system. Once, before anything else.
pub fn lend(system: Box<dyn System>) {
    let _ = SYSTEM.set(system);
}

pub(crate) fn system() -> &'static dyn System {
    #[cfg(feature = "encryption")]
    return &**SYSTEM.get_or_init(|| Box::new(own::Own));
    #[cfg(not(feature = "encryption"))]
    return &**SYSTEM.get().expect("the app has to lend its encryption first");
}

pub fn random<const N: usize>() -> [u8; N] {
    let mut out = [0; N];
    system().random(&mut out);
    out
}

pub(crate) fn hex(data: &[u8]) -> String {
    data.iter().map(|b| format!("{b:02x}")).collect()
}

/// HKDF with SHA-256 and without a salt, for up to 32 bytes.
pub(crate) fn derive(master: &[u8], purpose: &str) -> [u8; 32] {
    let key = system().hmac(&[0; 32], master);
    system().hmac(&key, &[purpose.as_bytes(), &[1]].concat())
}

#[cfg(feature = "encryption")]
mod own {
    use super::System;
    use aes::cipher::{BlockModeEncrypt, KeyIvInit, block_padding::Pkcs7};
    use ring::{aead, digest, hmac, pbkdf2, rand};
    use std::num::NonZeroU32;

    pub struct Own;

    fn key(key: &[u8; 32]) -> Option<aead::LessSafeKey> {
        aead::UnboundKey::new(&aead::AES_256_GCM, key).ok().map(aead::LessSafeKey::new)
    }

    impl System for Own {
        fn random(&self, out: &mut [u8]) {
            rand::SecureRandom::fill(&rand::SystemRandom::new(), out).expect("the system has no random numbers");
        }
        fn sha256(&self, data: &[u8]) -> [u8; 32] {
            digest::digest(&digest::SHA256, data).as_ref().try_into().unwrap()
        }
        fn hmac(&self, key: &[u8], data: &[u8]) -> [u8; 32] {
            hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, key), data).as_ref().try_into().unwrap()
        }
        fn stretch(&self, password: &[u8], salt: &[u8], rounds: u32) -> [u8; 32] {
            let mut out = [0; 32];
            pbkdf2::derive(pbkdf2::PBKDF2_HMAC_SHA256, NonZeroU32::new(rounds).unwrap_or(NonZeroU32::MIN), salt, password, &mut out);
            out
        }
        fn cbc_seal(&self, key: &[u8; 16], iv: &[u8; 16], data: &[u8]) -> Option<Vec<u8>> {
            Some(cbc::Encryptor::<aes::Aes128>::new(key.into(), iv.into()).encrypt_padded_vec::<Pkcs7>(data))
        }
        fn gcm_seal(&self, k: &[u8; 32], nonce: &[u8; 12], data: &[u8], about: &[u8]) -> Option<Vec<u8>> {
            let mut out = data.to_vec();
            key(k)?.seal_in_place_append_tag(aead::Nonce::assume_unique_for_key(*nonce), aead::Aad::from(about), &mut out).ok()?;
            Some(out)
        }
        fn gcm_open(&self, k: &[u8; 32], nonce: &[u8; 12], sealed: &[u8], about: &[u8]) -> Option<Vec<u8>> {
            let mut out = sealed.to_vec();
            let length = key(k)?.open_in_place(aead::Nonce::assume_unique_for_key(*nonce), aead::Aad::from(about), &mut out).ok()?.len();
            out.truncate(length);
            Some(out)
        }
    }
}
