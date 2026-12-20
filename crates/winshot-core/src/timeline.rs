use crate::{Error, Result, geometry::Rect};

#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct GifFrame {
    pub index: u32,
    pub delay_cs: u16,
}

#[derive(Clone, Copy, Debug)]
pub struct GifOptions {
    pub fps: u32,
    pub speed_num: u32,
    pub speed_den: u32,
    pub ping_pong: bool,
    /// None means play once, Some(0) means loop forever.
    pub repeats: Option<u16>,
}

impl Default for GifOptions {
    fn default() -> Self {
        Self {
            fps: 0,
            speed_num: 1,
            speed_den: 1,
            ping_pong: false,
            repeats: Some(0),
        }
    }
}

pub fn gif_plan(
    delays: &[u16],
    first: u32,
    last: u32,
    options: GifOptions,
) -> Result<Vec<GifFrame>> {
    if delays.is_empty() || options.speed_num == 0 || options.speed_den == 0 {
        return Err(Error::InvalidInput);
    }
    if delays.len() > 1_000_000 {
        return Err(Error::Limit);
    }
    let first = first.min(delays.len() as u32 - 1);
    let last = last.clamp(first, delays.len() as u32 - 1);
    let reverse = if options.ping_pong {
        first.saturating_add(1)..last
    } else {
        last..last
    };
    let den = u128::from(options.fps.max(1)) * u128::from(options.speed_num);
    let mut accumulated = 0;
    let mut emitted = 0;
    Ok((first..=last)
        .chain(reverse.rev())
        .map(|index| {
            let delay = if options.fps != 0 {
                100
            } else {
                match delays[index as usize] {
                    0 => 10,
                    value => value,
                }
            };
            accumulated += (u128::from(delay) * u128::from(options.speed_den))
                .clamp(2 * den, u128::from(u16::MAX) * den);
            let rounded = (accumulated + den / 2) / den;
            let frame = GifFrame {
                index,
                delay_cs: (rounded - emitted) as u16,
            };
            emitted = rounded;
            frame
        })
        .collect())
}

pub fn gif_dimensions(
    width: i32,
    height: i32,
    aspect: f64,
    scale: f64,
) -> Result<(Rect, [i32; 2])> {
    if width < 1 || height < 1 || !aspect.is_finite() || !scale.is_finite() || scale <= 0.0 {
        return Err(Error::InvalidInput);
    }
    let (mut w, mut h) = (width, height);
    if aspect > 0.0 {
        if f64::from(w) > f64::from(h) * aspect {
            w = (f64::from(h) * aspect).round_ties_even().max(1.0) as i32;
        } else {
            h = (f64::from(w) / aspect).round_ties_even().max(1.0) as i32;
        }
    }
    let size = [w, h].map(|v| (f64::from(v) * scale).round_ties_even().max(1.0));
    if size.iter().any(|v| *v > f64::from(i32::MAX)) {
        return Err(Error::Limit);
    }
    Ok((
        Rect {
            x: (width - w) / 2,
            y: (height - h) / 2,
            width: w,
            height: h,
        },
        size.map(|v| v as i32),
    ))
}

/// Map monotonic wall clock ticks to recording ticks. Pauses must be sorted and disjoint.
pub fn active_ticks(start: u64, time: u64, pauses: &[(u64, u64)]) -> Result<u64> {
    if time < start {
        return Err(Error::InvalidInput);
    }
    let mut end = start;
    let mut result = time - start;
    for &(a, b) in pauses {
        if a < end || b < a {
            return Err(Error::InvalidInput);
        }
        result -= b.min(time).saturating_sub(a.min(time));
        end = b;
    }
    Ok(result)
}

pub fn trim(duration: u64, start: u64, end: u64, sync: &[u64]) -> Result<(u64, u64)> {
    if start >= end
        || end > duration
        || !sync.windows(2).all(|pair| pair[0] < pair[1])
        || sync.last().is_some_and(|&tick| tick > duration)
    {
        return Err(Error::InvalidInput);
    }
    let preceding = sync.partition_point(|&tick| tick <= start);
    Ok((
        if preceding == 0 {
            0
        } else {
            sync[preceding - 1]
        },
        end,
    ))
}

pub const MINIMUM_TRIM_SECONDS: f64 = 0.1;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct VideoRange {
    pub start: f64,
    pub end: f64,
}

impl VideoRange {
    pub fn clamp(start: f64, end: f64, duration: f64) -> Result<Self> {
        if !duration.is_finite() || duration <= 0.0 {
            return Err(Error::InvalidInput);
        }
        let minimum = MINIMUM_TRIM_SECONDS.min(duration);
        let start = if start.is_finite() { start } else { 0.0 }.clamp(0.0, duration - minimum);
        let end = if end.is_finite() { end } else { duration }.clamp(start + minimum, duration);
        Ok(Self { start, end })
    }

    /// Size of an MP4 estimate from the selected time span and encoder bitrates.
    pub fn estimate(self, video_bps: u32, audio_bps: u32) -> Result<VideoEstimate> {
        let seconds = self.end - self.start;
        let bytes = (f64::from(video_bps) + f64::from(audio_bps)) * seconds / 8.0;
        if self.start < 0.0 || !seconds.is_finite() || seconds <= 0.0 {
            return Err(Error::InvalidInput);
        }
        if bytes >= u64::MAX as f64 {
            return Err(Error::Limit);
        }
        Ok(VideoEstimate {
            seconds,
            bytes: bytes.round_ties_even() as u64,
        })
    }
}

pub const MP4_ESTIMATED_AUDIO_BPS: u32 = 192_000;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct VideoEstimate {
    pub seconds: f64,
    pub bytes: u64,
}

/// One slot in a thumbnail strip. The decoder can request a frame at timestamp_ms.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ThumbnailSlot {
    pub x: u32,
    pub width: u32,
    pub timestamp_ms: u64,
    pub label: String,
}

/// Distribute samples over the visible strip, including both ends when space permits.
pub fn thumbnail_strip(
    duration_ms: u64,
    width: u32,
    minimum_width: u32,
) -> Result<Vec<ThumbnailSlot>> {
    if minimum_width == 0 {
        return Err(crate::Error::InvalidInput);
    }
    if width == 0 {
        return Ok(Vec::new());
    }
    let count = (width / minimum_width).clamp(1, 512);
    let edge = |index| (u64::from(width) * u64::from(index) / u64::from(count)) as u32;
    Ok((0..count)
        .map(|index| {
            let timestamp_ms = if count == 1 {
                duration_ms / 2
            } else {
                (u128::from(duration_ms) * u128::from(index) / u128::from(count - 1)) as u64
            };
            let seconds = timestamp_ms / 1000;
            let label = if seconds >= 3600 {
                format!(
                    "{}:{:02}:{:02}",
                    seconds / 3600,
                    seconds / 60 % 60,
                    seconds % 60
                )
            } else {
                format!("{}:{:02}", seconds / 60, seconds % 60)
            };
            ThumbnailSlot {
                x: edge(index),
                width: edge(index + 1) - edge(index),
                timestamp_ms,
                label,
            }
        })
        .collect())
}

/// Populate the visible slots using the platform decoder for the requested timestamps.
/// Frames are resized only after seeking, so changing the strip width cannot alter
/// the source timing or the video file.
pub fn thumbnail_frames(
    duration_ms: u64,
    width: u32,
    minimum_width: u32,
    height: u32,
    mut frame_at: impl FnMut(u64) -> Result<crate::pixels::Image>,
) -> Result<Vec<(ThumbnailSlot, crate::pixels::Image)>> {
    if height == 0 {
        return Err(Error::InvalidInput);
    }
    thumbnail_strip(duration_ms, width, minimum_width)?
        .into_iter()
        .map(|slot| {
            let frame = frame_at(slot.timestamp_ms)?;
            let view = frame.view();
            let w = view.width() as u64;
            let h = view.height() as u64;
            let out_w = u64::from(slot.width).min(w * u64::from(height) / h).max(1) as u32;
            let out_h = u64::from(height).min(h * u64::from(slot.width) / w).max(1) as u32;
            Ok((slot, view.resize(out_w, out_h)?))
        })
        .collect()
}
