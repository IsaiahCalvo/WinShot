use crate::{geometry::Rect, pixels::View};
mod matrix;

#[derive(Debug, Eq, PartialEq)]
pub struct Detection {
    pub text: String,
    pub bounds: Rect,
}

pub fn decode_fast(view: View<'_>) -> Option<Detection> {
    let raster = Raster {
        view,
        thresholds: &[],
    };
    if view.width().min(view.height()) < 21 {
        return None;
    }
    let stride = (view.width().min(view.height()) / 300).max(1);
    if stride < 2 {
        // Wider symbols can resolve finder centers from a sparser first pass.
        // Retain the denser search for small modules and unlucky row alignment.
        if view.width().min(view.height()) >= 300
            && let Some(hit) = scan(raster, 4).0
        {
            return Some(hit);
        }
        return scan(raster, 2).0.or_else(|| scan(raster, 1).0);
    }
    let (hit, count) = scan(raster, (stride * 2).min(6));
    hit.or_else(|| {
        if count > 0 {
            scan(raster, stride.min(3)).0
        } else {
            None
        }
    })
}

pub fn decode_deep(view: View<'_>) -> Option<Detection> {
    if view.width().min(view.height()) < 21 {
        return None;
    }
    let raster = Raster {
        view,
        thresholds: &[],
    };
    if let Some(hit) = scan(raster, 1).0 {
        return Some(hit);
    }
    let columns = view.width().div_ceil(8);
    let rows = view.height().div_ceil(8);
    let mut range = vec![(255, 0); columns * rows];
    let mut thresholds = vec![128; columns * rows];
    for y in 0..view.height() {
        for x in 0..view.width() {
            let value = raster.luma(x, y);
            let cell = &mut range[y / 8 * columns + x / 8];
            cell.0 = cell.0.min(value);
            cell.1 = cell.1.max(value);
        }
    }
    if range.iter().map(|&(_, max)| max).max()? - range.iter().map(|&(min, _)| min).min()? < 14 {
        return None;
    }
    for row in 0..rows {
        for col in 0..columns {
            let (mut low, mut high) = (255, 0);
            for y in row.saturating_sub(2)..=(row + 2).min(rows - 1) {
                for x in col.saturating_sub(2)..=(col + 2).min(columns - 1) {
                    let (min, max) = range[y * columns + x];
                    low = low.min(min);
                    high = high.max(max);
                }
            }
            let i = row * columns + col;
            thresholds[i] = if high - low >= 14 {
                (u16::from(low) + u16::from(high)).div_ceil(2) as u8
            } else if col > 0 {
                thresholds[i - 1]
            } else if row > 0 {
                thresholds[i - columns]
            } else {
                128
            };
        }
    }
    scan(
        Raster {
            view,
            thresholds: &thresholds,
        },
        1,
    )
    .0
}

#[derive(Clone, Copy)]
struct Raster<'a> {
    view: View<'a>,
    thresholds: &'a [u8],
}

impl Raster<'_> {
    fn luma(self, x: usize, y: usize) -> u8 {
        let [b, g, r, _] = self.view.pixel(x, y).map(u16::from);
        ((15 * b + 75 * g + 38 * r) >> 7) as u8
    }

    fn dark(self, x: i32, y: i32) -> bool {
        let (x, y) = (x as usize, y as usize);
        let threshold = if self.thresholds.is_empty() {
            128
        } else {
            self.thresholds[y / 8 * self.view.width().div_ceil(8) + x / 8]
        };
        self.luma(x, y) < threshold
    }

    fn inside(self, x: i32, y: i32) -> bool {
        (x as usize) < self.view.width() && (y as usize) < self.view.height()
    }

    fn matches(self, p: Point, dark: bool) -> bool {
        let (x, y) = (p.0 as i32, p.1 as i32);
        self.inside(x, y) && self.dark(x, y) == dark
    }
}

#[derive(Clone, Copy, Default)]
struct Point(f32, f32);

impl Point {
    fn length(self) -> f32 {
        self.0.hypot(self.1)
    }
    fn dot(self, other: Self) -> f32 {
        self.0 * other.0 + self.1 * other.1
    }
    fn det(self, other: Self) -> f32 {
        self.0 * other.1 - self.1 * other.0
    }
}
impl std::ops::Add for Point {
    type Output = Self;
    fn add(self, p: Self) -> Self {
        Self(self.0 + p.0, self.1 + p.1)
    }
}
impl std::ops::Sub for Point {
    type Output = Self;
    fn sub(self, p: Self) -> Self {
        Self(self.0 - p.0, self.1 - p.1)
    }
}
impl std::ops::Mul<f32> for Point {
    type Output = Self;
    fn mul(self, k: f32) -> Self {
        Self(self.0 * k, self.1 * k)
    }
}
impl std::ops::Div<f32> for Point {
    type Output = Self;
    fn div(self, k: f32) -> Self {
        Self(self.0 / k, self.1 / k)
    }
}

#[derive(Clone, Copy)]
struct Finder {
    center: Point,
    pitch: f32,
    dark: bool,
    hits: u32,
}

fn scan(image: Raster<'_>, stride: usize) -> (Option<Detection>, usize) {
    let mut found = Vec::with_capacity(64);
    let width = image.view.width() as i32;
    for y in (stride / 2..image.view.height()).step_by(stride) {
        let y = y as i32;
        let mut edges = [0; 5];
        let mut last = false;
        let row = image.view.row(y as usize);
        for x in 0..=width {
            let dark = if x == width {
                !last
            } else if image.thresholds.is_empty() {
                let i = x as usize * 4;
                15 * u16::from(row[i]) + 75 * u16::from(row[i + 1]) + 38 * u16::from(row[i + 2])
                    < 128 << 7
            } else {
                image.dark(x, y)
            };
            if dark == last {
                continue;
            }
            let [a, b, c, d, e] = edges;
            if x - a >= 7 && ratio([b - a, c - b, d - c, e - d, x - e], x - a) {
                check(image, (c + d) / 2, y, x - a, &mut found);
            }
            last = dark;
            edges = [b, c, d, e, x];
        }
    }
    (
        if found.len() >= 3 {
            locate(image, &found)
        } else {
            None
        },
        found.len(),
    )
}

fn ratio([a, b, c, d, e]: [i32; 5], total: i32) -> bool {
    let margin = (total >> 1) + 2;
    let low = (total - margin).max(1);
    (7 * c - 2 * total + 2) as u32 <= (2 * total + 4) as u32
        && [a, b, d, e]
            .iter()
            .all(|x| (low..=total + margin).contains(&(7 * x)))
}

fn cross(
    image: Raster<'_>,
    x: i32,
    y: i32,
    dx: i32,
    dy: i32,
    expected: i32,
    dark: bool,
) -> Option<(f32, i32)> {
    if !image.inside(x, y) || image.dark(x, y) != dark {
        return None;
    }
    let limit = expected * 2 / 3 + 2;
    let at = |offset: i32, color: bool| {
        let (xx, yy) = (x + dx * offset, y + dy * offset);
        image.inside(xx, yy) && image.dark(xx, yy) == color
    };
    let (mut left, mut right) = (1, 1);
    while left <= limit && at(-left, dark) {
        left += 1;
    }
    while right <= limit && at(right, dark) {
        right += 1;
    }
    let core = left + right - 1;
    if core * 5 < expected || core > limit {
        return None;
    }
    let (mut a, mut b, mut d, mut e) = (0, 0, 0, 0);
    while b <= limit && at(-left - b, !dark) {
        b += 1;
    }
    while d <= limit && at(right + d, !dark) {
        d += 1;
    }
    let outer = if dx != 0 && dy != 0 {
        ((b + d + 1) / 2).max(1)
    } else {
        limit
    };
    while a < outer && at(-left - b - a, dark) {
        a += 1;
    }
    while e < outer && at(right + d + e, dark) {
        e += 1;
    }
    let width = a + b + core + d + e;
    (width * 100 >= expected * 55
        && width * 100 <= expected * 165
        && ratio([a, b, core, d, e], width))
    .then_some(((right - left) as f32 * 0.5, width))
}

fn check(image: Raster<'_>, x: i32, y: i32, width: i32, found: &mut Vec<Finder>) {
    let dark = image.dark(x, y);
    let Some((sy, vertical)) = cross(image, x, y, 0, 1, width, dark) else {
        return;
    };
    let cy = y as f32 + 0.5 + sy;
    let y = cy as i32;
    let Some((sx, horizontal)) = cross(image, x, y, 1, 0, vertical, dark) else {
        return;
    };
    let cx = x as f32 + 0.5 + sx;
    let x = cx as i32;
    if cross(image, x, y, 1, 1, width, dark).is_none()
        && cross(image, x, y, 1, -1, width, dark).is_none()
    {
        return;
    }
    let center = Point(cx, cy);
    let pitch = (horizontal + vertical) as f32 / 14.0;
    for finder in found.iter_mut() {
        let diff = center - finder.center;
        if finder.dark != dark || diff.dot(diff) > pitch * pitch * 2.0 {
            continue;
        }
        finder.hits += 1;
        let weight = 1.0 / finder.hits as f32;
        finder.center = finder.center + diff * weight;
        finder.pitch += weight * (pitch - finder.pitch);
        return;
    }
    if found.len() < 64 {
        found.push(Finder {
            center,
            pitch,
            dark,
            hits: 1,
        });
    }
}

fn locate(image: Raster<'_>, found: &[Finder]) -> Option<Detection> {
    let mut choices: Vec<(f32, Finder, Finder, Finder)> = Vec::with_capacity(13);
    for (i, &a) in found.iter().enumerate() {
        for (j, &b) in found.iter().enumerate() {
            if i == j || a.dark != b.dark || (a.pitch - b.pitch).abs() > 0.55 * a.pitch {
                continue;
            }
            let u = b.center - a.center;
            let width = u.length();
            if width < 8.0 * a.pitch || width > 215.0 * a.pitch {
                continue;
            }
            for (k, &c) in found.iter().enumerate().skip(j + 1) {
                if i == k || a.dark != c.dark || (a.pitch - c.pitch).abs() > 0.55 * a.pitch {
                    continue;
                }
                let v = c.center - a.center;
                let height = v.length();
                if height < width * 0.63 || height > width * 1.58 {
                    continue;
                }
                let skew = u.dot(v).abs() / (width * height);
                if skew > 0.38 {
                    continue;
                }
                let score = skew
                    + (width - height).abs() / (width + height)
                    + ((b.pitch - a.pitch).abs() + (c.pitch - a.pitch).abs()) / (4.0 * a.pitch)
                    + 0.5 / a.hits.min(b.hits).min(c.hits) as f32;
                let index = choices.partition_point(|item| item.0 <= score);
                if index < 12 {
                    choices.insert(
                        index,
                        if u.det(v) > 0.0 {
                            (score, a, b, c)
                        } else {
                            (score, a, c, b)
                        },
                    );
                    choices.truncate(12);
                }
            }
        }
    }
    for (_, origin, right, down) in choices {
        let (u, v) = (right.center - origin.center, down.center - origin.center);
        let pitch = (origin.pitch + right.pitch + down.pitch) / 3.0;
        let modules =
            (u.length() + v.length()) / (2.0 * pitch) * u.length() / u.0.abs().max(u.1.abs());
        let estimate = (((modules - 10.0) / 4.0).round_ties_even() as i32).clamp(1, 40);
        let radius = (estimate / 8).max(1);
        for delta in 0..=2 * radius {
            let version = estimate
                + if delta % 2 == 0 {
                    delta / 2
                } else {
                    -(delta + 1) / 2
                };
            if !(1..=40).contains(&version) {
                continue;
            }
            let grid = Grid {
                origin: origin.center,
                u,
                v,
                n: version as usize * 4 + 17,
                g: 0.0,
                h: 0.0,
            };
            if let Some(hit) = read(image, grid, origin.dark) {
                return Some(hit);
            }
            if version > 1 {
                if let Some(hit) =
                    align(image, grid, origin.dark).and_then(|grid| read(image, grid, origin.dark))
                {
                    return Some(hit);
                }
            }
        }
    }
    None
}

#[derive(Clone, Copy)]
struct Grid {
    origin: Point,
    u: Point,
    v: Point,
    n: usize,
    g: f32,
    h: f32,
}

impl Grid {
    fn map(self, x: f32, y: f32) -> Point {
        let span = (self.n - 7) as f32;
        let (s, t) = ((x - 3.5) / span, (y - 3.5) / span);
        self.origin
            + (self.u * (s * (1.0 + self.g)) + self.v * (t * (1.0 + self.h)))
                / (1.0 + self.g * s + self.h * t)
    }

    fn bounds(self, view: View<'_>) -> Rect {
        let n = self.n as f32;
        let corners = [
            self.map(0.0, 0.0),
            self.map(n, 0.0),
            self.map(0.0, n),
            self.map(n, n),
        ];
        let min_x = corners
            .iter()
            .map(|p| p.0)
            .fold(f32::INFINITY, f32::min)
            .max(0.0);
        let max_x = corners
            .iter()
            .map(|p| p.0)
            .fold(0.0, f32::max)
            .min(view.width() as f32);
        let min_y = corners
            .iter()
            .map(|p| p.1)
            .fold(f32::INFINITY, f32::min)
            .max(0.0);
        let max_y = corners
            .iter()
            .map(|p| p.1)
            .fold(0.0, f32::max)
            .min(view.height() as f32);
        let (x, y) = (
            (min_x + 0.001).floor() as i32,
            (min_y + 0.001).floor() as i32,
        );
        Rect {
            x,
            y,
            width: (max_x - 0.001).ceil() as i32 - x,
            height: (max_y - 0.001).ceil() as i32 - y,
        }
    }
}

fn align(image: Raster<'_>, grid: Grid, dark: bool) -> Option<Grid> {
    let span = (grid.n - 7) as f32;
    let t = (span - 3.0) / span;
    let p = grid.n as f32 - 6.5;
    let predicted = grid.map(p, p);
    let dx = grid.u / span;
    let dy = grid.v / span;
    let radius = (span * 0.12).clamp(4.0, 16.0);
    let mut best = 4.0;
    let mut center = Point::default();
    for y in 0..=(radius * 4.0) as i32 {
        for x in 0..=(radius * 4.0) as i32 {
            let (x, y) = (x as f32 * 0.5 - radius, y as f32 * 0.5 - radius);
            let p = predicted + dx * x + dy * y;
            if !image.matches(p, dark)
                || [dx, dy]
                    .iter()
                    .any(|&d| !image.matches(p + d, !dark) || !image.matches(p - d, !dark))
            {
                continue;
            }
            let mut score = 0.005 * (x * x + y * y);
            for j in -2i32..=2 {
                if score >= best {
                    break;
                }
                for i in -2i32..=2 {
                    if !image.matches(
                        p + dx * i as f32 + dy * j as f32,
                        if i.abs().max(j.abs()) == 1 {
                            !dark
                        } else {
                            dark
                        },
                    ) {
                        score += 1.0;
                    }
                }
            }
            if score < best {
                best = score;
                center = p;
            }
        }
    }
    if best >= 4.0 {
        return None;
    }
    let offset = |dir: Point| {
        let mut positive = 1;
        let mut negative = 1;
        while positive < 20 && image.matches(center + dir * (positive as f32 / 16.0), dark) {
            positive += 1;
        }
        while negative < 20 && image.matches(center - dir * (negative as f32 / 16.0), dark) {
            negative += 1;
        }
        (positive - negative) as f32 / 32.0
    };
    let r = center + dx * offset(dx) + dy * offset(dy) - grid.origin;
    let det = grid.u.det(grid.v);
    let (a, b) = (r.det(grid.v) / det, grid.u.det(r) / det);
    let scale = (1.0 - 2.0 * t) / (t * (1.0 - a - b));
    let (g, h) = (a * scale - 1.0, b * scale - 1.0);
    (g.abs() < 0.5 && h.abs() < 0.5).then_some(Grid { g, h, ..grid })
}

fn read(image: Raster<'_>, grid: Grid, dark: bool) -> Option<Detection> {
    let n = grid.n;
    let mut misses = 0;
    for i in 8..n - 8 {
        let color = if i % 2 == 0 { dark } else { !dark };
        let p = i as f32 + 0.5;
        misses += usize::from(!image.matches(grid.map(p, 6.5), color));
        misses += usize::from(!image.matches(grid.map(6.5, p), color));
        if misses * 100 > (n - 16) * 55 {
            return None;
        }
    }
    let mut bits = Vec::with_capacity(n * n);
    for y in 0..n {
        for x in 0..n {
            let p = grid.map(x as f32 + 0.5, y as f32 + 0.5);
            let (x, y) = (p.0 as i32, p.1 as i32);
            if !image.inside(x, y) {
                return None;
            }
            bits.push(u8::from(image.dark(x, y) == dark));
        }
    }
    let text = matrix::decode(&mut bits, n)?;
    if text.is_empty() {
        return None;
    }
    Some(Detection {
        text,
        bounds: grid.bounds(image.view),
    })
}
