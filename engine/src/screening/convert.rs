//! Converts films with ffmpeg: one pass over the film makes every quality, locked before it reaches the disk.

use openscreening::captions::Captions;
use openscreening::film::{self, Details, Piece, Prepared, Rendition};
use openscreening::ladder::{self, FilmInfo, Output};
use openscreening::mp4::Cutter;
use openscreening::vault::Vault;
use rustix::io::{FdFlags, fcntl_setfd};
use serde_json::Value;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Write, pipe};
use std::os::fd::AsRawFd;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::thread;

type Failure = Box<dyn std::error::Error + Send + Sync>;

/// Seconds of film in one piece. A player can start at each half of it.
const PIECE: f64 = 4.;

pub struct Wishes {
    pub title: String,
    pub by: String,
    pub note: String,
    pub captions: Vec<Captions>,
    pub asks_for_notes: bool,
    /// Puts the title in the address, which everybody who sees the link can read.
    pub named: bool,
    pub ultra: bool,
}

struct Source {
    info: FilmInfo,
    video: u64,
    audio: Vec<u64>,
    /// The frames per second to make, as a fraction.
    rate: (u64, u64),
    /// Set for HDR: the filter that adds what the film does not say about its colours.
    hdr: Option<String>,
}

/// Converts and locks a film into `folder`.
pub fn prepare(film: &Path, wishes: Wishes, folder: &Path, progress: impl Fn(f64) + Sync) -> Result<Prepared, Failure> {
    let source = inspect(film)?;
    let vault = Vault::default();
    let tone = tone(source.hdr.as_deref())?;
    let renditions = convert(film, &source, &tone, wishes.ultra, &vault, folder, progress)?;
    let poster = cover(film, &source, &tone)?;
    let FilmInfo { duration, width, height, frame_rate, .. } = source.info;
    let slug = film::slug(if wishes.named { &wishes.title } else { "" });
    let Wishes { title, by, note, captions, asks_for_notes, .. } = wishes;
    let details = Details { title, by, note, duration, width, height, frame_rate, asks_for_notes, poster, captions, renditions, downloads: vec![] };
    Ok(Prepared { slug, folder: folder.into(), vault, details })
}

fn tool(name: &str) -> Command {
    let mut command = Command::new(name);
    command.stdin(Stdio::null());
    command
}

fn missing(error: io::Error) -> Failure {
    if error.kind() == io::ErrorKind::NotFound { "Install ffmpeg first: screening converts films with it.".into() } else { error.into() }
}

fn inspect(film: &Path) -> Result<Source, Failure> {
    let entries = "format=duration:stream=index,codec_type,width,height,r_frame_rate,avg_frame_rate,sample_aspect_ratio,color_transfer\
                   :stream_disposition=default,attached_pic:stream_side_data=rotation";
    let out = tool("ffprobe").args(["-v", "error", "-show_entries", entries, "-of", "json"]).arg(film).output().map_err(missing)?;
    let about: Value = serde_json::from_slice(&out.stdout).unwrap_or_default();
    let duration = about["format"]["duration"].as_str().and_then(|d| d.parse::<f64>().ok()).filter(|d| *d > 0.);
    let (true, Some(duration)) = (out.status.success(), duration) else { return Err("This file could not be opened as a film.".into()) };
    let streams = about["streams"].as_array().cloned().unwrap_or_default();
    let is = |stream: &Value, kind: &str| stream["codec_type"] == kind;
    let marked = |stream: &Value, mark: &str| stream["disposition"][mark] == 1;
    let video = streams.iter().find(|s| is(s, "video") && !marked(s, "attached_pic")).ok_or("This file has no video.")?;

    let fraction = |text: &Value, mark: char| {
        let (a, b) = text.as_str()?.split_once(mark)?;
        Some((a.parse::<u64>().ok()?, b.parse::<u64>().ok()?)).filter(|(a, b)| *a > 0 && *b > 0)
    };
    let (mut width, mut height) = (video["width"].as_f64().unwrap_or(0.), video["height"].as_f64().unwrap_or(0.));
    if let Some((a, b)) = fraction(&video["sample_aspect_ratio"], ':') {
        width *= a as f64 / b as f64;
    }
    let turned = video["side_data_list"].as_array().into_iter().flatten().find_map(|data| data["rotation"].as_i64()).unwrap_or(0);
    if turned % 180 != 0 {
        (width, height) = (height, width);
    }

    // Phones film at a changing rate, for which the first number can be far too high.
    let per_second = |(a, b): (u64, u64)| a as f64 / b as f64;
    let (mut rate, average) = (fraction(&video["r_frame_rate"], '/').unwrap_or((25, 1)), fraction(&video["avg_frame_rate"], '/').unwrap_or((25, 1)));
    if per_second(rate) > per_second(average) * 1.1 && per_second(rate) > 60.5 {
        let usual = [(24, 1), (25, 1), (30, 1), (50, 1), (60, 1)];
        rate = usual.into_iter().find(|usual| per_second(*usual) >= per_second(average) * 0.98).unwrap_or((60, 1));
    }
    while per_second(rate) > 60.5 {
        rate.1 *= 2;
    }

    // One language at a time. Without a mark, the first track is the one that players choose.
    let sounds: Vec<_> = streams.iter().filter(|s| is(s, "audio")).collect();
    let mut audio: Vec<_> = sounds.iter().filter(|s| marked(s, "default")).filter_map(|s| s["index"].as_u64()).collect();
    if audio.is_empty() {
        audio = sounds.first().and_then(|s| s["index"].as_u64()).into_iter().collect();
    }
    let info =
        FilmInfo { duration, width: width.round() as u32, height: height.round() as u32, frame_rate: per_second(rate), has_audio: !audio.is_empty() };
    if info.width < 2 || info.height < 2 {
        return Err("This file has no video.".into());
    }
    let hdr = matches!(video["color_transfer"].as_str(), Some("smpte2084" | "arib-std-b67")).then(|| {
        // Without these labels the film can't be converted. HDR nearly always has these.
        let usual = [("color_primaries", "color_primaries=bt2020"), ("color_space", "colorspace=bt2020nc"), ("color_range", "range=tv")];
        let missing = usual.iter().filter(|(label, _)| matches!(video[*label].as_str(), None | Some("unknown"))).map(|(_, option)| *option);
        let missing: Vec<_> = missing.collect();
        if missing.is_empty() { String::new() } else { format!("setparams={},", missing.join(":")) }
    });
    Ok(Source { info, video: video["index"].as_u64().unwrap_or(0), audio, rate, hdr })
}

/// Brings HDR to what every browser shows.
fn tone(hdr: Option<&str>) -> Result<String, Failure> {
    let Some(labels) = hdr else { return Ok(String::new()) };
    let filters = tool("ffmpeg").args(["-v", "quiet", "-filters"]).output().map_err(missing)?.stdout;
    if !String::from_utf8_lossy(&filters).contains(" zscale ") {
        return Err("This film is in HDR, and this ffmpeg can't convert it: it was built without zimg.".into());
    }
    Ok(format!("{labels}zscale=t=linear:npl=203,format=gbrpf32le,zscale=p=bt709,tonemap=mobius:desat=0,zscale=t=bt709:m=bt709:r=tv,"))
}

/// ffmpeg, stopped when the work ends in any other way than by waiting for it.
struct Running(Child);
impl Drop for Running {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn convert(
    film: &Path,
    source: &Source,
    tone: &str,
    ultra: bool,
    vault: &Vault,
    folder: &Path,
    progress: impl Fn(f64) + Sync,
) -> Result<Vec<Rendition>, Failure> {
    let outputs = ladder::outputs(&source.info, ultra);
    let (duration, count, (rate, base)) = (source.info.duration, outputs.len(), source.rate);
    let names = |kind: &str| (0..count).map(|i| format!("[{kind}{i}]")).collect::<String>();

    // Picture and sound both go on until the film is over, with the last picture or with silence: a browser stops where one of
    // them ends, and never finishes the film.
    let mut graph = format!(
        "[0:{}]fps={rate}/{base}:start_time=0,{tone}tpad=stop_mode=clone:stop_duration={duration},split={count}{}",
        source.video,
        names("in")
    );
    for (i, o) in outputs.iter().enumerate() {
        graph += &format!(";[in{i}]scale={}:{}:out_color_matrix=bt709:out_range=tv,setsar=1,format=yuv420p[v{i}]", o.width, o.height);
    }
    if !source.audio.is_empty() {
        for (n, index) in source.audio.iter().enumerate() {
            graph += &format!(";[0:{index}]aresample=48000:async=1:first_pts=0,aformat=sample_fmts=fltp:channel_layouts=stereo[s{n}]");
        }
        let tracks: String = (0..source.audio.len()).map(|n| format!("[s{n}]")).collect();
        graph += &format!(";{tracks}amix=inputs={}:normalize=0,apad,asplit={count}{}", source.audio.len(), names("a"));
    }

    let mut command = tool("ffmpeg");
    command.args(["-v", "error", "-nostdin", "-progress", "pipe:1", "-i"]).arg(film).args(["-filter_complex", &graph]);
    let (mut readers, mut writers) = (vec![], vec![]);
    for (i, o) in outputs.iter().enumerate() {
        let (reader, writer) = pipe()?;
        // ffmpeg inherits this end.
        fcntl_setfd(&writer, FdFlags::empty())?;
        command.args(["-map", &format!("[v{i}]")]);
        if !source.audio.is_empty() {
            command.args(["-map", &format!("[a{i}]"), "-c:a", "aac", "-b:a", "160k"]);
        }
        command.args(["-c:v", "libx264", "-preset", "veryfast", "-profile:v", "high", "-sc_threshold", "0"]);
        command.args(["-force_key_frames", &format!("expr:gte(t,n_forced*{})", PIECE / 2.)]);
        for (name, value) in [("-b:v", o.bitrate), ("-maxrate", o.bitrate / 2 * 3), ("-bufsize", o.bitrate * 2)] {
            command.args([name, &value.to_string()]);
        }
        command.args(["-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-t", &duration.to_string()]);
        command.args([
            "-movflags",
            "+frag_keyframe+delay_moov+default_base_moof+negative_cts_offsets",
            "-f",
            "mp4",
            &format!("pipe:{}", writer.as_raw_fd()),
        ]);
        readers.push(reader);
        writers.push(writer);
    }
    let mut child = Running(command.stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().map_err(missing)?);
    drop(writers);

    let (stdout, mut stderr) = (child.0.stdout.take().unwrap(), child.0.stderr.take().unwrap());
    let (made, complaints) = thread::scope(|scope| {
        let work: Vec<_> = readers
            .into_iter()
            .zip(&outputs)
            .enumerate()
            .map(|(i, (reader, output))| scope.spawn(move || keep(reader, output, i as u32, !source.audio.is_empty(), vault, folder)))
            .collect();
        scope.spawn(|| {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if let Some(time) = line.strip_prefix("out_time_us=").and_then(|t| t.parse::<f64>().ok()) {
                    progress((time / 1e6 / duration).clamp(0., 1.));
                }
            }
        });
        let mut complaints = String::new();
        let _ = stderr.read_to_string(&mut complaints);
        (work.into_iter().map(|w| w.join().unwrap()).collect::<Vec<_>>(), complaints)
    });
    let ended = child.0.wait()?;
    if !ended.success() {
        let why = if complaints.contains("Unknown encoder") {
            "This ffmpeg has no H.264 encoder (libx264)."
        } else {
            // The first complaint is the cause, the others follow from it. It starts with the part of ffmpeg, in brackets.
            let first = complaints.lines().next().unwrap_or("");
            first.split_once("] ").map_or(first, |(_, why)| why)
        };
        return Err(format!("The film could not be converted. {why}").into());
    }
    made.into_iter().collect()
}

/// Locks the pieces of one quality as they come, and writes them into one file.
fn keep(mut reader: impl Read, output: &Output, index: u32, audio: bool, vault: &Vault, folder: &Path) -> Result<Rendition, Failure> {
    let name = format!("{}.bin", output.size);
    let (mut file, mut cutter) = (File::create(folder.join(&name))?, Cutter::new(PIECE));
    let (mut pieces, mut offset, mut buffer) = (vec![], 0, vec![0; 1 << 18]);
    loop {
        let count = reader.read(&mut buffer)?;
        let done = if count == 0 { cutter.finish().into_iter().collect() } else { cutter.push(&buffer[..count]) };
        for (data, duration) in done {
            let sealed = vault.seal_piece(&data, index, pieces.len() as u32)?;
            file.write_all(&sealed)?;
            pieces.push(Piece { offset, length: sealed.len() as u64, duration });
            offset += sealed.len() as u64;
        }
        if count == 0 {
            break;
        }
    }
    if pieces.is_empty() || cutter.header.is_empty() {
        return Err("The film could not be converted. No video came out.".into());
    }
    Ok(Rendition::new(name, output.width, output.height, cutter.header, audio, pieces))
}

/// The best of a few frames.
fn cover(film: &Path, source: &Source, tone: &str) -> Result<Vec<u8>, Failure> {
    let frame = |time: f64, size: u32, kind: &[&str]| -> Result<Vec<u8>, Failure> {
        let (width, height) = (source.info.width as f64, source.info.height as f64);
        let scale = (size as f64 / width.max(height)).min(1.);
        let filter = format!("{tone}scale={}:{},setsar=1", (width * scale).round().max(1.), (height * scale).round().max(1.));
        let mut command = tool("ffmpeg");
        command.args(["-v", "error", "-ss", &time.to_string(), "-i"]).arg(film);
        command.args(["-map", &format!("0:{}", source.video), "-frames:v", "1", "-vf", &filter]).args(kind).arg("pipe:1");
        Ok(command.output().map_err(missing)?.stdout)
    };
    let mut best = (-1., source.info.duration / 3.);
    for time in film::cover_times(source.info.duration) {
        let score = film::appeal(&frame(time, 96, &["-pix_fmt", "rgba", "-f", "rawvideo"])?);
        if score > best.0 {
            best = (score, time);
        }
    }
    frame(best.1, 1280, &["-pix_fmt", "yuvj420p", "-q:v", "4", "-f", "mjpeg"])
}
