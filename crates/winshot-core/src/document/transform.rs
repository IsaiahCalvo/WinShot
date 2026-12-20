use super::{Annotation, Point, Project};
use crate::{Error, Result, geometry::Rect};
use serde_json::{Value, json};
use std::sync::Arc;

#[derive(Clone, Copy)]
pub(super) struct Affine(pub [f64; 6]);

impl Affine {
    pub(super) fn of(mark: &Annotation) -> Self {
        Self(
            mark.array("pageTransform")
                .unwrap_or([1.0, 0.0, 0.0, 1.0, 0.0, 0.0]),
        )
    }
    pub(super) fn at(self, [x, y]: Point) -> Point {
        let [a, b, c, d, e, f] = self.0;
        [a * x + c * y + e, b * x + d * y + f]
    }
    // Apply the embedded transform first, then the new page operation.
    pub(super) fn then(self, next: Self) -> Self {
        let [a, b, c, d, e, f] = self.0;
        let [g, h, i, j, k, l] = next.0;
        Self([
            g * a + i * b,
            h * a + j * b,
            g * c + i * d,
            h * c + j * d,
            g * e + i * f + k,
            h * e + j * f + l,
        ])
    }

    pub(super) fn put(self, mark: &mut Annotation) -> Result<()> {
        if self
            .0
            .into_iter()
            .any(|n| !n.is_finite() || n.abs() >= f64::from(i32::MAX) / 2.0)
        {
            return Err(Error::Limit);
        }
        mark.0.insert("pageTransform".into(), json!(self.0));
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CropOutcome {
    Applied,
    RequiresFlatten,
}

impl Project {
    pub fn crop(
        &mut self,
        area: Rect,
        aspect: Option<f64>,
        flatten_crossing: bool,
    ) -> Result<CropOutcome> {
        let bounds = self.source.view().bounds();
        if area.intersect(bounds) != Some(area) {
            return Err(Error::InvalidInput);
        }
        let area = match aspect {
            Some(ratio) => {
                let [x, y, width, height] =
                    [area.x, area.y, area.width, area.height].map(f64::from);
                let [x, y, w, h] = crate::geometry::crop_aspect([x, y, width, height], ratio)
                    .ok_or(Error::InvalidInput)?;
                Rect {
                    x: x.ceil() as i32,
                    y: y.ceil() as i32,
                    width: (x + w).floor() as i32 - x.ceil() as i32,
                    height: (y + h).floor() as i32 - y.ceil() as i32,
                }
            }
            None => area,
        };
        let (right, bottom) = area.edges().ok_or(Error::InvalidInput)?;
        let mut retained = Vec::new();
        let mut crossing = false;
        for mark in &self.schema.annotations {
            if mark.is_guide() {
                continue;
            }
            let Some([x, y, w, h]) = mark.bounds()? else {
                crossing = true;
                continue;
            };
            let [left, top, right, bottom] = [area.x, area.y, right, bottom].map(f64::from);
            if x > right || y > bottom || x + w < left || y + h < top {
                continue;
            }
            crossing |= x < left || y < top || x + w > right || y + h > bottom;
            let mut mark = mark.clone();
            let shift = Affine([1.0, 0.0, 0.0, 1.0, -left, -top]);
            Affine::of(&mark).then(shift).put(&mut mark)?;
            retained.push(mark);
        }
        if crossing && !flatten_crossing {
            return Ok(CropOutcome::RequiresFlatten);
        }
        let image = if crossing {
            let mut staged = self.clone();
            staged.set_page_bounds(None)?;
            let rendered = staged.flatten(false)?;
            retained.clear();
            rendered.view().crop(area)?
        } else {
            self.source.view().crop(area)?
        };
        self.set_page_bounds(None)?;
        self.source = Arc::new(image);
        self.schema.annotations = retained;
        if crossing {
            self.images.clear();
            self.schema.extra.remove("backdrop");
        }
        Ok(CropOutcome::Applied)
    }

    pub fn transform_with_marks(&mut self, operation: super::SourceTransform) -> Result<()> {
        let view = self.source.view();
        let w = view.width() as f64;
        let h = view.height() as f64;
        let transform = Affine(match operation {
            super::SourceTransform::Clockwise => [0.0, 1.0, -1.0, 0.0, h, 0.0],
            super::SourceTransform::CounterClockwise => [0.0, -1.0, 1.0, 0.0, 0.0, w],
            super::SourceTransform::FlipHorizontal => [-1.0, 0.0, 0.0, 1.0, w, 0.0],
            super::SourceTransform::FlipVertical => [1.0, 0.0, 0.0, -1.0, 0.0, h],
        });
        let mut next = self.clone();
        next.transform_source(operation)?;
        next.transform_page(transform)?;
        *self = next;
        Ok(())
    }

    pub fn resize_with_marks(&mut self, width: u32, height: Option<u32>) -> Result<()> {
        let old = self.source.view();
        let height = height.unwrap_or_else(|| {
            (f64::from(width) * old.height() as f64 / old.width() as f64)
                .round()
                .max(1.0) as u32
        });
        let transform = Affine([
            f64::from(width) / old.width() as f64,
            0.0,
            0.0,
            f64::from(height) / old.height() as f64,
            0.0,
            0.0,
        ]);
        let mut next = self.clone();
        next.source = Arc::new(old.resize(width, height)?);
        next.transform_page(transform)?;
        *self = next;
        Ok(())
    }

    fn transform_page(&mut self, transform: Affine) -> Result<()> {
        if let Some(page) = self.page_bounds()? {
            let (r, b) = page.edges().ok_or(Error::InvalidInput)?;
            let [x, y] = transform.at([f64::from(page.x), f64::from(page.y)]);
            let [r, b] = transform.at([f64::from(r), f64::from(b)]);
            let [l, t, r, b] = [
                x.min(r).floor(),
                y.min(b).floor(),
                x.max(r).ceil(),
                y.max(b).ceil(),
            ];
            if [l, t, r, b]
                .into_iter()
                .any(|n| n < f64::from(i32::MIN) || n > f64::from(i32::MAX))
            {
                return Err(Error::Limit);
            }
            self.set_page_bounds(Some(Rect {
                x: l as i32,
                y: t as i32,
                width: (r - l) as i32,
                height: (b - t) as i32,
            }))?;
        }
        for mark in &mut self.schema.annotations {
            Affine::of(mark).then(transform).put(mark)?;
        }
        Ok(())
    }

    /// Resize around a fixed handle, optionally applying a uniform factor.
    pub fn resize_marks(
        &mut self,
        indices: &[usize],
        anchor: Point,
        handle: Point,
        pointer: Point,
        constrain: bool,
    ) -> Result<()> {
        if ![anchor, handle, pointer]
            .into_iter()
            .flatten()
            .all(f64::is_finite)
        {
            return Err(Error::InvalidInput);
        }
        let ratio = |i: usize| {
            let original: f64 = handle[i] - anchor[i];
            if original.abs() < 1e-6 {
                1.0
            } else {
                let factor = (pointer[i] - anchor[i]) / original;
                factor.signum() * factor.abs().max(0.001)
            }
        };
        let [mut x, mut y] = [ratio(0), ratio(1)];
        if constrain {
            let factor = if (handle[0] - anchor[0]).abs() < 1e-6 {
                y.abs()
            } else if (handle[1] - anchor[1]).abs() < 1e-6 {
                x.abs()
            } else {
                x.abs().min(y.abs())
            };
            x = factor.copysign(x);
            y = factor.copysign(y);
        }
        let transform = Affine([x, 0.0, 0.0, y, anchor[0] * (1.0 - x), anchor[1] * (1.0 - y)]);
        let mut staged = Vec::new();
        for i in self.select(&[], indices, false) {
            let mut mark = self.schema.annotations[i].clone();
            if mark.string("type") == "text"
                && let Some(rect @ [x, y, w, h]) = mark.array::<4>("rect")
                && w > 0.0
                && h > 0.0
            {
                let corners = super::text::corners(rect);
                let place = super::render::placement(&mark, &corners, [0.0; 2])?;
                let before = corners.map(place);
                let after = before.map(|point| transform.at(point));
                let axis = |end: usize, length: f64| -> Result<[f64; 3]> {
                    let [dx, dy] = [after[end][0] - after[0][0], after[end][1] - after[0][1]];
                    let [u, v] = [before[end][0] - before[0][0], before[end][1] - before[0][1]];
                    let new_length = length * dx.hypot(dy) / u.hypot(v);
                    if !new_length.is_finite() || new_length <= 0.0 {
                        return Err(Error::InvalidInput);
                    }
                    Ok([dx / new_length, dy / new_length, new_length])
                };
                let [a, b, width] = axis(1, w)?;
                let [c, d, height] = axis(3, h)?;
                let [left, top] = after[0];
                mark.0.retain(|key, _| {
                    !["rect", "pageTransform", "angle", "tx", "ty"]
                        .iter()
                        .any(|name| key.eq_ignore_ascii_case(name))
                });
                mark.0.insert("rect".into(), json!([x, y, width, height]));
                Affine([a, b, c, d, left - a * x - c * y, top - b * x - d * y]).put(&mut mark)?;
            } else {
                Affine::of(&mark).then(transform).put(&mut mark)?;
            }
            staged.push((i, mark));
        }
        for (i, mark) in staged {
            self.schema.annotations[i] = mark;
        }
        Ok(())
    }

    /// Insert a decoded file as an editable layer at its original scale.
    pub fn insert_image(&mut self, bytes: &[u8], position: Point) -> Result<usize> {
        if !position.into_iter().all(f64::is_finite) {
            return Err(Error::InvalidInput);
        }
        let image = crate::pixels::decode_image(bytes)?;
        let view = image.view();
        let rect = [
            position[0],
            position[1],
            view.width() as f64,
            view.height() as f64,
        ];
        let asset = self.add_image(image)?;
        let index = self.schema.annotations.len();
        let z = self
            .schema
            .annotations
            .iter()
            .map(|mark| mark.number("z", 0.0))
            .fold(0.0, f64::max)
            + 1.0;
        let mut mark = Annotation::new("image");
        for (key, value) in [
            ("image", json!(asset)),
            ("rect", json!(rect)),
            ("z", Value::from(z)),
        ] {
            mark.0.insert(key.into(), value);
        }
        self.schema.annotations.push(mark);
        Ok(index)
    }
}
