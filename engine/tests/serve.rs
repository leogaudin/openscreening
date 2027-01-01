//! `screening serve` at its own address, as viewers, its owner and strangers meet it.

use openscreening::captions::Captions;
use openscreening::film::{Access, Details, Download, Piece, Prepared, Rendition};
use openscreening::library::{Library, Secrets};
use openscreening::system::random;
use openscreening::vault::Vault;
use serde_json::{Value, json};
use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant};

const SLUG: &str = "abcdefgh2345";
const PASSWORD: &str = "a long password";

/// The keys as the command line keeps them.
struct Keys(PathBuf);
impl Secrets for Keys {
    fn save(&self, name: &str, data: &[u8]) -> openscreening::Result<()> {
        fs::create_dir_all(&self.0)?;
        Ok(fs::write(self.0.join(name), data)?)
    }
    fn load(&self, name: &str) -> Option<Vec<u8>> {
        fs::read(self.0.join(name)).ok()
    }
    fn remove(&self, _: &str) {}
}

struct Server {
    folder: PathBuf,
    port: u16,
    program: Child,
    film: Vec<u8>,
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.program.kill();
        let _ = self.program.wait();
        let _ = fs::remove_dir_all(&self.folder);
    }
}

struct Answer {
    status: u16,
    head: String,
    body: Vec<u8>,
}

impl Answer {
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap()
    }
    fn text(&self) -> String {
        String::from_utf8_lossy(&self.body).into_owned()
    }
    /// The first answer in `data`, and what comes after it.
    fn read(data: &[u8], has_body: bool) -> (Self, &[u8]) {
        let end = data.windows(4).position(|w| w == b"\r\n\r\n").expect("an answer") + 4;
        let head = String::from_utf8_lossy(&data[..end]).into_owned();
        let length = head.split("content-length: ").nth(1).unwrap().split("\r\n").next().unwrap().parse().unwrap();
        let (body, rest) = data[end..].split_at(if has_body { length } else { 0 });
        (Self { status: head[9..12].parse().unwrap(), body: body.to_vec(), head }, rest)
    }
}

impl Server {
    /// One film, made while the computer still used a relay, and a folder with a film to add.
    fn start() -> Self {
        let folder = std::env::temp_dir().join(format!("serve-{}", openscreening::film::tail()));
        let (home, films, film) = (folder.join("home"), folder.join("films"), random::<1000>().to_vec());
        fs::create_dir_all(films.join("Series")).unwrap();
        fs::write(films.join("Holiday.MP4"), "not really a film").unwrap();
        fs::write(films.join("letter.txt"), "private").unwrap();
        fs::write(films.join(".hidden.mp4"), "").unwrap();
        fs::write(folder.join("1080.bin"), &film).unwrap();
        std::os::unix::fs::symlink(&home, films.join("outside")).unwrap();

        let library = Library::open(&home, Box::new(Keys(home.join("keys")))).unwrap();
        let ready = Prepared { slug: SLUG.into(), folder: folder.clone(), vault: Vault::default(), details: details() };
        let kept = library.host(&ready, &Access::Link, "https://relay.test/account/abcdefgh2345").unwrap();
        let file = folder.join("Stills.zip");
        fs::write(&file, vec![7; 5_000_000]).unwrap();
        library.finish(library.offer(&kept.id, &file).unwrap().change).unwrap();

        let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let program = Command::new(env!("CARGO_BIN_EXE_screening"))
            .arg("serve")
            .envs([("ADDRESS", "https://films.test/"), ("PASSWORD", PASSWORD)])
            .env("PORT", port.to_string())
            .env("SCREENING_HOME", &home)
            .env("FILMS", &films)
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let server = Self { folder, port, program, film };
        let end = Instant::now() + Duration::from_secs(20);
        while TcpStream::connect(("127.0.0.1", port)).is_err() {
            assert!(Instant::now() < end, "the server didn't start");
            sleep(Duration::from_millis(20));
        }
        server
    }

    fn send(&self, text: &str) -> Vec<u8> {
        let mut stream = TcpStream::connect(("127.0.0.1", self.port)).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        stream.write_all(text.as_bytes()).unwrap();
        let mut data = vec![];
        let _ = stream.read_to_end(&mut data);
        data
    }

    fn get(&self, path: &str, headers: &str) -> Answer {
        Answer::read(&self.send(&format!("GET {path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n{headers}\r\n")), true).0
    }

    fn ask(&self, visit: &str, what: Value) -> Answer {
        let what = what.to_string();
        let head = format!("POST /api HTTP/1.1\r\nHost: x\r\nConnection: close\r\nCookie: a=b; {visit}\r\nContent-Type: application/json\r\n");
        Answer::read(&self.send(&format!("{head}Content-Length: {}\r\n\r\n{what}", what.len())), true).0
    }

    fn enter(&self) -> String {
        let answer = self.ask("", json!({ "do": "enter", "password": PASSWORD }));
        assert_eq!(answer.status, 200);
        assert!(answer.head.contains("; HttpOnly; SameSite=Strict"));
        answer.head.split("set-cookie: ").nth(1).unwrap().split(';').next().unwrap().to_owned()
    }
}

fn details() -> Details {
    let pieces = vec![Piece { offset: 0, length: 600, duration: 4. }, Piece { offset: 600, length: 400, duration: 2. }];
    Details {
        title: "Zanzibar 1964".into(),
        by: String::new(),
        note: String::new(),
        duration: 6.,
        width: 1920,
        height: 1080,
        frame_rate: 25.,
        asks_for_notes: false,
        poster: vec![1, 2, 3],
        captions: Vec::<Captions>::new(),
        renditions: vec![Rendition::new("1080.bin".into(), 1920, 1080, b"....avcC\x01\x64\x00\x28".to_vec(), true, pieces)],
        sounds: vec![],
        chapters: vec![],
        downloads: vec![],
        growing: false,
    }
}

#[test]
fn viewers_get_films_and_nothing_else() {
    let server = Server::start();
    let page = server.get(&format!("/{SLUG}?from=chat"), "");
    assert_eq!(page.status, 200);
    assert!(page.text().contains("id=\"film\"") && !page.text().contains("Zanzibar"));
    assert!(page.head.contains("x-robots-tag: noindex") && page.head.contains("cache-control: no-store"));
    let zipped = server.get(&format!("/{SLUG}"), "Accept-Encoding: br, gzip\r\n");
    assert!(zipped.head.contains("content-encoding: gzip") && zipped.body.len() < page.body.len() / 2);

    let file = format!("/{SLUG}.files/1080.bin");
    assert_eq!(server.get(&file, "").body, server.film);
    let part = server.get(&file, "Range: bytes=600-999\r\n");
    assert_eq!((part.status, &part.body[..]), (206, &server.film[600..]));
    assert!(part.head.contains("content-range: bytes 600-999/1000"));
    assert_eq!(server.get(&file, "Range: bytes=1000-\r\n").status, 416);

    // Two requests in one go, and one without a body.
    let both = server.send(&format!("HEAD {file} HTTP/1.1\r\nHost: x\r\n\r\nGET {file} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"));
    let (first, rest) = Answer::read(&both, false);
    let (second, rest) = Answer::read(rest, true);
    assert!(first.head.contains("content-length: 1000") && second.body == server.film && rest.is_empty());

    for path in ["/", "/desk.js"] {
        assert_eq!(server.get(path, "").status, 200, "{path}");
    }
    let files = [".files/film.json", ".files/cover.jpg", ".files/..%2flibrary.json", ".files/../library.json", ".files/", ".json"];
    for path in files.map(|file| format!("/{SLUG}{file}")).iter().map(String::as_str).chain(["/library.json", "/keys/queue", "/nothing", "//"]) {
        assert_eq!(server.get(path, "").status, 404, "{path}");
    }
    let refused = |request: &str| Answer::read(&server.send(request), true).0.status;
    assert_eq!(refused(&format!("DELETE /{SLUG} HTTP/1.1\r\nConnection: close\r\n\r\n")), 405);
    assert_eq!(refused("POST /api HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"), 411);
    assert_eq!(refused("POST /api HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nab"), 400);
    assert_eq!(refused("POST /api HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n"), 413);
    assert_eq!(refused("nonsense\r\n\r\n"), 400);
}

#[test]
fn only_the_owner_manages_films() {
    let server = Server::start();
    for visit in ["", "screening=", "screening=guess"] {
        assert_eq!(server.ask(visit, json!({ "do": "look" })).status, 401);
    }
    let began = Instant::now();
    assert_eq!(server.ask("", json!({ "do": "enter", "password": "a long passwore" })).status, 401);
    assert!(began.elapsed() >= Duration::from_secs(1), "guessing has to be slow");

    let visit = server.enter();
    // A form on another website can send this, but not as JSON.
    let form = server.send(&format!(
        "POST /api HTTP/1.1\r\nConnection: close\r\nCookie: {visit}\r\nContent-Type: text/plain\r\nContent-Length: 13\r\n\r\n{{\"do\":\"look\"}}"
    ));
    assert_eq!(Answer::read(&form, true).0.status, 400);

    // The film has moved to the address of the server, and its download is locked on its way out.
    let state = server.ask(&visit, json!({ "do": "look" })).json();
    let (id, link) = (state["films"][0]["id"].clone(), state["films"][0]["link"].as_str().unwrap().to_owned());
    assert!(link.starts_with(&format!("https://films.test/{SLUG}#")), "{link}");
    assert_eq!(server.get(&format!("/covers/{}", id.as_str().unwrap()), &format!("Cookie: {visit}\r\n")).body, [1, 2, 3]);
    assert_eq!(server.get(&format!("/covers/{}", id.as_str().unwrap()), "").status, 404);
    let shelf = server.folder.join("home").join(format!("{SLUG}.files"));
    let download = fs::read_dir(&shelf).unwrap().map(|f| f.unwrap().file_name().into_string().unwrap()).find(|f| f.starts_with(Download::PREFIX));
    let sent = server.get(&format!("/{SLUG}.files/{}", download.unwrap()), "").body;
    assert_eq!(sent.len() as u64, Download::sealed_size(5_000_000));
    assert!(!sent.windows(16).any(|part| part == [7; 16]));

    let locked = server.ask(&visit, json!({ "do": "allow", "film": id, "who": { "password": "four short words" } })).json();
    assert_eq!((&locked["films"][0]["who"], &locked["films"][0]["link"]), (&json!("password"), &json!(format!("https://films.test/{SLUG}"))));
    assert_eq!(server.ask(&visit, json!({ "do": "allow", "film": id, "who": { "password": "" } })).status, 400);
    assert_eq!(server.ask(&visit, json!({ "do": "allow", "film": id, "who": "open" })).status, 200);
    let page = server.get(&format!("/{SLUG}"), "");
    assert!(page.text().contains("<title>Zanzibar 1964</title>") && page.head.contains("x-robots-tag: all"));

    assert_eq!(server.ask(&visit, json!({ "do": "remove", "film": id })).json()["films"], json!([]));
    assert_eq!(server.get(&format!("/{SLUG}"), "").status, 404);
    assert!(!shelf.exists());
    assert_eq!(server.ask(&visit, json!({ "do": "leave" })).status, 401);
    assert_eq!(server.ask(&visit, json!({ "do": "look" })).status, 401);
}

#[test]
fn new_films_come_only_from_the_folder() {
    let server = Server::start();
    let visit = server.enter();
    let folder = |path: &str| server.ask(&visit, json!({ "do": "folder", "path": path }));
    let top = folder("").json();
    assert_eq!((&top["folders"], &top["films"]), (&json!(["Series"]), &json!([{ "name": "Holiday.MP4", "bytes": 17 }])));
    for path in ["..", "../home", "/etc", "Series/../..", "outside", "outside/keys", "gone"] {
        assert_eq!(folder(path).status, 400, "{path}");
    }
    let add = |path: &str| server.ask(&visit, json!({ "do": "add", "path": path, "title": "Holiday", "who": "link" }));
    assert_eq!(add("outside/library.json").status, 400);

    // What can't be converted says so, and stays until its owner has seen it.
    assert_eq!(add("Holiday.MP4").status, 200);
    let end = Instant::now() + Duration::from_secs(20);
    let job = loop {
        let job = server.ask(&visit, json!({ "do": "look" })).json()["jobs"][0].clone();
        if job["why"].is_string() {
            break job;
        }
        assert!(Instant::now() < end, "{job}");
        sleep(Duration::from_millis(50));
    };
    assert_eq!(job["title"], "Holiday");
    assert!(server.folder.join("home/keys/queue").exists());
    assert_eq!(server.ask(&visit, json!({ "do": "stop", "job": job["id"] })).json()["jobs"], json!([]));
    let left = fs::read_dir(server.folder.join("home"))
        .unwrap()
        .filter(|f| f.as_ref().unwrap().file_name().to_string_lossy().starts_with(".work"));
    assert_eq!(left.count(), 0);
}
