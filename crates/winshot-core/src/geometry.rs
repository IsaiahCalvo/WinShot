#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

impl Rect {
    pub fn edges(self) -> Option<(i32, i32)> {
        if self.width <= 0 || self.height <= 0 {
            return None;
        }
        Some((
            self.x.checked_add(self.width)?,
            self.y.checked_add(self.height)?,
        ))
    }

    pub fn intersect(self, other: Self) -> Option<Self> {
        let (right, bottom) = self.edges()?;
        let (other_right, other_bottom) = other.edges()?;
        let x = self.x.max(other.x);
        let y = self.y.max(other.y);
        let width = right.min(other_right).checked_sub(x)?;
        let height = bottom.min(other_bottom).checked_sub(y)?;
        (width > 0 && height > 0).then_some(Self {
            x,
            y,
            width,
            height,
        })
    }

    pub fn contains(self, x: i32, y: i32) -> bool {
        self.edges()
            .is_some_and(|(right, bottom)| x >= self.x && x < right && y >= self.y && y < bottom)
    }

    pub fn nudge(self, dx: i32, dy: i32, bounds: Self) -> Option<Self> {
        self.edges()?;
        let (right, bottom) = bounds.edges()?;
        if self.width > bounds.width || self.height > bounds.height {
            return None;
        }
        Some(Self {
            x: self
                .x
                .saturating_add(dx)
                .clamp(bounds.x, right - self.width),
            y: self
                .y
                .saturating_add(dy)
                .clamp(bounds.y, bottom - self.height),
            ..self
        })
    }

    pub fn snap(self, targets: &[Self], distance: u32, bounds: Self) -> Option<Self> {
        let (right, bottom) = self.edges()?;
        let best = |low: i32, high: i32, axis: bool| {
            targets
                .iter()
                .filter_map(|target| {
                    let (r, b) = target.edges()?;
                    Some(if axis { [target.x, r] } else { [target.y, b] })
                })
                .flatten()
                .flat_map(|edge| [edge.checked_sub(low), edge.checked_sub(high)])
                .flatten()
                .filter(|delta| delta.unsigned_abs() <= distance)
                .min_by_key(|delta| delta.unsigned_abs())
                .unwrap_or(0)
        };
        self.nudge(
            best(self.x, right, true),
            best(self.y, bottom, false),
            bounds,
        )
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Display {
    pub pixels: Rect,
    pub scale: f64,
}

impl Display {
    pub fn local_points_to_pixels(self, x: f64, y: f64) -> Option<(i32, i32)> {
        if !self.scale.is_finite() || self.scale <= 0.0 {
            return None;
        }
        let convert = |value: f64, origin: i32| {
            let pixel = (value * self.scale).round_ties_even() + f64::from(origin);
            ((f64::from(i32::MIN)..=f64::from(i32::MAX)).contains(&pixel)).then_some(pixel as i32)
        };
        Some((convert(x, self.pixels.x)?, convert(y, self.pixels.y)?))
    }
}

pub fn desktop_to_bitmap(crop: Rect, desktop: Rect) -> Option<Rect> {
    let inside = desktop.intersect(crop)?;
    Some(Rect {
        x: inside.x - desktop.x,
        y: inside.y - desktop.y,
        ..inside
    })
}

pub fn downscale_size(size: [i32; 2], scale: f64) -> Option<[i32; 2]> {
    if !scale.is_finite() || scale <= 0.0 || size.iter().any(|&n| n <= 0) {
        return None;
    }
    Some(if scale <= 1.01 {
        size
    } else {
        size.map(|n| (f64::from(n) / scale).round_ties_even().max(1.0) as i32)
    })
}

#[derive(Clone, Copy, Debug)]
pub enum NudgeKey {
    Left,
    Right,
    Up,
    Down,
    Shrink,
    Grow,
}

pub fn selection_nudge(
    rect: Rect,
    bounds: Rect,
    key: NudgeKey,
    shift: bool,
    control: bool,
) -> Option<Rect> {
    rect.edges()?;
    bounds.edges()?;
    let step = if shift { 10 } else { 1 };
    let (dx, dy) = match key {
        NudgeKey::Left => (-step, 0),
        NudgeKey::Right => (step, 0),
        NudgeKey::Up => (0, -step),
        NudgeKey::Down => (0, step),
        NudgeKey::Shrink | NudgeKey::Grow => {
            let amount = if matches!(key, NudgeKey::Shrink) {
                -step
            } else {
                step
            };
            let grown = Rect {
                x: rect.x.saturating_sub(amount),
                y: rect.y.saturating_sub(amount),
                width: rect.width.saturating_add(2 * amount),
                height: rect.height.saturating_add(2 * amount),
            };
            return Some(grown.intersect(bounds).unwrap_or(rect));
        }
    };
    if control {
        let resized = Rect {
            width: rect.width.saturating_add(dx).max(1),
            height: rect.height.saturating_add(dy).max(1),
            ..rect
        };
        Some(resized.intersect(bounds).unwrap_or(rect))
    } else {
        rect.nudge(dx, dy, bounds)
    }
}

pub const RECORDING_RATIOS: [(&str, Option<f64>); 14] = [
    ("Freeform", None),
    ("1:1", Some(1.0)),
    ("5:4", Some(1.25)),
    ("4:3", Some(4.0 / 3.0)),
    ("7:5", Some(1.4)),
    ("3:2", Some(1.5)),
    ("16:10", Some(1.6)),
    ("16:9", Some(16.0 / 9.0)),
    ("1.85:1", Some(1.85)),
    ("2.35:1", Some(2.35)),
    ("4:5", Some(0.8)),
    ("3:4", Some(0.75)),
    ("2:3", Some(2.0 / 3.0)),
    ("9:16", Some(9.0 / 16.0)),
];

pub const CAPTURE_RATIOS: [usize; 12] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 13];

/// Largest centered rectangle with the requested width-to-height ratio.
pub fn crop_aspect([x, y, width, height]: [f64; 4], ratio: f64) -> Option<[f64; 4]> {
    if ![x, y, width, height, ratio].into_iter().all(f64::is_finite)
        || width <= 0.0
        || height <= 0.0
        || ratio <= 0.0
    {
        return None;
    }
    let w = width.min(height * ratio);
    let h = height.min(width / ratio);
    let l = x + (width - w) / 2.0;
    let t = y + (height - h) / 2.0;
    (l.is_finite() && t.is_finite() && w > 0.0 && h > 0.0).then_some([l, t, w, h])
}

pub fn fit_aspect(region: Rect, bounds: Rect, index: usize) -> Option<Rect> {
    region.edges()?;
    let (right, bottom) = bounds.edges()?;
    let Some(ratio) = RECORDING_RATIOS.get(index).and_then(|preset| preset.1) else {
        return Some(region);
    };
    if bounds.width < 2 || bounds.height < 2 {
        return Some(region);
    }
    let mut width = region.width;
    let mut height = (f64::from(width) / ratio).round_ties_even() as i32;
    if height > bounds.height || height < 2 {
        height = region.height.clamp(2, bounds.height);
        width = (f64::from(height) * ratio).round_ties_even() as i32;
    }
    if width > bounds.width {
        width = bounds.width;
        height = (f64::from(width) / ratio).round_ties_even() as i32;
    }
    width = width.clamp(2, bounds.width);
    height = height.clamp(2, bounds.height);
    let center = |origin: i32, old: i32, new: i32, low: i32, high: i32| {
        (i64::from(origin) + i64::from(old / 2) - i64::from(new / 2))
            .clamp(i64::from(low), i64::from(high - new)) as i32
    };
    Some(Rect {
        x: center(region.x, region.width, width, bounds.x, right),
        y: center(region.y, region.height, height, bounds.y, bottom),
        width,
        height,
    })
}

/// Last accepted physical selection. A disconnected display can leave no intersection.
#[derive(Default)]
pub struct PreviousRegion(Option<Rect>);

impl PreviousRegion {
    pub fn accept(&mut self, region: Rect) -> Option<()> {
        region.edges()?;
        self.0 = Some(region);
        Some(())
    }

    pub fn repeat(&self, desktop: Rect) -> Option<Rect> {
        self.0?.intersect(desktop)
    }
}

#[derive(Clone, Copy, Debug)]
pub enum RegionEdge {
    Left,
    Right,
    Top,
    Bottom,
}

/// Resolve a drag from its original bounds, so the opposite edge stays fixed
/// when the pointer crosses it. The pointer is a physical edge coordinate.
pub fn drag_edge(rect: Rect, edge: RegionEdge, pointer: i32, screen: Rect) -> Option<Rect> {
    let rect = rect.intersect(screen)?;
    let (right, bottom) = rect.edges()?;
    let (screen_right, screen_bottom) = screen.edges()?;
    let span = |anchor, low, high, increasing| {
        let moving = pointer.clamp(low, high);
        if moving == anchor {
            if (increasing && anchor < high) || anchor == low {
                (anchor, anchor + 1)
            } else {
                (anchor - 1, anchor)
            }
        } else {
            (moving.min(anchor), moving.max(anchor))
        }
    };
    let (x, right, y, bottom) = match edge {
        RegionEdge::Left | RegionEdge::Right => {
            let left = matches!(edge, RegionEdge::Left);
            let (x, r) = span(
                if left { right } else { rect.x },
                screen.x,
                screen_right,
                !left,
            );
            (x, r, rect.y, bottom)
        }
        RegionEdge::Top | RegionEdge::Bottom => {
            let top = matches!(edge, RegionEdge::Top);
            let (y, b) = span(
                if top { bottom } else { rect.y },
                screen.y,
                screen_bottom,
                !top,
            );
            (rect.x, right, y, b)
        }
    };
    Some(Rect {
        x,
        y,
        width: right - x,
        height: bottom - y,
    })
}

#[derive(Clone, Copy, Debug)]
pub enum DistanceUnit {
    Pixels,
    Dips { dpi: f64 },
    Points { pixels_per_point: f64 },
    Millimeters { dpi: f64 },
    Centimeters { dpi: f64 },
    Inches { dpi: f64 },
}

/// Horizontal, vertical and diagonal distances in the chosen unit.
pub fn distance_labels(a: [i32; 2], b: [i32; 2], unit: DistanceUnit) -> Option<[String; 3]> {
    let [x, y] = std::array::from_fn(|i| (f64::from(a[i]) - f64::from(b[i])).abs());
    let (numerator, denominator, suffix, decimals) = match unit {
        DistanceUnit::Pixels => (1.0, 1.0, "px", 0),
        DistanceUnit::Dips { dpi } => (96.0, dpi, "dip", 0),
        DistanceUnit::Points { pixels_per_point } => (1.0, pixels_per_point, "pt", 2),
        DistanceUnit::Millimeters { dpi } => (25.4, dpi, "mm", 2),
        DistanceUnit::Centimeters { dpi } => (2.54, dpi, "cm", 2),
        DistanceUnit::Inches { dpi } => (1.0, dpi, "in", 2),
    };
    if !denominator.is_finite() || denominator <= 0.0 {
        return None;
    }
    let values = [x, y, x.hypot(y)].map(|n| n * numerator / denominator);
    values
        .iter()
        .all(|n| n.is_finite())
        .then(|| values.map(|n| format!("{n:.decimals$} {suffix}")))
}
