//! Converts films with ffmpeg: one pass over the film makes every quality, locked before it reaches the disk.

use openscreening::captions::Captions;
use openscreening::film::{self, Details, Piece, Prepared, Rendition, Sound};
use openscreening::ladder::{self, FilmInfo, Output};
use openscreening::mp4::{self, Cutter};
use openscreening::original::{self, Codec, Picture, Way};
use openscreening::splice::Splicer;
use openscreening::tracks::{self, Chapter, Mix, Track};
use openscreening::vault::Vault;
use rustix::io::{FdFlags, fcntl_setfd};
use serde_json::Value;
use std::fs::File;
use std::io::{self, BufRead, BufReader, PipeReader, PipeWriter, Read, Write, pipe};
use std::os::fd::AsRawFd;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

type Failure = Box<dyn std::error::Error + Send + Sync>;

/// Seconds of film in one piece. A player can start at each half of it.
const PIECE: f64 = 4.;

/// After this time without any progress there will be none.
const STUCK: Duration = Duration::from_secs(300);

pub struct Wishes {
    pub title: String,
    pub by: String,
    pub note: String,
    pub captions: Vec<Captions>,
    pub asks_for_notes: bool,
    /// Puts the title in the address, which everybody who sees the link can read.
    pub named: bool,
    pub ultra: bool,
    /// Whether the film's own picture stays. Nothing leaves it to the film.
    pub keeps: Option<bool>,
}

struct Source {
    info: FilmInfo,
    video: u64,
    /// ffmpeg's numbers of the sound tracks, and what to make of them.
    audio: Vec<u64>,
    mixes: Vec<Mix>,
    subtitles: Vec<(u64, Track)>,
    chapters: Vec<Chapter>,
    /// The frames per second to make, as a fraction.
    rate: (u64, u64),
    /// Set for HDR: the filter that adds what the film does not say about its colours.
    hdr: Option<String>,
    picture: Picture,
}

/// What one run of ffmpeg makes.
struct Run<'a> {
    /// The film's own picture, as it is, and not these qualities.
    copies: bool,
    outputs: Vec<Output>,
    sounds: &'a [Mix],
    /// The number of the first file.
    first: u32,
    /// Where another quality is cut.
    like: &'a [Piece],
}

/// Converts and locks a film into `folder`.
/// `progress` says whether to go on.
pub fn prepare(film: &Path, wishes: Wishes, folder: &Path, progress: impl Fn(f64) -> bool + Sync) -> Result<Prepared, Failure> {
    let source = inspect(film)?;
    let vault = Vault::default();
    let tone = tone(source.hdr.as_deref())?;
    let subtitles = subtitles(film, &source)?;
    let way = source.picture.way(&source.info);
    let keeps = way != Way::Convert && wishes.keeps.unwrap_or(way == Way::Keep);
    if wishes.keeps == Some(true) && !keeps {
        return Err("Browsers can't play the picture of this film as it is. Leave --original out to convert it.".into());
    }
    let kept = if keeps {
        let run = Run { copies: true, outputs: vec![], sounds: &source.mixes, first: 0, like: &[] };
        Some(convert(film, &source, &tone, run, &vault, folder, &progress)?)
    } else {
        None
    };
    // A film with a start that is missing, or with whole pictures that are far apart, has to be converted after all.
    let kept = kept.filter(|(made, _)| made[0].pieces.iter().all(|p| p.duration <= original::LONGEST));
    let growing = kept.is_some() && !beside(&source).is_empty();
    let (renditions, sounds) = match kept {
        Some(kept) => kept,
        None => {
            match way {
                Way::Heavy if wishes.keeps.is_none() => crate::done(&format!(
                    "This film has {} Mbit/s, more than many connections can take. Converting it, so that it plays smoothly for everyone. \
                     With --original it stays as it is",
                    source.picture.bitrate / 1_000_000
                )),
                Way::Convert => crate::done("Browsers can't play the picture of this film as it is. Converting it"),
                _ => {}
            }
            let run = Run { copies: false, outputs: ladder::outputs(&source.info, wishes.ultra), sounds: &source.mixes, first: 0, like: &[] };
            convert(film, &source, &tone, run, &vault, folder, &progress)?
        }
    };
    let poster = cover(film, &source, &tone)?;
    let FilmInfo { duration, width, height, frame_rate, .. } = source.info;
    let slug = film::slug(if wishes.named { &wishes.title } else { "" });
    let Wishes { title, by, note, mut captions, asks_for_notes, .. } = wishes;
    let mut labels = captions.iter().map(|c| c.label.clone()).collect();
    let inside = source.subtitles.iter().zip(subtitles).filter(|(_, vtt)| vtt.contains("-->"));
    captions.extend(inside.map(|((_, track), vtt)| tracks::captions(track, vtt, &mut labels)));
    let (chapters, downloads) = (source.chapters, vec![]);
    let mut details = Details {
        title,
        by,
        note,
        duration,
        width,
        height,
        frame_rate,
        asks_for_notes,
        poster,
        captions,
        renditions,
        sounds,
        chapters,
        downloads,
        growing,
    };
    details.lock_captions(&vault, folder)?;
    Ok(Prepared { slug, folder: folder.into(), vault, details })
}

fn beside(source: &Source) -> Vec<Output> {
    original::beside(&source.info, source.picture.codec, source.picture.bitrate)
}

/// Makes the other qualities of a film that is shown with its own picture.
pub fn grow(film: &Path, details: &Details, vault: &Vault, folder: &Path, progress: impl Fn(f64) -> bool + Sync) -> Result<Vec<Rendition>, Failure> {
    let source = inspect(film)?;
    let like = details.renditions.first().map_or(&[][..], |r| &r.pieces);
    let run = Run { copies: false, outputs: beside(&source), sounds: &[], first: (details.renditions.len() + details.sounds.len()) as u32, like };
    Ok(convert(film, &source, &tone(source.hdr.as_deref())?, run, vault, folder, &progress)?.0)
}

/// The captions that lie next to a film and are named like it: `film.srt`, `film.en.srt`.
pub fn captions_beside(film: &Path) -> Vec<Captions> {
    let (Some(folder), Some(stem)) = (film.parent(), film.file_stem().and_then(|stem| stem.to_str())) else { return vec![] };
    let names = folder.read_dir().into_iter().flatten().flatten().filter_map(|entry| entry.file_name().into_string().ok());
    let mut names: Vec<_> = names.filter(|name| name.strip_prefix(stem).is_some_and(|rest| rest.starts_with('.'))).collect();
    names.retain(|name| [".srt", ".vtt"].iter().any(|kind| name.to_lowercase().ends_with(kind)));
    names.sort();
    names.iter().filter_map(|name| Captions::new(name, &std::fs::read(folder.join(name)).ok()?).ok()).collect()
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
    let entries = "format=duration,bit_rate:stream=index,codec_type,codec_name,width,height,r_frame_rate,avg_frame_rate,sample_aspect_ratio\
                   ,color_transfer,pix_fmt,field_order,bit_rate\
                   :stream_disposition=default,attached_pic,forced,hearing_impaired:stream_tags=language,title,BPS\
                   :stream_side_data=rotation,dv_bl_signal_compatibility_id\
                   :chapter=start_time:chapter_tags=title";
    let out = tool("ffprobe")
        .args(["-v", "error", "-show_chapters", "-show_entries", entries, "-of", "json"])
        .arg(film)
        .output()
        .map_err(missing)?;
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
    let mut is_plain = true;
    if let Some((a, b)) = fraction(&video["sample_aspect_ratio"], ':') {
        width *= a as f64 / b as f64;
        is_plain = a == b;
    }
    let turned = video["side_data_list"].as_array().into_iter().flatten().find_map(|data| data["rotation"].as_i64()).unwrap_or(0);
    is_plain &= turned == 0;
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

    let word = |value: &Value| value.as_str().unwrap_or("").to_owned();
    let tracks = |kind: &str| -> Vec<(u64, Track)> {
        let track = |s: &Value| Track {
            language: word(&s["tags"]["language"]),
            title: word(&s["tags"]["title"]),
            is_on: marked(s, "default"),
            is_forced: marked(s, "forced"),
            is_for_deaf: marked(s, "hearing_impaired"),
        };
        streams.iter().filter(|s| is(s, kind)).filter_map(|s| Some((s["index"].as_u64()?, track(s)))).collect()
    };
    let (audio, sounds): (Vec<_>, Vec<_>) = tracks("audio").into_iter().unzip();
    // The others are pictures of text, as on discs.
    let is_text = |index: u64| {
        matches!(word(&streams[index as usize]["codec_name"]).as_str(), "subrip" | "srt" | "ass" | "ssa" | "webvtt" | "mov_text" | "text")
    };
    let subtitles = tracks("subtitle").into_iter().filter(|(index, _)| is_text(*index)).collect();
    let chapters = about["chapters"].as_array().into_iter().flatten();
    let chapters = chapters.filter_map(|c| Some(Chapter { time: c["start_time"].as_str()?.parse().ok()?, title: word(&c["tags"]["title"]) }));
    let chapters = tracks::chapters(chapters.collect(), duration);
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
    let bitrate = [&video["bit_rate"], &video["tags"]["BPS"], &about["format"]["bit_rate"]].into_iter().find_map(|b| b.as_str()?.parse().ok());
    // Some Dolby Vision has colours that only Dolby's own decoders know.
    let is_odd = video["side_data_list"].as_array().into_iter().flatten().any(|data| data["dv_bl_signal_compatibility_id"] == 0);
    let codec = match video["codec_name"].as_str() {
        Some("h264") => Codec::H264,
        Some("hevc") if !is_odd => Codec::Hevc,
        _ => Codec::Other,
    };
    let picture = Picture {
        codec,
        depth: if word(&video["pix_fmt"]).contains("10") { 10 } else { 8 },
        is_usual: matches!(video["pix_fmt"].as_str(), Some("yuv420p" | "yuvj420p" | "yuv420p10le")),
        is_interlaced: matches!(video["field_order"].as_str(), Some("tt" | "bb" | "tb" | "bt")),
        is_plain,
        bitrate: bitrate.unwrap_or(u64::MAX),
    };
    Ok(Source { picture, info, video: video["index"].as_u64().unwrap_or(0), mixes: tracks::mixes(&sounds), audio, subtitles, chapters, rate, hdr })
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

/// A pipe to read from, and ffmpeg's name for its other end, which it inherits. The writers have to be dropped once it runs.
fn channel(writers: &mut Vec<PipeWriter>) -> Result<(PipeReader, String), Failure> {
    let (reader, writer) = pipe()?;
    fcntl_setfd(&writer, FdFlags::empty())?;
    let name = format!("pipe:{}", writer.as_raw_fd());
    writers.push(writer);
    Ok((reader, name))
}

/// What ffmpeg has to say when it fails. The first complaint is the cause, the others follow from it. It starts with the part of
/// ffmpeg, in brackets.
fn failure(complaints: &str) -> Failure {
    let first = complaints.lines().next().unwrap_or("");
    let why = match first.split_once("] ") {
        _ if complaints.contains("Unknown encoder") => "This ffmpeg has no H.264 encoder (libx264).",
        Some((_, why)) => why,
        None => first,
    };
    format!("The film could not be converted. {why}").into()
}

/// The caption tracks as WebVTT. They are read before the rest: ffmpeg 8.0 holds everything back until every output has begun, and
/// waits forever for a caption track that is empty or starts late.
fn subtitles(film: &Path, source: &Source) -> Result<Vec<String>, Failure> {
    if source.subtitles.is_empty() {
        return Ok(vec![]);
    }
    let (mut command, mut writers, mut readers) = (tool("ffmpeg"), vec![], vec![]);
    command.args(["-v", "error", "-nostdin", "-i"]).arg(film);
    for (index, _) in &source.subtitles {
        let (reader, name) = channel(&mut writers)?;
        command.args(["-map", &format!("0:{index}"), "-c:s", "webvtt", "-f", "webvtt", &name]);
        readers.push(reader);
    }
    let mut child = Running(command.stderr(Stdio::piped()).spawn().map_err(missing)?);
    drop(writers);
    let read = |mut reader: PipeReader| {
        let mut text = vec![];
        let _ = reader.read_to_end(&mut text);
        String::from_utf8_lossy(&text).into_owned()
    };
    let mut complaints = String::new();
    let texts = thread::scope(|scope| {
        let work: Vec<_> = readers.into_iter().map(|reader| scope.spawn(move || read(reader))).collect();
        let _ = child.0.stderr.take().unwrap().read_to_string(&mut complaints);
        work.into_iter().map(|w| w.join().unwrap()).collect()
    });
    if child.0.wait()?.success() { Ok(texts) } else { Err(failure(&complaints)) }
}

fn convert(
    film: &Path,
    source: &Source,
    tone: &str,
    Run { copies, outputs, sounds, first, like }: Run,
    vault: &Vault,
    folder: &Path,
    progress: &(impl Fn(f64) -> bool + Sync),
) -> Result<(Vec<Rendition>, Vec<Sound>), Failure> {
    let (duration, count, (rate, base)) = (source.info.duration, outputs.len(), source.rate);
    let names = |kind: &str| (0..count).map(|i| format!("[{kind}{i}]")).collect::<String>();

    // Picture and sound both go on until the film is over, with the last picture or with silence: a browser stops where one of
    // them ends, and never finishes the film.
    // HDR takes long. In the size that is needed, it takes a third of the time of 4K.
    let small = outputs.iter().max_by_key(|o| o.width).filter(|_| !tone.is_empty());
    let small = small.map(|o| format!("scale={}:{}:flags=bicubic,", o.width, o.height)).unwrap_or_default();
    let mut picture = format!(
        "[0:{}]fps={rate}/{base}:start_time=0,{small}{tone}tpad=stop_mode=clone:stop_duration={duration},split={count}{}",
        source.video,
        names("in")
    );
    for (i, o) in outputs.iter().enumerate() {
        picture += &format!(";[in{i}]scale={}:{}:out_color_matrix=bt709:out_range=tv,setsar=1,format=yuv420p[v{i}]", o.width, o.height);
    }
    // One sound goes into every quality. With several, each has a file of its own, and the qualities have none. That is also so
    // next to the film's own picture, which more qualities join later.
    let is_inside = sounds.len() == 1 && !copies;
    let alone = if is_inside { &[] } else { sounds };
    let sound = |(n, mix): (usize, &Mix)| {
        let even = "aresample=48000:async=1:first_pts=0,aformat=sample_fmts=fltp:channel_layouts=stereo";
        let tracks: String = mix.tracks.iter().map(|n| format!("[0:{}]{even}[s{n}];", source.audio[*n])).collect();
        let inputs: String = mix.tracks.iter().map(|n| format!("[s{n}]")).collect();
        let to = if is_inside { format!(",asplit={count}{}", names("a")) } else { format!("[m{n}]") };
        format!("{tracks}{inputs}amix=inputs={}:normalize=0,apad{to}", mix.tracks.len())
    };
    let graphs = (!copies).then_some(picture).into_iter().chain(sounds.iter().enumerate().map(sound));

    // A server also has to send films meanwhile.
    let mut command = tool("nice");
    command.args(["-n", "10", "ffmpeg", "-v", "error", "-nostdin", "-progress", "pipe:1", "-i"]).arg(film);
    for graph in graphs {
        command.args(["-filter_complex", &graph]);
    }
    let mut writers = vec![];
    let mut channel = || channel(&mut writers);
    let (length, sound) = (duration.to_string(), ["-c:a", "aac", "-b:a", "160k"]);
    // Every fragment is complete, and says itself when it starts.
    let fragments = "+delay_moov+default_base_moof+negative_cts_offsets";
    // Also within a long piece, so that jumping into it is quick.
    let keys = if like.is_empty() {
        format!("expr:gte(t,n_forced*{})", PIECE / 2.)
    } else {
        let mut start = 0.;
        let keys = mp4::ends(like).into_iter().chain([duration]).flat_map(|end| {
            let parts = ((end - start) / PIECE).ceil().max(1.);
            let keys: Vec<_> = (0..parts as u32).map(|i| start + (end - start) * i as f64 / parts).collect();
            start = end;
            keys
        });
        // A little early: a time that falls just after its picture would wait for the next one.
        keys.map(|key| format!("{:.3}", (key - 0.005).max(0.))).collect::<Vec<_>>().join(",")
    };
    let mut files = vec![];
    for (i, o) in outputs.iter().enumerate() {
        command.args(["-map", &format!("[v{i}]")]);
        if is_inside {
            command.args(["-map", &format!("[a{i}]")]).args(sound);
        }
        command.args(["-c:v", "libx264", "-preset", "veryfast", "-profile:v", "high", "-sc_threshold", "0"]);
        command.args(["-force_key_frames", &keys]);
        for (name, value) in [("-b:v", o.bitrate), ("-maxrate", o.bitrate / 2 * 3), ("-bufsize", o.bitrate * 2)] {
            command.args([name, &value.to_string()]);
        }
        command.args(["-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-t", &length]);
        let (reader, name) = channel()?;
        command.args(["-movflags", &format!("{fragments}+frag_keyframe"), "-f", "mp4", &name]);
        files.push((reader, format!("{}.bin", o.size), (o.width, o.height)));
    }
    if copies {
        let (reader, name) = channel()?;
        command.args(["-map", &format!("0:{}", source.video), "-c:v", "copy"]);
        if source.picture.codec == Codec::Hevc {
            command.args(["-tag:v", "hvc1"]);
        }
        command.args(["-movflags", &format!("{fragments}+frag_keyframe"), "-f", "mp4", &name]);
        files.push((reader, "original.bin".into(), (source.info.width, source.info.height)));
    }
    let count = files.len();
    for n in 0..alone.len() {
        let (reader, name) = channel()?;
        command.args(["-map", &format!("[m{n}]")]).args(sound).args(["-t", &length]);
        command.args(["-movflags", fragments, "-frag_duration", &format!("{}", PIECE / 2. * 1e6), "-f", "mp4", &name]);
        files.push((reader, format!("sound-{}.bin", n + 1), (0, 0)));
    }
    let child = Mutex::new(Running(command.stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().map_err(missing)?));
    drop(writers);

    let (stdout, mut stderr) = {
        let mut child = child.lock().unwrap();
        (child.0.stdout.take().unwrap(), child.0.stderr.take().unwrap())
    };
    let is_stuck = AtomicBool::new(false);
    let (made, complaints) = thread::scope(|scope| {
        let work: Vec<_> = files
            .into_iter()
            .enumerate()
            .map(|(i, (reader, name, size))| {
                scope.spawn(move || {
                    if copies && i == 0 {
                        let splicer = Splicer::new(&folder.join(name), size, PIECE, first, source.hdr.is_some(), vault.clone())?;
                        return splice(reader, splicer);
                    }
                    keep(
                        reader,
                        &folder.join(name),
                        size,
                        first + i as u32,
                        is_inside || size.0 == 0,
                        if like.is_empty() { Cutter::new(PIECE) } else { Cutter::like(like) },
                        vault,
                    )
                })
            })
            .collect();
        scope.spawn(|| {
            // ffmpeg says twice a second how far it is, also when it waits for itself, which some versions do.
            let (mut news, mut moved) = (["frame=", "total_size=", "out_time_us="].map(|name| (name, String::new())), Instant::now());
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                let Some((name, last)) = news.iter_mut().find(|(name, _)| line.starts_with(*name)) else { continue };
                if *last != line {
                    (*last, moved) = (line.clone(), Instant::now());
                }
                let time = line[name.len()..].parse::<f64>().ok().filter(|_| *name == "out_time_us=");
                let goes_on = time.is_none_or(|time| progress((time / 1e6 / duration).clamp(0., 1.)));
                if moved.elapsed() > STUCK {
                    is_stuck.store(true, Ordering::Relaxed);
                }
                if !goes_on || moved.elapsed() > STUCK {
                    let _ = child.lock().unwrap().0.kill();
                }
            }
        });
        let mut complaints = String::new();
        let _ = stderr.read_to_string(&mut complaints);
        (work.into_iter().map(|w| w.join().unwrap()).collect::<Vec<_>>(), complaints)
    });
    if !child.lock().unwrap().0.wait()?.success() {
        if is_stuck.into_inner() {
            return Err("ffmpeg got stuck on this film. Version 8.0 does that with some films: try a newer one.".into());
        }
        return Err(failure(&complaints));
    }
    let mut renditions = made.into_iter().collect::<Result<Vec<_>, _>>()?;
    let sounds = renditions.split_off(count).into_iter().zip(alone);
    let sounds = sounds.map(|(rendition, mix)| Sound { label: mix.label.clone(), language: mix.language.clone(), rendition }).collect();
    Ok((renditions, sounds))
}

/// Cuts the film's own picture.
fn splice(mut reader: impl Read, mut splicer: Splicer) -> Result<Rendition, Failure> {
    let mut buffer = vec![0; 1 << 20];
    loop {
        match reader.read(&mut buffer)? {
            0 => return Ok(splicer.finish()?),
            count => splicer.push(&buffer[..count])?,
        }
    }
}

/// Locks the pieces of one quality or one sound as they come, and writes them into one file.
fn keep(
    mut reader: impl Read,
    path: &Path,
    (width, height): (u32, u32),
    index: u32,
    audio: bool,
    mut cutter: Cutter,
    vault: &Vault,
) -> Result<Rendition, Failure> {
    let mut file = File::create(path)?;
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
    Ok(Rendition {
        number: Some(index),
        ..Rendition::new(path.file_name().unwrap_or_default().to_string_lossy().into_owned(), width, height, cutter.header, audio, pieces)
    })
}

/// The best of a few frames.
fn cover(film: &Path, source: &Source, tone: &str) -> Result<Vec<u8>, Failure> {
    let frame = |time: f64, size: u32, kind: &[&str]| -> Result<Vec<u8>, Failure> {
        let (width, height) = (source.info.width as f64, source.info.height as f64);
        let scale = (size as f64 / width.max(height)).min(1.);
        let filter = format!("scale={}:{},{tone}setsar=1", (width * scale).round().max(1.), (height * scale).round().max(1.));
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
