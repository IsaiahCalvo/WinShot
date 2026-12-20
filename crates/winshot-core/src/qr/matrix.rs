mod text;

fn bch(value: u32, polynomial: u32, shift: u32) -> u32 {
    let word = value << shift;
    let mut remainder = word;
    for i in (0..6).rev() {
        if remainder & (1 << (i + shift)) != 0 {
            remainder ^= polynomial << i;
        }
    }
    word | remainder
}

fn closest(first: u32, second: u32, version: bool) -> Option<usize> {
    let candidates = if version { 7..=40 } else { 0..=31 };
    candidates
        .map(|v| {
            let word = if version {
                bch(v, 0x1f25, 12)
            } else {
                bch(v, 0x537, 10) ^ 0x5412
            };
            (
                (first ^ word)
                    .count_ones()
                    .min((second ^ word).count_ones()),
                v,
            )
        })
        .min()
        .filter(|&(distance, _)| distance < 4)
        .map(|(_, value)| value as usize)
}

pub(super) fn decode(bits: &mut [u8], n: usize) -> Option<String> {
    let version = (n - 17) / 4;
    if version >= 7 {
        let (mut v1, mut v2) = (0, 0);
        for i in 0..18 {
            let (x, y) = (n - 11 + i % 3, i / 3);
            v1 |= u32::from(bits[y * n + x]) << i;
            v2 |= u32::from(bits[x * n + y]) << i;
        }
        if closest(v1, v2, true)? != version {
            return None;
        }
    }
    let (mut f1, mut f2) = (0, 0);
    for i in 0..15 {
        let x = if i <= 7 {
            8
        } else if i == 8 {
            7
        } else {
            14 - i
        };
        let y = if i < 6 {
            i
        } else if i == 6 {
            7
        } else {
            8
        };
        f1 |= u32::from(bits[y * n + x]) << i;
        f2 |= u32::from(
            bits[if i < 8 {
                8 * n + n - 1 - i
            } else {
                (n - 15 + i) * n + 8
            }],
        ) << i;
    }
    let format = closest(f1, f2, false)?;
    let mut reserve = |x, y, w, h| {
        for row in y..y + h {
            let start: usize = row * n + x;
            bits[start..start + w].fill(2);
        }
    };
    for (x, y, w, h) in [
        (0, 0, 9, 9),
        (n - 8, 0, 8, 9),
        (0, n - 8, 9, 8),
        (6, 0, 1, n),
        (0, 6, n, 1),
    ] {
        reserve(x, y, w, h);
    }
    if version >= 7 {
        reserve(n - 11, 0, 3, 6);
        reserve(0, n - 11, 6, 3);
    }
    if version > 1 {
        let count = version / 7 + 2;
        let step = if version == 32 {
            26
        } else {
            2 * ((n - 13 + 2 * count - 3) / (2 * count - 2))
        };
        for row in 0..count {
            for col in 0..count {
                if row == 0 && (col == 0 || col == count - 1) || col == 0 && row == count - 1 {
                    continue;
                }
                let position = |i| {
                    if i == 0 {
                        6
                    } else {
                        n - 7 - (count - 1 - i) * step
                    }
                };
                reserve(position(col) - 2, position(row) - 2, 5, 5);
            }
        }
    }
    let mut words = Vec::with_capacity(n * n / 8);
    let (mut byte, mut pending) = (0u8, 0);
    let mut up = true;
    let mut right = n - 1;
    while right > 0 {
        if right == 6 {
            right -= 1;
        }
        for row in 0..n {
            let y = if up { n - 1 - row } else { row };
            for x in (right - 1..=right).rev() {
                let bit = bits[y * n + x];
                if bit == 2 {
                    continue;
                }
                let flip = match format & 7 {
                    0 => (x + y) % 2 == 0,
                    1 => y % 2 == 0,
                    2 => x % 3 == 0,
                    3 => (x + y) % 3 == 0,
                    4 => (y / 2 + x / 3) % 2 == 0,
                    5 => x * y % 6 == 0,
                    6 => (x * y % 2 + x * y % 3) % 2 == 0,
                    _ => ((x + y) % 2 + x * y % 3) % 2 == 0,
                };
                byte = byte << 1 | (bit ^ u8::from(flip));
                pending += 1;
                if pending == 8 {
                    words.push(byte);
                    pending = 0;
                }
            }
        }
        up = !up;
        right = right.saturating_sub(2);
    }
    unpack(&words, version, (format >> 3) ^ 1)
}

const PARITY: [usize; 160] = [
    7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28, 28, 28, 30, 30,
    26, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 10, 16, 26, 18, 24, 16, 18, 22,
    22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26, 26, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28,
    28, 28, 28, 28, 28, 28, 28, 28, 13, 22, 18, 26, 18, 24, 18, 22, 20, 24, 28, 26, 24, 20, 30, 24,
    28, 28, 26, 30, 28, 30, 30, 30, 30, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30,
    17, 28, 22, 16, 22, 28, 26, 26, 24, 28, 24, 28, 22, 24, 24, 30, 28, 28, 26, 28, 30, 24, 30, 30,
    30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30,
];
const BLOCKS: [usize; 160] = [
    1, 1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 4, 6, 6, 6, 6, 7, 8, 8, 9, 9, 10, 12, 12, 12, 13, 14,
    15, 16, 17, 18, 19, 19, 20, 21, 22, 24, 25, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10,
    11, 13, 14, 16, 17, 17, 18, 20, 21, 23, 25, 26, 28, 29, 31, 33, 35, 37, 38, 40, 43, 45, 47, 49,
    1, 1, 2, 2, 4, 4, 6, 6, 8, 8, 8, 10, 12, 16, 12, 17, 16, 18, 21, 20, 23, 23, 25, 27, 29, 34,
    34, 35, 38, 40, 43, 45, 48, 51, 53, 56, 59, 62, 65, 68, 1, 1, 2, 4, 4, 4, 5, 6, 8, 8, 11, 11,
    16, 16, 18, 16, 19, 21, 25, 25, 25, 34, 30, 32, 35, 37, 40, 42, 45, 48, 51, 54, 57, 60, 63, 66,
    70, 74, 77, 81,
];

fn unpack(words: &[u8], version: usize, level: usize) -> Option<String> {
    let index = level * 40 + version - 1;
    let (parity, blocks) = (PARITY[index], BLOCKS[index]);
    let length = words.len().checked_sub(parity * blocks)?;
    let common = length / blocks;
    let short = blocks - length % blocks;
    let mut block = vec![0; common + 1 + parity];
    let mut data = Vec::with_capacity(length);
    for i in 0..blocks {
        for j in 0..common {
            block[j] = words[j * blocks + i];
        }
        let size = if i >= short {
            block[common] = words[common * blocks + i - short];
            common + 1
        } else {
            common
        };
        for j in 0..parity {
            block[size + j] = words[length + j * blocks + i];
        }
        if !correct(&mut block[..size + parity], parity) {
            return None;
        }
        data.extend_from_slice(&block[..size]);
    }
    text::segments(&data, version)
}

const fn field() -> ([u8; 512], [usize; 256]) {
    let mut exp = [0; 512];
    let mut log = [0; 256];
    let mut x = 1usize;
    let mut i = 0;
    while i < 255 {
        exp[i] = x as u8;
        log[x] = i;
        x <<= 1;
        if x >= 256 {
            x ^= 0x11d;
        }
        i += 1;
    }
    while i < 512 {
        exp[i] = exp[i - 255];
        i += 1;
    }
    (exp, log)
}
const FIELD: ([u8; 512], [usize; 256]) = field();

fn mul(a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 {
        0
    } else {
        FIELD.0[FIELD.1[a as usize] + FIELD.1[b as usize]]
    }
}
fn div(a: u8, b: u8) -> u8 {
    if a == 0 {
        0
    } else {
        FIELD.0[FIELD.1[a as usize] + 255 - FIELD.1[b as usize]]
    }
}
fn evaluate(poly: &[u8], x: u8) -> u8 {
    poly.iter().rev().fold(0, |value, &c| mul(value, x) ^ c)
}

fn clean(block: &[u8], syndromes: &mut [u8]) -> bool {
    let mut errors = 0;
    for (i, s) in syndromes.iter_mut().enumerate() {
        *s = block.iter().fold(0, |value, &c| {
            (if value == 0 {
                0
            } else {
                FIELD.0[FIELD.1[value as usize] + i]
            }) ^ c
        });
        errors |= *s;
    }
    errors == 0
}

fn correct(block: &mut [u8], parity: usize) -> bool {
    let mut syndromes = [0; 30];
    let syndromes = &mut syndromes[..parity];
    if clean(block, syndromes) {
        return true;
    }
    let mut locator = [0; 31];
    let mut previous = [0; 31];
    locator[0] = 1;
    previous[0] = 1;
    let (mut degree, mut shift, mut scale) = (0, 1, 1);
    for i in 0..parity {
        let mut delta = syndromes[i];
        for j in 1..=degree {
            delta ^= mul(locator[j], syndromes[i - j]);
        }
        if delta != 0 {
            let saved = locator;
            let factor = div(delta, scale);
            for j in shift..=parity {
                locator[j] ^= mul(factor, previous[j - shift]);
            }
            if 2 * degree <= i {
                degree = i + 1 - degree;
                if degree * 2 > parity {
                    return false;
                }
                previous = saved;
                scale = delta;
                shift = 0;
            }
        }
        shift += 1;
    }
    let mut omega = [0; 15];
    for i in 0..degree {
        for j in 0..=i {
            omega[i] ^= mul(syndromes[i - j], locator[j]);
        }
    }
    let mut roots = 0;
    for (pos, value) in block.iter_mut().rev().enumerate() {
        let x = FIELD.0[255 - pos];
        if evaluate(&locator[..=degree], x) != 0 {
            continue;
        }
        let mut derivative = 0;
        for j in (1..=degree).rev() {
            derivative = mul(derivative, x) ^ if j % 2 == 1 { locator[j] } else { 0 };
        }
        if derivative == 0 {
            return false;
        }
        *value ^= div(evaluate(&omega[..degree], x), mul(x, derivative));
        roots += 1;
    }
    roots == degree && clean(block, syndromes)
}
