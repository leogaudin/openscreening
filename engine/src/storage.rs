//! Any storage that speaks the S3 protocol: Cloudflare R2, Amazon S3, Backblaze B2, Garage, MinIO and others.
//! The engine signs the requests, the app sends them.

use crate::system::{hex, system};
use crate::{Error, Result, bytes};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;

/// Something to do in a storage.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "do", rename_all = "camelCase")]
pub enum Step {
    Put {
        key: String,
        headers: BTreeMap<String, String>,
        #[serde(with = "bytes")]
        body: Vec<u8>,
    },
    /// Large, and never changed again. A temporary file goes away afterwards, whether it worked or not.
    PutFile {
        key: String,
        headers: BTreeMap<String, String>,
        path: PathBuf,
        size: u64,
        temporary: bool,
    },
    Delete {
        key: String,
    },
    DeleteAll {
        prefix: String,
    },
}

impl Step {
    pub fn put(key: &str, kind: &str, body: Vec<u8>, gzip: bool) -> Self {
        let mut headers = BTreeMap::from([("content-type".into(), kind.into()), ("cache-control".into(), "no-cache".into())]);
        if gzip {
            headers.insert("content-encoding".into(), "gzip".into());
        }
        Self::Put { key: key.into(), headers, body }
    }

    /// The files of a film never change, so everyone may keep them.
    pub fn put_file(key: String, path: PathBuf, size: u64, temporary: bool) -> Self {
        let headers = [("content-type", "application/octet-stream"), ("cache-control", "public, max-age=31536000, immutable")];
        Self::PutFile { key, headers: headers.map(|(k, v)| (k.into(), v.into())).into(), path, size, temporary }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Storage {
    pub endpoint: String,
    pub region: String,
    pub bucket: String,
    pub access_key: String,
    pub secret_key: String,
    /// Only for temporary keys.
    #[serde(default)]
    pub session_token: Option<String>,
    /// Where viewers reach the bucket, for example `https://films.example.com`.
    pub public_base: String,
}

/// A request that is ready to be sent.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Request {
    pub url: String,
    pub headers: BTreeMap<String, String>,
}

impl Storage {
    /// Files up to this size go in one request. Larger ones go in parts, so that a dropped connection costs one part.
    pub const PART: usize = 16 << 20;
    pub const AT_ONCE: usize = 4;

    pub fn link(&self, key: &str) -> String {
        format!("{}/{}", self.public_base.trim_end_matches('/'), path(key))
    }

    /// Signature version 4. `now` is in seconds since 1970.
    pub fn sign(
        &self,
        method: &str,
        key: &str,
        query: &BTreeMap<String, String>,
        headers: &BTreeMap<String, String>,
        body: &[u8],
        now: u64,
    ) -> Request {
        let (origin, base) = match self.endpoint.split_once("://").and_then(|(scheme, rest)| rest.find('/').map(|i| scheme.len() + 3 + i)) {
            Some(at) => (&self.endpoint[..at], self.endpoint[at..].trim_end_matches('/')),
            None => (&self.endpoint[..], ""),
        };
        let place = format!("{base}/{}{}{}", escape(&self.bucket), if key.is_empty() { "" } else { "/" }, path(key));
        let mut query: Vec<_> = query.iter().map(|(k, v)| format!("{}={}", escape(k), escape(v))).collect();
        query.sort();
        let query = query.join("&");

        let stamp = stamp(now);
        let (day, hash) = (&stamp[..8], hex(&system().sha256(body)));
        let mut all = headers.clone();
        // Systems like to add a content type to a request with a body, and Amazon refuses one that isn't signed.
        if !body.is_empty() {
            all.entry("content-type".into()).or_insert("application/octet-stream".into());
        }
        all.insert("host".into(), origin.split("://").last().unwrap().into());
        all.insert("x-amz-date".into(), stamp.clone());
        all.insert("x-amz-content-sha256".into(), hash.clone());
        if let Some(token) = &self.session_token {
            all.insert("x-amz-security-token".into(), token.clone());
        }
        let names = all.keys().cloned().collect::<Vec<_>>().join(";");
        let lines: String = all.iter().map(|(name, value)| format!("{name}:{value}\n")).collect();
        let canonical = [method, &place, &query, &lines, &names, &hash].join("\n");
        let scope = format!("{day}/{}/s3/aws4_request", self.region);
        let text = ["AWS4-HMAC-SHA256", &stamp, &scope, &hex(&system().sha256(canonical.as_bytes()))].join("\n");
        let steps = [day, &self.region, "s3", "aws4_request", &text];
        let signature = steps.iter().fold(format!("AWS4{}", self.secret_key).into_bytes(), |key, part| system().hmac(&key, part.as_bytes()).to_vec());

        all.remove("host");
        let signed = format!("AWS4-HMAC-SHA256 Credential={}/{scope}, SignedHeaders={names}, Signature={}", self.access_key, hex(&signature));
        all.insert("authorization".into(), signed);
        Request { url: format!("{origin}{place}{}{query}", if query.is_empty() { "" } else { "?" }), headers: all }
    }
}

/// How to see whether viewers can use a storage: put a small file there, read a part of it from its public address, and delete it.
#[derive(Serialize)]
pub struct Check {
    pub put: Step,
    pub link: String,
    pub range: String,
    pub delete: Step,
}

impl Storage {
    pub fn check(&self) -> Result<Check> {
        let host = self.public_base.split("://").nth(1).unwrap_or("").split(['/', ':']).next().unwrap_or("");
        let is_here = host == "localhost" || host.ends_with(".localhost") || host == "127.0.0.1";
        // Browsers only decrypt on a page that arrived safely.
        if !self.public_base.starts_with("https://") && !is_here {
            return Err(Error::Broken("The public address must start with https.".into()));
        }
        let key = format!("openscreening-check-{}", crate::film::tail());
        let put = Step::put(&key, "text/plain", b"0123456789".to_vec(), false);
        Ok(Check { put, link: self.link(&key), range: "bytes=2-4".into(), delete: Step::Delete { key } })
    }
}

pub fn check_answer(status: u16, body: &[u8]) -> Result<()> {
    match status {
        206 if body == b"234" => Ok(()),
        200..300 => Err(Error::Broken("The public address can't send parts of a file, which video needs.".into())),
        _ => Err(Error::Broken(format!("The upload worked, but viewers can't reach it at the public address ({status})."))),
    }
}

/// The body that ends an upload in parts.
pub fn complete(tags: &[String]) -> String {
    let parts: String =
        tags.iter().enumerate().map(|(i, tag)| format!("<Part><PartNumber>{}</PartNumber><ETag>{tag}</ETag></Part>", i + 1)).collect();
    format!("<CompleteMultipartUpload>{parts}</CompleteMultipartUpload>")
}

/// One answer to the question for the list of files: their names and sizes, and where the list goes on.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
pub struct Listing {
    pub files: BTreeMap<String, u64>,
    pub next: Option<String>,
}

pub fn listing(xml: &str) -> Listing {
    let entries = xml.split("<Contents>").skip(1).filter_map(|entry| Some((tag("Key", entry)?, tag("Size", entry)?.parse().ok()?)));
    Listing { files: entries.collect(), next: tag("NextContinuationToken", xml) }
}

pub fn tag(name: &str, xml: &str) -> Option<String> {
    let text = xml.split_once(&format!("<{name}>"))?.1.split_once(&format!("</{name}>"))?.0;
    Some(text.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&#39;", "'").replace("&amp;", "&"))
}

/// What the storage means when it says no.
pub fn trouble(status: u16, xml: &str) -> Error {
    let code = tag("Code", xml).unwrap_or_default();
    Error::Broken(match code.as_str() {
        "InvalidAccessKeyId" | "SignatureDoesNotMatch" => "The storage did not accept the access key.".into(),
        "NoSuchBucket" => "The bucket does not exist.".into(),
        "AccessDenied" => "The access key may not write to this bucket.".into(),
        _ => {
            let code = if code.is_empty() { code } else { format!(", {code}") };
            format!("The storage answered with an error ({status}{code}). {}", tag("Message", xml).unwrap_or_default()).trim_end().into()
        }
    })
}

fn path(key: &str) -> String {
    key.split('/').map(escape).collect::<Vec<_>>().join("/")
}

fn escape(s: &str) -> String {
    let plain = |b: u8| b.is_ascii_alphanumeric() || b"-._~".contains(&b);
    s.bytes().map(|b| if plain(b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect()
}

/// `19700101T000000Z`, after Howard Hinnant's days-to-date formula.
fn stamp(now: u64) -> String {
    let (days, time) = (now / 86400 + 719_468, now % 86400);
    let (era, day) = (days / 146_097, days % 146_097);
    let year = (day - day / 1460 + day / 36_524 - day / 146_096) / 365;
    let day = day - (365 * year + year / 4 - year / 100);
    let month = (5 * day + 2) / 153;
    let (day, month) = (day - (153 * month + 2) / 5 + 1, if month < 10 { month + 3 } else { month - 9 });
    let year = era * 400 + year + u64::from(month <= 2);
    format!("{year:04}{month:02}{day:02}T{:02}{:02}{:02}Z", time / 3600, time / 60 % 60, time % 60)
}
