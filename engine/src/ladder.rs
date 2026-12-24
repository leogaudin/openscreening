//! Which qualities a film gets.

use serde::{Deserialize, Serialize};

/// A size is the height of the 16:9 frame that the film fills: 1920 × 800 is a 1080 film.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Step {
    pub size: u32,
    /// For a full 16:9 picture.
    pub bitrate: u32,
}

const STANDARD: [Step; 3] =
    [Step { size: 360, bitrate: 800_000 }, Step { size: 720, bitrate: 3_500_000 }, Step { size: 1080, bitrate: 7_500_000 }];
const ULTRA: Step = Step { size: 2160, bitrate: 22_000_000 };

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FilmInfo {
    pub duration: f64,
    pub width: u32,
    pub height: u32,
    pub frame_rate: f64,
    pub has_audio: bool,
}

/// One quality to make.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Output {
    pub size: u32,
    pub width: u32,
    pub height: u32,
    /// Bits per second, for this picture and its frame rate.
    pub bitrate: u32,
}

pub fn size(width: u32, height: u32) -> u32 {
    width.min(height).max((width.max(height) as f64 * 9. / 16.).round() as u32)
}

/// The film is never enlarged, and its own size is the best quality unless the ladder ends below it.
pub fn steps(film: u32, ultra: bool) -> Vec<Step> {
    let mut steps = STANDARD.to_vec();
    if ultra {
        steps.push(ULTRA);
    }
    if film >= steps[steps.len() - 1].size {
        return steps;
    }
    let next = *steps.iter().find(|s| s.size >= film).unwrap();
    // A step just below the film's own size would only cost storage.
    steps.retain(|s| s.size as f64 <= film as f64 * 0.85);
    steps.push(Step { size: film, bitrate: (next.bitrate as f64 * (film as f64 / next.size as f64).powf(1.5)) as u32 });
    steps
}

/// How much of its 16:9 frame the film covers.
fn share(width: u32, height: u32) -> f64 {
    let size = size(width, height) as f64;
    width as f64 * height as f64 / (size * size * 16. / 9.)
}

pub fn outputs(film: &FilmInfo, ultra: bool) -> Vec<Output> {
    let (own, share) = (size(film.width, film.height), share(film.width, film.height));
    // More bits for 50 and 60 frames per second.
    let rate = if film.frame_rate > 40. { 1.5 } else { 1. };
    let steps = steps(own, ultra).into_iter();
    steps
        .map(|step| {
            let even = |v: u32| ((v as f64 * step.size as f64 / own as f64 / 2.).round() as u32 * 2).max(2);
            Output { size: step.size, width: even(film.width), height: even(film.height), bitrate: (step.bitrate as f64 * share * rate) as u32 }
        })
        .collect()
}

/// About how much storage a film takes.
pub fn bytes(film: &FilmInfo, ultra: bool) -> u64 {
    let bitrate: u32 = steps(size(film.width, film.height), ultra).iter().map(|s| s.bitrate).sum();
    (bitrate as f64 * share(film.width, film.height) * film.duration / 8.) as u64
}
