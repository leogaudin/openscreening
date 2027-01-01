//! The engine for programs in other languages: one call that takes a request as JSON, with bytes next to it where they are large,
//! and answers with JSON or with bytes. `include/openscreening.h` says the same in C.

use crate::captions::Captions;
use crate::film::{self, Access, Details, Piece, Prepared, Rendition};
use crate::ladder::{self, FilmInfo};
use crate::library::{Film, Library, Plan, Secrets};
use crate::notes::{self, Note};
use crate::original::{self, Codec, Picture};
use crate::relay::{self, Question};
use crate::splice::Splicer;
use crate::storage::{self, Storage};
use crate::tracks::{self, Chapter, Cue, Track};
use crate::vault::Vault;
use crate::{Error, Result, bytes, matroska, system, version};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::ffi::c_void;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, LazyLock, Mutex};

type Key = Vec<u8>;

#[derive(Deserialize)]
#[serde(tag = "do", rename_all = "camelCase", rename_all_fields = "camelCase")]
enum Call {
    SealPiece {
        #[serde(with = "bytes")]
        master: Key,
        rendition: u32,
        piece: u32,
    },
    /// A film's key, new and random.
    NewMaster,
    FrameSize {
        width: u32,
        height: u32,
    },
    Outputs {
        film: FilmInfo,
        ultra: bool,
    },
    Bytes {
        film: FilmInfo,
        ultra: bool,
    },
    /// Whether a film's own picture can stay. With the box for the decoder next to it.
    Way {
        film: FilmInfo,
        codec: Codec,
        is_plain: bool,
        bitrate: u64,
    },
    /// What to make besides the film's own picture.
    Beside {
        film: FilmInfo,
        codec: Codec,
        bitrate: u64,
    },
    /// Starts a file with the film's own picture. The answer is its number for the next two.
    Splicer {
        file: PathBuf,
        width: u32,
        height: u32,
        length: f64,
        number: u32,
        is_hdr: bool,
        /// Where the film's own picture is cut, for a converted one.
        ends: Option<Vec<f64>>,
        #[serde(with = "bytes")]
        master: Key,
    },
    /// With the next bytes of the picture, as an MP4 file in fragments.
    Splice {
        splicer: u32,
    },
    /// Ends the file. Nothing when the work was given up.
    Spliced {
        splicer: u32,
        is_whole: bool,
    },
    Rendition {
        file: String,
        width: u32,
        height: u32,
        audio: bool,
        pieces: Vec<Piece>,
    },
    CoverTimes {
        duration: f64,
    },
    Appeal,
    Slug {
        title: String,
    },
    /// With the file next to it.
    Captions {
        name: String,
    },
    /// Which sounds viewers can choose.
    Mixes {
        tracks: Vec<Track>,
    },
    /// Captions from inside a film.
    Subtitles {
        tracks: Vec<Subtitles>,
    },
    Chapters {
        chapters: Vec<Chapter>,
        duration: f64,
    },
    /// Writes a small film `into` a file that Apple's frameworks can read instead of this MKV or WebM. Nothing for other files.
    Matroska {
        file: PathBuf,
        into: PathBuf,
    },
    /// Writes the captions into the film's folder, and gives the details without them.
    LockCaptions {
        film: Parts,
    },
    Upload {
        film: Parts,
        access: Access,
        address: String,
    },

    Films {
        library: u32,
    },
    Add {
        library: u32,
        film: Parts,
        access: Access,
        page: String,
    },
    Host {
        library: u32,
        film: Parts,
        access: Access,
        page: String,
    },
    MoveTo {
        library: u32,
        base: String,
    },
    Link {
        library: u32,
        film: Film,
    },
    Details {
        library: u32,
        film: Film,
    },
    Find {
        library: u32,
        slug: String,
        file: String,
    },
    Read {
        library: u32,
        slug: String,
        file: String,
        start: u64,
        end: u64,
    },
    /// Other qualities will come. With what the app needs to find the original again.
    Promise {
        library: u32,
        film: Film,
    },
    Promised {
        library: u32,
    },
    /// What is needed to make the other qualities of a film.
    Claim {
        library: u32,
        film: Film,
    },
    Grow {
        library: u32,
        id: String,
        renditions: Vec<Rendition>,
        folder: PathBuf,
    },
    OpenFor {
        library: u32,
        id: String,
        access: Access,
    },
    Offer {
        library: u32,
        id: String,
        file: PathBuf,
    },
    Withdraw {
        library: u32,
        id: String,
        download: String,
    },
    Remove {
        library: u32,
        id: String,
    },
    Finish {
        library: u32,
        change: String,
    },
    Notes {
        library: u32,
        film: Film,
    },
    SaveNotes {
        library: u32,
        film: Film,
        notes: Vec<Note>,
    },

    ParseNotes {
        message: String,
    },
    Resolve {
        notes: Vec<Note>,
        title: String,
        rate: f64,
    },
    Csv {
        notes: Vec<Note>,
        rate: f64,
    },

    Sign {
        storage: Storage,
        method: String,
        key: String,
        query: BTreeMap<String, String>,
        headers: BTreeMap<String, String>,
        now: u64,
    },
    StorageLink {
        storage: Storage,
        key: String,
    },
    Check {
        storage: Storage,
    },
    CheckAnswer {
        status: u16,
    },
    Listing,
    Complete {
        tags: Vec<String>,
    },
    Tag {
        name: String,
    },
    StorageTrouble {
        status: u16,
    },

    NewSecret,
    IsSecret {
        text: String,
    },
    Answer {
        question: Question,
        size: u64,
    },
    RelayTrouble {
        status: u16,
        code: String,
    },
    IsNewer {
        version: String,
        current: String,
    },
}

#[derive(Deserialize)]
struct Subtitles {
    track: Track,
    cues: Vec<Cue>,
}

/// A film that has been converted.
#[derive(Deserialize)]
struct Parts {
    slug: String,
    folder: PathBuf,
    #[serde(with = "bytes")]
    master: Key,
    details: Details,
}

impl TryFrom<Parts> for Prepared {
    type Error = Error;
    fn try_from(p: Parts) -> Result<Self> {
        Ok(Self { slug: p.slug, folder: p.folder, vault: Vault::new(&p.master)?, details: p.details })
    }
}

static LIBRARIES: LazyLock<Mutex<HashMap<u32, Arc<Library>>>> = LazyLock::new(Mutex::default);
static SPLICERS: LazyLock<Mutex<HashMap<u32, Splicer>>> = LazyLock::new(Mutex::default);
static NEXT: AtomicU32 = AtomicU32::new(1);

fn library(id: u32) -> Result<Arc<Library>> {
    LIBRARIES.lock().unwrap().get(&id).cloned().ok_or(Error::Broken("This library is closed.".into()))
}

fn json(value: impl Serialize) -> Result<Vec<u8>> {
    Ok(serde_json::to_vec(&value)?)
}

/// The change is a text, that the app gives back as it is.
fn plan(plan: Plan) -> Result<Vec<u8>> {
    json(serde_json::json!({ "steps": plan.steps, "change": serde_json::to_string(&plan.change)? }))
}

fn answer(request: &[u8], blob: &[u8]) -> Result<Vec<u8>> {
    let text = || String::from_utf8_lossy(blob);
    match serde_json::from_slice(request)? {
        Call::SealPiece { master, rendition, piece } => Vault::new(&master)?.seal_piece(blob, rendition, piece),
        Call::NewMaster => Ok(system::random::<32>().to_vec()),
        Call::FrameSize { width, height } => json(ladder::size(width, height)),
        Call::Outputs { film, ultra } => json(ladder::outputs(&film, ultra)),
        Call::Bytes { film, ultra } => json(ladder::bytes(&film, ultra)),
        Call::Way { film, codec, is_plain, bitrate } => json(Picture::new(codec, blob, is_plain, bitrate).way(&film)),
        Call::Beside { film, codec, bitrate } => json(original::beside(&film, codec, bitrate)),
        Call::Splicer { file, width, height, length, number, is_hdr, ends, master } => {
            let splicer = Splicer::new(&file, (width, height), length, number, is_hdr, Vault::new(&master)?)?.from_zero();
            let splicer = if let Some(ends) = ends { splicer.like(ends) } else { splicer };
            let id = NEXT.fetch_add(1, Ordering::Relaxed);
            SPLICERS.lock().unwrap().insert(id, splicer);
            json(id)
        }
        Call::Splice { splicer: id } => {
            // Others go on in the meantime.
            let mut splicer = SPLICERS.lock().unwrap().remove(&id).ok_or(Error::Unknown)?;
            splicer.push(blob)?;
            SPLICERS.lock().unwrap().insert(id, splicer);
            json(())
        }
        Call::Spliced { splicer, is_whole } => {
            let splicer = SPLICERS.lock().unwrap().remove(&splicer);
            json(splicer.filter(|_| is_whole).map(Splicer::finish).transpose()?)
        }
        Call::Rendition { file, width, height, audio, pieces } => json(Rendition::new(file, width, height, blob.to_vec(), audio, pieces)),
        Call::CoverTimes { duration } => json(film::cover_times(duration)),
        Call::Appeal => json(film::appeal(blob)),
        Call::Slug { title } => json(film::slug(&title)),
        Call::Captions { name } => json(Captions::new(&name, blob)?),
        Call::Mixes { tracks } => json(tracks::mixes(&tracks)),
        Call::Subtitles { tracks } => {
            let (mut labels, some) = (vec![], tracks.iter().filter(|t| !t.cues.is_empty()));
            json(some.map(|t| tracks::captions(&t.track, tracks::web_vtt(&t.cues), &mut labels)).collect::<Vec<_>>())
        }
        Call::Matroska { file, into } => json(matroska::open(&file, &into)?),
        Call::Chapters { chapters, duration } => json(tracks::chapters(chapters, duration)),
        Call::LockCaptions { film } => {
            let mut film = Prepared::try_from(film)?;
            film.details.lock_captions(&film.vault, &film.folder)?;
            json(film.details)
        }
        Call::Upload { film, access, address } => {
            let film = Prepared::try_from(film)?;
            json(film.upload(&film::Door::new(&access, &film.vault)?, &address)?)
        }

        Call::Films { library: l } => json(library(l)?.films()),
        Call::Add { library: l, film, access, page } => json(library(l)?.add(&film.try_into()?, &access, &page)?),
        Call::Host { library: l, film, access, page } => json(library(l)?.host(&film.try_into()?, &access, &page)?),
        Call::MoveTo { library: l, base } => json(library(l)?.move_to(&base)?),
        Call::Link { library: l, film } => json(library(l)?.link(&film)),
        Call::Details { library: l, film } => json(library(l)?.details(&film)?),
        Call::Find { library: l, slug, file } => json(library(l)?.find(&file, &slug).map(|shelved| shelved.size)),
        Call::Read { library: l, slug, file, start, end } => library(l)?.find(&file, &slug).ok_or(Error::Unknown)?.read(start..end),
        Call::Promise { library: id, film } => json(library(id)?.promise(&film, blob)?),
        Call::Promised { library: id } => json(library(id)?.promised()),
        Call::Claim { library: id, film } => json(library(id)?.claim(&film).map(|claim| {
            let bytes = |data: &[u8]| base64::Engine::encode(&base64::engine::general_purpose::STANDARD, data);
            serde_json::json!({ "original": bytes(&claim.original), "master": bytes(&claim.ready.vault.master), "details": claim.ready.details })
        })),
        Call::Grow { library: id, id: film, renditions, folder } => plan(library(id)?.grow(&film, renditions, &folder)?),
        Call::OpenFor { library: l, id, access } => plan(library(l)?.open_for(&id, &access)?),
        Call::Offer { library: l, id, file } => plan(library(l)?.offer(&id, &file)?),
        Call::Withdraw { library: l, id, download } => plan(library(l)?.withdraw(&id, &download)?),
        Call::Remove { library: l, id } => plan(library(l)?.remove(&id)?),
        Call::Finish { library: l, change } => json(library(l)?.finish(serde_json::from_str(&change)?)?),
        Call::Notes { library: l, film } => json(library(l)?.notes(&film)),
        Call::SaveNotes { library: l, film, notes } => json(library(l)?.save_notes(&film, &notes)?),

        Call::ParseNotes { message } => json(notes::parse(&message)),
        Call::Resolve { notes, title, rate } => Ok(notes::resolve(&notes, &title, rate, 1).into_bytes()),
        Call::Csv { notes, rate } => Ok(notes::csv(&notes, rate, 1).into_bytes()),

        Call::Sign { storage, method, key, query, headers, now } => json(storage.sign(&method, &key, &query, &headers, blob, now)),
        Call::StorageLink { storage, key } => json(storage.link(&key)),
        Call::Check { storage } => json(storage.check()?),
        Call::CheckAnswer { status } => json(storage::check_answer(status, blob)?),
        Call::Listing => json(storage::listing(&text())),
        Call::Complete { tags } => Ok(storage::complete(&tags).into_bytes()),
        Call::Tag { name } => json(storage::tag(&name, &text())),
        Call::StorageTrouble { status } => json(storage::trouble(status, &text()).to_string()),

        Call::NewSecret => json(relay::new_secret()),
        Call::IsSecret { text } => json(relay::is_secret(&text)),
        Call::Answer { question, size } => {
            json(question.answer(size).map(|(part, range)| serde_json::json!({ "start": part.start, "end": part.end, "range": range })))
        }
        Call::RelayTrouble { status, code } => json(relay::trouble(status, &code).to_string()),
        Call::IsNewer { version, current } => json(version::is_newer(&version, &current)),
    }
}

// ---- C

/// Bytes that the engine made. Give them back with `screening_free`.
#[repr(C)]
pub struct Reply {
    bytes: *mut u8,
    count: usize,
    /// If not, the bytes are JSON with a `code` and a `message`.
    ok: bool,
}

impl Reply {
    fn new(result: Result<Vec<u8>>) -> Self {
        let ok = result.is_ok();
        let data = result.unwrap_or_else(|e| serde_json::json!({ "code": e.code(), "message": e.to_string() }).to_string().into_bytes());
        let mut data = std::mem::ManuallyDrop::new(data.into_boxed_slice());
        Self { bytes: data.as_mut_ptr(), count: data.len(), ok }
    }
}

/// # Safety
/// `bytes` must point to `count` readable bytes, or `count` must be 0.
unsafe fn slice<'a>(bytes: *const u8, count: usize) -> &'a [u8] {
    if count == 0 { &[] } else { unsafe { std::slice::from_raw_parts(bytes, count) } }
}

/// # Safety
/// Both pointers must point to as many readable bytes as said.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn screening_call(request: *const u8, count: usize, blob: *const u8, blob_count: usize) -> Reply {
    let (request, blob) = unsafe { (slice(request, count), slice(blob, blob_count)) };
    let result = std::panic::catch_unwind(|| answer(request, blob));
    Reply::new(result.unwrap_or_else(|_| Err(Error::Broken("The engine stopped unexpectedly.".into()))))
}

/// # Safety
/// `reply` must come from the engine, and not be used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn screening_free(reply: Reply) {
    drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(reply.bytes, reply.count)) });
}

/// Where the app keeps keys. All functions can be called from any thread.
#[repr(C)]
pub struct AppSecrets {
    context: *mut c_void,
    save: extern "C" fn(*mut c_void, name: *const u8, count: usize, data: *const u8, data_count: usize) -> bool,
    /// Writes up to `room` bytes, and says how many. 0 when there is nothing.
    load: extern "C" fn(*mut c_void, name: *const u8, count: usize, out: *mut u8, room: usize) -> usize,
    remove: extern "C" fn(*mut c_void, name: *const u8, count: usize),
    /// The library is closed.
    release: extern "C" fn(*mut c_void),
}

unsafe impl Send for AppSecrets {}
unsafe impl Sync for AppSecrets {}

impl Secrets for AppSecrets {
    fn save(&self, name: &str, data: &[u8]) -> Result<()> {
        let saved = (self.save)(self.context, name.as_ptr(), name.len(), data.as_ptr(), data.len());
        saved.then_some(()).ok_or(Error::Broken("The key of this film could not be kept.".into()))
    }
    fn load(&self, name: &str) -> Option<Vec<u8>> {
        let mut out = vec![0; 256];
        let count = (self.load)(self.context, name.as_ptr(), name.len(), out.as_mut_ptr(), out.len());
        out.truncate(count);
        (count > 0).then_some(out)
    }
    fn remove(&self, name: &str) {
        (self.remove)(self.context, name.as_ptr(), name.len());
    }
}

impl Drop for AppSecrets {
    fn drop(&mut self) {
        (self.release)(self.context);
    }
}

/// Opens the library in a folder. The answer is its number, as JSON.
///
/// # Safety
/// `folder` must point to `count` bytes of UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn screening_open(folder: *const u8, count: usize, secrets: AppSecrets) -> Reply {
    let folder = String::from_utf8_lossy(unsafe { slice(folder, count) }).into_owned();
    Reply::new(Library::open(folder, Box::new(secrets)).and_then(|library| {
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        LIBRARIES.lock().unwrap().insert(id, Arc::new(library));
        json(id)
    }))
}

#[unsafe(no_mangle)]
pub extern "C" fn screening_close(library: u32) {
    LIBRARIES.lock().unwrap().remove(&library);
}

/// The encryption of the system. Every function writes its result to `out`, whose size follows from the input.
#[repr(C)]
pub struct AppSystem {
    random: extern "C" fn(out: *mut u8, count: usize) -> bool,
    sha256: extern "C" fn(data: *const u8, count: usize, out: *mut u8),
    hmac: extern "C" fn(key: *const u8, key_count: usize, data: *const u8, count: usize, out: *mut u8),
    stretch: extern "C" fn(password: *const u8, password_count: usize, salt: *const u8, salt_count: usize, rounds: u32, out: *mut u8) -> bool,
    /// `out` has room for one block of 16 bytes more than the data. Gives the length, 0 when it failed.
    cbc_seal: extern "C" fn(key: *const u8, iv: *const u8, data: *const u8, count: usize, out: *mut u8) -> usize,
    /// `out` has room for the data and a tag of 16 bytes.
    gcm_seal:
        extern "C" fn(key: *const u8, nonce: *const u8, data: *const u8, count: usize, about: *const u8, about_count: usize, out: *mut u8) -> bool,
}

impl system::System for AppSystem {
    fn random(&self, out: &mut [u8]) {
        assert!((self.random)(out.as_mut_ptr(), out.len()), "the system has no random numbers");
    }
    fn sha256(&self, data: &[u8]) -> [u8; 32] {
        let mut out = [0; 32];
        (self.sha256)(data.as_ptr(), data.len(), out.as_mut_ptr());
        out
    }
    fn hmac(&self, key: &[u8], data: &[u8]) -> [u8; 32] {
        let mut out = [0; 32];
        (self.hmac)(key.as_ptr(), key.len(), data.as_ptr(), data.len(), out.as_mut_ptr());
        out
    }
    fn stretch(&self, password: &[u8], salt: &[u8], rounds: u32) -> [u8; 32] {
        let mut out = [0; 32];
        assert!(
            (self.stretch)(password.as_ptr(), password.len(), salt.as_ptr(), salt.len(), rounds, out.as_mut_ptr()),
            "no key from this password"
        );
        out
    }
    fn cbc_seal(&self, key: &[u8; 16], iv: &[u8; 16], data: &[u8]) -> Option<Vec<u8>> {
        let mut out = vec![0; data.len() + 16];
        let count = (self.cbc_seal)(key.as_ptr(), iv.as_ptr(), data.as_ptr(), data.len(), out.as_mut_ptr());
        out.truncate(count);
        (count > 0).then_some(out)
    }
    fn gcm_seal(&self, key: &[u8; 32], nonce: &[u8; 12], data: &[u8], about: &[u8]) -> Option<Vec<u8>> {
        let mut out = vec![0; data.len() + 16];
        (self.gcm_seal)(key.as_ptr(), nonce.as_ptr(), data.as_ptr(), data.len(), about.as_ptr(), about.len(), out.as_mut_ptr()).then_some(out)
    }
}

/// Lends the engine the encryption of the system. Once, before anything else.
#[unsafe(no_mangle)]
pub extern "C" fn screening_lend(system: AppSystem) {
    system::lend(Box::new(system));
}
