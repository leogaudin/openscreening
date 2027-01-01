//! The films that have been put online from this computer, and what is needed to change them later.

use crate::film::{Access, COVER, Details, Door, Download, Prepared, Rendition, tail};
use crate::notes::{Note, uuid};
use crate::storage::Step;
use crate::vault::{Lock, Vault};
use crate::{Error, Result, base64_url};
use serde::{Deserialize, Serialize};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom, Write};
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Link,
    Password,
    Open,
}

/// Where viewers get a film from: this computer, through the relay, or a storage.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub enum Place {
    #[serde(rename = "mac")]
    Here,
    #[serde(rename = "storage")]
    Storage,
}

/// One film in the library. Its secrets are kept elsewhere, never in this file.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Film {
    pub id: String,
    pub slug: String,
    pub title: String,
    pub kind: Kind,
    pub duration: f64,
    pub bytes: u64,
    pub page: String,
    /// Seconds since the start of 2001, as Apple counts.
    pub added: f64,
    pub place: Place,
    /// The key behind the password. The password itself is kept nowhere.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    lock: Option<Lock>,
}

impl Film {
    fn door(&self) -> Door {
        match (self.kind, &self.lock) {
            (Kind::Open, _) => Door::Open,
            (_, Some(lock)) => Door::Lock(lock.clone()),
            _ => Door::Link,
        }
    }

    fn set(&mut self, door: Door) {
        (self.kind, self.lock) = match door {
            Door::Open => (Kind::Open, None),
            Door::Link => (Kind::Link, None),
            Door::Lock(lock) => (Kind::Password, Some(lock)),
        };
    }
}

/// Where the keys are kept: the keychain on a Mac.
pub trait Secrets: Send + Sync {
    fn save(&self, name: &str, data: &[u8]) -> Result<()>;
    fn load(&self, name: &str) -> Option<Vec<u8>>;
    fn remove(&self, name: &str);
}

/// Changes to a film come in two halves: first the steps in its storage, if it is in one, and when they have worked, `finish`.
pub struct Plan {
    pub steps: Vec<Step>,
    pub change: Change,
}

#[derive(Serialize, Deserialize)]
pub struct Change {
    film: Film,
    details: Option<Details>,
    copy: Option<(PathBuf, String)>,
    /// New qualities, which move to the others.
    #[serde(default)]
    join: Vec<(PathBuf, String)>,
    drop: Option<String>,
    gone: bool,
}

/// A file as viewers get it.
pub struct Shelved {
    pub size: u64,
    path: PathBuf,
    /// Downloads lie here as they are, and are locked on their way out.
    lock: Option<(Vault, String)>,
}

/// A film whose other qualities are being made by this program.
pub struct Claim {
    pub original: Vec<u8>,
    pub ready: Prepared,
    _lock: File,
}

pub struct Library {
    folder: PathBuf,
    secrets: Box<dyn Secrets>,
    list: Mutex<(Vec<Film>, Option<SystemTime>)>,
}

const PAGE: &str = "film.json";

impl Library {
    /// A damaged list must not be replaced by an empty one: it is the only record of what is online.
    pub fn open(folder: impl Into<PathBuf>, secrets: Box<dyn Secrets>) -> Result<Self> {
        let library = Self { folder: folder.into(), secrets, list: Mutex::default() };
        fs::create_dir_all(&library.folder)?;
        *library.list.lock().unwrap() = library.read_list()?;
        Ok(library)
    }

    fn read_list(&self) -> Result<(Vec<Film>, Option<SystemTime>)> {
        let path = self.folder.join("library.json");
        let Ok(about) = fs::metadata(&path) else { return Ok(Default::default()) };
        Ok((serde_json::from_slice(&fs::read(path)?)?, about.modified().ok()))
    }

    /// The newest first. Another program may have changed the list: a service shows the films while the command line adds one.
    pub fn films(&self) -> Vec<Film> {
        let mut list = self.list.lock().unwrap();
        let changed = fs::metadata(self.folder.join("library.json")).and_then(|about| about.modified()).ok();
        if changed != list.1
            && let Ok(new) = self.read_list()
        {
            *list = new;
        }
        let mut films = list.0.clone();
        films.sort_by(|a, b| b.added.total_cmp(&a.added));
        films
    }

    pub fn film(&self, id: &str) -> Result<Film> {
        self.films().into_iter().find(|f| f.id == id).ok_or(Error::Unknown)
    }

    fn edit(&self, edit: impl FnOnce(&mut Vec<Film>)) -> Result<()> {
        // One program at a time.
        let lock = File::create(self.folder.join(".lock"))?;
        lock.lock()?;
        let mut films = self.read_list()?.0;
        edit(&mut films);
        let path = self.folder.join("library.json");
        write(&path, &serde_json::to_vec(&films)?)?;
        *self.list.lock().unwrap() = (films, fs::metadata(&path)?.modified().ok());
        Ok(())
    }

    fn details_file(&self, film: &Film) -> PathBuf {
        self.folder.join(format!("{}.json", film.id))
    }
    fn notes_file(&self, film: &Film) -> PathBuf {
        self.folder.join(format!("{}.notes.json", film.id))
    }
    fn promise_file(&self, film: &Film) -> PathBuf {
        self.folder.join(format!("{}.promise", film.id))
    }
    fn shelf(&self, slug: &str) -> PathBuf {
        self.folder.join(format!("{slug}.files"))
    }

    pub fn details(&self, film: &Film) -> Result<Details> {
        Ok(serde_json::from_slice(&fs::read(self.details_file(film))?)?)
    }

    /// Moves within the same disk cost nothing, so a film that will be hosted here is best made in this folder.
    pub fn folder(&self) -> &Path {
        &self.folder
    }

    fn vault(&self, film: &Film) -> Result<Vault> {
        Vault::new(&self.secrets.load(&film.id).ok_or(Error::BadKey)?)
    }

    fn prepared(&self, film: &Film) -> Result<Prepared> {
        Ok(Prepared { slug: film.slug.clone(), folder: self.folder.clone(), vault: self.vault(film)?, details: self.details(film)? })
    }

    // ---- New films

    /// Remembers a film that is in a storage.
    pub fn add(&self, ready: &Prepared, access: &Access, page: &str) -> Result<Film> {
        self.remember(ready, Door::new(access, &ready.vault)?, page, Place::Storage)
    }

    /// Shows a film from this computer: its locked files move into the library.
    pub fn host(&self, ready: &Prepared, access: &Access, page: &str) -> Result<Film> {
        let (door, shelf) = (Door::new(access, &ready.vault)?, self.shelf(&ready.slug));
        fs::create_dir_all(&shelf)?;
        self.write_page(ready, &door)?;
        for (file, _) in ready.details.files() {
            relocate(&ready.folder.join(file), &shelf.join(file))?;
        }
        self.remember(ready, door, page, Place::Here)
    }

    fn remember(&self, ready: &Prepared, door: Door, page: &str, place: Place) -> Result<Film> {
        let added = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0., |t| t.as_secs_f64()) - 978_307_200.;
        let Details { title, duration, .. } = &ready.details;
        let (id, slug, bytes) = (uuid(), ready.slug.clone(), ready.bytes());
        let mut film =
            Film { id, slug, title: title.clone(), kind: Kind::Link, duration: *duration, bytes, page: page.into(), added, place, lock: None };
        film.set(door);
        self.secrets.save(&film.id, &ready.vault.master)?;
        write(&self.details_file(&film), &serde_json::to_vec(&ready.details)?)?;
        self.edit(|films| films.push(film.clone()))?;
        Ok(film)
    }

    /// Makes sure that the links to films on this computer start with `base`.
    pub fn settle(&self, base: &str) -> Result<()> {
        let is_right = |film: &Film| film.place != Place::Here || film.page == format!("{base}/{}", film.slug);
        if self.films().iter().all(is_right) { Ok(()) } else { self.move_to(base) }
    }

    /// Films on this computer get new links when they go through another relay.
    pub fn move_to(&self, base: &str) -> Result<()> {
        self.edit(|films| {
            for film in films.iter_mut().filter(|f| f.place == Place::Here) {
                film.page = format!("{}/{}", base.trim_end_matches('/'), film.slug);
            }
        })
    }

    // ---- What viewers see

    /// The full link, with the secret part when the film needs one.
    pub fn link(&self, film: &Film) -> String {
        match self.secrets.load(&film.id) {
            Some(master) if film.kind == Kind::Link => format!("{}#{}", film.page, base64_url(&master)),
            _ => film.page.clone(),
        }
    }

    fn write_page(&self, ready: &Prepared, door: &Door) -> Result<()> {
        let shelf = self.shelf(&ready.slug);
        // The cover is a file of its own only while anyone may watch.
        if *door == Door::Open {
            write(&shelf.join(COVER), &ready.details.poster)?;
        }
        write(&shelf.join(PAGE), ready.sealed(door)?.as_bytes())?;
        if *door != Door::Open {
            let _ = fs::remove_file(shelf.join(COVER));
        }
        Ok(())
    }

    /// The whole page of a film that is shown from this computer, and whether anyone may watch it.
    pub fn page(&self, slug: &str) -> Option<(String, bool)> {
        let film = self.films().into_iter().find(|f| f.slug == slug && f.place == Place::Here)?;
        Some((self.prepared(&film).ok()?.page(&film.door(), Some(&film.page)).ok()?, film.kind == Kind::Open))
    }

    /// Finds what a viewer asks for. Only films that are shown from this computer are here.
    pub fn find(&self, file: &str, slug: &str) -> Option<Shelved> {
        let (name, kind) = file.split_once('.').unwrap_or((file, "x"));
        let plain = name.starts_with(|c: char| c.is_ascii_lowercase() || c.is_ascii_digit())
            && name.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
            && !kind.is_empty()
            && kind.bytes().all(|b| b.is_ascii_lowercase());
        let film = self.films().into_iter().find(|f| plain && f.slug == slug && f.place == Place::Here)?;
        let path = self.shelf(slug).join(file);
        let size = fs::metadata(&path).ok().filter(|about| about.is_file())?.len();
        if !file.starts_with(Download::PREFIX) {
            return Some(Shelved { size, path, lock: None });
        }
        Some(Shelved { size: Download::sealed_size(size), path, lock: Some((self.vault(&film).ok()?, file.into())) })
    }

    // ---- Changes

    /// Changes who can watch. The video files stay as they are.
    pub fn open_for(&self, id: &str, access: &Access) -> Result<Plan> {
        let mut film = self.film(id)?;
        let ready = self.prepared(&film)?;
        film.set(Door::new(access, &ready.vault)?);
        self.plan(film, ready, None)
    }

    /// Offers a file next to the film. On this computer it is a copy, that shares its space with the original where the disk can do that.
    pub fn offer(&self, id: &str, file: &Path) -> Result<Plan> {
        let film = self.film(id)?;
        let mut ready = self.prepared(&film)?;
        let name = file.file_name().unwrap_or_default().to_string_lossy().into_owned();
        let download = Download { id: format!("{}{}", Download::PREFIX, tail()), name, size: fs::metadata(file)?.len() };
        ready.details.downloads.push(download.clone());
        if film.place == Place::Here {
            return self.plan(film, ready, Some((file.into(), download.id)));
        }
        let locked = std::env::temp_dir().join(format!("screening-{}", download.id));
        let vault = ready.vault.clone();
        let key = format!("{}.files/{}", film.slug, download.id);
        let mut plan = self.plan(film, ready, None)?;
        if let Err(error) = lock_file(file, &download, &vault, &locked) {
            let _ = fs::remove_file(&locked);
            return Err(error);
        }
        plan.steps.insert(0, Step::put_file(key, locked, Download::sealed_size(download.size), true));
        Ok(plan)
    }

    pub fn withdraw(&self, id: &str, download: &str) -> Result<Plan> {
        let film = self.film(id)?;
        let mut ready = self.prepared(&film)?;
        ready.details.downloads.retain(|d| d.id != download);
        let key = format!("{}.files/{download}", film.slug);
        let mut plan = self.plan(film, ready, None)?;
        plan.change.drop = Some(download.into());
        if plan.change.film.place == Place::Storage {
            plan.steps.push(Step::Delete { key });
        }
        Ok(plan)
    }

    /// Takes the film offline, page first, then forgets it.
    pub fn remove(&self, id: &str) -> Result<Plan> {
        let film = self.film(id)?;
        let steps = match film.place {
            Place::Here => vec![],
            Place::Storage => vec![Step::Delete { key: film.slug.clone() }, Step::DeleteAll { prefix: format!("{}.files/", film.slug) }],
        };
        Ok(Plan { steps, change: Change { film, details: None, copy: None, join: vec![], drop: None, gone: true } })
    }

    fn plan(&self, mut film: Film, ready: Prepared, copy: Option<(PathBuf, String)>) -> Result<Plan> {
        film.bytes = ready.bytes() + ready.details.downloads.iter().map(|d| d.size).sum::<u64>();
        let steps = if film.place == Place::Storage { ready.publish(&film.door(), &film.page)? } else { vec![] };
        Ok(Plan { steps, change: Change { film, details: Some(ready.details), copy, join: vec![], drop: None, gone: false } })
    }

    pub fn finish(&self, change: Change) -> Result<Film> {
        let film = change.film;
        if change.gone {
            self.edit(|films| films.retain(|f| f.id != film.id))?;
            let _ = fs::remove_file(self.details_file(&film));
            let _ = fs::remove_file(self.notes_file(&film));
            let _ = fs::remove_file(self.promise_file(&film));
            let _ = fs::remove_dir_all(self.shelf(&film.slug));
            self.secrets.remove(&film.id);
            return Ok(film);
        }
        let details = change.details.ok_or(Error::Unknown)?;
        if film.place == Place::Here {
            if let Some((from, name)) = change.copy {
                fs::copy(from, self.shelf(&film.slug).join(name))?;
            }
            for (from, name) in change.join {
                relocate(&from, &self.shelf(&film.slug).join(name))?;
            }
            let ready = Prepared { slug: film.slug.clone(), folder: self.folder.clone(), vault: self.vault(&film)?, details: details.clone() };
            self.write_page(&ready, &film.door())?;
            if let Some(name) = change.drop {
                fs::remove_file(self.shelf(&film.slug).join(name))?;
            }
        }
        write(&self.details_file(&film), &serde_json::to_vec(&details)?)?;
        if !details.growing {
            let _ = fs::remove_file(self.promise_file(&film));
        }
        self.edit(|films| films.iter_mut().filter(|f| f.id == film.id).for_each(|f| *f = film.clone()))?;
        Ok(film)
    }

    // ---- Films that get more qualities while they are already shown

    /// Remembers where the original is, in the system's own words, until its other qualities are made.
    pub fn promise(&self, film: &Film, original: &[u8]) -> Result<()> {
        write(&self.promise_file(film), original)
    }

    pub fn promised(&self) -> Vec<Film> {
        self.films().into_iter().filter(|film| self.promise_file(film).exists()).collect()
    }

    /// The work for a film that lacks qualities. Nothing while another program is at it.
    pub fn claim(&self, film: &Film) -> Option<Claim> {
        let lock = File::open(self.promise_file(film)).ok()?;
        lock.try_lock().ok()?;
        let original = fs::read(self.promise_file(film)).ok()?;
        Some(Claim { original, ready: self.prepared(film).ok()?, _lock: lock })
    }

    /// New qualities join a film, from `folder`. Without any, the film stays as it is, and nothing more is promised.
    pub fn grow(&self, id: &str, more: Vec<Rendition>, folder: &Path) -> Result<Plan> {
        let film = self.film(id)?;
        let mut ready = self.prepared(&film)?;
        let files: Vec<_> = more.iter().map(|r| (r.file.clone(), r.bytes())).collect();
        ready.details.renditions.extend(more);
        ready.details.growing = false;
        let (slug, is_here) = (film.slug.clone(), film.place == Place::Here);
        let mut plan = self.plan(film, ready, None)?;
        if is_here {
            plan.change.join = files.into_iter().map(|(file, _)| (folder.join(&file), file)).collect();
        } else {
            // The page goes last here too.
            let files = files.iter().map(|(file, size)| Step::put_file(format!("{slug}.files/{file}"), folder.join(file), *size, false));
            plan.steps.splice(0..0, files);
        }
        Ok(plan)
    }

    // ---- Notes

    /// The notes that came back about a film.
    pub fn notes(&self, film: &Film) -> Vec<Note> {
        fs::read(self.notes_file(film)).ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default()
    }

    pub fn save_notes(&self, film: &Film, notes: &[Note]) -> Result<()> {
        write(&self.notes_file(film), &serde_json::to_vec(notes)?)
    }
}

impl Shelved {
    /// Downloads are read one whole chunk at a time.
    pub fn read(&self, range: Range<u64>) -> Result<Vec<u8>> {
        if range.start > range.end || range.end > self.size {
            return Err(Error::BadRange);
        }
        let Some((vault, name)) = &self.lock else { return read(&self.path, range) };
        let index = range.start / Download::SEALED;
        if !range.start.is_multiple_of(Download::SEALED) || range.end != (range.start + Download::SEALED).min(self.size) {
            return Err(Error::BadRange);
        }
        let start = index * Download::CHUNK;
        let length = range.end - range.start - (Download::SEALED - Download::CHUNK).min(range.end - range.start);
        vault.seal_chunk(&read(&self.path, start..start + length)?, name, index)
    }
}

fn read(path: &Path, range: Range<u64>) -> Result<Vec<u8>> {
    let mut file = File::open(path)?;
    file.seek(SeekFrom::Start(range.start))?;
    let mut data = vec![0; (range.end - range.start) as usize];
    file.read_exact(&mut data).map_err(|_| Error::BadRange)?;
    Ok(data)
}

/// Moving only works on the same disk.
fn relocate(from: &Path, to: &Path) -> Result<()> {
    Ok(fs::rename(from, to).or_else(|_| fs::copy(from, to).and_then(|_| fs::remove_file(from)))?)
}

/// All or nothing: a crash never leaves half a file.
fn write(path: &Path, data: &[u8]) -> Result<()> {
    let new = path.with_file_name(format!(".{}.new", path.file_name().unwrap_or_default().to_string_lossy()));
    fs::write(&new, data)?;
    Ok(fs::rename(new, path)?)
}

fn lock_file(file: &Path, download: &Download, vault: &Vault, to: &Path) -> Result<()> {
    let mut target = File::create(to)?;
    for index in 0..download.size.div_ceil(Download::CHUNK) {
        let start = index * Download::CHUNK;
        let chunk = read(file, start..(start + Download::CHUNK).min(download.size))?;
        target.write_all(&vault.seal_chunk(&chunk, &download.id, index)?)?;
    }
    Ok(())
}
