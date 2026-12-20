/// Decode the plain RGBA layout used by our project writer. Other PNG layouts
/// use the general decoder, including interlaced images and other filters.
pub fn read_project_png(png: &[u8], width: usize, height: usize) -> Option<Vec<u8>> {
    let stride = width.checked_mul(4)?.checked_add(1)?;
    let length = stride.checked_mul(height)?;
    let header = png.get(..33)?;
    if &header[..16] != b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR"
        || header[24..29] != [8, 6, 0, 0, 0]
        || crc32fast::hash(&header[12..29]).to_be_bytes() != header[29..33]
    {
        return None;
    }
    let mut compressed = &png[33..];
    // Inflate straight into a full deflate history so there is no streaming
    // buffer copy or per-scanline call into the inflater.
    let mut data = Vec::new();
    let mut written = 0;
    let mut decoder = fdeflate::Decompressor::new();
    loop {
        let size = u32::from_be_bytes(compressed.get(..4)?.try_into().ok()?) as usize;
        let end = size.checked_add(8)?;
        let chunk = compressed.get(4..end)?;
        let crc = compressed.get(end..end.checked_add(4)?)?;
        if crc32fast::hash(chunk).to_be_bytes() != crc {
            return None;
        }
        match &chunk[..4] {
            b"IEND" if size == 0 && written == length && decoder.is_done() => break,
            b"IDAT" => {
                if data.is_empty() {
                    data = vec![0; length];
                }
                let (consumed, count) =
                    decoder.read(&chunk[4..], &mut data, written, false).ok()?;
                if consumed != size {
                    return None;
                }
                written += count;
            }
            _ => return None,
        }
        compressed = &compressed[end + 4..];
    }
    let row_bytes = stride - 1;
    let mut previous_filter = u8::MAX;
    let mut previous = Vec::new();
    #[cfg(target_arch = "x86_64")]
    let avx2 = std::arch::is_x86_feature_detected!("avx2");
    for y in 0..height {
        let from = y * stride;
        let to = y * row_bytes;
        let filter = data[from];
        let end = from + stride;
        if filter > 2 {
            return None;
        }
        #[cfg(target_arch = "x86_64")]
        if filter == 2 && y != 0 && avx2 {
            // The prior decoded row is disjoint. Each delta block is read
            // before compaction overwrites any bytes in it.
            unsafe { undo_up(&mut data, from + 1, to, row_bytes) };
            previous_filter = 2;
            continue;
        }
        let delta = &data[from + 1..end];
        let zero_up = filter == 2 && y != 0 && is_zero(delta);
        if zero_up || (filter < 2 && filter == previous_filter && delta == previous) {
            data.copy_within(to - row_bytes..to, to);
        } else {
            previous.clear();
            previous.extend_from_slice(delta);
            let (decoded, tail) = data.split_at_mut(to);
            let output = &mut tail[..row_bytes];
            match filter {
                0 => swap_red_blue(&previous, output),
                1 => undo_sub(&previous, output),
                2 => {
                    swap_red_blue(&previous, output);
                    if y != 0 {
                        let prior = &decoded[to - row_bytes..];
                        for (out, &base) in output.iter_mut().zip(prior) {
                            *out = out.wrapping_add(base);
                        }
                    }
                }
                _ => unreachable!(),
            }
        }
        previous_filter = filter;
    }
    data.truncate(height * row_bytes);
    Some(data)
}

fn is_zero(row: &[u8]) -> bool {
    #[cfg(all(target_arch = "aarch64", target_feature = "neon"))]
    let row = {
        use std::arch::aarch64::*;

        let (blocks, tail) = row.as_chunks::<128>();
        // Reduce once per block rather than comparing each vector separately.
        for block in blocks {
            // Each load stays inside the block. This build enables NEON.
            let nonzero = unsafe {
                let start = block.as_ptr();
                let pair = |offset| {
                    vorrq_u8(
                        vld1q_u8(start.add(offset)),
                        vld1q_u8(start.add(offset + 16)),
                    )
                };
                vmaxvq_u8(vorrq_u8(
                    vorrq_u8(pair(0), pair(32)),
                    vorrq_u8(pair(64), pair(96)),
                ))
            };
            if nonzero != 0 {
                return false;
            }
        }
        tail
    };
    let (blocks, tail) = row.as_chunks::<64>();
    blocks.iter().all(|block| *block == [0; 64]) && tail.iter().all(|&byte| byte == 0)
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn undo_up(data: &mut [u8], from: usize, to: usize, bytes: usize) {
    use std::arch::x86_64::*;
    let order = _mm256_broadcastsi128_si256(_mm_setr_epi8(
        2, 1, 0, 3, 6, 5, 4, 7, 10, 9, 8, 11, 14, 13, 12, 15,
    ));
    let data = data.as_mut_ptr();
    // Rows fit the inflated buffer. The output starts before its delta
    // bytes, so forward vector loads also work when the two ranges overlap.
    unsafe {
        let delta = data.add(from);
        let output = data.add(to);
        let prior = output.sub(bytes);
        let aligned = bytes / 32 * 32;
        for x in (0..aligned).step_by(32) {
            let rgba = _mm256_loadu_si256(delta.add(x).cast());
            let base = _mm256_loadu_si256(prior.add(x).cast());
            let bgra = _mm256_add_epi8(_mm256_shuffle_epi8(rgba, order), base);
            _mm256_storeu_si256(output.add(x).cast(), bgra);
        }
        for x in (aligned..bytes).step_by(4) {
            let [r, g, b, a] = delta.add(x).cast::<[u8; 4]>().read();
            let base = prior.add(x).cast::<[u8; 4]>().read();
            let samples = [b, g, r, a];
            output.add(x).cast::<[u8; 4]>().write(std::array::from_fn(|i| {
                base[i].wrapping_add(samples[i])
            }));
        }
    }
}

fn undo_sub(source: &[u8], dest: &mut [u8]) {
    let mut previous = [0u8; 4];
    #[cfg(target_arch = "x86_64")]
    let (source, dest) = {
        use safe_arch::{add_i8_m128i, byte_shl_imm_u128_m128i, m128i};
        let (blocks, tail_in) = source.as_chunks::<16>();
        let (out, tail_out) = dest.as_chunks_mut::<16>();
        let mut carry = safe_arch::zeroed_m128i();
        for (&block, out) in blocks.iter().zip(out) {
            let input = m128i::from(block);
            let pairs = add_i8_m128i(input, byte_shl_imm_u128_m128i::<4>(input));
            let rgba = add_i8_m128i(
                carry,
                add_i8_m128i(pairs, byte_shl_imm_u128_m128i::<8>(pairs)),
            );
            carry = safe_arch::shuffle_ai_f32_all_m128i::<255>(rgba);
            *out = swap_four_pixels(rgba.into());
        }
        previous.copy_from_slice(&<[u8; 16]>::from(carry)[..4]);
        (tail_in, tail_out)
    };
    for (pixel, out) in source
        .as_chunks::<4>()
        .0
        .iter()
        .zip(dest.as_chunks_mut::<4>().0)
    {
        for i in 0..4 {
            previous[i] = previous[i].wrapping_add(pixel[i]);
        }
        *out = [previous[2], previous[1], previous[0], previous[3]];
    }
}

pub fn write_png<'a>(
    width: usize,
    height: usize,
    rows: &mut dyn Iterator<Item = &'a [u8]>,
    output: &mut dyn std::io::Write,
) -> std::io::Result<()> {
    use std::io::{self, BufWriter, Write};

    fn chunk(output: &mut dyn Write, kind: &[u8; 4], data: &[u8]) -> io::Result<()> {
        let mut crc = crc32fast::Hasher::new();
        crc.update(kind);
        crc.update(data);
        output.write_all(&(data.len() as u32).to_be_bytes())?;
        output.write_all(kind)?;
        output.write_all(data)?;
        output.write_all(&crc.finalize().to_be_bytes())
    }

    struct Idat<'a>(&'a mut dyn Write);
    impl Write for Idat<'_> {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            chunk(self.0, b"IDAT", data)?;
            Ok(data.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    output.write_all(b"\x89PNG\r\n\x1a\n")?;
    let mut header = [0; 13];
    header[..4].copy_from_slice(&(width as u32).to_be_bytes());
    header[4..8].copy_from_slice(&(height as u32).to_be_bytes());
    header[8..10].copy_from_slice(&[8, 6]); // Eight-bit RGBA.
    chunk(output, b"IHDR", &header)?;
    let row_len = 1 + width * 4;
    let capacity = row_len.saturating_mul(height).clamp(512, 64 * 1024);
    let mut compressor =
        fdeflate::Compressor::new(BufWriter::with_capacity(capacity, Idat(output)))?;
    let mut row = vec![0; row_len];
    let mut previous = &[][..];
    for source in rows {
        if source.len() != width * 4 {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        // fdeflate codes zero runs and small signed residuals compactly.
        if source == previous {
            row[0] = 2;
            row[1..].fill(0);
        } else if !previous.is_empty() && prefer_up(source, previous) {
            row[0] = 2;
            delta_rgba(source, previous, &mut row[1..]);
        } else {
            row[0] = 1;
            let (first, rest) = row[1..].split_at_mut(4);
            swap_red_blue(&source[..4], first);
            delta_rgba(&source[4..], &source[..source.len() - 4], rest);
        }
        compressor.write_data(&row)?;
        previous = source;
    }
    compressor.finish()?.flush()?;
    chunk(output, b"IEND", &[])
}

fn prefer_up(source: &[u8], above: &[u8]) -> bool {
    let cost = |current: &[u8; 4], base: &[u8; 4]| {
        let mut bits = 0;
        for c in 0..4 {
            let delta = current[c].wrapping_sub(base[c]) as i8;
            bits += (8 - delta.unsigned_abs().leading_zeros()) as i32;
        }
        bits
    };
    let pixels = source.as_chunks::<4>().0;
    let above = above.as_chunks::<4>().0;
    let mut score = 0;
    // Sample whole pixels across the row to estimate the code lengths.
    for x in (1..pixels.len()).step_by(8) {
        score += cost(&pixels[x], &pixels[x - 1]) - cost(&pixels[x], &above[x]);
    }
    score > 0
}

fn delta_rgba(source: &[u8], base: &[u8], dest: &mut [u8]) {
    #[cfg(target_arch = "x86_64")]
    let (source, base, dest) = {
        use safe_arch::{m128i, sub_i8_m128i};
        let (source, tail_in) = source.as_chunks::<16>();
        let (base, tail_base) = base.as_chunks::<16>();
        let (dest, tail_out) = dest.as_chunks_mut::<16>();
        for ((&src, &base), out) in source.iter().zip(base).zip(dest) {
            let delta = sub_i8_m128i(m128i::from(src), m128i::from(base));
            *out = swap_four_pixels(delta.into());
        }
        (tail_in, tail_base, tail_out)
    };
    #[cfg(all(target_arch = "aarch64", target_feature = "neon"))]
    let (source, base, dest) = {
        use std::arch::aarch64::*;
        let (source, tail_in) = source.as_chunks::<16>();
        let (base, tail_base) = base.as_chunks::<16>();
        let (dest, tail_out) = dest.as_chunks_mut::<16>();
        let order = [2, 1, 0, 3, 6, 5, 4, 7, 10, 9, 8, 11, 14, 13, 12, 15];
        // Each vector load and store fits a complete 16-byte chunk.
        unsafe {
            let order = vld1q_u8(order.as_ptr());
            for ((src, base), out) in source.iter().zip(base).zip(dest) {
                let delta = vsubq_u8(vld1q_u8(src.as_ptr()), vld1q_u8(base.as_ptr()));
                vst1q_u8(out.as_mut_ptr(), vqtbl1q_u8(delta, order));
            }
        }
        (tail_in, tail_base, tail_out)
    };
    let channels = [2, 1, 0, 3];
    for ((src, base), out) in source
        .as_chunks::<4>()
        .0
        .iter()
        .zip(base.as_chunks::<4>().0)
        .zip(dest.as_chunks_mut::<4>().0)
    {
        *out = channels.map(|c| src[c].wrapping_sub(base[c]));
    }
}

#[inline]
fn swap_red_blue(source: &[u8], target: &mut [u8]) {
    #[cfg(target_arch = "x86_64")]
    let (source, target) = {
        let (source, tail_in) = source.as_chunks::<16>();
        let (target, tail_out) = target.as_chunks_mut::<16>();
        for (src, dst) in source.iter().zip(target) {
            *dst = swap_four_pixels(*src);
        }
        (tail_in, tail_out)
    };
    for (src, dst) in source.chunks_exact(4).zip(target.chunks_exact_mut(4)) {
        dst.copy_from_slice(&[src[2], src[1], src[0], src[3]]);
    }
}

pub fn swap_red_blue_in_place(data: &mut [u8]) {
    #[cfg(target_arch = "x86_64")]
    let data = {
        let (blocks, tail) = data.as_chunks_mut::<16>();
        for block in blocks {
            *block = swap_four_pixels(*block);
        }
        tail
    };
    for pixel in data.as_chunks_mut::<4>().0 {
        pixel.swap(0, 2);
    }
}

#[cfg(target_arch = "x86_64")]
#[inline]
fn swap_four_pixels(block: [u8; 16]) -> [u8; 16] {
    use safe_arch::{bitand_m128i, bitor_m128i, m128i, shl_imm_u32_m128i, shr_imm_u32_m128i};
    let pixel = m128i::from(block);
    let low = bitand_m128i(shr_imm_u32_m128i::<16>(pixel), m128i::from([0xffu32; 4]));
    let high = bitand_m128i(
        shl_imm_u32_m128i::<16>(pixel),
        m128i::from([0xff0000u32; 4]),
    );
    let unchanged = bitand_m128i(pixel, m128i::from([0xff00ff00u32; 4]));
    bitor_m128i(unchanged, bitor_m128i(low, high)).into()
}
