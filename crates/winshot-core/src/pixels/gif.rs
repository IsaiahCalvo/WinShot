use super::View;
use crate::{Error, Result};
use std::collections::HashMap;

pub struct GifEncoder {
    width: u16,
    height: u16,
    bytes: Vec<u8>,
}

impl GifEncoder {
    pub fn new(width: u16, height: u16, repeats: Option<u16>) -> Result<Self> {
        if width == 0 || height == 0 {
            return Err(Error::InvalidInput);
        }
        let mut bytes = b"GIF89a".to_vec();
        bytes.extend(width.to_le_bytes());
        bytes.extend(height.to_le_bytes());
        bytes.extend([0x70, 0, 0]);
        if let Some(repeats) = repeats {
            bytes.extend(b"\x21\xff\x0bNETSCAPE2.0\x03\x01");
            bytes.extend(repeats.to_le_bytes());
            bytes.push(0);
        }
        Ok(Self {
            width,
            height,
            bytes,
        })
    }

    pub fn frame(&mut self, view: View<'_>, delay: u16) -> Result<()> {
        if view.width() != self.width as usize || view.height() != self.height as usize {
            return Err(Error::InvalidInput);
        }
        let (palette, indices) = quantize(view);
        self.bytes.extend([0x21, 0xf9, 4, 4]);
        self.bytes.extend(delay.max(2).to_le_bytes());
        self.bytes.extend([0, 0, 0x2c, 0, 0, 0, 0]);
        self.bytes.extend(self.width.to_le_bytes());
        self.bytes.extend(self.height.to_le_bytes());
        let bits = palette.len().max(2).next_power_of_two().ilog2() as u8;
        self.bytes.push(0x80 | (bits - 1));
        let palette_bytes = 3 * (1 << bits);
        let end = self.bytes.len() + palette_bytes;
        self.bytes.extend(palette.iter().flatten());
        self.bytes.resize(end, 0);
        let minimum_code_size = bits.max(2);
        self.bytes.push(minimum_code_size);
        for block in lzw(&indices, minimum_code_size).chunks(255) {
            self.bytes.push(block.len() as u8);
            self.bytes.extend_from_slice(block);
        }
        self.bytes.push(0);
        Ok(())
    }

    pub fn finish(mut self) -> Vec<u8> {
        self.bytes.push(0x3b);
        self.bytes
    }
}

fn quantize(view: View<'_>) -> (Vec<[u8; 3]>, Vec<u8>) {
    let mut palette = [[0; 3]; 256];
    let mut colors = HashMap::with_capacity(256);
    let mut indices = Vec::with_capacity(view.width() * view.height());
    'exact: for y in 0..view.height() {
        for p in view.row(y).chunks_exact(4) {
            let rgb = [p[2], p[1], p[0]];
            let next = colors.len();
            let index = match colors.entry(rgb) {
                std::collections::hash_map::Entry::Occupied(entry) => *entry.get(),
                std::collections::hash_map::Entry::Vacant(entry) if next < 256 => {
                    palette[next] = rgb;
                    *entry.insert(next as u8)
                }
                _ => break 'exact,
            };
            indices.push(index);
        }
    }
    if indices.len() == view.width() * view.height() {
        return (palette[..colors.len()].to_vec(), indices);
    }

    // Reduce a five-bit RGB histogram with bottom-up octree merges.
    let mut levels: Vec<Vec<Bin>> = (0..=5)
        .map(|i| vec![Bin::default(); 1 << (i * 3)])
        .collect();
    for y in 0..view.height() {
        for p in view.row(y).chunks_exact(4) {
            let rgb = [p[2], p[1], p[0]];
            let key = bin_key(rgb);
            levels[5][key].add(rgb);
        }
    }
    let mut leaves = levels[5].iter().filter(|b| b.count > 0).count();
    for level in (1..=5).rev() {
        if leaves <= 256 {
            break;
        }
        let mut groups: Vec<_> = levels[level]
            .chunks_exact(8)
            .enumerate()
            .filter_map(|(index, children)| {
                let count = children.iter().filter(|b| b.count != 0).count();
                (count > 1).then(|| (children.iter().map(|b| b.count).sum::<u64>(), index, count))
            })
            .collect();
        groups.sort_unstable();
        for (_, index, count) in groups {
            if leaves <= 256 {
                break;
            }
            let mut merged = Bin::default();
            for child in &mut levels[level][index * 8..index * 8 + 8] {
                merged.count += child.count;
                for c in 0..3 {
                    merged.sum[c] += child.sum[c];
                }
                *child = Bin::default();
            }
            levels[level - 1][index] = merged;
            leaves -= count - 1;
        }
        // With only one child the parent can move up without changing the leaf count.
        if leaves > 256 {
            let (parents, children) = levels.split_at_mut(level);
            for (parent, nodes) in parents[level - 1]
                .iter_mut()
                .zip(children[0].chunks_exact_mut(8))
            {
                if let Some(child) = nodes.iter_mut().find(|node| node.count > 0) {
                    *parent = std::mem::take(child);
                }
            }
        }
    }
    palette.fill([0; 3]);
    let mut map = vec![0u8; 32768];
    let mut next = 0;
    for (depth, level) in levels.iter().enumerate() {
        let shift = (5 - depth) * 3;
        for (index, bin) in level.iter().enumerate().filter(|(_, b)| b.count > 0) {
            palette[next] = bin.sum.map(|v| (v / bin.count) as u8);
            map[index << shift..(index + 1) << shift].fill(next as u8);
            next += 1;
        }
    }
    indices.clear();
    for y in 0..view.height() {
        indices.extend(
            view.row(y)
                .chunks_exact(4)
                .map(|p| map[bin_key([p[2], p[1], p[0]])]),
        );
    }
    (palette[..next].to_vec(), indices)
}

#[derive(Clone, Copy, Default)]
struct Bin {
    count: u64,
    sum: [u64; 3],
}
impl Bin {
    fn add(&mut self, rgb: [u8; 3]) {
        self.count += 1;
        for (sum, value) in self.sum.iter_mut().zip(rgb) {
            *sum += u64::from(value);
        }
    }
}

fn bin_key([r, g, b]: [u8; 3]) -> usize {
    let mut key = 0;
    for bit in (3..8).rev() {
        key = key * 8 + usize::from(((r >> bit) & 1) * 4 + ((g >> bit) & 1) * 2 + ((b >> bit) & 1));
    }
    key
}

fn lzw(indices: &[u8], minimum_code_size: u8) -> Vec<u8> {
    let mut bytes = Vec::new();
    let mut pending = 0u32;
    let mut bits = 0;
    let mut put = |code: u16, width: u32| {
        pending |= u32::from(code) << bits;
        bits += width;
        while bits >= 8 {
            bytes.push(pending as u8);
            pending >>= 8;
            bits -= 8;
        }
    };
    let mut map = HashMap::with_capacity(4096);
    let clear = 1u16 << minimum_code_size;
    let end = clear + 1;
    let initial_width = u32::from(minimum_code_size) + 1;
    let mut next = end + 1;
    let mut width = initial_width;
    put(clear, width);
    if let Some((&first, rest)) = indices.split_first() {
        let mut prefix = u16::from(first);
        for &symbol in rest {
            if let Some(&code) = map.get(&(prefix, symbol)) {
                prefix = code;
                continue;
            }
            put(prefix, width);
            if next == 1 << width && width < 12 {
                width += 1;
            }
            if next < 4096 {
                map.insert((prefix, symbol), next);
                next += 1;
            } else {
                put(clear, width);
                map.clear();
                width = initial_width;
                next = end + 1;
            }
            prefix = u16::from(symbol);
        }
        put(prefix, width);
        if next == 1 << width && width < 12 {
            width += 1;
        }
    }
    put(end, width);
    if bits > 0 {
        bytes.push(pending as u8);
    }
    bytes
}
