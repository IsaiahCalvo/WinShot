use std::mem::MaybeUninit;

#[cfg(target_arch = "x86_64")]
#[path = "fast_blur_x86.rs"]
mod x86;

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
    let mut scratch = Vec::with_capacity(width * height * 4);
    let offset = x * 4;
    let horizontal = Reciprocals::new(width, radius);
    let vertical = Reciprocals::new(height, radius);
    let source = View {
        data: image,
        stride,
    };
    let pending = &mut scratch.spare_capacity_mut()[..row_bytes * height];
    let populate = |part: &mut [MaybeUninit<u8>], first_row| {
        let mut row = vec![0; row_bytes];
        let mut previous: &[u8] = &[];
        for (y, dst) in part.chunks_exact_mut(row_bytes).enumerate() {
            let src = &source.row(first_row + y)[offset..offset + row_bytes];
            if src != previous {
                across_row(src, &mut row, &horizontal);
                previous = src;
            }
            dst.write_copy_of_slice(&row);
        }
    };
    std::thread::scope(|scope| {
        let (first, rest) = pending.split_at_mut(rows * row_bytes);
        for (i, part) in rest.chunks_mut(rows * row_bytes).enumerate() {
            let populate = &populate;
            scope.spawn(move || populate(part, top + (i + 1) * rows));
        }
        populate(first, top);
    });
    // Each part writes its entire slice, and the scope joins all parts here.
    #[allow(unsafe_code)]
    unsafe {
        scratch.set_len(row_bytes * height)
    };

    for pass in 0..passes {
        let source = View {
            data: image,
            stride,
        };
        let scratch = &mut scratch;
        if pass == 0 {
            // The first horizontal pass initialized the workspace above.
        } else if workers == 1 {
            across_rows(source, scratch, offset, top, row_bytes, &horizontal);
        } else {
            std::thread::scope(|scope| {
                let (first, rest) = scratch.split_at_mut(rows * row_bytes);
                for (i, part) in rest.chunks_mut(rows * row_bytes).enumerate() {
                    let scale = &horizontal;
                    scope.spawn(move || {
                        across_rows(source, part, offset, top + (i + 1) * rows, row_bytes, scale)
                    });
                }
                across_rows(source, first, offset, top, row_bytes, &horizontal);
            });
        }
        let target = &mut image[top * stride..(top + height) * stride];
        if workers == 1 {
            down_rows(scratch, target, 0, offset, stride, row_bytes, &vertical);
        } else {
            let scratch: &[u8] = scratch;
            std::thread::scope(|scope| {
                let (first, rest) = target.split_at_mut(rows * stride);
                for (i, part) in rest.chunks_mut(rows * stride).enumerate() {
                    let scale = &vertical;
                    scope.spawn(move || {
                        down_rows(
                            scratch,
                            part,
                            (i + 1) * rows,
                            offset,
                            stride,
                            row_bytes,
                            scale,
                        )
                    });
                }
                down_rows(scratch, first, 0, offset, stride, row_bytes, &vertical);
            });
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

fn across_rows(
    source: View<'_>,
    target: &mut [u8],
    offset: usize,
    top: usize,
    bytes: usize,
    scale: &Reciprocals,
) {
    let mut previous_input: &[u8] = &[];
    let mut remaining = target;
    let mut previous_output: &[u8] = &[];
    for y in top..top + remaining.len() / bytes {
        let (dst, tail) = remaining.split_at_mut(bytes);
        remaining = tail;
        let src = &source.row(y)[offset..offset + bytes];
        if src == previous_input {
            dst.copy_from_slice(previous_output);
            previous_output = dst;
            continue;
        }
        previous_input = src;
        across_row(src, dst, scale);
        previous_output = dst;
    }
}

#[inline]
fn across_row(src: &[u8], dst: &mut [u8], scale: &Reciprocals) {
    #[cfg(target_arch = "x86_64")]
    x86::across(src, dst, scale);
    #[cfg(not(target_arch = "x86_64"))]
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

fn down_rows(
    source: &[u8],
    target: &mut [u8],
    top: usize,
    offset: usize,
    stride: usize,
    bytes: usize,
    scale: &Reciprocals,
) {
    let r = scale.radius;
    let height = scale.values.len();
    // Keep the running sums and the three hot row segments in L1.
    const TILE: usize = 256 * 4;
    let rows = target.len() / stride;
    for left in (0..bytes).step_by(TILE) {
        let span = TILE.min(bytes - left);
        let mut sums = [0u64; TILE / 4];
        let sums = &mut sums[..span / 4];
        let row = |y| &source[y * bytes + left..y * bytes + left + span];
        for y in top.saturating_sub(r)..=(top + r).min(height - 1) {
            for (sum, input) in sums.iter_mut().zip(row(y).chunks_exact(4)) {
                *sum += expand(input);
            }
        }
        let mut remaining = &mut *target;
        let mut previous: &[u8] = &[];
        let mut reusable = false;
        for y in top..top + rows {
            let factor = scale.values[y];
            let (out, tail) = remaining.split_at_mut(stride);
            remaining = tail;
            let start = offset + left;
            let outputs = &mut out[start..start + span];
            let add = (y + r + 1 < height).then(|| row(y + r + 1));
            let remove = (y >= r).then(|| row(y - r));
            let unchanged = matches!((add, remove), (Some(a), Some(b)) if a == b);
            if unchanged && reusable {
                outputs.copy_from_slice(previous);
                previous = outputs;
                continue;
            }
            if let (Some(add), Some(remove)) = (add, remove) {
                #[cfg(target_arch = "x86_64")]
                let done = x86::vertical_row(sums, outputs, add, remove, 2 * r + 1);
                #[cfg(not(target_arch = "x86_64"))]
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
}
