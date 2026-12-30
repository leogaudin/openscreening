//! Shows films at this computer's own address. A reverse proxy such as Caddy or nginx stands in front of it and adds https.

use openscreening::film::{COVER, Download, gzip};
use openscreening::library::{Library, Shelved};
use openscreening::relay::range;
use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, Ipv6Addr, TcpListener, TcpStream};
use std::ops::Range;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::{Duration, Instant};

/// How long a quiet or very slow connection is kept.
const PATIENCE: Duration = Duration::from_secs(60);
const MOST_AT_ONCE: usize = 1000;
const MOST_HEAD: usize = 32 << 10;
const MOST_BODY: usize = 64 << 10;

pub struct Request {
    pub method: String,
    /// Without the part after the `?`.
    pub path: String,
    headers: Vec<(String, String)>,
    pub body: Vec<u8>,
    stays: bool,
}

impl Request {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(n, _)| n == name).map(|(_, value)| value.as_str())
    }
}

pub struct Answer {
    status: u16,
    headers: Vec<(&'static str, String)>,
    body: Body,
}

enum Body {
    Bytes(Vec<u8>),
    /// The first part of it has been read already.
    File(Vec<u8>, Shelved, Range<u64>),
}

impl Answer {
    /// Nothing is kept by browsers and proxies unless a caller says so.
    pub fn new(status: u16, kind: &str, body: impl Into<Vec<u8>>) -> Self {
        Self { status, headers: vec![], body: Body::Bytes(body.into()) }.with("content-type", kind).with("cache-control", "no-store")
    }

    pub fn with(mut self, name: &'static str, value: impl Into<String>) -> Self {
        self.headers.retain(|(n, _)| *n != name);
        self.headers.push((name, value.into()));
        self
    }

    fn zipped(self, request: &Request) -> io::Result<Self> {
        let Body::Bytes(bytes) = &self.body else { return Ok(self) };
        if !request.header("accept-encoding").is_some_and(|kinds| kinds.contains("gzip")) {
            return Ok(self);
        }
        let zipped = gzip(bytes).map_err(io::Error::other)?;
        Ok(Self { body: Body::Bytes(zipped), ..self }.with("content-encoding", "gzip").with("vary", "accept-encoding"))
    }
}

/// Listens on every address of this computer.
pub fn listen(port: u16) -> io::Result<TcpListener> {
    TcpListener::bind((Ipv6Addr::UNSPECIFIED, port)).or_else(|_| TcpListener::bind((Ipv4Addr::UNSPECIFIED, port)))
}

/// Answers for as long as the program runs, with a thread for each connection.
pub fn run(listener: &TcpListener, answer: impl Fn(&Request) -> Answer + Sync) {
    let (count, answer) = (AtomicUsize::new(0), &answer);
    thread::scope(|scope| {
        for stream in listener.incoming() {
            let Ok(stream) = stream else {
                // Mostly too many open files: a short wait helps, an endless loop doesn't.
                thread::sleep(Duration::from_millis(50));
                continue;
            };
            if count.fetch_add(1, Ordering::Relaxed) >= MOST_AT_ONCE {
                count.fetch_sub(1, Ordering::Relaxed);
                continue;
            }
            let count = &count;
            let talk = move || {
                // Viewers leave in the middle of a piece all the time.
                let _ = talk(stream, answer);
                count.fetch_sub(1, Ordering::Relaxed);
            };
            if thread::Builder::new().stack_size(1 << 20).spawn_scoped(scope, talk).is_err() {
                count.fetch_sub(1, Ordering::Relaxed);
            }
        }
    });
}

fn talk(mut stream: TcpStream, answer: &(impl Fn(&Request) -> Answer + Sync)) -> io::Result<()> {
    stream.set_read_timeout(Some(PATIENCE))?;
    stream.set_write_timeout(Some(PATIENCE))?;
    stream.set_nodelay(true)?;
    let mut left = vec![];
    loop {
        match read(&mut stream, &mut left)? {
            Ok(Some(request)) => {
                send(&mut stream, &request, answer(&request))?;
                if !request.stays {
                    return Ok(());
                }
            }
            Ok(None) => return Ok(()),
            Err(status) => return write!(stream, "HTTP/1.1 {status} {}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n", reason(status)),
        }
    }
}

/// The next request, nothing when the other side has gone, or why it can't be served. `left` is what came after it.
fn read(stream: &mut TcpStream, left: &mut Vec<u8>) -> io::Result<Result<Option<Request>, u16>> {
    let mut end = Instant::now() + PATIENCE;
    let mut more = |left: &mut Vec<u8>| -> io::Result<bool> {
        let mut some = [0; 4096];
        let count = stream.read(&mut some)?;
        if left.is_empty() {
            end = Instant::now() + PATIENCE;
        }
        left.extend(&some[..count]);
        // Somebody who sends a letter a second would hold a connection for hours.
        Ok(count > 0 && Instant::now() < end)
    };
    loop {
        let mut headers = [httparse::EMPTY_HEADER; 64];
        let mut head = httparse::Request::new(&mut headers);
        let length = match head.parse(left) {
            Ok(httparse::Status::Complete(length)) => length,
            Ok(httparse::Status::Partial) if left.len() < MOST_HEAD => match more(left)? {
                true => continue,
                false => return Ok(Ok(None)),
            },
            Ok(httparse::Status::Partial) => return Ok(Err(431)),
            Err(_) => return Ok(Err(400)),
        };
        let headers: Vec<_> = head.headers.iter().map(|h| (h.name.to_lowercase(), String::from_utf8_lossy(h.value).trim().to_owned())).collect();
        let sizes: Vec<_> = headers.iter().filter(|(name, _)| name == "content-length").map(|(_, value)| value.parse::<usize>()).collect();
        let size = match sizes[..] {
            // Where a request ends has to be certain: the proxy in front must never see it differently.
            _ if headers.iter().any(|(name, _)| name == "transfer-encoding") => return Ok(Err(411)),
            [] => 0,
            [Ok(size)] if size <= MOST_BODY => size,
            [Ok(_)] => return Ok(Err(413)),
            _ => return Ok(Err(400)),
        };
        let path = head.path.and_then(|path| path.split('?').next()).unwrap_or("/").to_owned();
        let method = head.method.unwrap_or("").to_owned();
        let closes = headers.iter().any(|(name, value)| name == "connection" && value.eq_ignore_ascii_case("close"));
        let stays = head.version == Some(1) && !closes;
        while left.len() < length + size {
            if !more(left)? {
                return Ok(Ok(None));
            }
        }
        let body = left[length..length + size].to_vec();
        left.drain(..length + size);
        return Ok(Ok(Some(Request { method, path, headers, body, stays })));
    }
}

fn send(stream: &mut TcpStream, request: &Request, answer: Answer) -> io::Result<()> {
    let size = match &answer.body {
        Body::Bytes(bytes) => bytes.len() as u64,
        Body::File(first, _, rest) => first.len() as u64 + rest.end - rest.start,
    };
    let mut head = format!("HTTP/1.1 {} {}\r\ncontent-length: {size}\r\n", answer.status, reason(answer.status));
    for (name, value) in &answer.headers {
        // Nothing from a film gets here, but a line break must never start a header of its own.
        head += &format!("{name}: {}\r\n", value.replace(['\r', '\n'], " "));
    }
    head += "x-content-type-options: nosniff\r\nreferrer-policy: no-referrer\r\n";
    head += if request.stays { "\r\n" } else { "connection: close\r\n\r\n" };
    stream.write_all(head.as_bytes())?;
    if request.method == "HEAD" {
        return Ok(());
    }
    match answer.body {
        Body::Bytes(bytes) => stream.write_all(&bytes),
        Body::File(first, file, rest) => {
            stream.write_all(&first)?;
            for start in rest.clone().step_by(Download::SEALED as usize) {
                stream.write_all(&file.read(start..(start + Download::SEALED).min(rest.end)).map_err(io::Error::other)?)?;
            }
            Ok(())
        }
    }
}

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        204 => "No Content",
        206 => "Partial Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        405 => "Method Not Allowed",
        411 => "Length Required",
        413 => "Content Too Large",
        416 => "Range Not Satisfiable",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        _ => "Error",
    }
}

// ---- What viewers see. The relay says the same in relay.js.

pub fn film(library: &Library, request: &Request) -> Answer {
    if !matches!(request.method.as_str(), "GET" | "HEAD") {
        return message(405, "Nothing to do here", "This page only shows films.").with("allow", "GET, HEAD");
    }
    let path = request.path.trim_start_matches('/');
    let found = match path.split_once(".files/") {
        Some((slug, file)) if file != "film.json" => part(library, slug, file, request),
        Some(_) => None,
        None => page(library, path, request),
    };
    found.unwrap_or_else(|| message(404, "No film here", "The link may be incomplete, or the film was taken offline."))
}

fn page(library: &Library, slug: &str, request: &Request) -> Option<Answer> {
    let (page, is_open) = library.page(slug)?;
    let robots = if is_open { "all" } else { "noindex" };
    Answer::new(200, "text/html; charset=utf-8", page).with("x-robots-tag", robots).zipped(request).ok()
}

fn part(library: &Library, slug: &str, file: &str, request: &Request) -> Option<Answer> {
    let found = library.find(file, slug)?;
    let (size, wanted) = (found.size, request.header("range"));
    let first = |part: Range<u64>| {
        let middle = (part.start + Download::SEALED).min(part.end);
        Some((found.read(part.start..middle).ok()?, middle..part.end, format!("bytes {}-{}/{size}", part.start, part.end.saturating_sub(1))))
    };
    let Some((first, rest, about)) = range(wanted, size).and_then(first) else {
        return Some(Answer::new(416, "text/plain", "").with("content-range", format!("bytes */{size}")));
    };
    let kind = if file == COVER { "image/jpeg" } else { "application/octet-stream" };
    let answer = Answer { status: if wanted.is_some() { 206 } else { 200 }, headers: vec![], body: Body::File(first, found, rest) };
    let answer = answer.with("content-type", kind).with("cache-control", "private, max-age=3600").with("accept-ranges", "bytes");
    Some(if wanted.is_some() { answer.with("content-range", about) } else { answer }.with("x-robots-tag", "noindex"))
}

/// A page with a few words. They come from here, never from outside.
pub fn message(status: u16, title: &str, line: &str) -> Answer {
    let page = include_str!("message.html").replace("%TITLE%", title).replace("%LINE%", line);
    let policy = "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'";
    Answer::new(status, "text/html; charset=utf-8", page).with("x-robots-tag", "noindex").with("content-security-policy", policy)
}
