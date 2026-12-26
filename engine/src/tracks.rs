//! What a film brings along besides its picture: sound and captions in several languages, and chapters.

use crate::captions::{Captions, plain};
use serde::{Deserialize, Serialize};

/// A track of sound or captions, as the film describes it.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Track {
    pub language: String,
    pub title: String,
    /// Players choose it when nobody says otherwise.
    pub is_on: bool,
    /// Captions only where somebody speaks another language than the rest of the film.
    pub is_forced: bool,
    /// Captions that also describe sounds.
    pub is_for_deaf: bool,
}

/// A sound that viewers can choose, and the film's tracks that are heard together in it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Mix {
    pub label: String,
    pub language: String,
    pub tracks: Vec<usize>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Chapter {
    /// Seconds.
    pub time: f64,
    pub title: String,
}

#[derive(Deserialize)]
pub struct Cue {
    pub start: f64,
    pub end: f64,
    pub text: String,
}

/// The usual sound comes first. Films with several languages have a track for each, and mostly only one of them is on.
/// Cameras have a track for each microphone: these belong together.
pub fn mixes(tracks: &[Track]) -> Vec<Mix> {
    let known = |track: &Track| language(&track.language).map(|(tag, _)| tag);
    let mut languages: Vec<_> = tracks.iter().filter_map(known).collect();
    languages.sort();
    languages.dedup();
    let is_talk = |track: &Track| track.title.to_lowercase().contains("comment");
    if languages.len() < 2 && tracks.iter().all(|t| t.is_on && !is_talk(t)) {
        let all = (0..tracks.len()).collect();
        return tracks.first().map(|first| Mix { label: name(first, "Sound", 1), language: tag(first), tracks: all }).into_iter().collect();
    }
    let mut order: Vec<_> = (0..tracks.len()).collect();
    order.sort_by_key(|i| !tracks[*i].is_on);
    let mut labels = vec![];
    let mix = |i: usize| Mix { label: own(name(&tracks[i], "Sound", i + 1), &mut labels), language: tag(&tracks[i]), tracks: vec![i] };
    order.into_iter().map(mix).collect()
}

/// Captions from inside the film. `labels` are the names that are taken.
pub fn captions(track: &Track, vtt: String, labels: &mut Vec<String>) -> Captions {
    Captions { label: own(name(track, "Captions", labels.len() + 1), labels), language: tag(track), vtt, file: None }
}

pub fn web_vtt(cues: &[Cue]) -> String {
    let time = |s: f64| {
        let ms = (s.max(0.) * 1000.).round() as u64;
        format!("{:02}:{:02}:{:02}.{:03}", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    };
    let mut vtt = "WEBVTT\n".to_owned();
    for Cue { start, end, text } in cues {
        // An empty line would end the cue.
        let lines: Vec<_> = text.lines().map(str::trim).filter(|line| !line.is_empty()).map(plain).collect();
        if !lines.is_empty() && end > start {
            vtt += &format!("\n{} --> {}\n{}\n", time(*start), time(*end), lines.join("\n"));
        }
    }
    vtt
}

/// One chapter alone is no help, and some programs write empty ones.
pub fn chapters(found: Vec<Chapter>, duration: f64) -> Vec<Chapter> {
    let mut all: Vec<_> = found.into_iter().filter(|c| (0. ..duration - 0.5).contains(&c.time)).collect();
    all.sort_by(|a, b| a.time.total_cmp(&b.time));
    all.dedup_by(|b, a| b.time - a.time < 0.5);
    for (i, chapter) in all.iter_mut().enumerate() {
        chapter.title = one_line(&chapter.title, 60);
        if chapter.title.is_empty() {
            chapter.title = format!("Chapter {}", i + 1);
        }
    }
    if all.len() < 2 { vec![] } else { all }
}

fn tag(track: &Track) -> String {
    language(&track.language).map_or("und".to_owned(), |(tag, _)| tag)
}

/// What viewers read in the menu: "French", "English (Commentary)", "German (forced)".
fn name(track: &Track, kind: &str, number: usize) -> String {
    let (known, region) = (entry(&track.language).and_then(|line| line.split_once(' ')), track.language.split_once(['-', '_']));
    let mut title = Title::new(&track.title, &entry(&track.language).map_or(String::new(), |line| format!("{line} {OWN_NAMES}")));
    title.is_forced |= track.is_forced;
    title.is_for_deaf |= track.is_for_deaf;
    let name = match known {
        Some((_, name)) => {
            // "French (France)" says it already.
            title.parts.extend(region.filter(|_| title.parts.is_empty()).map(|(_, region)| region.to_owned()));
            name.to_owned()
        }
        None if title.parts.is_empty() => format!("{kind} {number}"),
        None => title.parts.remove(0),
    };
    let mut more = title.parts;
    more.extend(title.is_forced.then(|| "forced".into()));
    more.extend(title.is_for_deaf.then(|| "SDH".into()));
    if more.is_empty() { name } else { format!("{name} ({})", more.join(", ")) }
}

/// What a track's title says that viewers can use. "FR VFF : DTS-HD MA 5.1" says "VFF", and "French [Full]" nothing new.
struct Title {
    parts: Vec<String>,
    is_forced: bool,
    is_for_deaf: bool,
}

impl Title {
    /// `known`: words that only say the track's language again.
    fn new(text: &str, known: &str) -> Self {
        let mut title = Title { parts: vec![], is_forced: false, is_for_deaf: false };
        let text = one_line(text, 300);
        // The name of a whole file.
        if text.split(' ').any(|word| word.matches('.').count() > 3) {
            return title;
        }
        for part in text.split(['(', ')', '[', ']', '|', ':', ',']) {
            let mut words: Vec<&str> = vec![];
            for word in part.split(' ') {
                let plain = word.to_lowercase();
                match plain.as_str() {
                    "forced" | "forcés" | "forces" => title.is_forced = true,
                    "sdh" => title.is_for_deaf = true,
                    // The number before it belongs to it: "768 kbps", "6 channels".
                    "kbps" | "kb/s" | "ch" | "chnls" | "channels" => drop(words.pop_if(|word| word.parse::<f64>().is_ok())),
                    _ if known.split([' ', ',']).any(|k| k.to_lowercase() == plain) || is_technical(&plain) => {}
                    _ => words.push(word),
                }
            }
            let part = words.join(" ");
            let part = part.trim_matches(|c: char| c == '-' || c == '–' || c.is_whitespace());
            if !part.is_empty() {
                title.parts.push(part.chars().take(60).collect());
            }
        }
        title
    }
}

/// How the track was stored in the film. Viewers get another format, in stereo.
fn is_technical(word: &str) -> bool {
    const WORDS: &str = "full subtitle subtitles sub subs srt subrip ass ssa pgs vobsub vtt webvtt utf-8 utf8 \
        dolby digital atmos truehd surround stereo mono dts-hd dts-x dts-es ma hra master-audio e-ac-3 ac-3 dd+ he-aac \
        itunes dvd bluray blu-ray web-dl webrip";
    const FORMATS: [&str; 11] = ["ac3", "eac3", "ddp", "dd", "dts", "aac", "flac", "opus", "mp3", "lpcm", "pcm"];
    let is_number = |text: &str| text.trim_end_matches("kbps").trim_start_matches('@').chars().all(|c| c.is_ascii_digit() || c == '.');
    // "ddp5.1", "dts@1509kbps", "192kbps", and channels such as "7.1".
    WORDS.split_whitespace().any(|w| w == word)
        || FORMATS.iter().any(|format| word.strip_prefix(format).is_some_and(is_number))
        || (word.ends_with("kbps") && is_number(word))
        || matches!(word.as_bytes(), [b'1'..=b'9', b'.', b'0'..=b'2'])
}

/// Two tracks never have the same name.
fn own(label: String, labels: &mut Vec<String>) -> String {
    let more = (2..).map(|n| format!("{label} {n}"));
    let free = std::iter::once(label.clone()).chain(more).find(|l| !labels.contains(l)).unwrap();
    labels.push(free.clone());
    free
}

fn one_line(text: &str, longest: usize) -> String {
    let words: Vec<_> = text.split(|c: char| c.is_whitespace() || c.is_control()).filter(|w| !w.is_empty()).collect();
    words.join(" ").chars().take(longest).collect()
}

/// The tag for browsers and the English name of a language, from a code of two or three letters: "fre", "fr", "pt-BR".
pub fn language(code: &str) -> Option<(String, String)> {
    let (codes, name) = entry(code)?.split_once(' ')?;
    let tag = codes.split(',').next()?;
    Some(match code.split_once(['-', '_']) {
        Some((_, region)) => (format!("{tag}-{region}"), format!("{name} ({region})")),
        None => (tag.to_owned(), name.to_owned()),
    })
}

/// The line of a language in the list.
fn entry(code: &str) -> Option<&'static str> {
    let code = code.split(['-', '_']).next()?;
    LANGUAGES
        .lines()
        .find(|line| line.split([',', ' ']).take_while(|c| c.starts_with(char::is_lowercase)).any(|c| c.eq_ignore_ascii_case(code)))
}

/// What the most common languages call themselves, and French films the English sound.
const OWN_NAMES: &str = "français francais anglais español deutsch italiano português";

/// ISO 639: the short code, and the long ones that films use.
const LANGUAGES: &str = "\
af,afr Afrikaans
am,amh Amharic
ar,ara Arabic
az,aze Azerbaijani
be,bel Belarusian
bg,bul Bulgarian
bn,ben Bengali
br,bre Breton
bs,bos Bosnian
ca,cat Catalan
cs,ces,cze Czech
cy,cym,wel Welsh
da,dan Danish
de,deu,ger German
el,ell,gre Greek
en,eng English
eo,epo Esperanto
es,spa Spanish
et,est Estonian
eu,eus,baq Basque
fa,fas,per Persian
fi,fin Finnish
fil Filipino
fo,fao Faroese
fr,fra,fre French
ga,gle Irish
gd,gla Gaelic
gl,glg Galician
gu,guj Gujarati
ha,hau Hausa
he,heb Hebrew
hi,hin Hindi
hr,hrv Croatian
hu,hun Hungarian
hy,hye,arm Armenian
id,ind Indonesian
ig,ibo Igbo
is,isl,ice Icelandic
it,ita Italian
ja,jpn Japanese
jv,jav Javanese
ka,kat,geo Georgian
kk,kaz Kazakh
km,khm Khmer
kn,kan Kannada
ko,kor Korean
ku,kur Kurdish
ky,kir Kyrgyz
la,lat Latin
lb,ltz Luxembourgish
lo,lao Lao
lt,lit Lithuanian
lv,lav Latvian
mg,mlg Malagasy
mi,mri,mao Māori
mk,mkd,mac Macedonian
ml,mal Malayalam
mn,mon Mongolian
mr,mar Marathi
ms,msa,may Malay
mt,mlt Maltese
my,mya,bur Burmese
nb,nob Norwegian
ne,nep Nepali
nl,nld,dut Dutch
nn,nno Norwegian
no,nor Norwegian
oc,oci Occitan
pa,pan Punjabi
pl,pol Polish
ps,pus Pashto
pt,por Portuguese
qu,que Quechua
ro,ron,rum Romanian
ru,rus Russian
rw,kin Kinyarwanda
sd,snd Sindhi
si,sin Sinhala
sk,slk,slo Slovak
sl,slv Slovenian
sm,smo Samoan
sn,sna Shona
so,som Somali
sq,sqi,alb Albanian
sr,srp Serbian
st,sot Sotho
su,sun Sundanese
sv,swe Swedish
sw,swa Swahili
ta,tam Tamil
te,tel Telugu
tg,tgk Tajik
th,tha Thai
ti,tir Tigrinya
tk,tuk Turkmen
tl,tgl Tagalog
tr,tur Turkish
tt,tat Tatar
ug,uig Uyghur
uk,ukr Ukrainian
ur,urd Urdu
uz,uzb Uzbek
vi,vie Vietnamese
wo,wol Wolof
xh,xho Xhosa
yi,yid Yiddish
yo,yor Yoruba
yue Cantonese
zh,zho,chi,cmn Chinese
zu,zul Zulu";
