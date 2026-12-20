use super::{
    Annotation,
    render::{Point, placement, polygon},
};
use crate::{Error, Result, color::Rgba, geometry::Rect, pixels::Image};
use serde_json::Value;

const LINE: f64 = 9.0;

#[derive(Clone, Copy, PartialEq)]
enum Face {
    Sans,
    Serif,
    Mono,
}

impl Face {
    fn of(mark: &Annotation) -> Self {
        let name = mark.string("fontFamily");
        let matches = |names: &[&str]| names.iter().any(|key| name.eq_ignore_ascii_case(key));
        if matches(&["Courier New", "Consolas", "monospace", "Cascadia Code"]) {
            Self::Mono
        } else if matches(&["Georgia", "Times New Roman", "serif", "Cambria"]) {
            Self::Serif
        } else {
            Self::Sans
        }
    }

    fn advance(self, ch: char) -> usize {
        match (self, ch) {
            (Self::Mono, _) => 6,
            (_, ' ' | '\t') => 4,
            (_, 'i' | 'l' | '!' | '.' | ',' | ':' | ';') => 4,
            _ => 6,
        }
    }
}

fn size(mark: &Annotation) -> f64 {
    let default = if mark.string("type") == "emoji" {
        36.0
    } else {
        24.0
    };
    mark.number("fontSize", default).clamp(4.0, 1000.0)
}

pub(super) fn natural_box(mark: &Annotation, [x, y]: Point) -> Option<[f64; 4]> {
    let text = mark.field("text")?.as_str()?;
    let size = size(mark);
    if mark.string("type") == "emoji" {
        return Some([x, y, size, size]);
    }
    let face = Face::of(mark);
    let mut width = 0;
    let mut lines = 0;
    for line in text.split('\n') {
        width = width.max(
            line.trim_end_matches('\r')
                .chars()
                .map(|ch| face.advance(ch))
                .sum::<usize>(),
        );
        lines += 1;
    }
    Some([x, y, (width + 1) as f64 * size / LINE, lines as f64 * size])
}

/// Break after the last fitting word. Split a word only if it exceeds a line.
fn wrap(line: &str, limit: usize, face: Face) -> (&str, &str, usize) {
    let mut width = 0;
    let mut break_at = None;
    let mut in_word = false;
    for (at, ch) in line.char_indices() {
        if ch.is_whitespace() && in_word {
            break_at = Some((at, width));
        }
        in_word = !ch.is_whitespace();
        let step = face.advance(ch);
        if at != 0 && width + step > limit {
            let (end, width) = break_at.unwrap_or((at, width));
            return (&line[..end], line[end..].trim_start(), width);
        }
        width += step;
    }
    (line, "", width)
}

// Original 5 × 7 bitmap alphabet. Each hex byte is one column, top bit first.
// Printable ASCII uses this face, and unsupported scalars use the replacement glyph.
#[rustfmt::skip]
const GLYPHS: [[u8; 5]; 95] = [
    [0,0,0,0,0], [0,0x7d,0,0,0], [0x70,0,0x70,0,0], [0x14,0x7f,0x14,0x7f,0x14],
    [0x12,0x2a,0x7f,0x2a,0x24], [0x62,0x64,0x08,0x13,0x23], [0x36,0x49,0x35,0x02,0x05],
    [0,0x70,0,0,0], [0,0x1c,0x22,0x41,0], [0,0x41,0x22,0x1c,0], [0x14,0x08,0x3e,0x08,0x14],
    [0x08,0x08,0x3e,0x08,0x08], [0,0x05,0x06,0,0], [0x08,0x08,0x08,0x08,0x08],
    [0,0x03,0x03,0,0], [0x02,0x04,0x08,0x10,0x20],
    [0x3e,0x45,0x49,0x51,0x3e], [0x00,0x21,0x7f,0x01,0x00], [0x23,0x45,0x49,0x51,0x21],
    [0x22,0x41,0x49,0x49,0x36], [0x0c,0x14,0x24,0x7f,0x04], [0x72,0x51,0x51,0x51,0x4e],
    [0x1e,0x29,0x49,0x49,0x06], [0x40,0x47,0x48,0x50,0x60], [0x36,0x49,0x49,0x49,0x36],
    [0x30,0x49,0x49,0x4a,0x3c], [0,0x36,0x36,0,0], [0,0x25,0x26,0,0], [0x08,0x14,0x22,0x41,0],
    [0x14,0x14,0x14,0x14,0x14], [0,0x41,0x22,0x14,0x08], [0x20,0x40,0x45,0x48,0x30],
    [0x3e,0x41,0x5d,0x55,0x38], [0x3f,0x48,0x48,0x48,0x3f], [0x7f,0x49,0x49,0x49,0x36],
    [0x3e,0x41,0x41,0x41,0x22], [0x7f,0x41,0x41,0x22,0x1c], [0x7f,0x49,0x49,0x49,0x41],
    [0x7f,0x48,0x48,0x48,0x40], [0x3e,0x41,0x49,0x49,0x2e], [0x7f,0x08,0x08,0x08,0x7f],
    [0x41,0x41,0x7f,0x41,0x41], [0x02,0x01,0x41,0x7e,0x40], [0x7f,0x08,0x14,0x22,0x41],
    [0x7f,0x01,0x01,0x01,0x01], [0x7f,0x20,0x10,0x20,0x7f], [0x7f,0x10,0x08,0x04,0x7f],
    [0x3e,0x41,0x41,0x41,0x3e], [0x7f,0x48,0x48,0x48,0x30], [0x3e,0x41,0x45,0x42,0x3d],
    [0x7f,0x48,0x4c,0x4a,0x31], [0x32,0x49,0x49,0x49,0x26], [0x40,0x40,0x7f,0x40,0x40],
    [0x7e,0x01,0x01,0x01,0x7e], [0x7c,0x02,0x01,0x02,0x7c], [0x7e,0x01,0x0e,0x01,0x7e],
    [0x63,0x14,0x08,0x14,0x63], [0x60,0x10,0x0f,0x10,0x60], [0x43,0x45,0x49,0x51,0x61],
    [0,0x7f,0x41,0x41,0], [0x20,0x10,0x08,0x04,0x02], [0,0x41,0x41,0x7f,0],
    [0x10,0x20,0x40,0x20,0x10], [1,1,1,1,1], [0,0x40,0x20,0,0],
    [0x02,0x15,0x15,0x15,0x0f], [0x7f,0x09,0x11,0x11,0x0e], [0x0e,0x11,0x11,0x11,0x02],
    [0x0e,0x11,0x11,0x09,0x7f], [0x0e,0x15,0x15,0x15,0x0c], [0x08,0x3f,0x48,0x40,0x20],
    [0x19,0x25,0x25,0x25,0x3e], [0x7f,0x08,0x10,0x10,0x0f], [0,0x5f,0x01,0,0],
    [0x02,0x01,0x11,0x5e,0], [0x7f,0x04,0x0a,0x11,0], [0,0x7e,1,0,0],
    [0x1f,0x10,0x0c,0x10,0x0f], [0x1f,0x08,0x10,0x10,0x0f], [0x0e,0x11,0x11,0x11,0x0e],
    [0x3f,0x24,0x24,0x24,0x18], [0x18,0x24,0x24,0x24,0x3f], [0x1f,0x08,0x10,0x10,0x08],
    [0x09,0x15,0x15,0x15,0x02], [0x10,0x7e,0x11,0x01,0x02], [0x1e,0x01,0x01,0x02,0x1f],
    [0x1c,0x02,0x01,0x02,0x1c], [0x1e,0x01,0x06,0x01,0x1e], [0x11,0x0a,0x04,0x0a,0x11],
    [0x39,0x05,0x05,0x05,0x3e], [0x11,0x13,0x15,0x19,0x11], [0x08,0x36,0x41,0x41,0],
    [0,0,0x7f,0,0], [0,0x41,0x41,0x36,0x08], [0x20,0x40,0x20,0x10,0x20],
];

fn glyph(ch: char) -> [u8; 5] {
    match ch {
        ' '..='~' => GLYPHS[ch as usize - 32],
        ch if ch.is_whitespace() => [0; 5],
        _ => [0x7f, 0x41, 0x49, 0x41, 0x7f],
    }
}

pub(super) fn corners([x, y, w, h]: [f64; 4]) -> [Point; 4] {
    [[x, y], [x + w, y], [x + w, y + h], [x, y + h]]
}

struct Painter<'a> {
    image: &'a mut Image,
    place: &'a dyn Fn(Point) -> Point,
    bounds: [f64; 4],
    opacity: f64,
}

impl Painter<'_> {
    fn rect(&mut self, [x, y, w, h]: [f64; 4], mut color: [u8; 4]) {
        let [left, top, width, height] = self.bounds;
        let right = (x + w).min(left + width);
        let bottom = (y + h).min(top + height);
        let x = x.max(left);
        let y = y.max(top);
        if right > x && bottom > y && color[3] != 0 {
            color[3] = (f64::from(color[3]) * self.opacity).round() as u8;
            let points = corners([x, y, right - x, bottom - y]).map(self.place);
            polygon(self.image, &points, color);
        }
    }
}

#[inline(never)]
pub(super) fn draw(image: &mut Image, mark: &Annotation, origin: Rect) -> Result<()> {
    let kind = mark.string("type");
    if !matches!(kind, "text" | "emoji") {
        return Err(Error::Unsupported);
    }
    let text = mark
        .field("text")
        .and_then(Value::as_str)
        .ok_or(Error::Unsupported)?;
    let explicit = mark.array::<4>("rect");
    let bounds @ [x, y, w, h] = explicit
        .or_else(|| {
            natural_box(
                mark,
                mark.field("points")?
                    .as_array()?
                    .first()
                    .and_then(super::array)?,
            )
        })
        .ok_or(Error::InvalidData)?;
    if w <= 0.0 || h <= 0.0 {
        return Err(Error::InvalidData);
    }
    let path = corners(bounds);
    let place = placement(mark, &path, [f64::from(origin.x), f64::from(origin.y)])?;
    let mut painter = Painter {
        image,
        place: &place,
        bounds,
        opacity: mark.number("opacity", 1.0).clamp(0.0, 1.0),
    };
    if kind == "emoji" {
        return draw_emoji(&mut painter, [x, y], w.min(h), text);
    }
    let color = |key| Rgba::parse(mark.string(key)).map(Rgba::bgra);
    if let Some(fill) = color("fillColor") {
        painter.rect(bounds, fill);
    }
    let ink = color("fontColor")
        .or_else(|| color("color"))
        .unwrap_or([0, 0, 0, 255]);
    let flag = |key| mark.field(key).and_then(Value::as_bool) == Some(true);
    let bold = flag("bold") || mark.string("style") == "Bold";
    let italic = flag("italic");
    let underline = flag("underline");
    let strike = flag("strike");
    let face = Face::of(mark);
    let cell = size(mark) / LINE;
    let line_height = LINE * cell;
    let limit = (w / cell).floor().max(1.0) as usize;
    let mut lines = Vec::new();
    let visible_lines = (h / line_height).ceil() as usize;
    'paragraphs: for paragraph in text.split('\n') {
        let mut remaining = paragraph.trim_end_matches('\r');
        loop {
            let (line, rest, width) = wrap(remaining, limit, face);
            lines.push((line, width));
            if lines.len() == visible_lines {
                break 'paragraphs;
            }
            if rest.is_empty() {
                break;
            }
            remaining = rest;
        }
    }
    let spare = (h - lines.len() as f64 * line_height).max(0.0);
    let top = y + match mark.string("verticalAlign") {
        "middle" | "center" => spare / 2.0,
        "bottom" => spare,
        _ => 0.0,
    };
    let align = mark.string("align");
    for (row, (line, width)) in lines.into_iter().enumerate() {
        let y = top + row as f64 * line_height;
        if y >= painter.bounds[1] + h {
            break;
        }
        let width = width as f64 * cell;
        let spare = (w - width).max(0.0);
        let start = x + match align {
            "center" => spare / 2.0,
            "right" => spare,
            _ => 0.0,
        };
        let mut cursor = start;
        for ch in line.chars() {
            let glyph = glyph(ch);
            for row in 0..7 {
                let mut bits = 0u8;
                for (col, bitmap) in glyph.iter().enumerate() {
                    bits |= ((bitmap >> (6 - row)) & 1) << col;
                }
                if face == Face::Serif && matches!(row, 0 | 6) && ch.is_ascii_alphabetic() {
                    bits |= (bits << 1 | bits >> 1) & 31;
                }
                if bold {
                    bits |= bits << 1;
                }
                if italic {
                    bits <<= (6 - row) / 3;
                }
                let top = y + row as f64 * cell;
                while bits != 0 {
                    let from = bits.trailing_zeros();
                    let len = (bits >> from).trailing_ones();
                    painter.rect(
                        [
                            cursor + f64::from(from) * cell,
                            top,
                            f64::from(len) * cell,
                            cell,
                        ],
                        ink,
                    );
                    bits &= !(((1u16 << len) - 1) << from) as u8;
                }
            }
            cursor += face.advance(ch) as f64 * cell;
        }
        if underline {
            painter.rect([start, y + 8.0 * cell, width, cell], ink);
        }
        if strike {
            painter.rect([start, y + 3.0 * cell, width, cell], ink);
        }
    }
    Ok(())
}

// Indexed bitmap art keeps the exported colors and silhouette independent of OS fonts.
type Bitmap = [&'static [u8; 10]; 10];
const SMILE: Bitmap = [
    b"...1111...",
    b"..111111..",
    b".11111111.",
    b".11211211.",
    b"1112112111",
    b"1111111111",
    b".13111131.",
    b".11333311.",
    b"..111111..",
    b"...1111...",
];
const HEART: Bitmap = [
    b".44....44.",
    b"4444..4444",
    b"4444444444",
    b"4444444444",
    b".44444444.",
    b"..444444..",
    b"...4444...",
    b"....44....",
    b"..........",
    b"..........",
];
const CHECK: Bitmap = [
    b"..........",
    b"........55",
    b".......55.",
    b"......55..",
    b".....55...",
    b"55..55....",
    b".5555.....",
    b"..55......",
    b"..........",
    b"..........",
];
const STAR: Bitmap = [
    b"....11....",
    b"....11....",
    b"...1111...",
    b"1111111111",
    b".11111111.",
    b"..111111..",
    b".11111111.",
    b".111..111.",
    b".11....11.",
    b"..........",
];

fn draw_emoji(painter: &mut Painter<'_>, [x, y]: Point, size: f64, text: &str) -> Result<()> {
    let bitmap = match text.trim_end_matches('\u{fe0f}') {
        "😀" | "😃" | "😄" | "🙂" | "😊" => &SMILE,
        "❤" | "♥" => &HEART,
        "✓" | "✔" | "✅" => &CHECK,
        "⭐" | "★" | "🌟" => &STAR,
        _ => return Err(Error::Unsupported),
    };
    let colors = [
        [18, 195, 255, 255],
        [24, 38, 62, 255],
        [39, 56, 145, 255],
        [72, 49, 225, 255],
        [63, 151, 41, 255],
    ];
    let cell = size / 10.0;
    for (row, pixels) in bitmap.iter().enumerate() {
        for (col, &value) in pixels.iter().enumerate() {
            if value != b'.' {
                let color = colors[(value - b'1') as usize];
                painter.rect(
                    [x + col as f64 * cell, y + row as f64 * cell, cell, cell],
                    color,
                );
            }
        }
    }
    Ok(())
}
