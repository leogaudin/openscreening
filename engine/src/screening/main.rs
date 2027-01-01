//! The command line: puts films online from any computer with ffmpeg, a server without a screen included.

mod convert;
mod desk;
mod keys;
mod net;
mod service;
mod site;

use desk::Desk;
use keys::{Files, ShortMemory};
use net::{Account, Bucket, Relay};
use openscreening::captions::Captions;
use openscreening::film::{Access, Door, Prepared, tail};
use openscreening::library::{Film, Kind, Library, Place, Secrets};
use openscreening::storage::Storage;
use openscreening::{notes, relay};
use serde_json::{Value, json};
use signal_hook::consts::{SIGHUP, SIGINT, SIGTERM};
use signal_hook::iterator::Signals;
use std::collections::HashSet;
use std::env;
use std::ffi::OsString;
use std::fs::DirBuilder;
use std::io::{IsTerminal, Read, Write, stderr, stdin, stdout};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::time::Instant;

type Failure = Box<dyn std::error::Error + Send + Sync>;

const HELP: &str = "\
Usage: screening <film> [options]      Show a film from this computer until you press Ctrl-C
       screening add <film> [options]  Keep a film: show it with `screening serve`, or put it in a storage
       screening serve                 Show the kept films from this computer, for as long as this runs.
                                       With PASSWORD set, you can add and manage films in a browser
       screening list                  The kept films and their links
       screening allow <film> --link | --password <text> | --open
                                       Change who can watch
       screening offer <film> <file>   Let viewers save a file
       screening notes [<film>]        Turn the notes that a viewer sent (standard input) into markers for DaVinci Resolve
       screening remove <film>         Delete a film and its link. The file you added it from stays
       screening install               Linux: keep `screening serve` running, also after a restart of the computer
       screening uninstall             Take that away again. Your films stay
       screening status                Whether it runs, what it converts, and whether the relay answers
       screening account               What is left at the relay, and where to get more
       screening check                 Test the storage

Options:
  --title <text>        Name shown on the page (default: the file name)
  --by <text>           Who made it
  --note <text>         A line under the title
  --captions <file>     A .vtt or .srt file (repeat for more languages, named like film.en.srt).
                        Captions, languages and chapters inside the film come along by themselves
  --open                Anyone who finds the page can watch, and the title is in the address
  --password <text>     Ask for this password
                        Without either, the film opens only with the full link
  --notes               Viewers can write notes about moments and send them to you
  --4k                  Also offer 4K, when the film has it
  --original            Keep the film's own picture, however fast a connection it needs
  --convert             Convert the picture, also when browsers could play it as it is
  --download <file>     A file that viewers can save (repeat for more)
  --storage             With add: put the film in your storage. Viewers can watch while this computer is off
  --out <folder>        Only convert and lock into this folder

Kept films are named by their title or by the last part of their link.

Settings, from the environment or from the file `settings` where kept films are (NAME=value):
  PASSWORD              With serve: opens your page, on PORT (default: 8000)
  FILMS                 The folder your page takes new films from
  ADDRESS               Show films at your own address, like https://films.example.com, and not through a relay.
                        A web server that passes requests on to PORT gives it https
  RELAY_URL             Default: https://watch.openscreening.app
  RELAY_KEY             For a relay that isn't open to everybody
  RELAY_SECRET          Your account at the relay, 43 characters. Default: made once and kept
  S3_ENDPOINT  S3_REGION  S3_BUCKET  S3_ACCESS_KEY  S3_SECRET_KEY  PUBLIC_URL
                        Your storage. S3_SESSION_TOKEN only for temporary keys
  SCREENING_HOME        Where kept films are. Default: ~/.local/share/openscreening

screening --licences shows the licences of the libraries in this program.";

fn main() {
    if let Err(error) = run(env::args().skip(1).collect()) {
        clean();
        eprintln!("{}screening: {error}", if IS_LINE_OPEN.load(Ordering::Relaxed) { "\n" } else { "" });
        std::process::exit(1);
    }
    clean();
}

fn run(args: Vec<String>) -> Result<(), Failure> {
    watch_for_the_end()?;
    let mut args = args.into_iter();
    let first = args.next().unwrap_or_default();
    match (first.as_str(), args.len()) {
        ("" | "-h" | "--help" | "help", _) => say(HELP),
        ("-V" | "--version", _) => say(env!("CARGO_PKG_VERSION")),
        ("--licences", 0) => say(include_str!("../../LICENCES.txt")),
        ("add", 1..) => add(Order::read(args)?),
        ("serve", 0) => serve(),
        ("list", 0) => list(),
        ("allow", 2..) => allow(&args.next().unwrap(), Order::read(args)?),
        ("offer", 2) => offer(&args.next().unwrap(), Path::new(&args.next().unwrap())),
        ("notes", 0 | 1) => markers(args.next()),
        ("remove", 1) => remove(&args.next().unwrap()),
        ("account", 0) => account(),
        ("check", 0) => bucket()?.check().and_then(|()| say("Viewers can reach this storage.")),
        ("install", 0) => service::install(),
        ("uninstall", 0) => service::uninstall(),
        ("status", 0) => service::status(),
        ("install" | "uninstall" | "status" | "add" | "serve" | "list" | "allow" | "offer" | "notes" | "remove" | "account" | "check", _)
            if !Path::new(&first).is_file() =>
        {
            Err(HELP.into())
        }
        _ => show(Order::read(std::iter::once(first).chain(args))?),
    }
}

/// `println` ends the program with a panic when the reader has gone.
fn say(text: impl std::fmt::Display) -> Result<(), Failure> {
    writeln!(stdout(), "{text}")?;
    Ok(stdout().flush()?)
}

// ---- What the person asks for

struct Order {
    film: Option<PathBuf>,
    title: Option<String>,
    by: String,
    note: String,
    captions: Vec<Captions>,
    access: Option<Access>,
    asks_for_notes: bool,
    ultra: bool,
    keeps: Option<bool>,
    downloads: Vec<PathBuf>,
    is_for_storage: bool,
    out: Option<PathBuf>,
}

impl Order {
    fn read(mut args: impl Iterator<Item = String>) -> Result<Self, Failure> {
        let mut o = Self {
            film: None,
            title: None,
            by: String::new(),
            note: String::new(),
            captions: vec![],
            access: None,
            asks_for_notes: false,
            ultra: false,
            keeps: None,
            downloads: vec![],
            is_for_storage: false,
            out: None,
        };
        while let Some(arg) = args.next() {
            let mut value = || args.next().ok_or(format!("{arg} needs a value"));
            match arg.as_str() {
                "--title" => o.title = Some(value()?),
                "--by" => o.by = value()?,
                "--note" => o.note = value()?,
                "--captions" => {
                    let path = PathBuf::from(value()?);
                    let text = std::fs::read(&path).map_err(|e| format!("{}: {e}", path.display()))?;
                    let name = path.file_name().unwrap_or_default().to_string_lossy();
                    o.captions.push(Captions::new(&name, &text).map_err(|e| format!("{}: {e}", path.display()))?);
                }
                "--open" => o.access = Some(Access::Open),
                "--link" => o.access = Some(Access::Link),
                "--password" => o.access = Some(Access::Password(value()?)),
                "--notes" => o.asks_for_notes = true,
                "--4k" => o.ultra = true,
                "--original" => o.keeps = Some(true),
                "--convert" => o.keeps = Some(false),
                "--download" => o.downloads.push(value()?.into()),
                "--storage" => o.is_for_storage = true,
                "--out" => o.out = Some(value()?.into()),
                _ if arg.starts_with('-') => return Err(format!("unknown option {arg}\n\n{HELP}").into()),
                _ if o.film.is_none() => o.film = Some(arg.into()),
                _ => return Err(format!("one film at a time, not also {arg}").into()),
            }
        }
        // Better now than after an hour of converting.
        for file in o.film.iter().chain(&o.downloads) {
            std::fs::File::open(file).map_err(|e| format!("{}: {e}", file.display()))?;
        }
        if o.access == Some(Access::Password(String::new())) {
            return Err("the password is empty".into());
        }
        Ok(o)
    }

    /// Everything that can be shown at once. See `grow` for the rest.
    fn convert(self, folder: &Path) -> Result<Prepared, Failure> {
        let film = self.film.ok_or(HELP)?;
        let title = self.title.unwrap_or_else(|| film.file_stem().unwrap_or_default().to_string_lossy().into_owned());
        let named = self.access == Some(Access::Open);
        let wishes = convert::Wishes {
            title,
            by: self.by,
            note: self.note,
            captions: if self.captions.is_empty() { convert::captions_beside(&film) } else { self.captions },
            asks_for_notes: self.asks_for_notes,
            named,
            ultra: self.ultra,
            keeps: self.keeps,
        };
        let began = Instant::now();
        let ready = convert::prepare(&film, wishes, folder, |share| {
            progress("Preparing", share);
            true
        })?;
        let d = &ready.details;
        let made = [
            (d.renditions.len(), "quality", "qualities"),
            (d.sounds.len(), "sound", "sounds"),
            (d.captions.len(), "caption track", "caption tracks"),
            (d.chapters.len(), "chapter", "chapters"),
        ];
        let made: Vec<_> = made.iter().filter(|m| m.0 > 0).map(|(n, one, more)| format!("{n} {}", if *n == 1 { one } else { more })).collect();
        let (time, megabytes) = (began.elapsed().as_secs_f64(), ready.bytes() as f64 / 1e6);
        let what = if d.renditions[0].original { "Prepared" } else { "Converted" };
        done(&format!("{what} {:.0} s of film in {time:.0} s: {}, {megabytes:.1} MB", d.duration, made.join(", ")));
        Ok(ready)
    }

    /// Converts the film and keeps it in a library.
    fn keep(mut self, library: &Library, place: impl FnOnce(&Prepared, &Access) -> Result<Film, Failure>) -> Result<Film, Failure> {
        let (access, downloads) = (self.access.clone().unwrap_or(Access::Link), std::mem::take(&mut self.downloads));
        let (work, original) = (work_folder(library)?, self.film.as_deref().map(std::path::absolute).transpose()?);
        let ready = self.convert(&work.path)?;
        let film = place(&ready, &access)?;
        if let (true, Some(original)) = (ready.details.growing, original) {
            library.promise(&film, original.as_os_str().as_bytes())?;
        }
        for file in downloads {
            net::carry_out(library.offer(&film.id, &file)?, library, bucket, |share| progress(&format!("Uploading {}", file.display()), share))?;
        }
        Ok(library.film(&film.id)?)
    }
}

// ---- What it does

fn show(order: Order) -> Result<(), Failure> {
    if order.is_for_storage {
        return Err("--storage goes with `screening add`".into());
    }
    if let Some(out) = order.out.clone() {
        return only_convert(order, &out);
    }
    let way = Way::find()?;
    let base = way.base()?;
    // A library for as long as the program runs.
    let library = Library::open(scratch()?.join("library"), Box::new(ShortMemory::default()))?;
    let film = order.keep(&library, |ready, access| Ok(library.host(ready, access, &format!("{base}/{}", ready.slug))?))?;
    say(library.link(&film))?;
    way.show(&library, None)
}

/// A film that is being made more qualities for, and how far that is.
static GROWING: Mutex<Option<(String, f64)>> = Mutex::new(None);

/// Makes the qualities that are promised for a film which is already shown.
fn grow(library: &Library, film: &Film) -> Result<(), Failure> {
    let Some(claim) = library.claim(film) else { return Ok(()) };
    let original = PathBuf::from(OsString::from_vec(claim.original));
    if !original.exists() {
        // Perhaps its disk comes back.
        return Ok(());
    }
    let (details, work) = (&claim.ready.details, work_folder(library)?);
    let made = convert::grow(&original, details, &claim.ready.vault, &work.path, |share| {
        *GROWING.lock().unwrap() = Some((film.id.clone(), share));
        progress("Viewers can watch already. Making versions for other devices and connections", share);
        library.film(&film.id).is_ok()
    });
    *GROWING.lock().unwrap() = None;
    if library.film(&film.id).is_err() {
        return Ok(());
    }
    // Without them the film stays as it is, and the next try would fail too.
    let (made, trouble) = made.map_or_else(|why| (vec![], Some(why)), |made| (made, None));
    net::carry_out(library.grow(&film.id, made, &work.path)?, library, bucket, |_| {})?;
    match trouble {
        Some(why) => Err(format!("{} has only its original quality. {why}", film.title).into()),
        None => {
            done(&format!("{} has all its qualities", film.title));
            Ok(())
        }
    }
}

/// Keeps the promises, also those from before a restart.
fn keep_growing(library: &Library) {
    loop {
        for film in library.promised() {
            if let Err(why) = grow(library, &film) {
                done(&why.to_string());
            }
        }
        std::thread::sleep(std::time::Duration::from_secs(20));
    }
}

fn only_convert(order: Order, out: &Path) -> Result<(), Failure> {
    let access = order.access.clone().unwrap_or(Access::Link);
    if !order.downloads.is_empty() {
        return Err("--download doesn't go with --out".into());
    }
    std::fs::create_dir_all(out)?;
    // Next to where they will be, so that moving them there costs nothing.
    let work = out.join(format!(".{}", tail()));
    std::fs::create_dir(&work)?;
    remember_to_clean(&work);
    let original = order.film.clone();
    let mut ready = order.convert(&work)?;
    if let (true, Some(film)) = (ready.details.growing, original) {
        let more = convert::grow(&film, &ready.details, &ready.vault, &work, |share| {
            progress("Making versions for other devices and connections", share);
            true
        })?;
        done("All qualities are made");
        ready.details.renditions.extend(more);
        ready.details.growing = false;
    }
    let files = out.join(format!("{}.files", ready.slug));
    std::fs::create_dir(&files)?;
    for (file, _) in ready.details.files() {
        std::fs::rename(work.join(file), files.join(file))?;
    }
    let (door, page) = (Door::new(&access, &ready.vault)?, format!("{}.html", ready.slug));
    std::fs::write(out.join(&page), ready.page(&door, None)?)?;
    let key = if door == Door::Link { format!("#{}", openscreening::base64_url(&ready.vault.master)) } else { String::new() };
    say(format!("{page}{key}"))
}

fn add(order: Order) -> Result<(), Failure> {
    if order.out.is_some() {
        return Err("--out doesn't go with `screening add`".into());
    }
    let library = library()?;
    let film = if order.is_for_storage {
        let bucket = bucket()?;
        order.keep(&library, |ready, access| {
            let page = bucket.storage.link(&ready.slug);
            bucket.run(&ready.upload(&Door::new(access, &ready.vault)?, &page)?, |share| progress("Uploading", share))?;
            done("Uploaded");
            Ok(library.add(ready, access, &page)?)
        })?
    } else {
        let base = Way::find()?.base()?;
        order.keep(&library, |ready, access| Ok(library.host(ready, access, &format!("{base}/{}", ready.slug))?))?
    };
    if film.place == Place::Here {
        eprintln!("Viewers can watch while `screening serve` runs.");
    }
    say(library.link(&film))?;
    grow(&library, &film)
}

fn serve() -> Result<(), Failure> {
    let (library, way) = (library()?, Way::find()?);
    sweep(&library);
    let count = library.films().iter().filter(|film| film.place == Place::Here).count();
    let films = if count == 1 { "film" } else { "films" };
    let place = match &way {
        Way::Own(address) => format!("at {address}"),
        Way::Through(relay) => format!("through {}", relay.address),
    };
    done(&format!("Showing {count} {films} {place}. New ones join by themselves."));
    let password = setting("PASSWORD");
    if password.as_ref().is_some_and(|password| password.chars().count() < 8) {
        return Err("PASSWORD needs 8 characters or more: whoever knows it can remove your films".into());
    }
    way.show(&library, password)
}

/// How viewers reach this computer.
enum Way {
    /// At an address that leads here.
    Own(String),
    Through(Relay),
}

impl Way {
    fn find() -> Result<Self, Failure> {
        let Some(address) = setting("ADDRESS") else { return Ok(Self::Through(relay()?)) };
        let address = address.trim_end_matches('/').to_owned();
        let host = address.strip_prefix("https://").or_else(|| address.strip_prefix("http://")).unwrap_or_default();
        if host.is_empty() {
            return Err("ADDRESS must be a whole address, like https://films.example.com".into());
        }
        if address.starts_with("http://") && !["localhost", "127.0.0.1"].contains(&host.split(':').next().unwrap_or_default()) {
            eprintln!("Browsers only open films at addresses with https. At {address} they will show an error.");
        }
        Ok(Self::Own(address))
    }

    /// What comes before the name of a film in its address. Fails before any work when nobody could watch.
    fn base(&self) -> Result<String, Failure> {
        Ok(match self {
            Self::Own(address) => address.clone(),
            Self::Through(relay) => format!("{}/{}", relay.address, ready_account(relay)?.name),
        })
    }

    /// Shows the films for as long as the program runs, and with a password also the page of the owner.
    fn show(&self, library: &Library, password: Option<String>) -> Result<(), Failure> {
        IS_SHOWING.store(true, Ordering::Relaxed);
        if let Self::Own(address) = self {
            library.settle(address)?;
        }
        let listener = match self {
            Self::Through(_) if password.is_none() => None,
            _ => {
                let port = setting("PORT").map_or(Ok(8000), |port| port.parse::<u16>().map_err(|_| "PORT must be a number"))?;
                Some(site::listen(port).map_err(|e| format!("port {port} can't be used: {e}"))?)
            }
        };
        let keys = keys()?;
        let page = |slug: &str| Ok(format!("{}/{slug}", self.base()?));
        let desk = password.map(|password| Desk::new(library, &keys, password, setting("FILMS").map(PathBuf::from), &page));
        std::thread::scope(|scope| {
            if let Some(listener) = &listener {
                scope.spawn(|| {
                    site::run(listener, |request| {
                        let film = || match self {
                            Self::Own(_) => site::film(library, request),
                            Self::Through(_) => site::message(404, "No film here", "Films on this server have links to another address."),
                        };
                        desk.as_ref().and_then(|desk| desk.answer(request)).unwrap_or_else(film)
                    });
                });
            }
            if let Some(desk) = &desk {
                scope.spawn(|| desk.work());
                scope.spawn(|| desk.watch(|| self.about()));
            }
            scope.spawn(|| keep_growing(library));
            if let Self::Through(relay) = self {
                stay(relay, library);
            }
        });
        Ok(())
    }

    fn about(&self) -> Value {
        match self {
            Self::Own(address) => json!({ "address": address }),
            Self::Through(relay) => match relay.account() {
                Ok(account) => json!({ "relay": relay.address, "left": account.left, "shop": account.shop, "blocked": account.blocked }),
                Err(why) => json!({ "relay": relay.address, "trouble": why.to_string() }),
            },
        }
    }
}

fn stay(relay: &Relay, library: &Library) {
    let was_online = AtomicBool::new(true);
    relay.run(library, |state| match state {
        Ok(()) => {
            if let Ok(account) = relay.account() {
                let _ = net::settle(library, relay, &account);
                warn(&account);
            }
            if !was_online.swap(true, Ordering::Relaxed) {
                eprintln!("Online again");
            }
        }
        // Once is enough, however long it takes.
        Err(why) => {
            if was_online.swap(false, Ordering::Relaxed) {
                eprintln!("Offline: {why}");
            }
        }
    });
}

fn list() -> Result<(), Failure> {
    let library = library()?;
    for film in library.films() {
        let who = match film.kind {
            Kind::Open => "anyone",
            Kind::Password => "password",
            Kind::Link => "link",
        };
        let place = if film.place == Place::Here { "this computer" } else { "storage" };
        say(format!("{}\n  {who}, {place}, {:.1} MB\n  {}", film.title, film.bytes as f64 / 1e6, library.link(&film)))?;
    }
    Ok(())
}

fn allow(name: &str, order: Order) -> Result<(), Failure> {
    let (library, access) = (library()?, order.access.ok_or("say who can watch: --link, --password <text> or --open")?);
    let film = find(&library, name)?;
    net::carry_out(library.open_for(&film.id, &access)?, &library, bucket, |_| {})?;
    say(library.link(&library.film(&film.id)?))
}

fn offer(name: &str, file: &Path) -> Result<(), Failure> {
    let library = library()?;
    let film = find(&library, name)?;
    net::carry_out(library.offer(&film.id, file)?, &library, bucket, |share| progress("Uploading", share))?;
    done(&format!("Viewers of {} can save {}", film.title, file.file_name().unwrap_or_default().display()));
    Ok(())
}

fn markers(name: Option<String>) -> Result<(), Failure> {
    let (title, rate) = match name {
        Some(name) => {
            let library = library()?;
            let film = find(&library, &name)?;
            (film.title.clone(), library.details(&film)?.frame_rate)
        }
        None => ("Notes".into(), 25.),
    };
    if stdin().is_terminal() {
        eprintln!("Paste the notes, then press Ctrl-D.");
    }
    let mut message = String::new();
    stdin().read_to_string(&mut message)?;
    let found = notes::parse(&message);
    if found.is_empty() {
        return Err("there are no notes in this text".into());
    }
    write!(stdout(), "{}", notes::resolve(&found, &title, rate, 1))?;
    Ok(())
}

fn remove(name: &str) -> Result<(), Failure> {
    let library = library()?;
    let film = find(&library, name)?;
    net::carry_out(library.remove(&film.id)?, &library, bucket, |_| {})?;
    done(&format!("{} is offline", film.title));
    Ok(())
}

fn account() -> Result<(), Failure> {
    let relay = relay()?;
    let account = relay.account()?;
    say(format!("{}/{}", relay.address, account.name))?;
    match account.left {
        Some(left) => say(format!("{:.1} GB left to send", left as f64 / 1e9))?,
        None => say("No limit")?,
    }
    if let Some(why) = &account.blocked {
        say(format!("Blocked: {why}"))?;
    }
    if let Some(shop) = &account.shop {
        say(format!("More: {shop}"))?;
    }
    Ok(())
}

// ---- Where things are

fn home() -> Result<PathBuf, Failure> {
    if let Some(home) = setting("SCREENING_HOME") {
        return Ok(home.into());
    }
    let share = setting("XDG_DATA_HOME").map(PathBuf::from).or_else(|| Some(PathBuf::from(setting("HOME")?).join(".local/share")));
    Ok(share.ok_or("Set SCREENING_HOME first: there is no home folder.")?.join("openscreening"))
}

fn setting(name: &str) -> Option<String> {
    env::var(name).ok().filter(|value| !value.is_empty()).or_else(|| service::kept(name))
}

fn keys() -> Result<Files, Failure> {
    Ok(Files::new(home()?.join("keys"))?)
}

fn library() -> Result<Library, Failure> {
    Ok(Library::open(home()?, Box::new(keys()?))?)
}

fn find(library: &Library, name: &str) -> Result<Film, Failure> {
    // A whole link works too.
    let slug = name.split('#').next().unwrap_or(name).rsplit('/').next().unwrap_or(name);
    let mut found = library.films();
    found.retain(|film| film.slug == slug || film.title.to_lowercase() == name.to_lowercase());
    match found.len() {
        1 => Ok(found.remove(0)),
        0 => Err(format!("there is no film called {name}. See `screening list`").into()),
        _ => Err(format!("there are {} films called {name}. Use the last part of the link, see `screening list`", found.len()).into()),
    }
}

fn relay() -> Result<Relay, Failure> {
    let address = setting("RELAY_URL").unwrap_or("https://watch.openscreening.app".into()).trim_end_matches('/').to_owned();
    let secret = match setting("RELAY_SECRET") {
        Some(secret) => secret,
        None => {
            let keys = keys()?;
            let kept = keys.load("account").and_then(|data| String::from_utf8(data).ok());
            kept.map_or_else(|| relay::new_secret().pipe(|new| keys.save("account", new.as_bytes()).map(|()| new)), Ok)?
        }
    };
    if !relay::is_secret(&secret) {
        return Err("the secret of a relay account has 43 characters".into());
    }
    Ok(Relay { address, secret, key: setting("RELAY_KEY"), agent: net::agent() })
}

trait Pipe: Sized {
    fn pipe<T>(self, next: impl FnOnce(Self) -> T) -> T {
        next(self)
    }
}
impl Pipe for String {}

/// Fails before any work when nobody could watch.
fn ready_account(relay: &Relay) -> Result<Account, Failure> {
    let account = relay.account()?;
    if let Some(why) = &account.blocked {
        return Err(format!("the relay has blocked this account: {why}").into());
    }
    warn(&account);
    Ok(account)
}

fn warn(account: &Account) {
    if account.left == Some(0) {
        let more = account.shop.as_ref().map(|shop| format!(" Get more: {shop}")).unwrap_or_default();
        eprintln!("Nothing is left at the relay, so viewers can't watch.{more}");
    }
}

fn bucket() -> Result<Bucket, Failure> {
    let needed = ["S3_ENDPOINT", "S3_BUCKET", "S3_ACCESS_KEY", "S3_SECRET_KEY", "PUBLIC_URL"];
    let missing: Vec<_> = needed.into_iter().filter(|name| setting(name).is_none()).collect();
    if !missing.is_empty() {
        return Err(format!("set these first: {}", missing.join(", ")).into());
    }
    let [endpoint, bucket, access_key, secret_key, public_base] = needed.map(|name| setting(name).unwrap());
    let region = setting("S3_REGION").unwrap_or("auto".into());
    let storage = Storage { endpoint, region, bucket, access_key, secret_key, session_token: setting("S3_SESSION_TOKEN"), public_base };
    Ok(Bucket { storage, agent: net::agent() })
}

// ---- Leaving nothing behind

static SCRATCH: Mutex<Option<HashSet<PathBuf>>> = Mutex::new(None);
static IS_SHOWING: AtomicBool = AtomicBool::new(false);

fn remember_to_clean(folder: &Path) {
    SCRATCH.lock().unwrap().get_or_insert_default().insert(folder.into());
}

/// Films are converted next to the library, where moving them in costs nothing and the disk has room for films.
struct Work {
    path: PathBuf,
    /// Tells other programs that this work goes on.
    _lock: std::fs::File,
}

impl Drop for Work {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

fn work_folder(library: &Library) -> Result<Work, Failure> {
    let path = library.folder().join(format!("{WORK}{}", tail()));
    DirBuilder::new().mode(0o700).create(&path)?;
    remember_to_clean(&path);
    let lock = std::fs::File::create(path.join("lock"))?;
    lock.lock()?;
    Ok(Work { path, _lock: lock })
}

const WORK: &str = ".work-";

/// Removes what was left when the power went.
fn sweep(library: &Library) {
    for entry in library.folder().read_dir().into_iter().flatten().flatten() {
        let is_left = || std::fs::File::open(entry.path().join("lock")).is_ok_and(|lock| lock.try_lock().is_ok());
        if entry.file_name().to_string_lossy().starts_with(WORK) && is_left() {
            let _ = std::fs::remove_dir_all(entry.path());
        }
    }
}

/// A folder for work in progress.
fn scratch() -> Result<PathBuf, Failure> {
    let folder = env::temp_dir().join(format!("screening-{}", tail()));
    DirBuilder::new().mode(0o700).create(&folder)?;
    remember_to_clean(&folder);
    Ok(folder)
}

fn clean() {
    for folder in SCRATCH.lock().unwrap().take().unwrap_or_default() {
        let _ = std::fs::remove_dir_all(folder);
    }
}

fn watch_for_the_end() -> Result<(), Failure> {
    let mut signals = Signals::new([SIGINT, SIGTERM, SIGHUP])?;
    std::thread::spawn(move || {
        if let Some(signal) = signals.forever().next() {
            clean();
            // Showing a film ends this way. Everything else is cut short.
            std::process::exit(if IS_SHOWING.load(Ordering::Relaxed) { 0 } else { 128 + signal });
        }
    });
    Ok(())
}

// ---- Progress

static LAST: AtomicI64 = AtomicI64::new(-1);
static IS_LINE_OPEN: AtomicBool = AtomicBool::new(false);

fn progress(what: &str, share: f64) {
    let now = (share * 100.) as i64;
    if LAST.swap(now, Ordering::Relaxed) != now && stderr().is_terminal() {
        IS_LINE_OPEN.store(true, Ordering::Relaxed);
        eprint!("\r\x1b[K{what} {now} %");
    }
}

fn done(line: &str) {
    let start = if IS_LINE_OPEN.swap(false, Ordering::Relaxed) { "\r\x1b[K" } else { "" };
    eprintln!("{start}{line}");
}
