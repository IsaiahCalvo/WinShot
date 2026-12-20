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

struct Mean {
    count: m128i,
    inverse: m128i,
    shift_or_remainder: m128i,
    exact: bool,
}

impl Mean {
    fn new(count: usize) -> Self {
        let shift = count.ilog2();
        let scale = 1usize << (16 + shift);
        let inverse = scale.div_ceil(count);
        // Keep only the high half of the product, then shift away its
        // fractional bits. This reciprocal is exact when its maximum
        // error cannot carry a remainder of count-1 into the quotient.
        let exact = inverse < 65536 && 255 * count * (inverse * count - scale) < scale;
        Self {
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
        let average = if self.exact {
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

pub(super) fn across(src: &[u8], dst: &mut [u8], scale: &Reciprocals) {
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
        let mean = Mean::new(2 * r + 1);
        let mut running = m128i::from([sum; 2]);
        let pairs = (width - 2 * r - 1) / 2;
        let (adds, _) = src[4 * (2 * r + 1)..].as_chunks::<8>();
        let (removes, _) = src.as_chunks::<8>();
        let (outputs, _) = dst[4 * x..].as_chunks_mut::<8>();
        for ((target, add), remove) in outputs.iter_mut().zip(adds).zip(removes).take(pairs) {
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
    count: usize,
) -> usize {
    let mean = Mean::new(count);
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
