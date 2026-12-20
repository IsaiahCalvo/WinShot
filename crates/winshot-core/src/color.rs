pub type Triplet = [f64; 3];

#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Rgba {
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub a: u8,
}

impl Rgba {
    pub fn parse(hex: &str) -> Option<Self> {
        let hex = hex.trim().trim_start_matches('#').as_bytes();
        let digit = |d: u8| (d as char).to_digit(16).map(|n| n as u8);
        let pair = |i: usize| Some(digit(*hex.get(i)?)? * 16 + digit(*hex.get(i + 1)?)?);
        Some(match hex.len() {
            3 => Self {
                r: digit(hex[0])? * 17,
                g: digit(hex[1])? * 17,
                b: digit(hex[2])? * 17,
                a: 255,
            },
            6 => Self {
                r: pair(0)?,
                g: pair(2)?,
                b: pair(4)?,
                a: 255,
            },
            8 => Self {
                a: pair(0)?,
                r: pair(2)?,
                g: pair(4)?,
                b: pair(6)?,
            },
            _ => return None,
        })
    }

    pub fn hex(self) -> String {
        format!("#{:02X}{:02X}{:02X}", self.r, self.g, self.b)
    }
    pub fn bgra(self) -> [u8; 4] {
        [self.b, self.g, self.r, self.a]
    }
    pub fn rgb(self) -> Triplet {
        [self.r, self.g, self.b].map(|v| f64::from(v) / 255.0)
    }

    pub fn rgb_text(self) -> String {
        format!("rgb({}, {}, {})", self.r, self.g, self.b)
    }

    pub fn hsl_text(self) -> String {
        let [r, g, b] = [self.r, self.g, self.b].map(i32::from);
        let high = r.max(g).max(b);
        let low = r.min(g).min(b);
        let sum = high + low;
        let delta = high - low;
        let (h, s) = if delta == 0 {
            (0, 0)
        } else {
            let numerator = if high == r {
                g - b
            } else if high == g {
                2 * delta + b - r
            } else {
                4 * delta + r - g
            };
            let h = (60 * numerator).rem_euclid(360 * delta);
            (
                round_ratio(h, delta) % 360,
                round_ratio(100 * delta, 255 - (sum - 255).abs()),
            )
        };
        format!("hsl({h}, {s}%, {}%)", round_ratio(100 * sum, 510))
    }

    pub fn cmyk_percent(self) -> [u8; 4] {
        let [r, g, b] = [self.r, self.g, self.b].map(i32::from);
        let high = r.max(g).max(b);
        if high == 0 {
            return [0, 0, 0, 100];
        }
        let [c, m, y] = [r, g, b].map(|v| round_ratio(100 * (high - v), high) as u8);
        [c, m, y, round_ratio(100 * (255 - high), 255) as u8]
    }

    pub fn cmyk_text(self) -> String {
        let [c, m, y, k] = self.cmyk_percent();
        format!("cmyk({c}%, {m}%, {y}%, {k}%)")
    }
}

fn round_ratio(numerator: i32, denominator: i32) -> i32 {
    (2 * numerator + denominator) / (2 * denominator)
}

/// Preserve measured components alongside the display-mapped sRGB sample.
pub struct DisplaySample {
    pub input: Triplet,
    pub srgb: Triplet,
}

impl DisplaySample {
    pub fn new(input: Triplet, display_p3: bool) -> Self {
        let encoded = if display_p3 { p3_to_srgb(input) } else { input };
        Self {
            input,
            srgb: encoded.map(|c| c.clamp(0.0, 1.0)),
        }
    }

    pub fn rgba(&self) -> Rgba {
        let [r, g, b] = self.srgb.map(|c| (c * 255.0).round() as u8);
        Rgba { r, g, b, a: 255 }
    }
}

pub fn rgb_to_hsl([r, g, b]: Triplet) -> Triplet {
    let max = r.max(g).max(b);
    let min = r.min(g).min(b);
    let d = max - min;
    let l = (max + min) / 2.0;
    if d == 0.0 {
        return [0.0, 0.0, l];
    }
    let h = if max == r {
        (g - b) / d
    } else if max == g {
        (b - r) / d + 2.0
    } else {
        (r - g) / d + 4.0
    };
    [
        h.rem_euclid(6.0) * 60.0,
        d / (1.0 - (2.0 * l - 1.0).abs()),
        l,
    ]
}

pub fn hsl_to_rgb([h, s, l]: Triplet) -> Triplet {
    [0.0, 8.0, 4.0].map(|n| {
        let k = (n + h / 30.0).rem_euclid(12.0);
        l - s * l.min(1.0 - l) * (k - 3.0).min(9.0 - k).clamp(-1.0, 1.0)
    })
}

pub fn rgb_to_cmyk([r, g, b]: Triplet) -> [f64; 4] {
    let value = r.max(g).max(b);
    if value == 0.0 {
        return [0.0, 0.0, 0.0, 1.0];
    }
    [
        1.0 - r / value,
        1.0 - g / value,
        1.0 - b / value,
        1.0 - value,
    ]
}

pub fn cmyk_to_rgb([c, m, y, k]: [f64; 4]) -> Triplet {
    [c, m, y].map(|v| (1.0 - v) * (1.0 - k))
}

fn linear(v: f64) -> f64 {
    let x = v.abs();
    v.signum()
        * if x <= 0.04045 {
            x / 12.92
        } else {
            ((x + 0.055) / 1.055).powf(2.4)
        }
}

fn encoded(v: f64) -> f64 {
    let x = v.abs();
    v.signum()
        * if x <= 0.0031308 {
            x * 12.92
        } else {
            1.055 * x.powf(1.0 / 2.4) - 0.055
        }
}

fn convert(rgb: Triplet, matrix: [Triplet; 3]) -> Triplet {
    let [r, g, b] = rgb.map(linear);
    matrix.map(|[x, y, z]| encoded(x * r + y * g + z * b))
}

/// Preserves out-of-gamut values, so callers can choose how to map the result.
pub fn p3_to_srgb(rgb: Triplet) -> Triplet {
    convert(
        rgb,
        [
            [1.2249401763, -0.2249401763, 0.0],
            [-0.0420569547, 1.0420569547, 0.0],
            [-0.0196375546, -0.0786360456, 1.0982736002],
        ],
    )
}

pub fn srgb_to_p3(rgb: Triplet) -> Triplet {
    convert(
        rgb,
        [
            [0.8224619687, 0.1775380313, 0.0],
            [0.0331941989, 0.9668058011, 0.0],
            [0.0170826307, 0.0723974407, 0.9105199286],
        ],
    )
}

pub fn luminance(rgb: Triplet) -> f64 {
    let [r, g, b] = rgb.map(linear);
    0.2126 * r + 0.7152 * g + 0.0722 * b
}

pub fn contrast(first: Triplet, second: Triplet) -> f64 {
    let a = luminance(first);
    let b = luminance(second);
    (a.max(b) + 0.05) / (a.min(b) + 0.05)
}

/// APCA-W3 0.1.9 lightness contrast. Positive Lc means dark on light.
pub fn apca_lc(foreground: Triplet, background: Triplet) -> f64 {
    let y = |[r, g, b]: Triplet| {
        let y = 0.212_672_9 * r.clamp(0.0, 1.0).powf(2.4)
            + 0.715_152_2 * g.clamp(0.0, 1.0).powf(2.4)
            + 0.072_175 * b.clamp(0.0, 1.0).powf(2.4);
        y + (0.022 - y).max(0.0).powf(1.414)
    };
    let text = y(foreground);
    let paper = y(background);
    if (paper - text).abs() < 0.0005 {
        return 0.0;
    }
    let (raw, sign) = if paper > text {
        ((paper.powf(0.56) - text.powf(0.57)) * 1.14, 1.0)
    } else {
        ((text.powf(0.62) - paper.powf(0.65)) * 1.14, -1.0)
    };
    if raw < 0.1 {
        0.0
    } else {
        sign * (raw - 0.027) * 100.0
    }
}
