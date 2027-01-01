use openscreening::captions::{Captions, web_vtt};
use openscreening::film::{Access, Details, Door, Download, Piece, Prepared, Rendition, appeal, gzip, slug};
use openscreening::ladder::{self, FilmInfo};
use openscreening::library::{Film, Kind, Library, Place, Plan, Secrets};
use openscreening::mp4::Cutter;
use openscreening::notes::{self, Note};
use openscreening::original::{self, Codec, Picture, Way};
use openscreening::splice::Splicer;
use openscreening::storage::{Step, Storage, listing, tag, trouble};
use openscreening::tracks::{Chapter, Cue, Track, captions, chapters, mixes, web_vtt as web_vtt_of};
use openscreening::vault::{Lock, Vault};
use openscreening::{Error, Result, base64_url, from_base64_url, relay, system, version};
use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

/// Opens what the engine locked, the way the page does: a key for each purpose, then nonce, ciphertext and tag.
fn open(master: &[u8], purpose: &str, sealed: &[u8], about: &str) -> Option<Vec<u8>> {
    use aws_lc_rs::hkdf::{HKDF_SHA256, KeyType, Salt};
    struct Size;
    impl KeyType for Size {
        fn len(&self) -> usize {
            32
        }
    }
    let mut key = [0; 32];
    Salt::new(HKDF_SHA256, &[]).extract(master).expand(&[purpose.as_bytes()], Size).unwrap().fill(&mut key).unwrap();
    open_with(&key, sealed, about)
}

fn open_with(key: &[u8], sealed: &[u8], about: &str) -> Option<Vec<u8>> {
    use aws_lc_rs::aead::{AES_256_GCM, Aad, LessSafeKey, Nonce, UnboundKey};
    let (nonce, rest) = sealed.split_at_checked(12)?;
    let (key, mut data) = (LessSafeKey::new(UnboundKey::new(&AES_256_GCM, key).unwrap()), rest.to_vec());
    let length = key.open_in_place(Nonce::try_assume_unique_for_key(nonce).unwrap(), Aad::from(about.as_bytes()), &mut data).ok()?.len();
    data.truncate(length);
    Some(data)
}

fn open_chunk(master: &[u8], sealed: &[u8], file: &str, index: u64) -> Option<Vec<u8>> {
    open(master, "openscreening downloads v1", sealed, &format!("{file} {index}"))
}

const DETAILS: &str = "openscreening details v1";

/// A folder that goes away with the test.
struct Folder(PathBuf);
impl Folder {
    fn new() -> Self {
        let path = std::env::temp_dir().join(format!("engine-{}", base64_url(&system::random::<12>())));
        std::fs::create_dir_all(&path).unwrap();
        Self(path)
    }
}
impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[derive(Clone, Default)]
struct ShortMemory(Arc<Mutex<HashMap<String, Vec<u8>>>>);
impl Secrets for ShortMemory {
    fn save(&self, name: &str, data: &[u8]) -> Result<()> {
        self.0.lock().unwrap().insert(name.into(), data.into());
        Ok(())
    }
    fn load(&self, name: &str) -> Option<Vec<u8>> {
        self.0.lock().unwrap().get(name).cloned()
    }
    fn remove(&self, name: &str) {
        self.0.lock().unwrap().remove(name);
    }
}

// ---- Encryption

/// Films of the first Mac version must still open, so the engine has to give the same bytes as its Swift code did.
#[test]
fn locks_like_the_first_version() {
    use base64::{Engine, engine::general_purpose::STANDARD};
    let made: serde_json::Value = serde_json::from_str(include_str!("swift.json")).unwrap();
    let data = |name: &str| STANDARD.decode(made[name].as_str().unwrap()).unwrap();
    let (vault, text) = (Vault::new(&data("master")).unwrap(), data("text"));
    assert_eq!(vault.seal_piece(&text, 2, 300).unwrap(), data("piece"));
    assert_eq!(open(&vault.master, DETAILS, &data("details"), ""), Some(text.clone()));
    assert_eq!(open_chunk(&vault.master, &data("chunk"), "d-abc", 7), Some(text));
    let lock: Lock = serde_json::from_value(made["lock"].clone()).unwrap();
    let key = Lock::key(made["password"].as_str().unwrap(), &lock.salt, lock.rounds);
    assert_eq!(open_with(&key, &lock.sealed, "").unwrap(), vault.master);
    assert_eq!(base64_url(&vault.master), made["link"]);
}

#[test]
fn pieces_never_look_alike() {
    let (vault, piece) = (Vault::default(), vec![7; 100_000]);
    let a = vault.seal_piece(&piece, 0, 1).unwrap();
    assert_eq!(a, vault.seal_piece(&piece, 0, 1).unwrap());
    assert_eq!(a.len() % 16, 0);
    for other in [vault.seal_piece(&piece, 0, 2), vault.seal_piece(&piece, 1, 1), Vault::default().seal_piece(&piece, 0, 1)] {
        assert_ne!(a, other.unwrap());
    }
}

#[test]
fn tampering_and_swapping_are_noticed() {
    let vault = Vault::default();
    let mut details = vault.seal_details(b"Secret title").unwrap();
    assert_eq!(open(&vault.master, DETAILS, &details, "").unwrap(), b"Secret title");
    details[20] ^= 1;
    assert_eq!(open(&vault.master, DETAILS, &details, ""), None);
    let chunk = vault.seal_chunk(&[1, 2, 3], "d-a", 0).unwrap();
    assert_eq!(open_chunk(&vault.master, &chunk, "d-a", 0).unwrap(), [1, 2, 3]);
    assert!(open_chunk(&vault.master, &chunk, "d-a", 1).is_none() && open_chunk(&vault.master, &chunk, "d-b", 0).is_none());
}

#[test]
fn only_the_right_password_opens() {
    let vault = Vault::default();
    let lock = Lock::new(&vault.master, "café crème", 1000).unwrap();
    let open = |password| open_with(&Lock::key(password, &lock.salt, 1000), &lock.sealed, "");
    // The same letters typed on another keyboard: e + combining accent.
    for password in ["café crème", "cafe\u{301} cre\u{300}me"] {
        assert_eq!(open(password).unwrap(), vault.master);
    }
    assert_eq!(open("cafe creme"), None);
    const { assert!(Lock::ROUNDS >= 600_000) };
    // RFC 7914, section 11.
    let key: String = Lock::key("passwd", b"salt", 1).iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(key, "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc");
}

#[test]
fn the_secret_part_of_a_link_is_safe_in_an_address() {
    for _ in 0..50 {
        let text = relay::new_secret();
        assert!(relay::is_secret(&text));
        assert_eq!(base64_url(&from_base64_url(&text).unwrap()), text);
    }
    assert!(!relay::is_secret("short") && !relay::is_secret(&"é".repeat(43)));
}

// ---- Qualities

#[test]
fn a_film_keeps_its_own_size_and_is_never_enlarged() {
    let sizes = |ultra, w, h| ladder::steps(ladder::size(w, h), ultra).iter().map(|s| s.size).collect::<Vec<_>>();
    assert_eq!(sizes(false, 3840, 2160), [360, 720, 1080]);
    assert_eq!(sizes(true, 3840, 2160), [360, 720, 1080, 2160]);
    // Wide screen, 4:3 and phone films fill the same frame as 1920 × 1080.
    for (w, h) in [(1920, 800), (1440, 1080), (1080, 1920)] {
        assert_eq!(sizes(false, w, h), [360, 720, 1080]);
    }
    // In-between sizes stay as they are, without a near copy below.
    assert_eq!(sizes(false, 1280, 800), [360, 800]);
    assert_eq!(sizes(true, 2560, 1440), [360, 720, 1080, 1440]);
    assert_eq!(sizes(false, 320, 240), [240]);
}

#[test]
fn a_smaller_picture_gets_fewer_bits() {
    let film = |width, height, frame_rate| FilmInfo { duration: 60., width, height, frame_rate, has_audio: true };
    assert_eq!(ladder::bytes(&film(1920, 1080, 24.), false), 11_800_000 * 60 / 8);
    assert_eq!(ladder::bytes(&film(640, 360, 24.), false), 800_000 * 60 / 8);
    let top = |film| ladder::outputs(&film, false).pop().unwrap();
    let (wide, full, fast) = (top(film(1920, 800, 24.)), top(film(1920, 1080, 24.)), top(film(1920, 1080, 60.)));
    assert_eq!((wide.width, wide.height, full.width, full.height), (1920, 800, 1920, 1080));
    assert!(wide.bitrate < full.bitrate && full.bitrate == 7_500_000 && fast.bitrate == 11_250_000);
}

#[test]
fn a_picture_makes_a_better_cover_than_a_title_card() {
    let picture = |draw: fn(usize, usize) -> [u8; 3]| -> Vec<u8> {
        (0..54 * 96)
            .flat_map(|i| {
                let [r, g, b] = draw(i % 96, i / 96);
                [r, g, b, 0]
            })
            .collect()
    };
    let black = picture(|_, _| [0, 0, 0]);
    let titles = picture(|x, y| if (30..66).contains(&x) && (25..30).contains(&y) { [255; 3] } else { [0; 3] });
    let scene = picture(|x, y| if (4..50).contains(&y) { [(x * 255 / 96) as u8, 102, 64] } else { [0; 3] });
    assert!(appeal(&scene) > appeal(&titles) && appeal(&titles) > appeal(&black));
}

// ---- Pages

fn film(folder: &Folder) -> Prepared {
    let pieces = vec![Piece { offset: 0, length: 600, duration: 4. }, Piece { offset: 600, length: 400, duration: 2. }];
    let details = Details {
        title: "Zanzibar 1964".into(),
        by: String::new(),
        note: String::new(),
        duration: 6.,
        width: 1920,
        height: 1080,
        frame_rate: 25.,
        asks_for_notes: true,
        poster: vec![1],
        captions: vec![Captions::new("film.fr.srt", b"1\n00:00:01,500 --> 00:00:02,000\nsecret words").unwrap()],
        renditions: vec![Rendition::new("1080.bin".into(), 1920, 1080, b"....avcC\x01\x64\x00\x28".to_vec(), true, pieces)],
        sounds: vec![],
        chapters: vec![],
        downloads: vec![],
        growing: false,
    };
    std::fs::write(folder.0.join("1080.bin"), system::random::<1000>()).unwrap();
    Prepared { slug: "abcdefgh2345".into(), folder: folder.0.clone(), vault: Vault::default(), details }
}

/// Viewers get only the captions they choose, so each of them is a locked file.
#[test]
fn captions_become_locked_files() {
    let folder = Folder::new();
    let mut film = film(&folder);
    let long = "ä".repeat(Download::CHUNK as usize);
    film.details.captions.push(Captions { label: "German".into(), language: "de".into(), vtt: long.clone(), file: None });
    let before = film.bytes();
    film.details.lock_captions(&film.vault, &film.folder).unwrap();
    let details = film.details.clone();
    film.details.lock_captions(&film.vault, &film.folder).unwrap();
    assert_eq!(film.details, details, "once is enough");
    assert!(!serde_json::to_string(&details).unwrap().contains("secret words"));

    let files: Vec<_> = details.files().map(|(name, size)| (name, size, std::fs::metadata(folder.0.join(name)).unwrap().len())).collect();
    assert_eq!(files.iter().map(|f| f.0).collect::<Vec<_>>(), ["1080.bin", "captions-1.bin", "captions-2.bin"]);
    assert!(files.iter().all(|(_, said, is)| said == is) && film.bytes() == before + files[1].1 + files[2].1);
    let locked = std::fs::read(folder.0.join("captions-2.bin")).unwrap();
    let open =
        |i: usize| open_chunk(&film.vault.master, locked.chunks(Download::SEALED as usize).nth(i).unwrap(), "captions-2.bin", i as u64).unwrap();
    assert_eq!([open(0), open(1)].concat(), long.as_bytes());

    // They go where the film goes.
    let steps = film.upload(&Door::Link, "https://example.com/abcdefgh2345").unwrap();
    assert!(serde_json::to_string(&steps).unwrap().contains("abcdefgh2345.files/captions-2.bin"));
    let library = Library::open(folder.0.join("library"), Box::new(ShortMemory::default())).unwrap();
    library.host(&film, &Access::Link, "https://example.com/x/abcdefgh2345").unwrap();
    let kept = library.find("captions-2.bin", "abcdefgh2345").unwrap();
    assert_eq!((kept.size, kept.read(0..kept.size).unwrap()), (locked.len() as u64, locked));
}

#[test]
fn a_rendition_knows_its_numbers() {
    let r = film(&Folder::new()).details.renditions.remove(0);
    assert_eq!((r.codecs.as_str(), r.peak, r.average, r.bytes()), ("avc1.640028,mp4a.40.2", 1600, 1333, 1000));
}

#[test]
fn a_film_starts_with_short_pieces() {
    let whole = |kind: &[u8], inside: &[u8]| [&(inside.len() as u32 + 8).to_be_bytes(), kind, inside].concat();
    let numbers = |all: &[u32]| all.iter().flat_map(|n| n.to_be_bytes()).collect::<Vec<_>>();
    let media = [whole(b"mdhd", &numbers(&[0, 0, 0, 25, 0])), whole(b"hdlr", &[&[0; 8][..], b"vide"].concat())].concat();
    let track = [whole(b"tkhd", &numbers(&[0, 0, 0, 1])), whole(b"mdia", &media)].concat();
    // 25 pictures per second, in fragments of two seconds, and one second at the end.
    let moov = whole(b"moov", &[whole(b"trak", &track), whole(b"mvex", &whole(b"trex", &numbers(&[0, 1, 1, 1])))].concat());
    let part = |frames| whole(b"moof", &whole(b"traf", &[whole(b"tfhd", &numbers(&[0, 1])), whole(b"trun", &numbers(&[0, frames]))].concat()));
    let film = [moov.clone(), part(50).repeat(7), part(25)].concat();

    let mut cutter = Cutter::new(4.);
    let mut pieces: Vec<_> = film.chunks(33).flat_map(|some| cutter.push(some)).collect();
    pieces.extend(cutter.finish());
    assert_eq!(pieces.iter().map(|(_, seconds)| *seconds).collect::<Vec<_>>(), [2., 2., 2., 2., 4., 3.]);
    assert_eq!([cutter.header, pieces.into_iter().flat_map(|(data, _)| data).collect()].concat(), film);
}

fn boxed(kind: &[u8], inside: &[u8]) -> Vec<u8> {
    [&(inside.len() as u32 + 8).to_be_bytes(), kind, inside].concat()
}

fn numbers(all: &[u32]) -> Vec<u8> {
    all.iter().flat_map(|n| n.to_be_bytes()).collect()
}

/// HEVC, main profile, 4 bytes before each part.
const HVCC: [u8; 23] = [1, 1, 0x60, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 93, 0xF0, 0, 0xFC, 0xFD, 0xF8, 0xF8, 0, 0, 0x0F, 0];

/// Pictures that show before a key picture, but come after it, need the piece before: they move there. Otherwise browsers leave a hole.
#[test]
fn a_film_is_cut_without_converting_it() {
    let folder = Folder::new();
    let media =
        [boxed(b"mdhd", &numbers(&[0, 0, 0, 10_000, 0])), boxed(b"hdlr", &[&[0; 8][..], b"vide"].concat()), boxed(b"hev1", &boxed(b"hvcC", &HVCC))];
    let track = [boxed(b"tkhd", &numbers(&[0, 0, 0, 1])), boxed(b"mdia", &media.concat())].concat();
    let inside =
        [boxed(b"mvhd", &numbers(&[0, 0, 0, 1000, 0])), boxed(b"trak", &track), boxed(b"mvex", &boxed(b"trex", &numbers(&[0, 1, 1, 0, 0, 0])))];
    // One picture per second, as kind, time and whether it is a key picture.
    let pictures =
        [(19u8, 0u32, true), (1, 1, false), (1, 2, false), (1, 3, false), (21, 6, true), (8, 4, false), (9, 5, false), (1, 7, false), (1, 8, false)];
    let data: Vec<_> = pictures.iter().map(|(kind, time, _)| [0, 0, 0, 3, kind << 1, 1, *time as u8]).collect();
    let rows = pictures.iter().zip(0i32..).flat_map(|((_, time, key), turn)| {
        numbers(&[10_000, 7, if *key { 0x0200_0000 } else { 0x0101_0000 }, ((*time as i32 - turn) * 10_000) as u32])
    });
    let run = |place: u32| boxed(b"trun", &[numbers(&[0xF01, 9, place]), rows.clone().collect()].concat());
    let moof =
        |place| boxed(b"moof", &boxed(b"traf", &[boxed(b"tfhd", &numbers(&[0x20000, 1])), boxed(b"tfdt", &numbers(&[0, 0])), run(place)].concat()));
    let film = [boxed(b"ftyp", b"iso6"), boxed(b"moov", &inside.concat()), moof(moof(0).len() as u32 + 8), boxed(b"mdat", &data.concat())].concat();

    let vault = Vault::default();
    let mut splicer = Splicer::new(&folder.0.join("original.bin"), (1280, 720), 4., 0, false, Vault::new(&vault.master).unwrap()).unwrap();
    film.chunks(50).for_each(|some| splicer.push(some).unwrap());
    let made = splicer.finish().unwrap();
    assert_eq!(made.pieces.iter().map(|p| p.duration).collect::<Vec<_>>(), [6., 3.]);
    assert!(made.original && made.codecs.starts_with("hvc1.1.6.L93"), "{}", made.codecs);

    let locked = std::fs::read(folder.0.join("original.bin")).unwrap();
    let kinds = |i: usize| -> Vec<(u8, u8)> {
        let piece = &made.pieces[i];
        let open = open_piece(&vault.master, &locked[piece.offset as usize..][..piece.length as usize], 0, i as u32);
        let start = open.windows(4).position(|w| w == b"mdat").unwrap() + 4;
        open[start..].chunks(7).map(|p| (p[4] >> 1, p[6])).collect()
    };
    // Apple's writer starts later.
    let times = |splicer: Splicer| -> Vec<f64> {
        let mut splicer = splicer;
        let mut late = film.clone();
        let at = late.windows(4).position(|w| w == b"tfdt").unwrap() + 8;
        late[at..at + 4].copy_from_slice(&500u32.to_be_bytes());
        splicer.push(&late).unwrap();
        splicer.finish().unwrap().pieces.iter().map(|p| p.duration).collect()
    };
    let another = || Splicer::new(&folder.0.join("another.bin"), (1280, 720), 4., 0, false, Vault::default()).unwrap();
    assert_eq!(times(another().from_zero().like(vec![6.])), [6., 3.]);
    assert_eq!(times(another().from_zero().like(vec![])), [9.]);

    // The key picture is there twice: hidden at the end of one piece, and as one that needs nothing at the start of the next.
    assert_eq!(kinds(0), [(19, 0), (1, 1), (1, 2), (1, 3), (21, 6), (8, 4), (9, 5)]);
    assert_eq!(kinds(1), [(18, 6), (1, 7), (1, 8)]);
}

fn open_piece(master: &[u8], sealed: &[u8], file: u32, piece: u32) -> Vec<u8> {
    use aws_lc_rs::cipher::{AES_128, DecryptionContext, PaddedBlockDecryptingKey, UnboundCipherKey};
    use aws_lc_rs::hkdf::{HKDF_SHA256, KeyType, Salt};
    struct Size;
    impl KeyType for Size {
        fn len(&self) -> usize {
            16
        }
    }
    let mut key = [0; 16];
    Salt::new(HKDF_SHA256, &[]).extract(master).expand(&[b"openscreening video v1"], Size).unwrap().fill(&mut key).unwrap();
    let start: [u8; 16] = [&[0; 8][..], &file.to_be_bytes(), &piece.to_be_bytes()].concat().try_into().unwrap();
    let key = PaddedBlockDecryptingKey::cbc_pkcs7(UnboundCipherKey::new(&AES_128, &key).unwrap()).unwrap();
    let mut data = sealed.to_vec();
    key.decrypt(&mut data, DecryptionContext::Iv128(start.into())).unwrap().to_vec()
}

#[test]
fn only_what_browsers_cant_play_is_converted() {
    let film = |width, height| FilmInfo { duration: 60., width, height, frame_rate: 25., has_audio: true };
    let (hd, uhd) = (film(1920, 1080), film(3840, 2160));
    // A profile, level 4.0 and a picture of 1920 × 1080, as x264 writes them: 8 bits, then 10 bits.
    let usual = [1, 0x64, 0, 0x28, 0xFF, 0xE1, 0, 16, 0x67, 0x64, 0, 0x28, 0xAC, 0xD9, 0x40, 0x78, 0x02, 0x27, 0xE5, 0xC0, 0x44, 0, 0, 3];
    let deep = [1, 0x6E, 0, 0x28, 0xFF, 0xE1, 0, 16, 0x67, 0x6E, 0, 0x28, 0xA6, 0xCD, 0x94, 0x07, 0x80, 0x22, 0x7E, 0x5C, 0x04, 0x40, 0, 0];
    let way = |codec, config: &[u8], is_plain, bitrate, film: &FilmInfo| Picture::new(codec, config, is_plain, bitrate).way(film);
    assert_eq!(way(Codec::H264, &usual, true, 8_000_000, &hd), Way::Keep);
    assert_eq!(way(Codec::H264, &usual, false, 8_000_000, &hd), Way::Convert);
    assert_eq!(way(Codec::H264, &usual, true, 40_000_000, &hd), Way::Heavy);
    assert_eq!(way(Codec::H264, &deep, true, 8_000_000, &hd), Way::Convert);
    assert_eq!(way(Codec::Hevc, &HVCC, true, 15_000_000, &uhd), Way::Keep);
    assert_eq!(way(Codec::Hevc, &[1, 2], true, 15_000_000, &uhd), Way::Convert);
    assert_eq!(way(Codec::Other, &[], true, 8_000_000, &hd), Way::Convert);

    // Every browser plays H.264, so the others are only for slow connections. HEVC needs one of each size.
    let sizes = |codec, bitrate| original::beside(&hd, codec, bitrate).iter().map(|o| o.size).collect::<Vec<_>>();
    assert_eq!(sizes(Codec::H264, 8_000_000), [360, 720]);
    assert!(sizes(Codec::H264, 1_000_000).is_empty());
    assert_eq!(sizes(Codec::Hevc, 2_000_000), [360, 720, 1080]);
    assert!(original::beside(&hd, Codec::Hevc, 2_000_000).iter().all(|o| o.bitrate <= 4_000_000));
}

/// Viewers can watch a film while its other qualities are still being made, also over a restart.
#[test]
fn a_film_grows_while_it_is_shown() {
    let shelf = Shelf::new();
    let film = shelf.host(Access::Link);
    assert!(shelf.library.claim(&film).is_none() && shelf.library.promised().is_empty());
    shelf.library.promise(&film, b"/films/a.mkv").unwrap();
    let again = Library::open(shelf.folder.0.join("library"), Box::new(ShortMemory::default())).unwrap();
    assert_eq!(again.promised().iter().map(|f| &f.id).collect::<Vec<_>>(), [&film.id]);

    let claim = shelf.library.claim(&film).unwrap();
    assert_eq!(claim.original, b"/films/a.mkv");
    assert!(shelf.library.claim(&film).is_none(), "only one at a time");
    std::fs::write(shelf.folder.0.join("360.bin"), [7; 300]).unwrap();
    let small = Rendition { number: Some(1), ..claim.ready.details.renditions[0].clone() };
    let small = Rendition { file: "360.bin".into(), pieces: vec![Piece { offset: 0, length: 300, duration: 6. }], ..small };
    shelf.finish(shelf.library.grow(&film.id, vec![small], &shelf.folder.0));
    drop(claim);
    assert!(shelf.library.promised().is_empty());
    assert_eq!(shelf.library.find("360.bin", &film.slug).unwrap().size, 300);
    assert_eq!(shelf.library.film(&film.id).unwrap().bytes, film.bytes + 300);
}

#[test]
fn a_closed_page_says_nothing_about_the_film() {
    let folder = Folder::new();
    let film = film(&folder);
    for access in [Access::Link, Access::Password("a good password".into())] {
        let page = film.page(&Door::new(&access, &film.vault).unwrap(), None).unwrap();
        for secret in ["Zanzibar", "secret", &base64_url(&film.vault.master)[..40]] {
            assert!(!page.contains(secret), "{secret}");
        }
        assert!(!film.sealed(&Door::new(&access, &film.vault).unwrap()).unwrap().contains("\"key\""));
        assert!(page.contains("<title>Private screening</title>") && page.contains("noindex"));
        assert_eq!(page.contains("\"lock\""), access != Access::Link);
    }
}

#[test]
fn an_open_page_has_a_preview_that_a_title_cant_break() {
    let folder = Folder::new();
    let mut film = film(&folder);
    film.details.title = "100 %FILM% <b> </script>".into();
    film.details.note = "Say \"hi\" & bye".into();
    let page = film.page(&Door::Open, Some("https://films.test/abcdefgh2345")).unwrap();
    assert!(page.contains("<title>100 %FILM% &lt;b&gt; &lt;/script&gt;</title>"));
    assert!(page.contains("og:description\" content=\"Say &quot;hi&quot; &amp; bye\""));
    assert!(page.contains("og:image\" content=\"https://films.test/abcdefgh2345.files/cover.jpg\""));
    let json = page.split_once("id=\"film\">").unwrap().1.split_once("</script>").unwrap().0;
    let sealed: serde_json::Value = serde_json::from_str(json).unwrap();
    assert_eq!(sealed["title"], film.details.title);
    assert_eq!(sealed["files"], "abcdefgh2345.files");
}

#[test]
fn names_are_readable_and_unique() {
    let (a, b) = (slug("L'Été à Málaga — Director’s Cut"), slug("L'Été à Málaga — Director’s Cut"));
    assert!(a.starts_with("l-ete-a-malaga-director-s-") && a != b, "{a}");
    assert!(slug("東京").is_ascii() && slug("").len() == 12 && slug("!!!").len() == 12);
}

#[test]
fn gzip_opens_again() {
    use std::io::Read;
    let (text, mut out) = ("screening ".repeat(5000), String::new());
    flate2::read::GzDecoder::new(&gzip(text.as_bytes()).unwrap()[..]).read_to_string(&mut out).unwrap();
    assert_eq!(out, text);
}

// ---- Library

struct Shelf {
    folder: Folder,
    library: Library,
    ready: Prepared,
    video: Vec<u8>,
}

impl Shelf {
    fn new() -> Self {
        let folder = Folder::new();
        let library = Library::open(folder.0.join("library"), Box::new(ShortMemory::default())).unwrap();
        let ready = film(&folder);
        let video = std::fs::read(folder.0.join("1080.bin")).unwrap();
        Self { folder, library, ready, video }
    }
    fn host(&self, access: Access) -> Film {
        self.library.host(&self.ready, &access, "https://relay.test/mac/abcdefgh2345").unwrap()
    }
    fn page(&self) -> serde_json::Value {
        serde_json::from_slice(&self.read("film.json").unwrap()).unwrap()
    }
    fn read(&self, file: &str) -> Option<Vec<u8>> {
        self.library.find(file, "abcdefgh2345").map(|f| f.read(0..f.size).unwrap())
    }
    fn finish(&self, plan: Result<Plan>) -> Film {
        let plan = plan.unwrap();
        assert!(plan.steps.is_empty());
        self.library.finish(plan.change).unwrap()
    }
}

#[test]
fn the_shelf_has_only_locked_files_of_its_films() {
    let shelf = Shelf::new();
    let film = shelf.host(Access::Link);
    let secret = base64_url(&shelf.ready.vault.master);
    assert_eq!((film.place, shelf.library.link(&film)), (Place::Here, format!("https://relay.test/mac/abcdefgh2345#{secret}")));
    let page = String::from_utf8(shelf.read("film.json").unwrap()).unwrap();
    assert!(page.contains("\"details\"") && !page.contains("Zanzibar") && !page.contains("\"key\"") && !page.contains(&secret));
    assert_eq!(shelf.library.find("1080.bin", &film.slug).unwrap().read(10..20).unwrap(), shelf.video[10..20]);
    for file in ["../library.json", "..", ".hidden", "", ".", "720.bin", "a.b.c", "1080.", "film.json/", "Film.json"] {
        assert!(shelf.library.find(file, &film.slug).is_none(), "{file}");
    }
    assert!(shelf.library.find("1080.bin", "other").is_none() && shelf.library.find("library.json", "").is_none());
    assert!(shelf.library.find("1080.bin", &film.slug).unwrap().read(990..1001).is_err());
    shelf.finish(shelf.library.remove(&film.id));
    assert!(shelf.library.find("1080.bin", &film.slug).is_none() && shelf.library.films().is_empty());
    assert!(!shelf.folder.0.join("library/abcdefgh2345.files").exists());
}

#[test]
fn only_a_film_for_anyone_tells_the_relay_its_key_title_and_cover() {
    let shelf = Shelf::new();
    let id = shelf.host(Access::Link).id;
    let open = shelf.finish(shelf.library.open_for(&id, &Access::Open));
    assert_eq!((shelf.page()["title"].as_str(), shelf.library.link(&open)), (Some("Zanzibar 1964"), open.page.clone()));
    assert!(shelf.page()["key"].is_string());
    assert_eq!(shelf.read("cover.jpg"), Some(vec![1]));
    for (access, kind) in [(Access::Link, Kind::Link), (Access::Password("four short words".into()), Kind::Password)] {
        assert_eq!(shelf.finish(shelf.library.open_for(&id, &access)).kind, kind);
        assert!(["key", "title", "note"].iter().all(|name| shelf.page()[name].is_null()));
        assert!(shelf.read("cover.jpg").is_none());
    }
}

#[test]
fn downloads_are_locked_and_come_back_whole() {
    for size in [0, 1, Download::CHUNK, Download::CHUNK + 1, 3 * Download::CHUNK - 5] {
        let shelf = Shelf::new();
        let film = shelf.host(Access::Password("four short words".into()));
        let (path, data) = (shelf.folder.0.join("Final cut.mov"), (0..size).map(|i| ((i * 31) >> 3) as u8).collect::<Vec<_>>());
        std::fs::write(&path, &data).unwrap();
        let film = shelf.finish(shelf.library.offer(&film.id, &path));
        // The original may go: viewers get the copy.
        std::fs::remove_file(&path).unwrap();
        let download = shelf.library.details(&film).unwrap().downloads.remove(0);
        assert_eq!((download.name.as_str(), download.size, film.kind, film.bytes), ("Final cut.mov", size, Kind::Password, 1000 + size));
        let shelved = shelf.library.find(&download.id, &film.slug).unwrap();
        assert_eq!(shelved.size, Download::sealed_size(size));
        let chunks = (0..size.div_ceil(Download::CHUNK)).map(|i| {
            let start = i * Download::SEALED;
            let sealed = shelved.read(start..(start + Download::SEALED).min(shelved.size)).unwrap();
            open_chunk(&shelf.ready.vault.master, &sealed, &download.id, i).unwrap()
        });
        assert!(chunks.flatten().eq(data));
        assert!(size == 0 || shelved.read(1..2) == Err(Error::BadRange));
        let film = shelf.finish(shelf.library.withdraw(&film.id, &download.id));
        assert!(shelf.library.details(&film).unwrap().downloads.is_empty() && shelf.library.find(&download.id, &film.slug).is_none());
        assert_eq!((film.bytes, film.kind), (1000, Kind::Password));
    }
}

#[test]
fn a_film_in_a_storage_changes_there_first() {
    let shelf = Shelf::new();
    let names = |steps: &[Step]| -> Vec<String> {
        let name = |step: &Step| match step {
            Step::Put { key, .. } => format!("put {key}"),
            Step::PutFile { key, size, .. } => format!("file {key} {size}"),
            Step::Delete { key } => format!("delete {key}"),
            Step::DeleteAll { prefix } => format!("delete all {prefix}"),
        };
        steps.iter().map(name).collect()
    };
    let page = "https://films.test/abcdefgh2345";
    let upload = shelf.ready.upload(&Door::Open, page).unwrap();
    assert_eq!(names(&upload), ["file abcdefgh2345.files/1080.bin 1000", "put abcdefgh2345.files/cover.jpg", "put abcdefgh2345"]);
    let film = shelf.library.add(&shelf.ready, &Access::Open, page).unwrap();
    assert!(shelf.library.find("1080.bin", &film.slug).is_none());

    let close = shelf.library.open_for(&film.id, &Access::Link).unwrap();
    assert_eq!(names(&close.steps), ["put abcdefgh2345", "delete abcdefgh2345.files/cover.jpg"]);
    // Nothing has changed until the storage has.
    assert_eq!(shelf.library.film(&film.id).unwrap().kind, Kind::Open);
    assert_eq!(shelf.library.finish(close.change).unwrap().kind, Kind::Link);

    let file = shelf.folder.0.join("a.txt");
    std::fs::write(&file, "hello").unwrap();
    let offer = shelf.library.offer(&film.id, &file).unwrap();
    let Step::PutFile { key, path, size: 33, temporary: true, .. } = &offer.steps[0] else { panic!("{:?}", offer.steps[0]) };
    let id = key.strip_prefix("abcdefgh2345.files/").unwrap();
    assert_eq!(open_chunk(&shelf.ready.vault.master, &std::fs::read(path).unwrap(), id, 0).unwrap(), b"hello");
    std::fs::remove_file(path).unwrap();
    let id = id.to_owned();
    shelf.library.finish(offer.change).unwrap();
    let withdraw = shelf.library.withdraw(&film.id, &id).unwrap();
    assert_eq!(names(&withdraw.steps).last().unwrap(), &format!("delete abcdefgh2345.files/{id}"));
    let remove = shelf.library.remove(&film.id).unwrap();
    assert_eq!(names(&remove.steps), ["delete abcdefgh2345", "delete all abcdefgh2345.files/"]);
    shelf.library.finish(remove.change).unwrap();
    assert!(shelf.library.films().is_empty());
}

#[test]
fn films_are_remembered_without_their_keys_and_get_new_links() {
    let shelf = Shelf::new();
    let (film, folder) = (shelf.host(Access::Link), shelf.folder.0.join("library"));
    shelf.library.move_to("https://own.test/me/").unwrap();
    let again = Library::open(&folder, Box::new(ShortMemory::default())).unwrap();
    assert_eq!((again.films()[0].id.clone(), again.films()[0].page.as_str()), (film.id, "https://own.test/me/abcdefgh2345"));
    let secret = base64_url(&shelf.ready.vault.master);
    for file in std::fs::read_dir(&folder).unwrap().map(|f| f.unwrap().path()).filter(|p| p.is_file()) {
        assert!(!std::fs::read_to_string(&file).unwrap().contains(&secret[..40]), "{file:?}");
    }
    // Another program sees the change: here the first library removes the film that the second one shows.
    std::thread::sleep(std::time::Duration::from_millis(20));
    shelf.finish(shelf.library.remove(&shelf.library.films()[0].id));
    assert!(again.films().is_empty());
}

#[test]
fn reads_the_list_of_the_first_version_and_refuses_a_damaged_one() {
    let folder = Folder::new();
    let list = r#"[{"slug":"a-1","added":788918400.5,"bytes":1000,"id":"0D6E3B0C-3B0A-4C36-8E5F-0A1B2C3D4E5F","kind":"password","duration":1.5,"title":"A",
        "page":"https:\/\/x.test\/a-1","place":"mac","lock":{"rounds":600000,"salt":"AAAA","sealed":"AAAA"}}]"#;
    std::fs::write(folder.0.join("library.json"), list).unwrap();
    let film = Library::open(&folder.0, Box::new(ShortMemory::default())).unwrap().films().remove(0);
    assert_eq!((film.kind, film.place, film.page.as_str()), (Kind::Password, Place::Here, "https://x.test/a-1"));
    assert!(serde_json::to_string(&film).unwrap().contains("\"lock\":{\"rounds\":600000"));
    std::fs::write(folder.0.join("library.json"), "[{").unwrap();
    assert!(Library::open(&folder.0, Box::new(ShortMemory::default())).is_err());
}

// ---- Storage

fn storage(endpoint: &str) -> Storage {
    let text = |s: &str| s.to_owned();
    Storage {
        endpoint: text(endpoint),
        region: text("garage"),
        bucket: text("films"),
        access_key: text("a"),
        secret_key: text("b"),
        session_token: None,
        public_base: text("https://films.test/"),
    }
}

#[test]
fn addresses_are_escaped_once() {
    let query = BTreeMap::from([("uploadId".to_owned(), "a+b/c=".to_owned())]);
    let r = storage("http://localhost:3900").sign("PUT", "été.files/a b.bin", &query, &BTreeMap::new(), b"", 0);
    assert_eq!(r.url, "http://localhost:3900/films/%C3%A9t%C3%A9.files/a%20b.bin?uploadId=a%2Bb%2Fc%3D");
    assert_eq!(r.headers["x-amz-date"], "19700101T000000Z");
    assert!(r.headers["authorization"].contains("Credential=a/19700101/garage/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date,"));
    assert_eq!(storage("https://x.test/base/").sign("GET", "", &BTreeMap::new(), &BTreeMap::new(), b"", 0).url, "https://x.test/base/films");
    assert_eq!(storage("").link("a b"), "https://films.test/a%20b");
}

/// Amazon has accepted the signatures of the first version.
#[test]
fn signs_like_the_first_version() {
    let made: serde_json::Value = serde_json::from_str(include_str!("swift.json")).unwrap();
    let mut s = storage("https://s3.example.com/base");
    (s.region, s.access_key, s.secret_key, s.session_token) = ("eu-west-1".into(), "AK".into(), "s/e+c".into(), Some("tok".into()));
    let query = BTreeMap::from([("uploads".into(), "".into()), ("a".into(), "b/c".into())]);
    let r = s.sign(
        "POST",
        "été.files/a b.bin",
        &query,
        &BTreeMap::from([("cache-control".into(), "no-cache".into())]),
        b"Zanzibar 1964, the long way home",
        1_798_099_200,
    );
    assert_eq!((r.url.as_str(), r.headers["authorization"].as_str()), (made["url"].as_str().unwrap(), made["signed"].as_str().unwrap()));
}

#[test]
fn a_body_always_has_a_signed_type_and_a_right_date() {
    let s = storage("https://s3.example.com");
    let r = s.sign("PUT", "x", &BTreeMap::new(), &BTreeMap::new(), b"x", 1_369_353_600);
    assert_eq!(r.headers["x-amz-date"], "20130524T000000Z");
    // Without a content type the system adds its own, and Amazon answers SignatureDoesNotMatch.
    assert_eq!(r.headers["content-type"], "application/octet-stream");
    assert!(r.headers["authorization"].contains("SignedHeaders=content-type;host;"));
    for (now, text) in [
        (951_782_399, "20000228T235959Z"),
        (951_868_799, "20000229T235959Z"),
        (1_798_099_200, "20261224T080000Z"),
        (4_107_542_400, "21000301T000000Z"),
    ] {
        assert_eq!(s.sign("GET", "", &BTreeMap::new(), &BTreeMap::new(), b"", now).headers["x-amz-date"], text);
    }
}

#[test]
fn answers_of_a_storage_are_readable() {
    let list = listing(
        "<R><Contents><Key>a&amp;b</Key><Size>5</Size></Contents><Contents><Key>c</Key><Size>7</Size></Contents><NextContinuationToken>n=</NextContinuationToken></R>",
    );
    assert_eq!((list.files, list.next), (BTreeMap::from([("a&b".into(), 5), ("c".into(), 7)]), Some("n=".into())));
    assert_eq!(tag("Code", "<Error><Code>NoSuchBucket</Code></Error>").unwrap(), "NoSuchBucket");
    assert_eq!(trouble(404, "<Error><Code>NoSuchBucket</Code></Error>").to_string(), "The bucket does not exist.");
    assert_eq!(trouble(500, "").to_string(), "The storage answered with an error (500).");
}

// ---- Relay

#[test]
fn ranges_stay_inside_the_file() {
    let range = relay::range;
    assert_eq!(range(Some("bytes=0-99"), 1000), Some(0..100));
    assert_eq!(range(Some("bytes=900-"), 1000), Some(900..1000));
    assert_eq!(range(Some("bytes=900-5000"), 1000), Some(900..1000));
    assert_eq!(range(None, 1000), Some(0..1000));
    assert_eq!(range(Some("bytes=0-"), 5 << 30), Some(0..relay::MOST));
    for text in ["bytes=1000-", "bytes=5-2", "bytes=-5", "bytes=99999999999999999999-", "bytes=+1-2", "0-5", "bytes=1"] {
        assert_eq!(range(Some(text), 1000), None, "{text}");
    }
    assert_eq!(range(None, relay::MOST + 1), None);
    let question = relay::Question { id: "1".into(), film: "f".into(), file: "a".into(), range: Some("bytes=2-4".into()) };
    assert_eq!(question.answer(10), Some((2..5, Some("bytes 2-4/10".into()))));
}

// ---- Captions, notes, versions

#[test]
fn srt_becomes_web_vtt() {
    let vtt = web_vtt("\u{FEFF}1\r\n00:00:01,500 --> 00:00:02,000\r\nHello, you\r\n").unwrap();
    assert_eq!(vtt, "WEBVTT\n\n1\n00:00:01.500 --> 00:00:02.000\nHello, you\n");
    assert_eq!(web_vtt("just text"), Err(Error::NotCaptions));
    for (name, language, label) in [
        ("film.fr.srt", "fr", "French"),
        ("film.srt", "en", "English"),
        ("a.final.vtt", "en", "English"),
        ("a.pt-BR.vtt", "pt-BR", "Portuguese (BR)"),
        ("de.srt", "en", "English"),
    ] {
        let captions = Captions::new(name, b"WEBVTT").unwrap();
        assert_eq!((captions.language.as_str(), captions.label.as_str()), (language, label), "{name}");
    }
}

#[test]
fn old_subtitle_files_keep_their_letters() {
    let wide = |text: &str| [vec![0xFF, 0xFE], text.encode_utf16().flat_map(u16::to_le_bytes).collect()].concat();
    let line = "1\n00:00:01,000 --> 00:00:02,000\nDéjà vu… œuf";
    for file in [line.as_bytes().to_vec(), wide(line), b"1\n00:00:01,000 --> 00:00:02,000\n{\\an8}D\xe9j\xe0 vu\x85 \x9cuf".to_vec()] {
        assert!(Captions::new("a.srt", &file).unwrap().vtt.ends_with("\nDéjà vu… œuf"));
    }
}

// ---- Languages and chapters

fn track(language: &str, title: &str, is_on: bool) -> Track {
    Track { language: language.into(), title: title.into(), is_on, ..Default::default() }
}

#[test]
fn languages_are_a_choice_and_microphones_belong_together() {
    let made = |tracks: &[Track]| mixes(tracks).into_iter().map(|m| (m.label, m.language, m.tracks)).collect::<Vec<_>>();
    let is = |label: &str, language: &str, tracks: &[usize]| (label.to_owned(), language.to_owned(), tracks.to_vec());
    assert_eq!(made(&[]), []);
    assert_eq!(made(&[track("und", "", true)]), [is("Sound 1", "und", &[0])]);
    // A camera.
    assert_eq!(made(&[track("eng", "", true), track("eng", "", true)]), [is("English", "en", &[0, 1])]);
    // The one that is on comes first.
    let film = [track("ger", "", false), track("fre", "VFF", true), track("fre", "VFF", false)];
    assert_eq!(made(&film), [is("French (VFF)", "fr", &[1]), is("German", "de", &[0]), is("French (VFF) 2", "fr", &[2])]);
    // Some programs switch every track on.
    let film = [track("eng", "English 5.1", true), track("spa", "", true)];
    assert_eq!(made(&film), [is("English", "en", &[0]), is("Spanish", "es", &[1])]);
    let film = [track("eng", "", true), track("eng", "Director's\ncommentary", true)];
    assert_eq!(made(&film), [is("English", "en", &[0]), is("English (Director's commentary)", "en", &[1])]);
}

/// Titles from real films: file names, formats and the language again. Viewers get another format, in stereo.
#[test]
fn a_title_says_only_what_viewers_can_use() {
    let name = |language: &str, title: &str| captions(&track(language, title, false), String::new(), &mut vec![]).label;
    for (language, title, want) in [
        ("fre", "FR VFI : DTS-HD MA 5.1", "French (VFI)"),
        ("fre", "FR Forced : SRT", "French (forced)"),
        ("fre", "French (France) SDH", "French (France, SDH)"),
        ("fr-FR", "French (France)", "French (France)"),
        ("en-US", "", "English (US)"),
        ("fre", "Francais VFQ AC3 5.1", "French (VFQ)"),
        ("fre", "VOF  DDP 5.1 Atmos  768 kbps", "French (VOF)"),
        ("eng", "ENG VO : DDP 7.1", "English (VO)"),
        ("eng", "A.Film.1985.REMASTERED.1080p.BluRay.x264.TrueHD.7.1.Atmos-GROUP", "English"),
        ("eng", "English [Full]", "English"),
        ("eng", "Dolby Atmos 5.1", "English"),
        ("eng", "Original English Dub (1998)", "English (Original Dub, 1998)"),
        ("eng", "Director's commentary, 2.0 Stereo", "English (Director's commentary)"),
        ("spa", "Spanish DTS@1509Kbps 6 chnls", "Spanish"),
        ("por", "Brazilian Portuguese [Forced]", "Portuguese (Brazilian, forced)"),
        ("chi", "Chinese (Simplified) [Full]", "Chinese (Simplified)"),
        ("fil", "Filipino", "Filipino"),
        ("", "Español", "Español"),
        ("", "PGS", "Captions 1"),
    ] {
        assert_eq!(name(language, title), want, "{title}");
    }
}

#[test]
fn captions_from_inside_a_film_have_names_of_their_own() {
    let mut labels = vec!["French".to_owned()];
    let mut name = |track: Track| captions(&track, String::new(), &mut labels).label;
    assert_eq!(name(track("fra", "", true)), "French 2");
    assert_eq!(name(Track { is_forced: true, ..track("fra", "", false) }), "French (forced)");
    assert_eq!(name(Track { is_for_deaf: true, ..track("pt-BR", "", false) }), "Portuguese (BR, SDH)");
    assert_eq!(name(track("", "", false)), "Captions 5");
    let cue = |start, end, text: &str| Cue { start, end, text: text.into() };
    let vtt = web_vtt_of(&[cue(1.5, 3661.25, "a < b\n\n--> c"), cue(5., 6., " \n"), cue(7., 7., "x")]);
    assert_eq!(vtt, "WEBVTT\n\n00:00:01.500 --> 01:01:01.250\na &lt; b\n--&gt; c\n");
}

#[test]
fn chapters_are_in_order_and_have_names() {
    let chapter = |time, title: &str| Chapter { time, title: title.into() };
    let found = vec![chapter(60., " The\n end "), chapter(0., ""), chapter(60.2, "again"), chapter(99.8, "after the film")];
    assert_eq!(chapters(found, 100.), [chapter(0., "Chapter 1"), chapter(60., "The end")]);
    assert_eq!(chapters(vec![chapter(0., "all")], 100.), []);
}

fn plain(notes: &[Note]) -> Vec<String> {
    notes.iter().map(|n| format!("{}|{}|{}", n.time, n.text, n.author)).collect()
}

#[test]
fn reads_notes_as_the_player_and_people_write_them() {
    let player = "Notes on “The Long Way Home”\n\n0:14.28  The title is too small\n1:02:03.50  Love this cut\n— Anna\n";
    assert_eq!(plain(&notes::parse(player)), ["14.28|The title is too small|Anna", "3723.5|Love this cut|Anna"]);
    let people = "Hi! Some thoughts:\n\n> 0:05 - music too loud\n> and it starts too early\n* 1:30: can we lose this shot?\n- 12:01,5 typo in \"Barcelone\"\n\nThe meeting is at 15:30 tomorrow.\n";
    let read =
        ["5|music too loud and it starts too early|", "90|can we lose this shot?|", "721.5|typo in \"Barcelone\" The meeting is at 15:30 tomorrow.|"];
    assert_eq!(plain(&notes::parse(people)), read);
    assert_eq!(plain(&notes::parse("0:01 a\n— Anna\n\nNotes on “x”\n0:02 b\n— Bo\n0:03 -5 dB")), ["1|a|Anna", "2|b|Bo", "3|-5 dB|"]);
    for nothing in ["Looks great, ship it!", "0:75 not a time", "0:5 short", "10 things", "", "0:05", "1:2:3:04 x", "— Anna"] {
        assert!(notes::parse(nothing).is_empty(), "{nothing}");
    }
}

#[test]
fn notes_become_markers_and_rows() {
    assert_eq!(notes::timecode(14.28, 25., 1), "01:00:14:07");
    assert_eq!(notes::timecode(0., 24., 0), "00:00:00:00");
    // One minute of 23.976 film holds 1439 frames, so its last second is one frame short of a minute.
    assert_eq!(notes::timecode(60., 24000. / 1001., 1), "01:00:59:23");
    let edl = "TITLE: Cut 4\nFCM: NON-DROP FRAME\n\n001  001      V     C        01:00:01:00 01:00:01:01 01:00:01:00 01:00:01:01  \n |C:ResolveColorYellow |M:Bo: first |D:1\n\n002  001      V     C        01:00:02:00 01:00:02:01 01:00:02:00 01:00:02:01  \n |C:ResolveColorYellow |M:later / really |D:1\n";
    assert_eq!(notes::resolve(&[Note::new(2., "later | really", ""), Note::new(1., "first", "Bo")], "Cut 4", 25., 1), edl.replace('\n', "\r\n"));
    let csv = notes::csv(&[Note::new(1., "=HYPERLINK(\"x\")", "A, B")], 25., 1);
    assert_eq!(csv, "Timecode,Seconds,Note,From\n01:00:01:00,1.00,\"'=HYPERLINK(\"\"x\"\")\",\"A, B\"\n");
}

#[test]
fn knows_newer_versions() {
    for (new, current) in [("0.2", "0.1.0"), ("0.10", "0.9"), ("1.0.1", "1.0")] {
        assert!(version::is_newer(new, current), "{new} {current}");
    }
    for (new, current) in
        [("1.0", "1.0.0"), ("0.9", "0.10"), ("", "0.1"), ("2", "1.0"), ("9.9; rm", "1.0"), ("1.0-beta", "0.9"), ("1.", "0.9"), ("+1.0", "0.9")]
    {
        assert!(!version::is_newer(new, current), "{new} {current}");
    }
}
