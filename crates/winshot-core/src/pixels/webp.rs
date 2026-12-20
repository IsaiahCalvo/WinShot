use super::{Image, View};
use crate::{Error, Result};

struct Bits {
    bytes: Vec<u8>,
    pending: u32,
    count: u32,
}
impl Bits {
    fn new(bytes: Vec<u8>) -> Self {
        Self {
            bytes,
            pending: 0,
            count: 0,
        }
    }
    fn put(&mut self, value: u32, count: u32) {
        self.pending |= value << self.count;
        self.count += count;
        while self.count >= 8 {
            self.bytes.push(self.pending as u8);
            self.pending >>= 8;
            self.count -= 8;
        }
    }
    fn finish(mut self) -> Vec<u8> {
        if self.count != 0 {
            self.bytes.push(self.pending as u8);
        }
        self.bytes
    }
}

const TABLES: [u8; 58] = {
    let mut bytes = [0; 58];
    let mut offset = 3; // No transforms, color cache, or meta Huffman codes.
    let mut channel = 0;
    while channel < 4 {
        let green = channel == 0;
        let lengths = if green { 15 } else { 12 };
        table_bits(&mut bytes, &mut offset, 0, 1); // Full tree.
        table_bits(&mut bytes, &mut offset, lengths - 4, 4);
        let mut i = 0;
        while i < lengths {
            table_bits(
                &mut bytes,
                &mut offset,
                (i == 11 || green && i == 12) as u8,
                3,
            );
            i += 1;
        }
        table_bits(&mut bytes, &mut offset, 0, 1); // Use the full alphabet.
        if green {
            let mut symbol = 0;
            while symbol < 280 {
                table_bits(&mut bytes, &mut offset, (symbol >= 232) as u8, 1);
                symbol += 1;
            }
        }
        channel += 1;
    }
    table_bits(&mut bytes, &mut offset, 9, 4); // Singleton distance tree.
    assert!(offset == bytes.len() * 8);
    bytes
};

const fn table_bits(bytes: &mut [u8], offset: &mut usize, mut value: u8, count: usize) {
    let end = *offset + count;
    while *offset < end {
        bytes[*offset / 8] |= (value & 1) << (*offset % 8);
        value >>= 1;
        *offset += 1;
    }
}

pub fn encode_webp(view: View<'_>) -> Result<Vec<u8>> {
    if view.width() > 16384 || view.height() > 16384 {
        return Err(Error::Limit);
    }
    let mut header = vec![0; 25];
    header.extend_from_slice(&TABLES);
    let mut bits = Bits::new(header);
    let mut alpha = false;
    for y in 0..view.height() {
        let (mut row, []) = view.row(y).as_chunks::<4>() else {
            unreachable!()
        };
        while let Some((pixel, rest)) = row.split_first() {
            row = rest;
            alpha |= pixel[3] < 255;
            let g = u16::from(pixel[1]);
            if g < 232 {
                bits.put(u32::from((g as u8).reverse_bits()), 8);
            } else {
                bits.put(u32::from((g + 232).reverse_bits() >> 7), 9);
            }
            bits.put(
                u32::from_le_bytes([
                    pixel[2].reverse_bits(),
                    pixel[0].reverse_bits(),
                    pixel[3].reverse_bits(),
                    0,
                ]),
                24,
            );
            let run = same_pixels(&row[..row.len().min(4096)], *pixel);
            if run != 0 {
                row = &row[run..];
                let n = (run - 1) as u16;
                let extra = (n | 1).ilog2().saturating_sub(1);
                let prefix = (extra as u16) * 2 + (n >> extra);
                bits.put(u32::from((488 + prefix).reverse_bits() >> 7), 9);
                bits.put(u32::from(n) & ((1 << extra) - 1), extra);
            }
        }
    }
    let mut bytes = bits.finish();
    let length = (bytes.len() - 20) as u32;
    if length % 2 != 0 {
        bytes.push(0);
    }
    let riff = (bytes.len() - 8) as u32;
    let size =
        (view.width() as u32 - 1) | ((view.height() as u32 - 1) << 14) | (u32::from(alpha) << 28);
    bytes[..4].copy_from_slice(b"RIFF");
    bytes[4..8].copy_from_slice(&riff.to_le_bytes());
    bytes[8..16].copy_from_slice(b"WEBPVP8L");
    bytes[16..20].copy_from_slice(&length.to_le_bytes());
    bytes[20] = 0x2f;
    bytes[21..25].copy_from_slice(&size.to_le_bytes());
    Ok(bytes)
}

#[cfg(target_arch = "x86_64")]
use winshot_kernels::pixel_run as same_pixels;

#[cfg(all(target_arch = "aarch64", target_feature = "neon"))]
use winshot_kernels::pixel_run as same_pixels;

#[cfg(not(any(
    target_arch = "x86_64",
    all(target_arch = "aarch64", target_feature = "neon")
)))]
#[inline]
fn same_pixels(row: &[[u8; 4]], pixel: [u8; 4]) -> usize {
    let pattern = u64::from(u32::from_ne_bytes(pixel)) * 0x1_0000_0001;
    let pair = |a, b| u64::from(u32::from_ne_bytes(a)) | (u64::from(u32::from_ne_bytes(b)) << 32);
    let (groups, _) = row.as_chunks::<4>();
    let matching = groups
        .iter()
        .take_while(|group| {
            let [a, b, c, d] = **group;
            pair(a, b) == pattern && pair(c, d) == pattern
        })
        .count()
        * 4;
    matching
        + row[matching..]
            .iter()
            .take(3)
            .take_while(|p| **p == pixel)
            .count()
}

pub fn decode_webp(bytes: &[u8]) -> Result<Image> {
    let offset = 25 + TABLES.len();
    if bytes.len() < offset
        || &bytes[..4] != b"RIFF"
        || &bytes[8..16] != b"WEBPVP8L"
        || bytes[20] != 0x2f
    {
        return Err(Error::InvalidData);
    }
    let word = |pos| u32::from_le_bytes(bytes[pos..pos + 4].try_into().unwrap());
    let length = word(16) as usize;
    let size = word(21);
    if bytes.len() - 8 != word(4) as usize
        || length > bytes.len() - 20
        || length + (length & 1) != bytes.len() - 20
        || size >> 29 != 0
        || length + 20 < offset
    {
        return Err(Error::InvalidData);
    }
    if bytes[25..offset] != TABLES {
        return Err(Error::Unsupported);
    }
    let (w, h) = ((size & 16383) + 1, ((size >> 14) & 16383) + 1);
    let mut data = bytes[offset..20 + length].iter();
    if data.len() < h as usize * 4 {
        return Err(Error::InvalidData);
    }
    let mut pending = 0u32;
    let mut count = 0u32;
    let mut read = |n: u32| -> Result<u32> {
        while count < n {
            pending |= u32::from(*data.next().ok_or(Error::InvalidData)?) << count;
            count += 8;
        }
        let value = pending & ((1 << n) - 1);
        pending >>= n;
        count -= n;
        Ok(value)
    };
    let mut image = Image::new(w, h)?;
    let mut i = 0;
    let mut pixel = [0; 4];
    while i < image.data.len() {
        let mut symbol = u32::from((read(8)? as u8).reverse_bits());
        if symbol >= 232 {
            symbol = (symbol << 1) + read(1)? - 232;
        }
        if symbol < 256 {
            let r = (read(8)? as u8).reverse_bits();
            let b = (read(8)? as u8).reverse_bits();
            let a = (read(8)? as u8).reverse_bits();
            pixel = [b, symbol as u8, r, a];
            image.data[i..i + 4].copy_from_slice(&pixel);
            i += 4;
        } else {
            let prefix = symbol - 256;
            let extra = (prefix >> 1).saturating_sub(1);
            let run = (((prefix - 2 * extra) << extra) + read(extra)? + 1) as usize;
            if i == 0 || run > (image.data.len() - i) / 4 {
                return Err(Error::InvalidData);
            }
            for item in image.data[i..i + run * 4].chunks_exact_mut(4) {
                item.copy_from_slice(&pixel);
            }
            i += run * 4;
        }
    }
    Ok(image)
}
