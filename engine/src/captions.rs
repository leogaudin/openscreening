use crate::{Error, Result};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Captions {
    pub label: String,
    pub language: String,
    pub vtt: String,
}

impl Captions {
    /// Reads .vtt or .srt. `film.fr.srt` gives French; without a language in the name it is English.
    pub fn new(file_name: &str, text: &str) -> Result<Self> {
        let code = file_name.rsplit('.').nth(1).filter(|_| file_name.matches('.').count() > 1).unwrap_or("").replace('_', "-");
        let (language, label) = match (language(code.split('-').next().unwrap()), code.split_once('-')) {
            (Some(name), Some((_, region))) => (code.clone(), format!("{name} ({region})")),
            (Some(name), None) => (code.clone(), name.to_owned()),
            (None, _) => ("en".to_owned(), "English".to_owned()),
        };
        Ok(Self { label, language, vtt: web_vtt(text)? })
    }
}

pub fn web_vtt(text: &str) -> Result<String> {
    let text = text.replace('\u{FEFF}', "").replace("\r\n", "\n").replace('\r', "\n");
    if text.starts_with("WEBVTT") {
        return Ok(text);
    }
    if !text.contains("-->") {
        return Err(Error::NotCaptions);
    }
    // SRT differs in the header and in the comma before the milliseconds.
    let lines = text.split('\n').map(|line| if line.contains("-->") { line.replace(',', ".") } else { line.to_owned() });
    Ok(format!("WEBVTT\n\n{}", lines.collect::<Vec<_>>().join("\n")))
}

/// The English name of a language, from its two letters (ISO 639-1).
fn language(code: &str) -> Option<&'static str> {
    let code = code.to_ascii_lowercase();
    let mut all = LANGUAGES.split(' ').filter_map(|entry| entry.split_once(':'));
    all.find(|(c, _)| *c == code).map(|(_, name)| name)
}

const LANGUAGES: &str = "af:Afrikaans am:Amharic ar:Arabic az:Azerbaijani be:Belarusian bg:Bulgarian bn:Bengali br:Breton bs:Bosnian ca:Catalan cs:Czech \
cy:Welsh da:Danish de:German el:Greek en:English eo:Esperanto es:Spanish et:Estonian eu:Basque fa:Persian fi:Finnish fo:Faroese fr:French ga:Irish \
gd:Gaelic gl:Galician gu:Gujarati ha:Hausa he:Hebrew hi:Hindi hr:Croatian hu:Hungarian hy:Armenian id:Indonesian ig:Igbo is:Icelandic it:Italian \
ja:Japanese jv:Javanese ka:Georgian kk:Kazakh km:Khmer kn:Kannada ko:Korean ku:Kurdish ky:Kyrgyz la:Latin lb:Luxembourgish lo:Lao lt:Lithuanian \
lv:Latvian mg:Malagasy mi:Māori mk:Macedonian ml:Malayalam mn:Mongolian mr:Marathi ms:Malay mt:Maltese my:Burmese nb:Norwegian ne:Nepali nl:Dutch \
nn:Norwegian no:Norwegian oc:Occitan pa:Punjabi pl:Polish ps:Pashto pt:Portuguese qu:Quechua ro:Romanian ru:Russian rw:Kinyarwanda sd:Sindhi \
si:Sinhala sk:Slovak sl:Slovenian sm:Samoan sn:Shona so:Somali sq:Albanian sr:Serbian st:Sotho su:Sundanese sv:Swedish sw:Swahili ta:Tamil te:Telugu \
tg:Tajik th:Thai ti:Tigrinya tk:Turkmen tl:Tagalog tr:Turkish tt:Tatar ug:Uyghur uk:Ukrainian ur:Urdu uz:Uzbek vi:Vietnamese wo:Wolof xh:Xhosa \
yi:Yiddish yo:Yoruba zh:Chinese zu:Zulu";
