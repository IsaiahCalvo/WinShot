//! Fixed-size inner loops live in the speed-optimized kernels crate. Keep
//! every displacement in the coarse pass: a one-line peak can vanish if
//! offsets, rather than the lines used to evaluate them, are decimated.
pub const LANES: usize = 5;
const WIDTH: usize = 32;
pub const SAMPLES: usize = WIDTH * LANES;

#[derive(Clone, Copy, Default)]
pub struct Strip {
    pub hash: u32,
    pub mean: f32,
    pub energy: f32,
    pub texture: f32,
}
pub type Row = [Strip; LANES];

/// Ask the CPU for the next sampled runs while it computes this row.
/// Retina rows are far enough apart to defeat sequential prefetching.
#[cfg(target_arch = "aarch64")]
#[inline(never)]
pub fn prefetch_wide(pixels: &[[u8; 4]], starts: &[[usize; 4]; LANES]) {
    for &x in starts.as_flattened() {
        let pixel = &pixels[x];
        // SAFETY: PRFM only hints a load from an in-bounds, live pixel.
        unsafe {
            std::arch::asm!("prfm pldl1keep, [{p}]", p = in(reg) pixel,
                options(nostack, readonly, preserves_flags));
        }
    }
}

/// Wide viewports use a handful of short contiguous runs per lane. This
/// keeps the working set to about 20 cache lines per row on a 4K screen.
#[inline(never)]
pub fn wide_signature(
    pixels: &[[u8; 4]],
    starts: &[[usize; 4]; LANES],
    prior: &mut [u8; SAMPLES],
) -> Row {
    let mut row = Row::default();
    for s in 0..LANES {
        let mut hash = [2166136261u32; 8];
        let mut luma = [0u8; WIDTH];
        for (block, &start) in starts[s].iter().enumerate() {
            let run = &pixels[start..][..8];
            for i in 0..8 {
                let p = run[i];
                hash[i] = (hash[i] ^ u32::from_le_bytes(p)).wrapping_mul(16777619);
                luma[block * 8 + i] =
                    ((77 * u32::from(p[2]) + 151 * u32::from(p[1]) + 28 * u32::from(p[0])) >> 8)
                        as u8;
            }
        }
        let hash = hash.into_iter().fold(0u32, |acc, h| acc.rotate_left(5) ^ h);
        row[s] = summarize(hash, luma, &mut prior[s * WIDTH..][..WIDTH]);
    }
    row
}

/// Gather each pixel once. Gradients along and across motion suppress
/// +/-3 levels of compositor noise before summation.
#[inline(never)]
pub fn signature(pixels: &[[u8; 4]], indices: &[usize; SAMPLES], prior: &mut [u8; SAMPLES]) -> Row {
    let mut row = Row::default();
    for (s, strip) in row.iter_mut().enumerate() {
        let mut hash = 2166136261u32;
        let mut luma = [0u8; WIDTH];
        for (i, v) in luma.iter_mut().enumerate() {
            let p = pixels[indices[s * WIDTH + i]];
            hash = (hash ^ u32::from_le_bytes(p)).wrapping_mul(16777619);
            *v = ((77 * u32::from(p[2]) + 151 * u32::from(p[1]) + 28 * u32::from(p[0])) >> 8) as u8;
        }
        *strip = summarize(hash, luma, &mut prior[s * WIDTH..][..WIDTH]);
    }
    row
}

#[inline(always)]
fn summarize(hash: u32, luma: [u8; WIDTH], last: &mut [u8]) -> Strip {
    let (mut sum, mut energy, mut texture) = (0u32, 0u32, 0u32);
    for i in 0..WIDTH {
        sum += u32::from(luma[i]);
        energy += u32::from(luma[i].abs_diff(last[i]).saturating_sub(6));
        texture += u32::from(luma[i].abs_diff(luma[(i + 1) % WIDTH]).saturating_sub(6));
    }
    last.copy_from_slice(&luma);
    Strip {
        hash,
        mean: sum as f32 / WIDTH as f32,
        energy: energy as f32 / WIDTH as f32,
        texture: texture as f32 / WIDTH as f32,
    }
}

// Compare the most active lane on a sparse grid. Stop early on unrelated
// windows, but allow local animations. Leave all surviving peaks for the
// full resolution test, including competitors far from the last viewport.
#[inline(never)]
pub fn candidates(canvas: &[Row], frame: &[Row], lane: usize, minimum: usize, out: &mut Vec<i32>) {
    out.clear();
    for pos in -((frame.len() - minimum) as i32)..=(canvas.len() - minimum) as i32 {
        let a = &canvas[pos.max(0) as usize..];
        let b = &frame[(-pos).max(0) as usize..];
        let len = a.len().min(b.len());
        let step = (len - 1).div_ceil(40);
        let mut bad = 0;
        let mut useful = 0;
        for i in (1..len).step_by(step) {
            let x = a[i][lane];
            let y = b[i][lane];
            if (x.mean - y.mean).abs() > 8.
                || (x.energy - y.energy).abs() > 12.
                || (x.texture - y.texture).abs() > 12.
            {
                bad += 1;
                if bad > 5 {
                    break;
                }
            }
            useful += usize::from(x.energy > 1. || y.energy > 1.);
        }
        if bad <= 5 && (useful > 0 || step > 1) {
            out.push(pos);
        }
    }
}
