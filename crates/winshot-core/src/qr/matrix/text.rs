use std::sync::OnceLock;

fn table(name: usize) -> &'static [u16] {
    const TABLES: [(&[u8], usize); 5] = [
        (include_bytes!(concat!(env!("OUT_DIR"), "/single.z")), 4_864),
        (include_bytes!(concat!(env!("OUT_DIR"), "/sjis.z")), 23_436),
        (include_bytes!(concat!(env!("OUT_DIR"), "/big5.z")), 24_066),
        (include_bytes!(concat!(env!("OUT_DIR"), "/gb.z")), 24_066),
        (include_bytes!(concat!(env!("OUT_DIR"), "/kr.z")), 8_836),
    ];
    static DECODED: [OnceLock<Vec<u16>>; 5] = [const { OnceLock::new() }; 5];
    DECODED[name].get_or_init(|| {
        let (bytes, words) = TABLES[name];
        let data = fdeflate::decompress_to_vec_bounded(bytes, words * 2)
            .ok()
            .expect("generated QR table");
        assert_eq!(data.len(), words * 2);
        let (low, high) = data.split_at(words);
        let mut value = 0u16;
        low.iter()
            .zip(high)
            .map(|(&low, &high)| {
                value = value.wrapping_add(u16::from_le_bytes([low, high]));
                value
            })
            .collect()
    })
}

struct Reader<'a> {
    bytes: &'a [u8],
    offset: usize,
}
impl Reader<'_> {
    fn remaining(&self) -> usize {
        self.bytes.len() * 8 - self.offset
    }
    fn take(&mut self, count: usize) -> Option<usize> {
        if count > self.remaining() {
            return None;
        }
        let mut value = 0;
        for _ in 0..count {
            value = value << 1
                | usize::from((self.bytes[self.offset / 8] >> (7 - self.offset % 8)) & 1);
            self.offset += 1;
        }
        Some(value)
    }
}

pub(super) fn segments(data: &[u8], version: usize) -> Option<String> {
    const ALPHABET: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:";
    let mut reader = Reader {
        bytes: data,
        offset: 0,
    };
    let mut text = String::new();
    let tier = if version < 10 {
        0
    } else if version < 27 {
        1
    } else {
        2
    };
    let mut eci = None;
    let mut fnc = false;
    while reader.remaining() >= 4 {
        let mode = reader.take(4)?;
        match mode {
            0 => break,
            5 | 9 => {
                if mode == 9 {
                    reader.take(8)?;
                }
                fnc = true;
                continue;
            }
            7 => {
                let header = reader.take(8)?;
                let (mask, extra) = match header {
                    0..=127 => (127, 0),
                    128..=191 => (63, 8),
                    192..=223 => (31, 16),
                    _ => return None,
                };
                let code = ((header & mask) << extra) | reader.take(extra)?;
                if !matches!(code, 0..=13 | 15..=18 | 20..=30 | 170) {
                    return None;
                }
                eci = Some(code);
                continue;
            }
            _ => (),
        }
        let width = match mode {
            1 => 10 + 2 * tier,
            2 => 9 + 2 * tier,
            4 => {
                if tier == 0 {
                    8
                } else {
                    16
                }
            }
            8 => 8 + 2 * tier,
            _ => return None,
        };
        let count = reader.take(width)?;
        if count == 0 {
            return None;
        }
        match mode {
            1 => {
                let mut left = count;
                while left > 0 {
                    let digits = left.min(3);
                    let value = reader.take([0, 4, 7, 10][digits])?;
                    if value >= 10usize.pow(digits as u32) {
                        return None;
                    }
                    for position in (0..digits).rev() {
                        text.push(char::from(
                            b'0' + (value / 10usize.pow(position as u32) % 10) as u8,
                        ));
                    }
                    left -= digits;
                }
            }
            2 => {
                let mut run = Vec::with_capacity(count);
                for _ in 0..count / 2 {
                    let value = reader.take(11)?;
                    run.push(*ALPHABET.get(value / 45)?);
                    run.push(ALPHABET[value % 45]);
                }
                if count % 2 == 1 {
                    run.push(*ALPHABET.get(reader.take(6)?)?);
                }
                let mut i = 0;
                while i < run.len() {
                    if fnc && run[i] == b'%' {
                        if run.get(i + 1) == Some(&b'%') {
                            text.push('%');
                            i += 1;
                        } else {
                            text.push('\u{1d}');
                        }
                    } else {
                        text.push(char::from(run[i]));
                    }
                    i += 1;
                }
            }
            8 => {
                if count * 13 > reader.remaining() {
                    return None;
                }
                for _ in 0..count {
                    let value = reader.take(13)?;
                    let code = ((value / 192) << 8) | (value % 192);
                    let code = code + if code < 0x1f00 { 0x8140 } else { 0xc140 };
                    text.push(east_asian(20, (code >> 8) as u8, code as u8)?);
                }
            }
            _ => {
                if count * 8 > reader.remaining() {
                    return None;
                }
                let bytes: Vec<_> = (0..count).map(|_| reader.take(8).unwrap() as u8).collect();
                decode_bytes(&mut text, &bytes, eci)?;
            }
        }
    }
    Some(text)
}

fn decode_bytes(text: &mut String, bytes: &[u8], eci: Option<usize>) -> Option<()> {
    match eci {
        None => match std::str::from_utf8(bytes) {
            Ok(value) => text.push_str(value),
            Err(_) => text.extend(bytes.iter().copied().map(char::from)),
        },
        Some(1 | 3) => text.extend(bytes.iter().copied().map(char::from)),
        Some(26) => text.push_str(std::str::from_utf8(bytes).ok()?),
        Some(25) => {
            if bytes.len() % 2 != 0 {
                return None;
            }
            for ch in char::decode_utf16(
                bytes
                    .chunks_exact(2)
                    .map(|b| u16::from_be_bytes([b[0], b[1]])),
            ) {
                text.push(ch.ok()?);
            }
        }
        Some(27 | 170) => text.extend(
            bytes
                .iter()
                .map(|&b| if b.is_ascii() { char::from(b) } else { '?' }),
        ),
        Some(code @ (20 | 28 | 29 | 30)) => {
            let mut i = 0;
            while i < bytes.len() {
                let a = bytes[i];
                if a < 128 {
                    text.push(char::from(a));
                    i += 1;
                    continue;
                }
                if code == 20 && (0xa1..=0xdf).contains(&a) {
                    text.push(char::from_u32(0xff61 + u32::from(a - 0xa1))?);
                    i += 1;
                    continue;
                }
                let b = *bytes.get(i + 1)?;
                if code == 29 && b.is_ascii_digit() {
                    let c = *bytes.get(i + 2)?;
                    let d = *bytes.get(i + 3)?;
                    text.push(gb_long(a, b, c, d)?);
                    i += 4;
                } else {
                    text.push(east_asian(code, a, b)?);
                    i += 2;
                }
            }
        }
        Some(code) => {
            let row = match code {
                0 | 2 => 0,
                4..=13 => code - 3,
                15..=18 => code - 4,
                21..=24 => code - 6,
                _ => return None,
            };
            let table = table(0);
            for &value in bytes {
                let cp = table[row * 256 + usize::from(value)];
                text.push(char::from_u32(u32::from(cp))?);
            }
        }
    }
    Some(())
}

fn east_asian(eci: usize, a: u8, b: u8) -> Option<char> {
    let (index, lo, hi, from, to) = match eci {
        20 => (1, 0x81, 0xfc, 0x40, 0xfc),
        28 => (2, 0x81, 0xfe, 0x40, 0xfe),
        29 => (3, 0x81, 0xfe, 0x40, 0xfe),
        30 => (4, 0xa1, 0xfe, 0xa1, 0xfe),
        _ => return None,
    };
    if !(lo..=hi).contains(&a) || !(from..=to).contains(&b) {
        return None;
    }
    let i = usize::from(a - lo) * (usize::from(to - from) + 1) + usize::from(b - from);
    let cp = table(index)[i];
    char::from_u32(u32::from(cp))
}

fn gb_long(a: u8, b: u8, c: u8, d: u8) -> Option<char> {
    if !(0x81..=0xfe).contains(&a) || !(0x81..=0xfe).contains(&c) || !d.is_ascii_digit() {
        return None;
    }
    let index = (((u32::from(a - 0x81) * 10 + u32::from(b - b'0')) * 126 + u32::from(c - 0x81))
        * 10)
        + u32::from(d - b'0');
    let ranges = include_bytes!("gb-ranges.bin");
    let read = |i: usize| u32::from_le_bytes(ranges[i..i + 4].try_into().unwrap());
    let (mut low, mut high) = (0, ranges.len() / 12);
    while low < high {
        let middle = low + (high - low) / 2;
        let i = middle * 12;
        if index < read(i) {
            high = middle;
        } else if index > read(i + 4) {
            low = middle + 1;
        } else {
            return char::from_u32(read(i + 8) + index - read(i));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    #[test]
    fn packed_tables_match_every_original_mapping() {
        let originals: [&[u8]; 5] = [
            include_bytes!("single.bin"),
            include_bytes!("sjis.bin"),
            include_bytes!("big5.bin"),
            include_bytes!("gb.bin"),
            include_bytes!("kr.bin"),
        ];
        for (index, original) in originals.into_iter().enumerate() {
            assert!(
                super::table(index).iter().copied().eq(original
                    .chunks_exact(2)
                    .map(|pair| u16::from_le_bytes([pair[0], pair[1]])))
            );
        }
    }
}
