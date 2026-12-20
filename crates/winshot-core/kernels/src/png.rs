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
    let mut zero_delta = false;
    for y in 0..height {
        let from = y * stride;
        let to = y * row_bytes;
        let filter = data[from];
        let end = from + stride;
        if filter > 2 {
            return None;
        }
        let same_delta = filter == previous_filter && data[from + 1..end] == previous;
        if filter < 2 && same_delta {
            data.copy_within(to - row_bytes..to, to);
        } else {
            if !same_delta {
                previous.clear();
                previous.extend_from_slice(&data[from + 1..end]);
                zero_delta = filter == 2 && previous.iter().all(|&sample| sample == 0);
            }
            let (decoded, tail) = data.split_at_mut(to);
            let output = &mut tail[..row_bytes];
            match filter {
                0 => swap_red_blue(&previous, output),
                1 => undo_sub(&previous, output),
                2 => {
                    if y != 0 {
                        let prior = &decoded[to - row_bytes..];
                        if zero_delta {
                            output.copy_from_slice(prior);
                        } else {
                            swap_red_blue(&previous, output);
                            for (out, &base) in output.iter_mut().zip(prior) {
                                *out = out.wrapping_add(base);
                            }
                        }
                    } else {
                        swap_red_blue(&previous, output);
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
    let mut compressor =
        fdeflate::Compressor::new(BufWriter::with_capacity(64 * 1024, Idat(output)))?;
    let mut row = vec![0; 1 + width * 4];
    let mut previous = &[][..];
    for source in rows {
        if source.len() != width * 4 {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        // A zero transparent row already compresses as a single zero run.
        // For other rows Sub also turns opaque solid spans into zero runs.
        if source == previous {
            if row[0] != 2 {
                row[0] = 2;
                row[1..].fill(0);
            }
        } else if source.iter().step_by(128).all(|&value| value == 0)
            && source[3..].iter().step_by(128).all(|&value| value == 0)
        {
            row[0] = 0;
            swap_red_blue(source, &mut row[1..]);
        } else {
            row[0] = 1;
            sub_rgba(source, &mut row[1..]);
        }
        compressor.write_data(&row)?;
        previous = source;
    }
    compressor.finish()?.flush()?;
    chunk(output, b"IEND", &[])
}

fn sub_rgba(source: &[u8], dest: &mut [u8]) {
    #[cfg(not(target_arch = "x86_64"))]
    let mut previous = [0; 4];
    #[cfg(target_arch = "x86_64")]
    let (source, dest, mut previous) = {
        use safe_arch::{byte_shl_imm_u128_m128i, m128i, sub_i8_m128i};
        let (source, tail_in) = source.as_chunks::<16>();
        let (dest, tail_out) = dest.as_chunks_mut::<16>();
        let mut last = 0;
        for (&src, out) in source.iter().zip(dest) {
            let rgba = swap_four_pixels(src);
            let vector = m128i::from(rgba.map(|value| value as i8));
            let left = byte_shl_imm_u128_m128i::<4>(vector) | m128i::from([last, 0]);
            let filtered: [i8; 16] = sub_i8_m128i(vector, left).into();
            *out = filtered.map(|value| value as u8);
            last = u64::from(u32::from_le_bytes(rgba[12..].try_into().unwrap()));
        }
        (tail_in, tail_out, (last as u32).to_le_bytes())
    };
    for (src, dst) in source.chunks_exact(4).zip(dest.chunks_exact_mut(4)) {
        let current = [src[2], src[1], src[0], src[3]];
        for c in 0..4 {
            dst[c] = current[c].wrapping_sub(previous[c]);
        }
        previous = current;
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
