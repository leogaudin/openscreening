//! The owner's page: films, links and new films in a browser, for a server that nobody sits at.

use crate::site::{Answer, Request, message};
use crate::{Failure, GROWING, bucket, convert, net, work_folder};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use openscreening::film::{Access, tail};
use openscreening::library::{Film, Kind, Library, Place, Secrets};
use openscreening::system::random;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

/// Wrong passwords that are looked at in the same second.
const TRIES: usize = 8;
const COOKIE: &str = "screening";
const KINDS: [&str; 16] = ["mkv", "mp4", "mov", "m4v", "webm", "avi", "ts", "m2ts", "mts", "mpg", "mpeg", "wmv", "flv", "mxf", "3gp", "ogv"];

/// What the page asks for.
#[derive(Deserialize)]
#[serde(tag = "do", rename_all = "camelCase")]
enum Ask {
    Enter {
        password: String,
    },
    Leave,
    Look,
    Folder {
        path: String,
    },
    Add(Wish),
    Allow {
        film: String,
        who: Who,
    },
    Remove {
        film: String,
    },
    /// Takes a film out of the queue, also while it is being converted.
    Stop {
        job: String,
    },
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Who {
    Link,
    Password(String),
    Open,
}

impl Who {
    fn access(self) -> Result<Access, Failure> {
        Ok(match self {
            Self::Link => Access::Link,
            Self::Open => Access::Open,
            Self::Password(text) if text.is_empty() => return Err("Type a password for the viewers.".into()),
            Self::Password(text) => Access::Password(text),
        })
    }
}

#[derive(Clone, Serialize, Deserialize)]
struct Wish {
    path: String,
    title: String,
    #[serde(default)]
    note: String,
    #[serde(default)]
    notes: bool,
    #[serde(default)]
    ultra: bool,
    who: Who,
}

#[derive(Clone, Serialize, Deserialize)]
struct Job {
    id: String,
    wish: Wish,
    #[serde(skip)]
    share: Option<f64>,
    #[serde(skip)]
    began: Option<Instant>,
    /// Why it could not be done. It stays until the owner has seen it.
    why: Option<String>,
}

pub struct Desk<'a> {
    library: &'a Library,
    /// The queue holds passwords for viewers, so it lies with the keys.
    secrets: &'a dyn Secrets,
    password: String,
    /// Where new films come from.
    folder: Option<PathBuf>,
    /// The address of a new film.
    page: &'a (dyn Fn(&str) -> Result<String, Failure> + Sync),
    /// How viewers reach this server, and what is left there.
    about: Mutex<Value>,
    visits: Mutex<HashSet<String>>,
    tries: AtomicUsize,
    jobs: Mutex<Vec<Job>>,
    bell: Condvar,
}

impl<'a> Desk<'a> {
    pub fn new(
        library: &'a Library,
        secrets: &'a dyn Secrets,
        password: String,
        folder: Option<PathBuf>,
        page: &'a (dyn Fn(&str) -> Result<String, Failure> + Sync),
    ) -> Self {
        // A server that starts again goes on where it was.
        let jobs = secrets.load("queue").and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default();
        let (visits, tries, jobs, bell) = (Mutex::default(), AtomicUsize::new(0), Mutex::new(jobs), Condvar::new());
        Self { library, secrets, password, folder, page, about: Mutex::default(), visits, tries, jobs, bell }
    }

    /// Asks every minute, and not for every look at the page: a relay is far away, and may not answer.
    pub fn watch(&self, about: impl Fn() -> Value) {
        loop {
            let new = about();
            *self.about.lock().unwrap() = new;
            thread::sleep(Duration::from_secs(60));
        }
    }

    // ---- Requests

    pub fn answer(&self, request: &Request) -> Option<Answer> {
        let policy = "default-src 'none'; style-src 'self'; script-src 'self'; connect-src 'self'; img-src 'self' data:; \
                      form-action 'none'; base-uri 'none'; frame-ancestors 'none'";
        let file = |kind: &str, text: &str| Answer::new(200, kind, text).with("content-security-policy", policy).with("x-robots-tag", "noindex");
        Some(match (request.method.as_str(), request.path.as_str()) {
            ("GET" | "HEAD", "/") => file("text/html; charset=utf-8", include_str!("desk.html")),
            ("GET" | "HEAD", "/desk.css") => file("text/css; charset=utf-8", include_str!("desk.css")),
            ("GET" | "HEAD", "/desk.js") => file("text/javascript; charset=utf-8", include_str!("desk.js")),
            ("GET", path) if path.starts_with("/covers/") => self.cover(request, &path["/covers/".len()..]),
            ("POST", "/api") => self.api(request),
            (_, "/api") => message(405, "Nothing to do here", "This address is for the page of the owner."),
            _ => return None,
        })
    }

    fn visit(&self, request: &Request) -> Option<String> {
        let cookies = request.header("cookie")?;
        let visit = cookies.split(';').find_map(|cookie| cookie.trim().strip_prefix(COOKIE)?.strip_prefix('='))?;
        self.visits.lock().unwrap().contains(visit).then(|| visit.to_owned())
    }

    fn cover(&self, request: &Request, id: &str) -> Answer {
        let poster = || Some(self.library.details(&self.library.film(id).ok()?).ok()?.poster);
        match self.visit(request).and_then(|_| poster()) {
            Some(poster) => Answer::new(200, "image/jpeg", poster).with("cache-control", "private, max-age=86400"),
            None => Answer::new(404, "text/plain", ""),
        }
    }

    fn api(&self, request: &Request) -> Answer {
        let say = |status: u16, what: Value| Answer::new(status, "application/json", what.to_string());
        // Other websites can't send this kind without asking first, and nobody here says yes to them.
        if request.header("content-type") != Some("application/json") {
            return say(400, json!({ "error": "This is not a request from the page." }));
        }
        let ask = match serde_json::from_slice(&request.body) {
            Ok(ask) => ask,
            Err(_) => return say(400, json!({ "error": "This request could not be read. Load the page again." })),
        };
        let visit = self.visit(request);
        let cookie = |value: &str, seconds: u32| {
            let secure = if request.header("x-forwarded-proto") == Some("https") { "; Secure" } else { "" };
            format!("{COOKIE}={value}; Path=/; Max-Age={seconds}; HttpOnly; SameSite=Strict{secure}")
        };
        match (ask, visit) {
            (Ask::Enter { password }, _) => match self.enter(&password) {
                Ok(visit) => say(200, self.look()).with("set-cookie", cookie(&visit, 90 * 86400)),
                Err((status, why)) => say(status, json!({ "error": why })),
            },
            (_, None) => say(401, json!({ "error": "" })),
            (Ask::Leave, Some(visit)) => {
                self.visits.lock().unwrap().remove(&visit);
                say(401, json!({ "error": "" })).with("set-cookie", cookie("", 0))
            }
            (ask, _) => self.act(ask).map_or_else(|why| say(400, json!({ "error": why.to_string() })), |what| say(200, what)),
        }
    }

    fn enter(&self, password: &str) -> Result<String, (u16, &'static str)> {
        if self.tries.fetch_add(1, Ordering::Relaxed) >= TRIES {
            self.tries.fetch_sub(1, Ordering::Relaxed);
            return Err((429, "Too many tries. Wait a few seconds."));
        }
        let is_right = is_same(password, &self.password);
        if !is_right {
            // Guessing gets slow, for all guessers together.
            thread::sleep(Duration::from_secs(1));
        }
        self.tries.fetch_sub(1, Ordering::Relaxed);
        if !is_right {
            return Err((401, "This is not the password."));
        }
        let visit = URL_SAFE_NO_PAD.encode(random::<32>());
        self.visits.lock().unwrap().insert(visit.clone());
        Ok(visit)
    }

    fn act(&self, ask: Ask) -> Result<Value, Failure> {
        match ask {
            Ask::Folder { path } => return self.list(&path),
            Ask::Add(wish) => {
                self.locate(&wish.path)?;
                wish.who.clone().access()?;
                self.change(|jobs| jobs.push(Job { id: tail(), wish, share: None, began: None, why: None }))?;
            }
            Ask::Allow { film, who } => {
                net::carry_out(self.library.open_for(&film, &who.access()?)?, self.library, bucket, |_| {})?;
            }
            Ask::Remove { film } => net::carry_out(self.library.remove(&film)?, self.library, bucket, |_| {})?,
            Ask::Stop { job } => self.change(|jobs| jobs.retain(|j| j.id != job))?,
            Ask::Look | Ask::Enter { .. } | Ask::Leave => {}
        }
        Ok(self.look())
    }

    /// Everything the page shows.
    fn look(&self) -> Value {
        let growing = GROWING.lock().unwrap().clone();
        let film = |film: Film| {
            let who = match film.kind {
                Kind::Link => "link",
                Kind::Password => "password",
                Kind::Open => "open",
            };
            json!({
                "id": film.id, "title": film.title, "who": who, "link": self.library.link(&film), "duration": film.duration, "bytes": film.bytes,
                "isHere": film.place == Place::Here, "growing": growing.as_ref().filter(|(id, _)| *id == film.id).map(|(_, share)| share),
            })
        };
        let films: Vec<_> = self.library.films().into_iter().map(film).collect();
        let job = |job: &Job| {
            // The first moments say little about the rest.
            let share = job.share.filter(|share| *share > 0.01);
            let left = share.zip(job.began).map(|(share, began)| began.elapsed().as_secs_f64() * (1. / share - 1.));
            json!({ "id": job.id, "title": job.wish.title, "share": job.share, "left": left, "why": job.why })
        };
        let jobs: Vec<_> = self.jobs.lock().unwrap().iter().map(job).collect();
        json!({ "films": films, "jobs": jobs, "hasFolder": self.folder.is_some(), "about": *self.about.lock().unwrap() })
    }

    // ---- The folder with new films

    /// Never leaves the folder, whatever the page asks for and wherever links in it lead.
    fn locate(&self, path: &str) -> Result<PathBuf, Failure> {
        let folder = self.folder.as_ref().ok_or("This server has no folder for new films. Set FILMS.")?.canonicalize()?;
        if !Path::new(path).components().all(|part| matches!(part, Component::Normal(_))) {
            return Err("This is not in the folder.".into());
        }
        let found = folder.join(path).canonicalize().map_err(|_| "This is not there any more.")?;
        if found.starts_with(&folder) { Ok(found) } else { Err("This is not in the folder.".into()) }
    }

    fn list(&self, path: &str) -> Result<Value, Failure> {
        let (root, folder) = (self.locate("")?, self.locate(path)?);
        let (mut folders, mut films) = (vec![], vec![]);
        for entry in folder.read_dir().map_err(|e| format!("This folder can't be read: {e}"))?.flatten() {
            // Names that are not text can't be asked for.
            let Ok(name) = entry.file_name().into_string() else { continue };
            // What leads out of the folder can't be opened either.
            let Ok(found) = entry.path().canonicalize() else { continue };
            let Some(about) = found.starts_with(&root).then(|| found.metadata().ok()).flatten() else { continue };
            let kind = name.rsplit_once('.').map(|(_, kind)| kind.to_lowercase()).unwrap_or_default();
            if name.starts_with('.') {
            } else if about.is_dir() {
                folders.push(name);
            } else if KINDS.contains(&kind.as_str()) {
                films.push((name, about.len()));
            }
        }
        folders.sort_by_cached_key(|name| name.to_lowercase());
        films.sort_by_cached_key(|(name, _)| name.to_lowercase());
        let films: Vec<_> = films.into_iter().map(|(name, bytes)| json!({ "name": name, "bytes": bytes })).collect();
        Ok(json!({ "path": path, "folders": folders, "films": films }))
    }

    // ---- The queue

    fn change(&self, change: impl FnOnce(&mut Vec<Job>)) -> Result<(), Failure> {
        let mut jobs = self.jobs.lock().unwrap();
        change(&mut jobs);
        self.secrets.save("queue", &serde_json::to_vec(&*jobs)?)?;
        self.bell.notify_all();
        Ok(())
    }

    /// Converts one film after the other, for as long as the program runs.
    pub fn work(&self) {
        loop {
            let job = {
                let mut jobs = self.jobs.lock().unwrap();
                loop {
                    if let Some(job) = jobs.iter_mut().find(|job| job.why.is_none()) {
                        (job.share, job.began) = (Some(0.), Some(Instant::now()));
                        break job.clone();
                    }
                    jobs = self.bell.wait(jobs).unwrap();
                }
            };
            let done = self.convert(&job);
            // A film that was stopped is not in the queue any more, and nothing has to be said about it.
            let saved = self.change(|jobs| match done {
                Ok(()) => jobs.retain(|j| j.id != job.id),
                Err(why) => jobs.iter_mut().filter(|j| j.id == job.id).for_each(|j| (j.share, j.why) = (None, Some(why.to_string()))),
            });
            if let Err(why) = saved {
                eprintln!("The queue could not be saved: {why}");
                thread::sleep(Duration::from_secs(10));
            }
        }
    }

    fn convert(&self, job: &Job) -> Result<(), Failure> {
        let (film, wish) = (self.locate(&job.wish.path)?, job.wish.clone());
        let access = wish.who.access()?;
        let captions = convert::captions_beside(&film);
        let named = access == Access::Open;
        let wishes = convert::Wishes {
            title: wish.title,
            by: String::new(),
            note: wish.note,
            captions,
            asks_for_notes: wish.notes,
            named,
            ultra: wish.ultra,
            keeps: None,
        };
        let folder = work_folder(self.library)?;
        let ready = convert::prepare(&film, wishes, &folder.path, |share| {
            let mut jobs = self.jobs.lock().unwrap();
            let mine = jobs.iter_mut().find(|j| j.id == job.id);
            mine.map(|j| j.share = Some(share)).is_some()
        })?;
        // It may have been stopped since then.
        if self.jobs.lock().unwrap().iter().any(|j| j.id == job.id) {
            let shown = self.library.host(&ready, &access, &(self.page)(&ready.slug)?)?;
            if ready.details.growing {
                self.library.promise(&shown, film.as_os_str().as_bytes())?;
            }
        }
        Ok(())
    }
}

/// Takes the same time wherever the first difference is.
fn is_same(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0, |sum, (a, b)| sum | (a ^ b)) == 0
}
