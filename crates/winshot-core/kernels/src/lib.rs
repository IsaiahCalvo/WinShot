mod blur;
mod png;
mod resize;
pub mod scroll;

pub use blur::blur;
pub use png::{read_project_png, swap_red_blue_in_place, write_png};
pub use resize::resize_bilinear;

/// Count matching pixels in the caller's bounded row slice.
#[cfg(target_arch = "x86_64")]
pub fn pixel_run(row: &[[u8; 4]], pixel: [u8; 4]) -> usize {
    use std::arch::x86_64::*;
    // SSE2 is available on x86-64. Every vector load reads one complete group.
    unsafe {
        let pattern = _mm_set1_epi32(i32::from_ne_bytes(pixel));
        let (blocks, _) = row.as_chunks::<16>();
        let mut matched = 0;
        for block in blocks {
            let start = block.as_ptr().cast::<__m128i>();
            let equal = |index| _mm_cmpeq_epi32(_mm_loadu_si128(start.add(index)), pattern);
            let pairs = _mm_and_si128(equal(0), equal(1));
            let ends = _mm_and_si128(equal(2), equal(3));
            if _mm_movemask_ps(_mm_castsi128_ps(_mm_and_si128(pairs, ends))) != 15 {
                break;
            }
            matched += block.len();
        }
        let row = &row[matched..];
        let (groups, tail) = row.as_chunks::<4>();
        for (index, group) in groups.iter().enumerate() {
            let group = _mm_loadu_si128(group.as_ptr().cast());
            let mask = _mm_movemask_ps(_mm_castsi128_ps(_mm_cmpeq_epi32(group, pattern)));
            if mask != 15 {
                return matched + index * 4 + (!mask).trailing_zeros() as usize;
            }
        }
        matched + groups.len() * 4 + tail.iter().take_while(|p| **p == pixel).count()
    }
}

/// Count matching pixels in the caller's bounded row slice.
#[cfg(all(target_arch = "aarch64", target_feature = "neon"))]
pub fn pixel_run(row: &[[u8; 4]], pixel: [u8; 4]) -> usize {
    use std::arch::aarch64::{vandq_u32, vceqq_u32, vdupq_n_u32, vld1q_u32, vminvq_u32};

    // The target enables NEON. Each group holds two full vectors, and NEON loads allow unaligned addresses.
    unsafe {
        let pattern = vdupq_n_u32(u32::from_ne_bytes(pixel));
        let (groups, tail) = row.as_chunks::<8>();
        for (index, group) in groups.iter().enumerate() {
            let start = group.as_ptr().cast::<u32>();
            let first = vceqq_u32(vld1q_u32(start), pattern);
            let second = vceqq_u32(vld1q_u32(start.add(4)), pattern);
            if vminvq_u32(vandq_u32(first, second)) == 0 {
                return index * 8 + group.iter().take_while(|p| **p == pixel).count();
            }
        }
        groups.len() * 8 + tail.iter().take_while(|p| **p == pixel).count()
    }
}

#[inline(never)]
fn run_byte_stripes(
    target: &mut [std::mem::MaybeUninit<u8>],
    stripe: usize,
    run: &(dyn Fn(&mut [std::mem::MaybeUninit<u8>], usize) + Sync),
) {
    if target.len() <= stripe {
        run(target, 0);
        return;
    }
    std::thread::scope(|scope| {
        let (first, rest) = target.split_at_mut(stripe);
        for (index, part) in rest.chunks_mut(stripe).enumerate() {
            scope.spawn(move || run(part, index + 1));
        }
        run(first, 0);
    });
}

pub fn run_stripes(target: &mut [u8], stripe: usize, run: &(dyn Fn(&mut [u8], usize) + Sync)) {
    // MaybeUninit has the same layout as u8, and the callback only views
    // initialized bytes as u8. It cannot leave any bytes uninitialized.
    let target =
        unsafe { std::slice::from_raw_parts_mut(target.as_mut_ptr().cast(), target.len()) };
    run_byte_stripes(target, stripe, &|part, index| {
        let bytes = unsafe { std::slice::from_raw_parts_mut(part.as_mut_ptr().cast(), part.len()) };
        run(bytes, index);
    });
}

/// Commit and copy large pixel buffers in bands so one thread doesn't take
/// all of the destination page faults.
#[cfg(any(windows, all(target_os = "macos", target_arch = "aarch64")))]
pub fn clone_pixels(source: &[u8], workers: usize) -> Vec<u8> {
    if workers <= 1 {
        return source.to_vec();
    }
    let size = source.len();
    let page = if cfg!(target_os = "macos") { 16384 } else { 4096 };
    let band = size.div_ceil(workers).next_multiple_of(page);
    let mut copy = Vec::with_capacity(size);
    run_byte_stripes(
        &mut copy.spare_capacity_mut()[..size],
        band,
        &|part, index| {
            let start = index * band;
            part.write_copy_of_slice(&source[start..start + part.len()]);
        },
    );
    // Each band initializes its entire destination before the workers join.
    unsafe { copy.set_len(size) };
    copy
}
