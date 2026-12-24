//! The network: the line to the relay, and requests to a storage. Everything goes out from here, nothing comes in.

use openscreening::film::tail;
use openscreening::library::{Library, Place, Plan};
use openscreening::relay::{self, Question};
use openscreening::storage::{self, Step, Storage};
use serde::Deserialize;
use std::collections::BTreeMap;
use std::fs::File;
use std::io;
use std::net::{TcpStream, ToSocketAddrs};
use std::os::unix::fs::FileExt;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, mpsc};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tungstenite::client::IntoClientRequest;
use tungstenite::{Message, WebSocket, stream::MaybeTlsStream};
use ureq::http::{Request, Response};
use ureq::tls::{RootCerts, TlsConfig};
use ureq::{Agent, Body};

type Failure = Box<dyn std::error::Error + Send + Sync>;

/// How long a quiet connection is trusted.
const PATIENCE: Duration = Duration::from_secs(20);
/// How many answers go out at the same time.
const AT_ONCE: usize = 6;

pub fn agent() -> Agent {
    let tls = TlsConfig::builder().root_certs(RootCerts::WebPki).build();
    let quiet = Some(Duration::from_secs(60));
    let settings = Agent::config_builder().tls_config(tls).http_status_as_error(false).max_idle_connections_per_host(AT_ONCE + 2);
    settings.timeout_connect(quiet).timeout_per_read(quiet).timeout_per_write(quiet).user_agent("screening").build().new_agent()
}

fn text(mut answer: Response<Body>) -> String {
    answer.body_mut().read_to_string().unwrap_or_default()
}

// ---- Relay

/// What this computer has at a relay.
#[derive(Deserialize)]
pub struct Account {
    /// Part of every link to a film on this computer.
    pub name: String,
    pub blocked: Option<String>,
    /// Bytes that can still be sent to viewers, when the relay counts.
    pub left: Option<u64>,
    /// Where to get more credit, if this relay has a shop.
    pub shop: Option<String>,
}

pub struct Relay {
    pub address: String,
    /// The account.
    pub secret: String,
    /// Opens a relay that isn't for everybody.
    pub key: Option<String>,
    pub agent: Agent,
}

impl Relay {
    pub fn page(&self, account: &Account, slug: &str) -> String {
        format!("{}/{}/{slug}", self.address, account.name)
    }

    fn headers(&self) -> impl Iterator<Item = (&'static str, String)> {
        [("authorization", format!("Bearer {}", self.secret))].into_iter().chain(self.key.clone().map(|key| ("x-access-key", key)))
    }

    fn request(&self, method: &str, path: &str) -> ureq::http::request::Builder {
        let request = Request::builder().method(method).uri(format!("{}/{path}", self.address));
        self.headers().fold(request, |request, (name, value)| request.header(name, value))
    }

    pub fn account(&self) -> Result<Account, Failure> {
        #[derive(Deserialize)]
        struct No {
            error: String,
        }
        let answer = self.agent.run(self.request("GET", "v1/account").body(())?).map_err(|e| format!("The relay can't be reached: {e}"))?;
        let (status, text) = (answer.status().as_u16(), text(answer));
        if status == 200
            && let Ok(account) = serde_json::from_str(&text)
        {
            return Ok(account);
        }
        Err(relay::trouble(status, &serde_json::from_str::<No>(&text).map(|no| no.error).unwrap_or_default()).into())
    }

    /// Answers viewers for as long as the program runs. `said` hears when the line comes and goes.
    pub fn run(&self, library: &Library, said: impl Fn(Result<(), &str>)) {
        // Several computers can share an account.
        let me = tail();
        let (ask, questions) = mpsc::sync_channel::<Question>(1000);
        let questions = Mutex::new(questions);
        thread::scope(|scope| {
            for _ in 0..AT_ONCE {
                scope.spawn(|| {
                    while let Ok(question) = { questions.lock().unwrap().recv() } {
                        self.answer(&question, library);
                    }
                });
            }
            let mut pause = 1;
            loop {
                let ended = self.line(&me).and_then(|line| {
                    said(Ok(()));
                    pause = 1;
                    listen(line, &ask)
                });
                let why = ended.err().map_or_else(|| "the relay closed the line".to_owned(), |e| e.to_string());
                said(Err(&why));
                thread::sleep(Duration::from_secs(pause));
                pause = (pause * 2).min(30);
            }
        });
    }

    fn line(&self, me: &str) -> Result<Line, Failure> {
        let request = format!("ws{}/v1/line?mac={me}", self.address.strip_prefix("http").ok_or("The address of the relay must start with https://")?);
        let mut request = request.into_client_request()?;
        for (name, value) in self.headers() {
            request.headers_mut().insert(name, value.parse()?);
        }
        let uri = request.uri();
        let port = uri.port_u16().unwrap_or(if uri.scheme_str() == Some("wss") { 443 } else { 80 });
        let host = uri.host().ok_or("The relay has no address.")?.trim_matches(['[', ']']).to_owned();
        let mut last = io::Error::other("The relay has no address.");
        for address in (host.as_str(), port).to_socket_addrs()? {
            match TcpStream::connect_timeout(&address, PATIENCE) {
                Ok(stream) => {
                    stream.set_read_timeout(Some(PATIENCE))?;
                    stream.set_write_timeout(Some(PATIENCE))?;
                    stream.set_nodelay(true)?;
                    return Ok(tungstenite::client_tls(request, stream).map_err(|e| e.to_string())?.0);
                }
                Err(error) => last = error,
            }
        }
        Err(last.into())
    }

    fn answer(&self, question: &Question, library: &Library) {
        let path = format!("v1/answer/{}", question.id);
        let found = library.find(&question.file, &question.film).and_then(|file| {
            let (range, about) = question.answer(file.size)?;
            Some((file.read(range).ok()?, about))
        });
        // Viewers often leave or jump before a piece has arrived: then the relay hangs up, and that is fine.
        let _ = match found {
            Some((data, about)) => {
                let request = self.request("PUT", &path).header("content-type", "application/octet-stream");
                let request = if let Some(about) = about { request.header("content-range", about) } else { request };
                request.body(data).map_err(ureq::Error::from).and_then(|request| self.agent.run(request))
            }
            None => self.request("DELETE", &path).body(()).map_err(ureq::Error::from).and_then(|request| self.agent.run(request)),
        };
    }
}

type Line = WebSocket<MaybeTlsStream<TcpStream>>;

/// Passes the relay's questions on, until the line ends. After a quiet time it asks for a sign of life: without one, the line is dead.
fn listen(mut line: Line, ask: &mpsc::SyncSender<Question>) -> Result<(), Failure> {
    let mut is_waiting = false;
    loop {
        match line.read() {
            Ok(Message::Close(_)) => return Ok(()),
            Ok(message) => {
                is_waiting = false;
                if let Message::Text(text) = message
                    && let Ok(question) = serde_json::from_str(&text)
                {
                    ask.send(question)?;
                }
            }
            Err(tungstenite::Error::Io(e)) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => {
                if is_waiting {
                    return Err("the relay stopped answering".into());
                }
                line.send(Message::Ping(Default::default()))?;
                is_waiting = true;
            }
            Err(tungstenite::Error::Io(e)) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(tungstenite::Error::ConnectionClosed | tungstenite::Error::AlreadyClosed) => return Ok(()),
            Err(error) => return Err(error.into()),
        }
    }
}

// ---- Storage

/// Keeps a plan's promise: first the steps in the storage, then the change in the library.
pub fn carry_out(
    plan: Plan,
    library: &Library,
    storage: impl FnOnce() -> Result<Bucket, Failure>,
    progress: impl Fn(f64) + Sync,
) -> Result<(), Failure> {
    if !plan.steps.is_empty() {
        let done = storage().and_then(|bucket| bucket.run(&plan.steps, progress));
        clear(&plan.steps);
        done?;
    }
    library.finish(plan.change)?;
    Ok(())
}

fn clear(steps: &[Step]) {
    for step in steps {
        if let Step::PutFile { path, temporary: true, .. } = step {
            let _ = std::fs::remove_file(path);
        }
    }
}

pub struct Bucket {
    pub storage: Storage,
    pub agent: Agent,
}

struct Got {
    text: String,
    tag: String,
}

impl Bucket {
    pub fn run(&self, steps: &[Step], progress: impl Fn(f64) + Sync) -> Result<(), Failure> {
        let total: u64 = steps.iter().map(|step| if let Step::PutFile { size, .. } = step { *size } else { 0 }).sum();
        let sent = AtomicU64::new(0);
        let sent = |bytes: u64| progress((sent.fetch_add(bytes, Ordering::Relaxed) + bytes) as f64 / total.max(1) as f64);
        for step in steps {
            match step {
                Step::Put { key, headers, body } => drop(self.send("PUT", key, &[], headers, body)?),
                Step::PutFile { key, headers, path, size, .. } => self.put_file(key, headers, path, *size, &sent)?,
                Step::Delete { key } => drop(self.send("DELETE", key, &[], &BTreeMap::new(), &[])?),
                Step::DeleteAll { prefix } => {
                    for key in self.list(prefix)?.keys() {
                        self.send("DELETE", key, &[], &BTreeMap::new(), &[])?;
                    }
                }
            }
        }
        Ok(())
    }

    fn list(&self, prefix: &str) -> Result<BTreeMap<String, u64>, Failure> {
        let (mut files, mut next) = (BTreeMap::new(), String::new());
        loop {
            let query = [("list-type", "2"), ("prefix", prefix), ("continuation-token", &next)];
            let query = if next.is_empty() { &query[..2] } else { &query[..] };
            let page = storage::listing(&self.send("GET", "", query, &BTreeMap::new(), &[])?.text);
            files.extend(page.files);
            match page.next {
                Some(more) => next = more,
                None => return Ok(files),
            }
        }
    }

    fn put_file(&self, key: &str, headers: &BTreeMap<String, String>, path: &Path, size: u64, sent: &(impl Fn(u64) + Sync)) -> Result<(), Failure> {
        let file = File::open(path)?;
        let part = |index: u64| -> io::Result<Vec<u8>> {
            let start = index * Storage::PART as u64;
            let mut data = vec![0; (size - start).min(Storage::PART as u64) as usize];
            file.read_exact_at(&mut data, start)?;
            Ok(data)
        };
        if size <= Storage::PART as u64 {
            self.send("PUT", key, &[], headers, &part(0)?)?;
            sent(size);
            return Ok(());
        }
        let begun = self.send("POST", key, &[("uploads", "")], headers, &[])?;
        let upload = storage::tag("UploadId", &begun.text).ok_or("The storage did not start the upload.")?;
        let work = || -> Result<(), Failure> {
            let count = size.div_ceil(Storage::PART as u64);
            let (next, tags) = (AtomicU64::new(0), Mutex::new(vec![String::new(); count as usize]));
            // A few parts at a time fill the line better than one after the other.
            let deliver = || -> Result<(), Failure> {
                loop {
                    let index = next.fetch_add(1, Ordering::Relaxed);
                    if index >= count {
                        return Ok(());
                    }
                    let data = part(index)?;
                    let query = [("partNumber", &*(index + 1).to_string()), ("uploadId", &upload)];
                    let done = self.send("PUT", key, &query, &BTreeMap::new(), &data).inspect_err(|_| next.store(count, Ordering::Relaxed))?;
                    tags.lock().unwrap()[index as usize] = done.tag;
                    sent(data.len() as u64);
                }
            };
            thread::scope(|scope| {
                let work: Vec<_> = (0..Storage::AT_ONCE).map(|_| scope.spawn(deliver)).collect();
                work.into_iter().map(|w| w.join().unwrap()).collect::<Result<Vec<_>, _>>()
            })?;
            let list = storage::complete(&tags.into_inner().unwrap());
            let end = self.send("POST", key, &[("uploadId", &upload)], &BTreeMap::new(), list.as_bytes())?;
            // S3 can report a failed merge with status 200.
            if storage::tag("Code", &end.text).is_some() { Err(storage::trouble(200, &end.text).into()) } else { Ok(()) }
        };
        work().inspect_err(|_| {
            // Unfinished uploads are invisible but cost money.
            let _ = self.send("DELETE", key, &[("uploadId", &upload)], &BTreeMap::new(), &[]);
        })
    }

    fn send(&self, method: &str, key: &str, query: &[(&str, &str)], headers: &BTreeMap<String, String>, body: &[u8]) -> Result<Got, Failure> {
        let query = query.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        let mut pause = 1;
        loop {
            let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs();
            let signed = self.storage.sign(method, key, &query, headers, body, now);
            let request = signed
                .headers
                .iter()
                .fold(Request::builder().method(method).uri(&signed.url), |request, (name, value)| request.header(name, value));
            let answer = match method {
                "GET" | "DELETE" => self.agent.run(request.body(())?),
                _ => self.agent.run(request.body(body)?),
            };
            let failure: Failure = match answer {
                Ok(answer) => {
                    let status = answer.status().as_u16();
                    let tag = answer.headers().get("etag").and_then(|tag| tag.to_str().ok()).unwrap_or("").to_owned();
                    let text = text(answer);
                    if (200..300).contains(&status) {
                        return Ok(Got { text, tag });
                    }
                    let failure = storage::trouble(status, &text);
                    if status < 500 && status != 429 {
                        return Err(failure.into());
                    }
                    failure.into()
                }
                Err(error) => format!("The storage can't be reached: {error}").into(),
            };
            if pause > 8 {
                return Err(failure);
            }
            thread::sleep(Duration::from_secs(pause));
            pause *= 2;
        }
    }

    /// Writes a small file, reads a part of it the way a viewer would, and deletes it.
    pub fn check(&self) -> Result<(), Failure> {
        let check = self.storage.check()?;
        self.run(&[check.put], |_| {})?;
        let seen = self.agent.get(check.link).header("range", check.range).call();
        self.run(&[check.delete], |_| {})?;
        let answer = seen.map_err(|e| format!("Viewers can't reach the public address: {e}"))?;
        Ok(storage::check_answer(answer.status().as_u16(), text(answer).as_bytes())?)
    }
}

/// Films that are shown from here get the address of the relay that is in use now.
pub fn settle(library: &Library, relay: &Relay, account: &Account) -> openscreening::Result<()> {
    let base = relay.page(account, "");
    let is_new = |film: &openscreening::library::Film| film.place == Place::Here && !film.page.starts_with(&base);
    if library.films().iter().any(is_new) { library.move_to(&base) } else { Ok(()) }
}
