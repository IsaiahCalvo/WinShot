#[cfg(all(target_arch = "aarch64", target_feature = "neon"))]
#[path = "fast_blur_aarch64.rs"]
mod neon;
#[cfg(target_arch = "x86_64")]
#[path = "fast_blur_x86.rs"]
mod x86;

use std::sync::RwLock;

// Retain one set of bands for repeated large editor previews on Windows.
// Concurrent calls take separate scratch and hold the mutex only to swap it.
#[cfg(windows)]
static SCRATCH: std::sync::Mutex<Vec<RwLock<Band>>> = std::sync::Mutex::new(Vec::new());

#[derive(Clone, Copy)]
struct View<'a> {
    data: &'a [u8],
    stride: usize,
}

impl<'a> View<'a> {
    fn row(self, y: usize) -> &'a [u8] {
        &self.data[y * self.stride..][..self.stride]
    }
}

/// Apply a separable box filter to a checked BGRA rectangle. Radii must be
/// below 128 to keep each channel sum within its own 16-bit lane.
pub fn blur(
    image: &mut [u8],
    stride: usize,
    [x, top, width, height]: [usize; 4],
    radius: usize,
    passes: usize,
    workers: usize,
) {
    assert!(radius < 128 && width > 0 && height > 0 && passes > 0);
    assert!(workers > 0 && workers <= height);
    assert!(x <= stride / 4 && width <= stride / 4 - x);
    assert!(top <= image.len() / stride && height <= image.len() / stride - top);
    let rows = height.div_ceil(workers);
    let row_bytes = width * 4;
    let offset = x * 4;
    let horizontal = Reciprocals::new(width, radius);
    let vertical = Reciprocals::new(height, radius);
    let count = height.div_ceil(rows);
    let mut bands: Vec<RwLock<Band>> = Vec::new();
    #[cfg(windows)]
    let reuse = (8 * 1024 * 1024..=32 * 1024 * 1024).contains(&(row_bytes * height));
    #[cfg(windows)]
    if reuse {
        bands = std::mem::take(&mut *SCRATCH.lock().unwrap());
    }
    bands.resize_with(count, RwLock::default);
    let ready = std::sync::Barrier::new(count);
    let target = &mut image[top * stride..(top + height) * stride];
    let run = |part: &mut [u8], index: usize| {
        let start = index * rows;
        let part_rows = part.len() / stride;
        let halo_start = start.saturating_sub(vertical.radius);
        let halo_end = (start + part_rows + vertical.radius).min(height);
        let needed = &bands[halo_start / rows..halo_end.div_ceil(rows)];
        let mut guards = Vec::with_capacity(needed.len());
        let mut repeats = Vec::with_capacity(part_rows + 1);
        let mut row_pointers = Vec::with_capacity(needed.len() * rows);
        #[cfg(target_arch = "x86_64")]
        let avx2 = std::arch::is_x86_feature_detected!("avx2");
        for pass in 0..passes {
            bands[index].write().unwrap().populate(
                View { data: part, stride },
                offset,
                0,
                part_rows,
                &horizontal,
            );
            ready.wait();
            guards.extend(needed.iter().map(|band| band.read().unwrap()));
            if pass + 1 != passes {
                // Readers pin this pass before any worker can publish the next one.
                // After that, each writer waits only for readers of its own band.
                ready.wait();
            }
            {
                for band in &guards {
                    row_pointers.extend(
                        band.indices
                            .iter()
                            .map(|&i| band.data[i..i + row_bytes].as_ptr()),
                    );
                }
                // Every referenced band is read-locked until down_rows returns.
                let source = |y: usize| unsafe {
                    std::slice::from_raw_parts(row_pointers[y], row_bytes)
                };
                down_rows(
                    source,
                    halo_start / rows * rows,
                    part,
                    start,
                    offset,
                    stride,
                    row_bytes,
                    &vertical,
                    &mut repeats,
                    #[cfg(target_arch = "x86_64")]
                    avx2,
                );
            }
            row_pointers.clear();
            guards.clear();
        }
    };
    crate::run_stripes(target, rows * stride, &run);
    #[cfg(windows)]
    if reuse {
        let capacity: usize = bands
            .iter_mut()
            .map(|band| {
                let band = band.get_mut().unwrap();
                band.data.capacity() + band.indices.capacity() * size_of::<usize>()
            })
            .sum();
        if capacity <= 34 * 1024 * 1024 {
            let mut cached = SCRATCH.lock().unwrap();
            if cached.is_empty() {
                *cached = bands;
            }
        }
    }
}

#[derive(Default)]
struct Band {
    data: Vec<u8>,
    indices: Vec<usize>,
}

impl Band {
    fn populate(
        &mut self,
        source: View<'_>,
        offset: usize,
        top: usize,
        rows: usize,
        scale: &Reciprocals,
    ) {
        let bytes = scale.values.len() * 4;
        self.data
            .reserve((rows * bytes).saturating_sub(self.data.len()));
        self.indices.clear();
        self.indices.reserve(rows);
        let mut previous = &[][..];
        let mut end = 0;
        #[cfg(target_arch = "x86_64")]
        let mean = x86::Mean::new(2 * scale.radius + 1);
        for y in top..top + rows {
            let row = &source.row(y)[offset..offset + bytes];
            if row != previous {
                let start = end;
                end += bytes;
                if end > self.data.len() {
                    self.data.resize(end, 0);
                }
                across_row(
                    row,
                    &mut self.data[start..end],
                    scale,
                    #[cfg(target_arch = "x86_64")]
                    &mean,
                );
                previous = row;
            }
            self.indices.push(end - bytes);
        }
    }
}

struct Reciprocals {
    values: Vec<u32>,
    radius: usize,
}

impl Reciprocals {
    fn new(length: usize, radius: usize) -> Self {
        let radius = radius.min(length - 1);
        let values = (0..length)
            .map(|i| {
                let count = (i + radius).min(length - 1) - i.saturating_sub(radius) + 1;
                (1u32 << 24).div_ceil(count as u32)
            })
            .collect();
        Self { values, radius }
    }
}

#[inline(always)]
fn expand(p: &[u8]) -> u64 {
    u64::from(p[0]) | (u64::from(p[1]) << 16) | (u64::from(p[2]) << 32) | (u64::from(p[3]) << 48)
}

#[inline(always)]
fn store(p: &mut [u8], value: u64, scale: u32) {
    let avg = |shift: u32| ((((value >> shift) as u32 & 0xffff) * scale) >> 24) as u8;
    p[0] = avg(0);
    p[1] = avg(16);
    p[2] = avg(32);
    p[3] = avg(48);
}

#[inline]
fn across_row(
    src: &[u8],
    dst: &mut [u8],
    scale: &Reciprocals,
    #[cfg(target_arch = "x86_64")] mean: &x86::Mean,
) {
    #[cfg(target_arch = "x86_64")]
    x86::across(src, dst, scale, mean);
    #[cfg(all(target_arch = "aarch64", target_feature = "neon"))]
    unsafe {
        neon::across(src, dst, scale)
    };
    #[cfg(not(any(
        target_arch = "x86_64",
        all(target_arch = "aarch64", target_feature = "neon")
    )))]
    {
        let r = scale.radius;
        let width = src.len() / 4;
        let mut sum = src[..(r + 1) * 4].chunks_exact(4).map(expand).sum();
        for (x, out) in dst.chunks_exact_mut(4).enumerate() {
            store(out, sum, scale.values[x]);
            if x + r + 1 < width {
                sum += expand(&src[(x + r + 1) * 4..][..4]);
            }
            if x >= r {
                sum -= expand(&src[(x - r) * 4..][..4]);
            }
        }
    }
}

fn down_rows<'a>(
    source: impl Fn(usize) -> &'a [u8],
    source_top: usize,
    target: &mut [u8],
    top: usize,
    offset: usize,
    stride: usize,
    bytes: usize,
    scale: &Reciprocals,
    repeats: &mut Vec<bool>,
    #[cfg(target_arch = "x86_64")] avx2: bool,
) {
    let r = scale.radius;
    let height = scale.values.len();
    // Keep the running sums and the three hot row segments in L1.
    #[cfg(target_arch = "x86_64")]
    const TILE: usize = 1024 * 4;
    #[cfg(not(target_arch = "x86_64"))]
    const TILE: usize = 256 * 4;
    let rows = target.len() / stride;
    #[cfg(target_arch = "x86_64")]
    let mean = x86::Mean::new(2 * r + 1);
    // Consecutive rows with the same window sum can be copied across the full
    // stripe once. Handle the narrower repeats inside each tile separately.
    repeats.clear();
    repeats.extend((top..top + rows).map(|y| {
        y > top
            && y > r
            && y + r < height
            && scale.values[y] == scale.values[y - 1]
            && source(y + r - source_top).as_ptr() == source(y - r - 1 - source_top).as_ptr()
    }));
    // An identical window on both sides of a row needs neither an output
    // nor a sum update. A single sentinel covers the final row of each band.
    repeats.push(false);
    for left in (0..bytes).step_by(TILE) {
        let span = TILE.min(bytes - left);
        let mut sums = [0u64; TILE / 4];
        let sums = &mut sums[..span / 4];
        let row = |y: usize| &source(y - source_top)[left..left + span];
        for y in top.saturating_sub(r)..=(top + r).min(height - 1) {
            for (sum, input) in sums.iter_mut().zip(row(y).chunks_exact(4)) {
                *sum += expand(input);
            }
        }
        let mut previous: &[u8] = &[];
        let mut reusable = false;
        for (index, (out, pair)) in target
            .chunks_exact_mut(stride)
            .zip(repeats.windows(2))
            .enumerate()
        {
            let repeat = pair[0];
            if repeat && pair[1] {
                continue;
            }
            let y = top + index;
            let factor = scale.values[y];
            let start = offset + left;
            let outputs = &mut out[start..start + span];
            let add = (y + 1 < top + rows && y + r + 1 < height).then(|| row(y + r + 1));
            let remove = (y + 1 < top + rows && y >= r).then(|| row(y - r));
            let unchanged = pair[1]
                || matches!((add, remove), (Some(a), Some(b)) if a.as_ptr() == b.as_ptr() || a == b);
            if unchanged && repeat {
                continue;
            }
            if unchanged && reusable {
                outputs.copy_from_slice(previous);
                previous = outputs;
                continue;
            }
            if let (Some(add), Some(remove)) = (add, remove) {
                #[cfg(target_arch = "x86_64")]
                let done = if avx2 {
                    // The CPU and OS support AVX2 state for this thread.
                    unsafe { x86::vertical_row_avx2(sums, outputs, add, remove, &mean) }
                } else {
                    x86::vertical_row(sums, outputs, add, remove, &mean)
                };
                #[cfg(all(target_arch = "aarch64", target_feature = "neon"))]
                let done = unsafe { neon::vertical_row_neon(sums, outputs, add, remove, factor) };
                #[cfg(not(any(
                    target_arch = "x86_64",
                    all(target_arch = "aarch64", target_feature = "neon")
                )))]
                let done = 0;
                for (((out, sum), add), remove) in outputs[done * 4..]
                    .chunks_exact_mut(4)
                    .zip(&mut sums[done..])
                    .zip(add[done * 4..].chunks_exact(4))
                    .zip(remove[done * 4..].chunks_exact(4))
                {
                    store(out, *sum, factor);
                    *sum += expand(add);
                    *sum -= expand(remove);
                }
            } else {
                for (out, &sum) in outputs.chunks_exact_mut(4).zip(sums.iter()) {
                    store(out, sum, factor);
                }
                if let Some(add) = add {
                    for (sum, pixel) in sums.iter_mut().zip(add.chunks_exact(4)) {
                        *sum += expand(pixel);
                    }
                }
                if let Some(remove) = remove {
                    for (sum, pixel) in sums.iter_mut().zip(remove.chunks_exact(4)) {
                        *sum -= expand(pixel);
                    }
                }
            }
            reusable = unchanged; // The next window has the same width.
            previous = outputs;
        }
    }
    for (row, _) in repeats.iter().enumerate().filter(|&(_, repeat)| *repeat) {
        let dest = row * stride + offset;
        target.copy_within(dest - stride..dest - stride + bytes, dest);
    }
}
