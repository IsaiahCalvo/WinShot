use super::{Reciprocals, expand, store};
use std::arch::aarch64::*;

#[inline]
#[target_feature(enable = "neon")]
fn average(sum: uint16x8_t, scale: uint32x4_t) -> uint16x8_t {
    let low = vmulq_u32(vmovl_u16(vget_low_u16(sum)), scale);
    let high = vmulq_u32(vmovl_u16(vget_high_u16(sum)), scale);
    vcombine_u16(
        vmovn_u32(vshrq_n_u32::<24>(low)),
        vmovn_u32(vshrq_n_u32::<24>(high)),
    )
}

#[target_feature(enable = "neon")]
pub(super) fn across(src: &[u8], dst: &mut [u8], scale: &Reciprocals) {
    let r = scale.radius;
    let width = src.len() / 4;
    if r == 0 {
        dst.copy_from_slice(src);
        return;
    }
    let mut sum = src[..(r + 1) * 4].chunks_exact(4).map(expand).sum::<u64>();
    let scalar = |x: usize, sum: &mut u64, dst: &mut [u8]| {
        store(&mut dst[x * 4..][..4], *sum, scale.values[x]);
        if x + r + 1 < width {
            *sum += expand(&src[(x + r + 1) * 4..][..4]);
        }
        if x >= r {
            *sum -= expand(&src[(x - r) * 4..][..4]);
        }
    };
    for x in 0..r {
        scalar(x, &mut sum, dst);
    }
    let mut x = r;
    // Both halves hold the four channels of the current window, followed
    // by the exclusive prefix of the two adjacent add/remove deltas.
    let zero = vdupq_n_u16(0);
    let mut running = vreinterpretq_u16_u64(vdupq_n_u64(sum));
    if width > 2 * r + 2 {
        let reciprocal = vdupq_n_u32(scale.values[r]);
        while x + r + 2 < width {
            // The loop bounds guarantee both 8-byte loads and the store.
            unsafe {
                let add = src.as_ptr().add(4 * (x + r + 1));
                let remove = src.as_ptr().add(4 * (x - r));
                let out = dst.as_mut_ptr().add(4 * x);
                // When eight entering pixels equal their leaving partners,
                // all eight windows have the same sum.
                if x + r + 8 < width {
                    let first = veorq_u8(vld1q_u8(add), vld1q_u8(remove));
                    let second = veorq_u8(vld1q_u8(add.add(16)), vld1q_u8(remove.add(16)));
                    if vmaxvq_u8(vorrq_u8(first, second)) == 0 {
                        let pixel = vmovn_u16(average(running, reciprocal));
                        let block = vcombine_u8(pixel, pixel);
                        vst1q_u8(out, block);
                        vst1q_u8(out.add(16), block);
                        x += 8;
                        continue;
                    }
                }
                let add = vmovl_u8(vld1_u8(add));
                let remove = vmovl_u8(vld1_u8(remove));
                let delta = vsubq_u16(add, remove);
                let pair = vaddq_u16(running, vextq_u16::<4>(zero, delta));
                vst1_u8(out, vmovn_u16(average(pair, reciprocal)));
                let end = vget_high_u16(vaddq_u16(pair, delta));
                running = vcombine_u16(end, end);
            }
            x += 2;
        }
        sum = vgetq_lane_u64::<0>(vreinterpretq_u64_u16(running));
    }
    for x in x..width {
        scalar(x, &mut sum, dst);
    }
}

#[target_feature(enable = "neon")]
pub(super) fn vertical_row_neon(
    sums: &mut [u64],
    output: &mut [u8],
    add: &[u8],
    remove: &[u8],
    factor: u32,
) -> usize {
    let (sums, _) = sums.as_chunks_mut::<4>();
    let (output, _) = output.as_chunks_mut::<16>();
    let (add, _) = add.as_chunks::<16>();
    let (remove, _) = remove.as_chunks::<16>();
    let factor = vdupq_n_u32(factor);
    for (((sum, output), add), remove) in sums.iter_mut().zip(output).zip(add).zip(remove) {
        // The fixed-size arrays cover the unaligned vector accesses.
        unsafe {
            let p = sum.as_mut_ptr().cast::<u16>();
            let low = vld1q_u16(p);
            let high = vld1q_u16(p.add(8));
            vst1q_u8(
                output.as_mut_ptr(),
                vcombine_u8(
                    vmovn_u16(average(low, factor)),
                    vmovn_u16(average(high, factor)),
                ),
            );
            let a = vld1q_u8(add.as_ptr());
            let b = vld1q_u8(remove.as_ptr());
            vst1q_u16(p, vaddq_u16(low, vsubl_u8(vget_low_u8(a), vget_low_u8(b))));
            vst1q_u16(
                p.add(8),
                vaddq_u16(high, vsubl_u8(vget_high_u8(a), vget_high_u8(b))),
            );
        }
    }
    sums.len() * 4
}
