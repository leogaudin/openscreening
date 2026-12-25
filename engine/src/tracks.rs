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
    Captions { label: own(name(track, "Captions", labels.len() + 1), labels), language: tag(track), vtt }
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
        chapter.title = one_line(&chapter.title);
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
    let title = one_line(&track.title);
    let says = |word: &str| title.to_lowercase().contains(&word.to_lowercase());
    let (mut name, mut more) = match language(&track.language) {
        Some((_, language)) if says(&language) => (title.clone(), vec![]),
        Some((_, language)) => (language, vec![title.clone()]),
        None if title.is_empty() => (format!("{kind} {number}"), vec![]),
        None => (title.clone(), vec![]),
    };
    more.retain(|text| !text.is_empty());
    if track.is_forced && !says("forced") {
        more.push("forced".into());
    }
    if track.is_for_deaf && !says("sdh") {
        more.push("SDH".into());
    }
    if !more.is_empty() {
        name = format!("{name} ({})", more.join(", "));
    }
    name
}

/// Two tracks never have the same name.
fn own(label: String, labels: &mut Vec<String>) -> String {
    let more = (2..).map(|n| format!("{label} {n}"));
    let free = std::iter::once(label.clone()).chain(more).find(|l| !labels.contains(l)).unwrap();
    labels.push(free.clone());
    free
}

fn one_line(text: &str) -> String {
    let words: Vec<_> = text.split(|c: char| c.is_whitespace() || c.is_control()).filter(|w| !w.is_empty()).collect();
    words.join(" ").chars().take(60).collect()
}

/// The tag for browsers and the English name of a language, from a code of two or three letters: "fre", "fr", "pt-BR".
pub fn language(code: &str) -> Option<(String, String)> {
    let code = code.replace('_', "-");
    let (code, region) = code.split_once('-').map_or((code.as_str(), None), |(code, region)| (code, Some(region)));
    let (codes, name) =
        LANGUAGES.lines().filter_map(|l| l.split_once(' ')).find(|(codes, _)| codes.split(',').any(|c| c.eq_ignore_ascii_case(code)))?;
    let tag = codes.split(',').next()?;
    Some(match region {
        Some(region) => (format!("{tag}-{region}"), format!("{name} ({region})")),
        None => (tag.to_owned(), name.to_owned()),
    })
}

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
