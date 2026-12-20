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
    for source in rows {
        if source.len() != width * 4 {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        // A zero transparent row already compresses as a single zero run.
        // For other rows Sub also turns opaque solid spans into zero runs.
        if source.iter().step_by(128).all(|&value| value == 0)
            && source[3..].iter().step_by(128).all(|&value| value == 0)
        {
            row[0] = 0;
            swap_red_blue(source, &mut row[1..]);
        } else {
            row[0] = 1;
            sub_rgba(source, &mut row[1..]);
        }
        compressor.write_data(&row)?;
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
