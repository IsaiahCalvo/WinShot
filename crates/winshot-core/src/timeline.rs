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
