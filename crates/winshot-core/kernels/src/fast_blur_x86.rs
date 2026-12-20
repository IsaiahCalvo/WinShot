use safe_arch::{
    add_i16_m128i, cmp_gt_mask_i16_m128i, m128i, mul_i16_keep_low_m128i, mul_u16_keep_high_m128i,
    pack_i16_to_u8_m128i, set_splat_i16_m128i, shr_all_u16_m128i, sub_i16_m128i,
    unpack_high_i64_m128i, unpack_low_i8_m128i, unpack_low_i64_m128i, zeroed_m128i,
};

use super::{Reciprocals, expand, store};

#[inline(always)]
fn load_pair(pair: &[u8; 8]) -> m128i {
    unpack_low_i8_m128i(m128i::from([u64::from_le_bytes(*pair), 0]), zeroed_m128i())
}

pub(super) struct Mean {
    count: m128i,
    inverse: m128i,
    identity: bool,
    shift_or_remainder: m128i,
    exact: bool,
}

impl Mean {
    pub(super) fn new(count: usize) -> Self {
        let shift = count.ilog2();
        let scale = 1usize << (16 + shift);
        let inverse = scale.div_ceil(count);
        // Keep only the high half of the product, then shift away its
        // fractional bits. This reciprocal is exact when its maximum
        // error cannot carry a remainder of count-1 into the quotient.
        let exact = inverse < 65536 && 255 * count * (inverse * count - scale) < scale;
        Self {
            identity: count == 1,
            count: set_splat_i16_m128i(count as i16),
            inverse: set_splat_i16_m128i(if exact { inverse } else { 65536 / count } as i16),
            shift_or_remainder: if exact {
                m128i::from([u64::from(shift), 0])
            } else {
                set_splat_i16_m128i((count - 1) as i16)
            },
            exact,
        }
    }

    #[inline(always)]
    fn pixels(&self, sum: m128i) -> [u8; 8] {
        let quotient = mul_u16_keep_high_m128i(sum, self.inverse);
        let average = if self.identity {
            sum
        } else if self.exact {
            shr_all_u16_m128i(quotient, self.shift_or_remainder)
        } else {
            let remaining = sub_i16_m128i(sum, mul_i16_keep_low_m128i(quotient, self.count));
            let correction = cmp_gt_mask_i16_m128i(remaining, self.shift_or_remainder);
            sub_i16_m128i(quotient, correction)
        };
        let packed: [u64; 2] = pack_i16_to_u8_m128i(average, zeroed_m128i()).into();
        packed[0].to_le_bytes()
    }
}

pub(super) fn across(src: &[u8], dst: &mut [u8], scale: &Reciprocals, mean: &Mean) {
    let r = scale.radius;
    let width = src.len() / 4;
    let mut sum = src[..(r + 1) * 4].chunks_exact(4).map(expand).sum();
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
    if r != 0 && x + r + 2 < width {
        let mut running = m128i::from([sum; 2]);
        let pairs = (width - 2 * r - 1) / 2;
        let (adds, _) = src[4 * (2 * r + 1)..].as_chunks::<8>();
        let (removes, _) = src.as_chunks::<8>();
        const BLOCK: usize = 128;
        let (add_blocks, _) = src[4 * (2 * r + 1)..].as_chunks::<BLOCK>();
        let (remove_blocks, _) = src.as_chunks::<BLOCK>();
        let (output_blocks, _) = dst[4 * x..].as_chunks_mut::<BLOCK>();
        let blocks = pairs / (BLOCK / 8);
        for ((target, add), remove) in output_blocks
            .iter_mut()
            .zip(add_blocks)
            .zip(remove_blocks)
            .take(blocks)
        {
            let (target, _) = target.as_chunks_mut::<8>();
            if add == remove {
                target.fill(mean.pixels(running));
                continue;
            }
            let (add, _) = add.as_chunks::<8>();
            let (remove, _) = remove.as_chunks::<8>();
            for ((out, add), remove) in target.iter_mut().zip(add).zip(remove) {
                let delta = sub_i16_m128i(load_pair(add), load_pair(remove));
                let pair = add_i16_m128i(running, unpack_low_i64_m128i(zeroed_m128i(), delta));
                *out = mean.pixels(pair);
                let next = add_i16_m128i(pair, delta);
                running = unpack_high_i64_m128i(next, next);
            }
        }
        let done = blocks * (BLOCK / 8);
        let (outputs, _) = dst[4 * x..].as_chunks_mut::<8>();
        for ((target, add), remove) in outputs[done..]
            .iter_mut()
            .zip(&adds[done..])
            .zip(&removes[done..])
            .take(pairs - done)
        {
            let delta = sub_i16_m128i(load_pair(add), load_pair(remove));
            let pair = add_i16_m128i(running, unpack_low_i64_m128i(zeroed_m128i(), delta));
            *target = mean.pixels(pair);
            let next = add_i16_m128i(pair, delta);
            running = unpack_high_i64_m128i(next, next);
        }
        sum = <[u64; 2]>::from(running)[0];
        x += 2 * pairs;
    }
    for x in x..width {
        scalar(x, &mut sum, dst);
    }
}

pub(super) fn vertical_row(
    sums: &mut [u64],
    output: &mut [u8],
    add: &[u8],
    remove: &[u8],
    mean: &Mean,
) -> usize {
    let (sums, _) = sums.as_chunks_mut::<2>();
    let (outputs, _) = output.as_chunks_mut::<8>();
    let (adds, _) = add.as_chunks::<8>();
    let (removes, _) = remove.as_chunks::<8>();
    for (((sum, target), add), remove) in sums.iter_mut().zip(outputs).zip(adds).zip(removes) {
        let value = m128i::from(*sum);
        *target = mean.pixels(value);
        *sum = add_i16_m128i(value, sub_i16_m128i(load_pair(add), load_pair(remove))).into();
    }
    sums.len() * 2
}

/// Process eight BGRA pixels per iteration. The caller checks AVX2 once per band.
#[target_feature(enable = "avx2")]
pub(super) fn vertical_row_avx2(
    sums: &mut [u64],
    output: &mut [u8],
    add: &[u8],
    remove: &[u8],
    mean: &Mean,
) -> usize {
    use std::arch::x86_64::*;
    let (sums, _) = sums.as_chunks_mut::<8>();
    let (outputs, _) = output.as_chunks_mut::<32>();
    let (adds, _) = add.as_chunks::<32>();
    let (removes, _) = remove.as_chunks::<32>();
    let inverse = _mm256_broadcastsi128_si256(mean.inverse.0);
    let count = _mm256_broadcastsi128_si256(mean.count.0);
    let remainder = _mm256_broadcastsi128_si256(mean.shift_or_remainder.0);
    let update = |sum: &mut [u64; 4], add: &[u8; 16], remove: &[u8; 16]| {
        // Unaligned loads and stores each fit within their fixed-size array.
        unsafe {
            let value = _mm256_loadu_si256(sum.as_ptr().cast());
            let a = _mm256_cvtepu8_epi16(_mm_loadu_si128(add.as_ptr().cast()));
            let b = _mm256_cvtepu8_epi16(_mm_loadu_si128(remove.as_ptr().cast()));
            _mm256_storeu_si256(
                sum.as_mut_ptr().cast(),
                _mm256_add_epi16(value, _mm256_sub_epi16(a, b)),
            );
            if mean.identity {
                return value;
            }
            let quotient = _mm256_mulhi_epu16(value, inverse);
            if mean.exact {
                _mm256_srl_epi16(quotient, mean.shift_or_remainder.0)
            } else {
                let left = _mm256_sub_epi16(value, _mm256_mullo_epi16(quotient, count));
                _mm256_sub_epi16(quotient, _mm256_cmpgt_epi16(left, remainder))
            }
        }
    };
    for (((sum, target), add), remove) in sums.iter_mut().zip(outputs).zip(adds).zip(removes) {
        let ([first, last], []) = sum.as_chunks_mut::<4>() else {
            unreachable!()
        };
        let ([a0, a1], []) = add.as_chunks::<16>() else {
            unreachable!()
        };
        let ([b0, b1], []) = remove.as_chunks::<16>() else {
            unreachable!()
        };
        let packed = _mm256_packus_epi16(update(first, a0, b0), update(last, a1, b1));
        let ordered = _mm256_permute4x64_epi64::<0xd8>(packed);
        // The output contains exactly 32 bytes.
        unsafe { _mm256_storeu_si256(target.as_mut_ptr().cast(), ordered) };
    }
    sums.len() * 8
}
