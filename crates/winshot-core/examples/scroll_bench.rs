//! cargo run --release -p winshot-core --example scroll_bench
use std::{hint::black_box, time::Instant};
use winshot_core::{
    geometry::Rect,
    pixels::{IMAGE_BUDGET, Image},
    scroll::{Axis, Session},
};

fn rect(x: i32, y: i32, width: i32, height: i32) -> Rect {
    Rect {
        x,
        y,
        width,
        height,
    }
}

// Narrow reading column with irregular glyphs and whitespace. Prepare all
// frames outside the clock. A 64 pixel step models 3840 px/s at 60 Hz.
fn stream(w: i32, h: i32, noisy: bool) {
    const STEPS: i32 = 24;
    let mut page = Image::new(w as u32, (h + 64 * STEPS) as u32).unwrap();
    page.fill(page.view().bounds(), [245, 246, 248, 255]);
    let mut seed = 91u32;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        (seed >> 1) as i32
    };
    for y in (12..h + 64 * STEPS - 30).step_by(33) {
        let end = w / 2 + next() % (w / 4);
        for x in (w / 4..end).step_by(11) {
            let size = 5 + next() % 17;
            page.fill(
                rect(x, y + 22 - size, 2 + next() % 7, size),
                [41, 38, 30, 255],
            );
        }
    }
    let frames: Vec<_> = (0..=STEPS)
        .map(|i| {
            let mut f = page.view().crop(rect(0, 64 * i, w, h)).unwrap();
            if noisy {
                for p in f.as_bytes_mut().as_chunks_mut::<4>().0 {
                    let d = next() % 7 - 3;
                    for c in &mut p[..3] {
                        *c = (*c as i32 + d) as u8;
                    }
                }
            }
            f
        })
        .collect();
    let mut times = Vec::new();
    let mut missed = 0;
    for pass in 0..4 {
        let mut session = Session::begin(Axis::Vertical, frames[0].view(), IMAGE_BUDGET).unwrap();
        for f in &frames[1..] {
            let start = Instant::now();
            let matched = black_box(session.feed(f.view()));
            let ms = start.elapsed().as_secs_f64() * 1000.;
            if pass > 0 {
                times.push(ms);
                missed += usize::from(matched.map(|m| m.offset) != Ok(64));
            }
        }
    }
    times.sort_by(f64::total_cmp);
    println!(
        "{w}x{h} feed noise={noisy} n={} median={:.3} ms p95={:.3} ms missed={missed}",
        times.len(),
        times[times.len() / 2],
        times[(times.len() * 95).div_ceil(100) - 1]
    );
    assert_eq!(missed, 0);
}

fn main() {
    for (w, h) in [(960, 720), (2000, 1400), (3840, 2160)] {
        stream(w, h, false);
        stream(w, h, true);
    }
}
