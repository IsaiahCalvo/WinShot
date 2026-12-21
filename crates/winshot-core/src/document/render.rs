use super::{
    Annotation, CloudVertexFit, Project, RedactionEffect, RedactionStyle, array,
    cloud::{CloudGeometry, ellipse_geometry, rectangle_geometry, vertex_geometry},
    paths::{cloud_arc, polyline_spline},
};
use crate::{Error, Result, color::Rgba, geometry::Rect, pixels::Image};

pub type Point = [f64; 2];

#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize)]
pub struct Cubic {
    pub start: Point,
    pub first: Point,
    pub second: Point,
    pub end: Point,
}

fn interpolate(a: Point, b: Point, t: f64) -> Point {
    [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t]
}
fn distance(a: Point, b: Point) -> f64 {
    (b[0] - a[0]).hypot(b[1] - a[1])
}

impl Cubic {
    pub fn split(self, t: f64) -> (Self, Self) {
        let a = interpolate(self.start, self.first, t);
        let b = interpolate(self.first, self.second, t);
        let c = interpolate(self.second, self.end, t);
        let d = interpolate(a, b, t);
        let e = interpolate(b, c, t);
        let through = interpolate(d, e, t);
        (
            Self {
                start: self.start,
                first: a,
                second: d,
                end: through,
            },
            Self {
                start: through,
                first: e,
                second: c,
                end: self.end,
            },
        )
    }

    pub fn at(self, t: f64) -> Point {
        let a = interpolate(self.start, self.first, t);
        let b = interpolate(self.first, self.second, t);
        let c = interpolate(self.second, self.end, t);
        interpolate(interpolate(a, b, t), interpolate(b, c, t), t)
    }
}

pub fn bezier(points: &[Point]) -> Vec<Cubic> {
    points
        .windows(2)
        .enumerate()
        .map(|(i, pair)| {
            let [start, end] = [pair[0], pair[1]];
            let prior = points[i.saturating_sub(1)];
            let next = points[(i + 2).min(points.len() - 1)];
            Cubic {
                start,
                end,
                first: [
                    start[0] + (end[0] - prior[0]) / 6.0,
                    start[1] + (end[1] - prior[1]) / 6.0,
                ],
                second: [
                    end[0] - (next[0] - start[0]) / 6.0,
                    end[1] - (next[1] - start[1]) / 6.0,
                ],
            }
        })
        .collect()
}

pub fn arrow_curve(start: Point, mid: Point, end: Point) -> Cubic {
    let control = [
        mid[0] * 2.0 - (start[0] + end[0]) / 2.0,
        mid[1] * 2.0 - (start[1] + end[1]) / 2.0,
    ];
    quadratic(start, control, end)
}
fn quadratic(start: Point, control: Point, end: Point) -> Cubic {
    Cubic {
        start,
        end,
        first: interpolate(start, control, 2.0 / 3.0),
        second: interpolate(end, control, 2.0 / 3.0),
    }
}

pub fn revision_cloud(vertices: &[Point], intensity: f64) -> Vec<Cubic> {
    if vertices.len() < 3 || !vertices.iter().flatten().all(|x| x.is_finite()) {
        return Vec::new();
    }
    let spacing = 8.0 + intensity.clamp(1.0, 20.0) * 2.0;
    let twice_area: f64 = edges(vertices)
        .map(|(a, b)| a[0] * b[1] - b[0] * a[1])
        .sum();
    let outward = twice_area.signum();
    let mut result = Vec::new();
    for (a, b) in edges(vertices) {
        let length = distance(a, b);
        if length <= f64::EPSILON {
            continue;
        }
        let count = ((length / spacing).round() as usize).clamp(1, 4096);
        if result.len() + count * 2 > 100_000 {
            return Vec::new();
        }
        let depth = length / count as f64 * 0.30;
        for i in 0..count {
            let start = interpolate(a, b, i as f64 / count as f64);
            let end = interpolate(a, b, (i + 1) as f64 / count as f64);
            let [first, second, _] = cloud_arc(start, end, depth, outward as i32);
            result.extend([first, second]);
        }
    }
    result
}

fn edges(points: &[Point]) -> impl Iterator<Item = (Point, Point)> {
    points
        .iter()
        .copied()
        .zip(points.iter().copied().cycle().skip(1))
}

#[inline(never)]
pub(super) fn points(mark: &Annotation) -> Result<Vec<Point>> {
    let Some(raw) = mark.field("points").filter(|v| !v.is_null()) else {
        return Ok(Vec::new());
    };
    let raw = raw.as_array().ok_or(Error::InvalidData)?;
    if raw.len() > 100_000 {
        return Err(Error::Limit);
    }
    raw.iter()
        .map(|value| array(value).ok_or(Error::InvalidData))
        .collect()
}

#[inline(never)]
fn outline(mark: &Annotation) -> Result<(Vec<Point>, bool)> {
    let stored = points(mark)?;
    let shape = mark.string("type");
    let rect = mark.array::<4>("rect").or_else(|| {
        if matches!(shape, "text" | "emoji") {
            super::text::natural_box(mark, *stored.first()?)
        } else {
            None
        }
    });
    let mut closed = false;
    let path = match (shape, rect) {
        ("ellipse", Some([x, y, w, h])) => {
            closed = true;
            (0..64)
                .map(|i| {
                    let phase = f64::from(i) * std::f64::consts::TAU / 64.0;
                    [
                        x + w * (1.0 + phase.cos()) / 2.0,
                        y + h * (1.0 + phase.sin()) / 2.0,
                    ]
                })
                .collect()
        }
        ("polygon", _) => {
            closed = true;
            stored
        }
        ("curvedArrow", _) if stored.len() >= 3 => {
            sample(&[quadratic(stored[0], stored[1], stored[2])])
        }
        ("arrow" | "line", _) if stored.len() >= 2 && mark.array::<2>("mid").is_some() => {
            sample(&[arrow_curve(
                stored[0],
                mark.array("mid").unwrap(),
                stored[1],
            )])
        }
        ("highlighter", _) if stored.len() > 2 => sample(&bezier(&stored)),
        ("freehand", _)
            if mark.field("smooth").and_then(serde_json::Value::as_bool) == Some(true) =>
        {
            super::smooth_freehand(&stored)
        }
        ("freehand" | "highlighter", _) => stored,
        ("polyline", _)
            if mark
                .field("polylineCurved")
                .and_then(serde_json::Value::as_bool)
                == Some(true) =>
        {
            sample(&polyline_spline(
                &stored,
                mark.field("polylineCurveControls"),
            ))
        }
        (_, Some([x, y, w, h])) => {
            closed = true;
            vec![[x, y], [x + w, y], [x + w, y + h], [x, y + h]]
        }
        _ => stored,
    };
    if path.len() > 200_000 {
        return Err(Error::Limit);
    }
    if path
        .iter()
        .flatten()
        .any(|v| !v.is_finite() || v.abs() > f64::from(i32::MAX) / 2.0)
    {
        return Err(Error::Limit);
    }
    Ok((path, closed))
}

pub(super) fn cloud_fit(value: &serde_json::Value) -> Option<CloudVertexFit> {
    let field = |name: &str| {
        value
            .as_object()?
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value)
    };
    let numbers = |name| {
        field(name)?
            .as_array()?
            .iter()
            .map(serde_json::Value::as_f64)
            .collect::<Option<Vec<_>>>()
    };
    Some(CloudVertexFit {
        angles: numbers("angles")?,
        bends: numbers("bends")?,
        clearance: numbers("clearance")?,
        side: i32::try_from(field("side")?.as_i64()?).ok()?,
    })
}

#[inline(never)]
fn cloud(mark: &Annotation) -> Result<Option<(CloudGeometry, Vec<Point>)>> {
    if !mark.string("lineStyle").eq_ignore_ascii_case("cloud") {
        return Ok(None);
    }
    let intensity = mark.number("cloudIntensity", 2.0);
    let (geometry, ring) = match mark.string("type") {
        "polygon" | "polyline" => {
            let stored = points(mark)?;
            let fit = mark.field("cloudFit").and_then(cloud_fit);
            let closed = mark.string("type") == "polygon";
            let geometry = vertex_geometry(&stored, closed, intensity, fit.as_ref());
            (geometry, if closed { stored } else { Vec::new() })
        }
        "rectangle" | "ellipse" => {
            let rect @ [x, y, w, h] = mark.array("rect").ok_or(Error::InvalidData)?;
            if mark.string("type") == "ellipse" {
                (ellipse_geometry(rect, intensity), Vec::new())
            } else {
                (
                    rectangle_geometry(rect, intensity),
                    vec![[x, y], [x + w, y], [x + w, y + h], [x, y + h]],
                )
            }
        }
        _ => return Ok(None),
    };
    if geometry.strokes.is_empty()
        || geometry.strokes.iter().flatten().any(|c| {
            [c.start, c.first, c.second, c.end]
                .iter()
                .flatten()
                .any(|v| !v.is_finite() || v.abs() > f64::from(i32::MAX) / 2.0)
        })
    {
        return Err(Error::Limit);
    }
    Ok(Some((geometry, ring)))
}

#[derive(serde::Serialize)]
pub struct RevisionCloudPaths {
    pub strokes: Vec<Vec<Cubic>>,
    pub fill: Vec<Vec<Cubic>>,
}

impl Annotation {
    /// Return local-space curves for a native vector renderer.
    pub fn revision_cloud_paths(&self, filled: bool) -> Result<Option<RevisionCloudPaths>> {
        let Some((geometry, ring)) = cloud(self)? else {
            return Ok(None);
        };
        let fill = if filled && self.string("type") != "polyline" {
            geometry.fill(&ring, self.number("cloudIntensity", 2.0))
        } else {
            Vec::new()
        };
        Ok(Some(RevisionCloudPaths {
            strokes: geometry.strokes,
            fill,
        }))
    }
}

fn sample(curves: &[Cubic]) -> Vec<Point> {
    let mut result = Vec::new();
    let mut previous = None;
    for curve in curves {
        if let Some(end) = previous
            && end != curve.start
        {
            result.push(end);
        }
        previous = Some(curve.end);
        let len = distance(curve.start, curve.first)
            + distance(curve.first, curve.second)
            + distance(curve.second, curve.end);
        let steps = ((len / 2.0).ceil() as usize).clamp(1, 32);
        if result.len() + steps > 200_000 {
            // Let the caller reject the entire outline instead of drawing a truncated one.
            result.resize(200_001, [0.0; 2]);
            return result;
        }
        result.extend((0..steps).map(|i| curve.at(i as f64 / steps as f64)));
    }
    if let Some(curve) = curves.last() {
        result.push(curve.end);
    }
    result
}

fn extents(path: &[Point]) -> Option<[f64; 4]> {
    let [x, y] = *path.first()?;
    Some(
        path.iter()
            .fold([x, y, x, y], |[left, top, right, bottom], &[px, py]| {
                [left.min(px), top.min(py), right.max(px), bottom.max(py)]
            }),
    )
}

#[inline(never)]
pub(super) fn placement(
    mark: &Annotation,
    path: &[Point],
    origin: Point,
) -> Result<impl Fn(Point) -> Point + use<>> {
    let [left, top, right, bottom] = extents(path).unwrap_or([0.0; 4]);
    let [cx, cy] = [(left + right) / 2.0, (top + bottom) / 2.0];
    let angle = mark.number("angle", 0.0).to_radians();
    let (sin, cos) = angle.sin_cos();
    let tx = mark.number("tx", 0.0);
    let ty = mark.number("ty", 0.0);
    let transform = super::transform::Affine::of(mark);
    if [tx, ty, angle]
        .into_iter()
        .any(|v| !v.is_finite() || v.abs() > f64::from(i32::MAX) / 2.0)
    {
        return Err(Error::Limit);
    }
    Ok(move |[x, y]: Point| {
        let [x, y] = transform.at([
            cx + tx + (x - cx) * cos - (y - cy) * sin,
            cy + ty + (x - cx) * sin + (y - cy) * cos,
        ]);
        [x - origin[0], y - origin[1]]
    })
}

fn projection([px, py]: Point, [x, y]: Point, [u, v]: Point) -> f64 {
    let [dx, dy] = [u - x, v - y];
    let length = dx * dx + dy * dy;
    if length == 0.0 {
        0.0
    } else {
        (((px - x) * dx + (py - y) * dy) / length).clamp(0.0, 1.0)
    }
}

pub(super) fn contains(path: &[Point], [x, y]: Point) -> bool {
    edges(path)
        .filter(|(a, b)| {
            (a[1] > y) != (b[1] > y) && x < a[0] + (y - a[1]) * (b[0] - a[0]) / (b[1] - a[1])
        })
        .count()
        % 2
        != 0
}

pub(super) fn hit(mark: &Annotation, point: Point, tolerance: f64) -> Result<bool> {
    if !point.into_iter().all(f64::is_finite) || !tolerance.is_finite() || tolerance < 0.0 {
        return Err(Error::InvalidInput);
    }
    let (path, closed) = outline(mark)?;
    let place = placement(mark, &path, [0.0; 2])?;
    let path: Vec<_> = path.into_iter().map(place).collect();
    let filled = match Rgba::parse(mark.string("fillColor")) {
        Some(color) => color.bgra()[3] != 0,
        None => matches!(mark.string("fill"), "Solid" | "Quarter"),
    };
    if closed
        && (filled
            || matches!(
                mark.string("type"),
                "image"
                    | "redact"
                    | "spotlight"
                    | "magnifier"
                    | "text"
                    | "callout"
                    | "emoji"
                    | "step"
            ))
        && contains(&path, point)
    {
        return Ok(true);
    }
    let segments = if closed || path.len() == 1 {
        path.len()
    } else {
        path.len().saturating_sub(1)
    };
    let radius = mark.number("thickness", 2.0).clamp(0.0, 512.0) / 2.0 + tolerance;
    Ok(edges(&path)
        .take(segments)
        .any(|(a, b)| distance(point, interpolate(a, b, projection(point, a, b))) <= radius))
}

pub(super) fn bounds(mark: &Annotation) -> Result<Option<[f64; 4]>> {
    let (path, _) = outline(mark)?;
    let cloud = cloud(mark)?;
    let place = placement(mark, &path, [0.0; 2])?;
    let path = if let Some((geometry, _)) = cloud {
        geometry
            .strokes
            .iter()
            .flat_map(|curves| sample(curves))
            .collect()
    } else {
        path
    };
    let path: Vec<_> = path.into_iter().map(&place).collect();
    Ok(extents(&path).map(|[x, y, r, b]| {
        let padding = if matches!(mark.string("type"), "redact" | "image") {
            0.0
        } else {
            let width = mark.number("thickness", 2.0).clamp(0.0, 512.0);
            if matches!(mark.string("type"), "arrow" | "curvedArrow")
                && width > 0.0
                && (mark.string("head") != "none"
                    || !matches!(mark.string("startHead"), "" | "none"))
            {
                (width * 3.0).max(5.0)
            } else {
                width
            }
        };
        [
            x - padding,
            y - padding,
            r - x + padding * 2.0,
            b - y + padding * 2.0,
        ]
    }))
}

pub(super) enum RedactionMask {
    Rect(Rect),
    Polygon([Point; 4]),
}

impl RedactionMask {
    pub(super) fn blackout(&self, image: &mut Image) {
        const BLACK: [u8; 4] = [0, 0, 0, 255];
        match self {
            Self::Rect(rect) => image.fill(*rect, BLACK),
            Self::Polygon(path) => polygon(image, path, BLACK),
        }
    }

    fn covers(&self, x: i32, y: i32) -> bool {
        match self {
            Self::Rect(rect) => rect.contains(x, y),
            Self::Polygon(path) => contains(path, [f64::from(x) + 0.5, f64::from(y) + 0.5]),
        }
    }
}

pub(super) fn redaction_masks(
    image: &Image,
    mark: &Annotation,
    origin: Rect,
    sample_pixel_centers: bool,
) -> Result<Vec<RedactionMask>> {
    let [x, y, w, h] = mark.array::<4>("rect").ok_or(Error::InvalidData)?;
    if w <= 0.0 || h <= 0.0 {
        return Err(Error::InvalidData);
    }
    let corners = |x, y, r, b| [[x, y], [r, y], [r, b], [x, b]];
    let outer = corners(x, y, x + w, y + h);
    let place = placement(mark, &outer, [f64::from(origin.x), f64::from(origin.y)])?;
    let text_only = mark.text_only()?;
    let mask = |path: [Point; 4]| {
        let path = path.map(&place);
        let mut extents = extents(&path).unwrap();
        let axis_aligned =
            edges(&path).all(|(a, b)| (a[0] - b[0]).abs() < 1e-7 || (a[1] - b[1]).abs() < 1e-7);
        // OCR masks and legacy lens sampling use pixel centers, matching
        // the rasterizer's coverage rule for polygons.
        if axis_aligned && (text_only || sample_pixel_centers) {
            extents = extents.map(|edge| (edge - 0.5).ceil());
        }
        let bounds = integer_bounds(image, extents)?;
        Some(if axis_aligned {
            RedactionMask::Rect(bounds)
        } else {
            RedactionMask::Polygon(path)
        })
    };
    if !text_only {
        return Ok(mask(outer).into_iter().collect());
    }
    let mut masks = Vec::new();
    for rect in mark.text_rects()? {
        let (right, bottom) = rect.edges().unwrap();
        let left = f64::from(rect.x).max(0.0);
        let top = f64::from(rect.y).max(0.0);
        let right = f64::from(right).min(w);
        let bottom = f64::from(bottom).min(h);
        if right > left && bottom > top {
            masks.extend(mask(corners(x + left, y + top, x + right, y + bottom)));
        }
    }
    Ok(masks)
}

fn redact(image: &mut Image, mark: &Annotation, origin: Rect) -> Result<()> {
    let masks = redaction_masks(image, mark, origin, false)?;
    if masks.is_empty() {
        return Ok(());
    }
    let effect = mark.redaction_effect()?;
    let legacy = if effect.is_none() {
        Some(mark.redaction_style()?)
    } else {
        None
    };
    let effect = effect.unwrap_or_else(|| legacy.unwrap().effect());
    if effect == RedactionEffect::Blackout {
        for mask in masks {
            mask.blackout(image);
        }
        return Ok(());
    }
    let rects = masks
        .into_iter()
        .map(|mask| match mask {
            RedactionMask::Rect(rect) => Ok(rect),
            RedactionMask::Polygon(_) => Err(Error::Unsupported),
        })
        .collect::<Result<Vec<_>>>()?;
    if effect == RedactionEffect::Erase {
        return image.erase_regions(&rects);
    }
    let strength = mark.number("strength", 45.0).clamp(1.0, 100.0);
    let cell = mark.redaction_size("pixelateSize", 2)?;
    let radius = mark.redaction_size("blurRadius", 1)?;
    let default_cell = 2 + (strength * 0.28).round_ties_even() as u32;
    let default_radius = 1 + (strength * 0.24).round_ties_even() as u32;
    if let Some(style) = legacy.filter(|_| radius.is_none() && cell.is_none()) {
        if !mark.text_only()? {
            let rect = rects[0];
            let seed = mark.number("seed", 0.0) as i32;
            match style {
                RedactionStyle::SecureBlur => {
                    image.pixelate(rect, default_cell.max(3), Some(seed))?;
                    image.gaussian_blur(rect, (default_radius / 2).max(2))?;
                }
                RedactionStyle::SmoothBlur => image.gaussian_blur(rect, default_radius)?,
                RedactionStyle::Pixelate => image.pixelate(rect, default_cell, Some(seed))?,
                RedactionStyle::Blackout => unreachable!(),
            }
            let (right, bottom) = rect.edges().unwrap();
            for y in rect.y..bottom {
                for pixel in image.row_mut(y as usize)[rect.x as usize * 4..right as usize * 4]
                    .chunks_exact_mut(4)
                {
                    pixel[3] = 255;
                }
            }
            return Ok(());
        }
    }
    match effect {
        RedactionEffect::Blur => image.blur_regions(&rects, radius.unwrap_or(default_radius)),
        RedactionEffect::Pixelate => {
            let seed = mark
                .field("seed")
                .and_then(|value| value.as_u64().or_else(|| value.as_i64().map(|n| n as u64)))
                .unwrap_or(0);
            image.pixelate_regions(&rects, cell.unwrap_or(default_cell), Some(seed))
        }
        RedactionEffect::Blackout | RedactionEffect::Erase => unreachable!(),
    }
}

pub(super) fn draw(
    image: &mut Image,
    mark: &Annotation,
    origin: Rect,
    project: &Project,
    protected: &[RedactionMask],
) -> Result<()> {
    let kind = mark.string("type");
    if kind == "redact" {
        return redact(image, mark, origin);
    }
    let (path, closed) = outline(mark)?;
    let origin = [f64::from(origin.x), f64::from(origin.y)];
    let place = placement(mark, &path, origin)?;
    let path: Vec<_> = path.into_iter().map(&place).collect();
    let color = |key| Rgba::parse(mark.string(key)).map(Rgba::bgra);
    let opacity = mark.number("opacity", 1.0).clamp(0.0, 1.0);
    let apply_opacity = |mut pixel: [u8; 4]| {
        pixel[3] = (f64::from(pixel[3]) * opacity).round() as u8;
        pixel
    };
    let stroke = apply_opacity(color("color").unwrap_or([0, 0, 255, 255]));
    let width = mark.number("thickness", 2.0).clamp(0.0, 512.0);
    let fill = || {
        color("fillColor")
            .map(apply_opacity)
            .or_else(|| match mark.string("fill") {
                "Solid" => Some(stroke),
                "Quarter" => Some([stroke[0], stroke[1], stroke[2], stroke[3] / 4]),
                _ => None,
            })
    };
    if let Some((geometry, ring)) = cloud(mark)? {
        if closed && let Some(fill) = fill().filter(|p| p[3] != 0) {
            let figures: Vec<_> = geometry
                .fill(&ring, mark.number("cloudIntensity", 2.0))
                .iter()
                .map(|curves| sample(curves).into_iter().map(&place).collect::<Vec<_>>())
                .collect();
            fill_paths(image, &figures, fill)?;
        }
        if width > 0.0 {
            for curves in geometry.strokes {
                let stroke_points: Vec<_> = sample(&curves).into_iter().map(&place).collect();
                stroke_path(image, &stroke_points, false, width, stroke, "");
            }
        }
        return Ok(());
    }
    match kind {
        "image" => {
            let [left, top, w, h] = mark.array::<4>("rect").ok_or(Error::InvalidData)?;
            if w <= 0.0 || h <= 0.0 {
                return Err(Error::InvalidData);
            }
            let [x0, y0] = place([left, top]);
            let [x1, y1] = place([left + w, top]);
            let [x2, y2] = place([left, top + h]);
            let (a, b, c, d) = (x1 - x0, y1 - y0, x2 - x0, y2 - y0);
            let determinant = a * d - b * c;
            if determinant.abs() < 1e-10 {
                return Err(Error::InvalidData);
            }
            let flip_x = mark.field("flipX").and_then(serde_json::Value::as_bool) == Some(true);
            let flip_y = mark.field("flipY").and_then(serde_json::Value::as_bool) == Some(true);
            let index = mark
                .field("image")
                .and_then(serde_json::Value::as_u64)
                .ok_or(Error::InvalidData)?;
            let source = project
                .images
                .get(usize::try_from(index).map_err(|_| Error::InvalidData)?)
                .ok_or(Error::InvalidData)?
                .view();
            let [x, y, right, bottom] = extents(&path).ok_or(Error::InvalidData)?;
            let Some(area) = integer_bounds(image, [x, y, right, bottom]) else {
                return Ok(());
            };
            if right <= x || bottom <= y {
                return Err(Error::InvalidData);
            }
            let alpha = mark.number("alpha", 1.0).clamp(0.0, 1.0);
            for yy in area.y..area.y + area.height {
                for xx in area.x..area.x + area.width {
                    let x = f64::from(xx) + 0.5 - x0;
                    let y = f64::from(yy) + 0.5 - y0;
                    let mut u = (x * d - y * c) / determinant;
                    let mut v = (y * a - x * b) / determinant;
                    if !(0.0..1.0).contains(&u) || !(0.0..1.0).contains(&v) {
                        continue;
                    }
                    if flip_x {
                        u = 1.0 - u;
                    }
                    if flip_y {
                        v = 1.0 - v;
                    }
                    let sx = (u * source.width() as f64) as usize;
                    let sy = (v * source.height() as f64) as usize;
                    let mut pixel =
                        source.pixel(sx.min(source.width() - 1), sy.min(source.height() - 1));
                    pixel[3] = (f64::from(pixel[3]) * alpha).round() as u8;
                    blend(image, xx, yy, pixel);
                }
            }
        }
        "spotlight" => {
            let bounds = image.view().bounds();
            for py in 0..bounds.height {
                for px in 0..bounds.width {
                    if !contains(&path, [f64::from(px) + 0.5, f64::from(py) + 0.5]) {
                        blend(image, px, py, [0, 0, 0, 153]);
                    }
                }
            }
        }
        "magnifier" => {
            let sample = points(mark)?.first().copied().ok_or(Error::InvalidData)?;
            let [x, y, w, h] = mark.array::<4>("rect").ok_or(Error::InvalidData)?;
            let center = place([x + w / 2.0, y + h / 2.0]);
            let sample = place(sample);
            let zoom = mark.number("magnification", 2.0).clamp(1.0, 16.0);
            let [left, top, right, bottom] = extents(&path).ok_or(Error::InvalidData)?;
            let Some(area) = integer_bounds(image, [left, top, right, bottom]) else {
                return Ok(());
            };
            let mut lens = Image::new(area.width as u32, area.height as u32)?;
            let [rx, ry] = [(right - left) / 2.0, (bottom - top) / 2.0];
            if rx <= 0.0 || ry <= 0.0 {
                return Err(Error::InvalidData);
            }
            let source = image.view();
            for yy in 0..area.height {
                for xx in 0..area.width {
                    let dx = f64::from(xx + area.x) + 0.5 - center[0];
                    let dy = f64::from(yy + area.y) + 0.5 - center[1];
                    if (dx / rx).hypot(dy / ry) > 1.0 {
                        continue;
                    }
                    let sx = ((sample[0] + dx / zoom).floor() as i32)
                        .clamp(0, source.width() as i32 - 1);
                    let sy = ((sample[1] + dy / zoom).floor() as i32)
                        .clamp(0, source.height() as i32 - 1);
                    let pixel = if protected.iter().any(|mask| mask.covers(sx, sy)) {
                        [0, 0, 0, 255]
                    } else {
                        source.pixel(sx as usize, sy as usize)
                    };
                    lens.set(xx as usize, yy as usize, pixel);
                }
            }
            for y in 0..area.height {
                for x in 0..area.width {
                    blend(
                        image,
                        x + area.x,
                        y + area.y,
                        lens.view().pixel(x as usize, y as usize),
                    );
                }
            }
        }
        "arrow" | "curvedArrow" | "line" | "rectangle" | "ellipse" | "polygon" | "polyline"
        | "freehand" | "highlighter" => {
            if path.is_empty() {
                return Err(Error::InvalidData);
            }
            if matches!(kind, "freehand" | "highlighter") && width > 0.0 {
                return ink(
                    image,
                    mark,
                    &path,
                    &place,
                    width,
                    stroke,
                    kind == "highlighter",
                );
            }
            if closed && let Some(fill) = fill() {
                polygon(image, &path, fill);
            }
            if width > 0.0 {
                stroke_path(
                    image,
                    &path,
                    closed,
                    width,
                    stroke,
                    mark.string("lineStyle"),
                );
                if path.len() >= 2 {
                    let last = path.len() - 1;
                    let end = mark.string("head");
                    let end = if end.is_empty() && matches!(kind, "arrow" | "curvedArrow") {
                        "solidTriangle"
                    } else {
                        end
                    };
                    head(image, path[last - 1], path[last], width, stroke, end);
                    head(
                        image,
                        path[1],
                        path[0],
                        width,
                        stroke,
                        mark.string("startHead"),
                    );
                }
            }
        }
        _ => return Err(Error::Unsupported),
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn ink(
    image: &mut Image,
    mark: &Annotation,
    path: &[Point],
    place: &impl Fn(Point) -> Point,
    width: f64,
    color: [u8; 4],
    multiply: bool,
) -> Result<()> {
    let [x, y, r, b] = extents(path).ok_or(Error::InvalidData)?;
    let pen_aspect = mark.number("penAspect", 1.0).clamp(0.125, 8.0);
    let a = width / 2.0;
    let Some(area) = integer_bounds(
        image,
        [x - a, y - a * pen_aspect, r + a, b + a * pen_aspect],
    ) else {
        return Ok(());
    };
    let mut mask = Image::new(area.width as u32, area.height as u32)?;
    let offset = |[x, y]: Point| [x - f64::from(area.x), y - f64::from(area.y)];
    let local: Vec<_> = path.iter().copied().map(offset).collect();
    if pen_aspect == 1.0 {
        stroke_path(
            &mut mask,
            &local,
            false,
            width,
            [255; 4],
            mark.string("lineStyle"),
        );
    } else {
        let transformed: Vec<_> = local.iter().map(|&[x, y]| [x, y / pen_aspect]).collect();
        for y in 0..area.height {
            for x in 0..area.width {
                if touches(
                    &transformed,
                    [f64::from(x) + 0.5, (f64::from(y) + 0.5) / pen_aspect],
                    a,
                ) {
                    mask.set(x as usize, y as usize, [255; 4]);
                }
            }
        }
    }
    if let Some(cuts) = mark.field("inkCuts").and_then(serde_json::Value::as_array) {
        for cut in cuts {
            let fields = Annotation(cut.as_object().ok_or(Error::InvalidData)?.clone());
            let rx = fields.number("width", 0.0) / 2.0;
            let ry = fields.number("height", 0.0) / 2.0;
            if rx <= 0.0 || ry <= 0.0 {
                return Err(Error::InvalidData);
            }
            let points: Vec<_> = points(&fields)?
                .into_iter()
                .map(place)
                .map(offset)
                .collect();
            let Some([x, y, r, b]) = extents(&points) else {
                continue;
            };
            let Some(cut_area) = integer_bounds(&mask, [x - rx, y - ry, r + rx, b + ry]) else {
                continue;
            };
            let normalized: Vec<_> = points.iter().map(|&[x, y]| [x / rx, y / ry]).collect();
            for y in cut_area.y..cut_area.y + cut_area.height {
                for x in cut_area.x..cut_area.x + cut_area.width {
                    if touches(
                        &normalized,
                        [(f64::from(x) + 0.5) / rx, (f64::from(y) + 0.5) / ry],
                        1.0,
                    ) {
                        mask.set(x as usize, y as usize, [0; 4]);
                    }
                }
            }
        }
    }
    for y in 0..area.height {
        for x in 0..area.width {
            if mask.view().pixel(x as usize, y as usize)[3] == 0 {
                continue;
            }
            let [x, y] = [x + area.x, y + area.y];
            let mut pixel = color;
            if multiply {
                let dst = image.view().pixel(x as usize, y as usize);
                for channel in 0..3 {
                    let mixed = 255 * 255 - u32::from(dst[3]) * (255 - u32::from(dst[channel]));
                    pixel[channel] = ((u32::from(pixel[channel]) * mixed + 32512) / 65025) as u8;
                }
            }
            blend(image, x, y, pixel);
        }
    }
    Ok(())
}

fn touches(path: &[Point], p: Point, radius: f64) -> bool {
    edges(path)
        .take(path.len().saturating_sub(1).max(1))
        .any(|(a, b)| distance(p, interpolate(a, b, projection(p, a, b))) <= radius)
}

fn integer_bounds(image: &Image, [x, y, r, b]: [f64; 4]) -> Option<Rect> {
    let bounds = image.view().bounds();
    let x = (x.floor() as i32).clamp(0, bounds.width);
    let y = (y.floor() as i32).clamp(0, bounds.height);
    let r = (r.ceil() as i32).clamp(x, bounds.width);
    let b = (b.ceil() as i32).clamp(y, bounds.height);
    (r > x && b > y).then_some(Rect {
        x,
        y,
        width: r - x,
        height: b - y,
    })
}

#[inline(never)]
pub(super) fn blend(image: &mut Image, x: i32, y: i32, p: [u8; 4]) {
    if p[3] == 255 {
        image.set(x as usize, y as usize, p);
        return;
    }
    let dst = image.view().pixel(x as usize, y as usize);
    let a = u32::from(p[3]);
    let d = u32::from(dst[3]) * (255 - a);
    let sum = a * 255 + d;
    if sum == 0 {
        return;
    }
    let mut out = [0; 4];
    for c in 0..3 {
        out[c] = ((u32::from(p[c]) * a * 255 + u32::from(dst[c]) * d + sum / 2) / sum) as u8;
    }
    out[3] = ((sum + 127) / 255) as u8;
    image.set(x as usize, y as usize, out);
}

pub(super) fn polygon(image: &mut Image, points: &[Point], color: [u8; 4]) {
    scan_fill(image, &[points], extents(points), color, true);
}

fn fill_paths(image: &mut Image, paths: &[Vec<Point>], color: [u8; 4]) -> Result<()> {
    let all: Vec<_> = paths.iter().flatten().copied().collect();
    if all.len() > 200_000 {
        return Err(Error::Limit);
    }
    let contours: Vec<_> = paths.iter().map(Vec::as_slice).collect();
    scan_fill(image, &contours, extents(&all), color, false);
    Ok(())
}

#[inline(never)]
fn scan_fill(
    image: &mut Image,
    paths: &[&[Point]],
    bounds: Option<[f64; 4]>,
    color: [u8; 4],
    even_odd: bool,
) {
    let Some(area) = bounds.and_then(|b| integer_bounds(image, b)) else {
        return;
    };
    let mut hits = Vec::new();
    for y in area.y..area.y + area.height {
        let py = f64::from(y) + 0.5;
        hits.clear();
        hits.extend(
            paths
                .iter()
                .flat_map(|path| edges(path))
                .filter_map(|(a, b)| {
                    ((a[1] > py) != (b[1] > py)).then(|| {
                        (
                            a[0] + (py - a[1]) * (b[0] - a[0]) / (b[1] - a[1]),
                            if b[1] > a[1] { 1 } else { -1 },
                        )
                    })
                }),
        );
        hits.sort_unstable_by(|a, b| a.0.total_cmp(&b.0));
        let mut winding = 0i32;
        let mut start = area.x;
        for (hit, direction) in hits.iter().copied() {
            let x = ((hit - 0.5).ceil() as i32).clamp(area.x, area.x + area.width);
            if (if even_odd { winding & 1 } else { winding }) != 0 {
                for x in start..x {
                    blend(image, x, y, color);
                }
            }
            start = x;
            winding += direction;
        }
    }
}

fn stroke_path(
    image: &mut Image,
    path: &[Point],
    closed: bool,
    width: f64,
    color: [u8; 4],
    style: &str,
) {
    let radius = width / 2.0;
    let mut prior = 0.0;
    let n = if closed || path.len() == 1 {
        path.len()
    } else {
        path.len() - 1
    };
    for (a, b) in edges(path).take(n) {
        let length = distance(a, b);
        let left = a[0].min(b[0]) - radius;
        let top = a[1].min(b[1]) - radius;
        let area = integer_bounds(
            image,
            [left, top, a[0].max(b[0]) + radius, a[1].max(b[1]) + radius],
        );
        if let Some(area) = area {
            for y in area.y..area.y + area.height {
                for x in area.x..area.x + area.width {
                    let p = [f64::from(x) + 0.5, f64::from(y) + 0.5];
                    let t = if length == 0.0 {
                        0.0
                    } else {
                        (((p[0] - a[0]) * (b[0] - a[0]) + (p[1] - a[1]) * (b[1] - a[1]))
                            / (length * length))
                            .clamp(0.0, 1.0)
                    };
                    let phase = (prior + length * t) / width;
                    let visible = match style {
                        "dashed" => phase % 6.0 < 4.0,
                        "dotted" => phase % 3.0 < 1.0,
                        _ => true,
                    };
                    if visible && distance(p, interpolate(a, b, t)) <= radius {
                        blend(image, x, y, color);
                    }
                }
            }
        }
        prior += length;
    }
}

fn head(image: &mut Image, a: Point, tip: Point, width: f64, color: [u8; 4], style: &str) {
    let len = distance(a, tip);
    if len == 0.0 {
        return;
    }
    let (dx, dy) = ((tip[0] - a[0]) / len, (tip[1] - a[1]) / len);
    let span = (width * 3.0).max(5.0);
    let at = |back: f64, side: f64| {
        [
            tip[0] - dx * back - dy * side,
            tip[1] - dy * back + dx * side,
        ]
    };
    let (left, right) = (at(span, span / 2.0), at(span, -span / 2.0));
    match style {
        "solidTriangle" => polygon(image, &[tip, left, right], color),
        "vShape" => stroke_path(image, &[left, tip, right], false, width, color, ""),
        "openTriangle" => stroke_path(image, &[left, tip, right], true, width, color, ""),
        "horizontalLine" => stroke_path(
            image,
            &[at(0.0, span / 2.0), at(0.0, -span / 2.0)],
            false,
            width,
            color,
            "",
        ),
        "openCircle" => {
            let circle: Vec<_> = (0..24)
                .map(|i| {
                    let phase = f64::from(i) * std::f64::consts::TAU / 24.0;
                    at(span / 2.0 * (1.0 + phase.cos()), span / 2.0 * phase.sin())
                })
                .collect();
            stroke_path(image, &circle, true, width, color, "");
        }
        _ => (),
    }
}
