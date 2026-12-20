use super::{Annotation, Point, Project, labels::put as set, render};
use crate::{Error, Result};
use serde_json::{Value, json};

fn add([x, y]: Point, [u, v]: Point) -> Point {
    [x + u, y + v]
}

fn sub([x, y]: Point, [u, v]: Point) -> Point {
    [x - u, y - v]
}

fn rotate([x, y]: Point, sin: f64, cos: f64) -> Point {
    [x * cos - y * sin, x * sin + y * cos]
}

fn valid(point: Point) -> bool {
    point
        .into_iter()
        .all(|v| v.is_finite() && v.abs() < f64::from(i32::MAX) / 2.0)
}

fn rect_contains([x, y, w, h]: [f64; 4], [u, v]: Point) -> bool {
    x <= u && u <= x + w && y <= v && v <= y + h
}

impl Annotation {
    pub fn bounds(&self) -> Result<Option<[f64; 4]>> {
        render::bounds(self)
    }

    pub fn hit(&self, point: Point, tolerance: f64) -> Result<bool> {
        render::hit(self, point, tolerance)
    }

    /// Updates the point the shaft must cross halfway between the endpoints.
    pub fn bend(&mut self, point: Point, straight_within: f64) -> Result<()> {
        let points = render::points(self)?;
        let [a, b] = *points.first_chunk::<2>().ok_or(Error::InvalidInput)?;
        if !matches!(self.string("type"), "arrow" | "line")
            || !valid(point)
            || !straight_within.is_finite()
            || straight_within < 0.0
        {
            return Err(Error::InvalidInput);
        }
        let [x, y] = sub(b, a);
        let [u, v] = sub(point, a);
        let length = x.hypot(y);
        let midpoint = if length == 0.0 || (x * v - y * u).abs() <= straight_within * length {
            Value::Null
        } else {
            json!(point)
        };
        set(self, "mid", midpoint);
        Ok(())
    }

    /// Splices vertices without changing the shape's open or closed status.
    pub fn splice_vertices(
        &mut self,
        range: std::ops::Range<usize>,
        replacement: &[Point],
    ) -> Result<()> {
        let minimum = match self.string("type") {
            "polygon" => 3,
            "polyline" => 2,
            _ => return Err(Error::InvalidInput),
        };
        let mut points = render::points(self)?;
        if range.start > range.end
            || range.end > points.len()
            || points.len() - range.len() + replacement.len() < minimum
            || !replacement.iter().copied().all(valid)
        {
            return Err(Error::InvalidInput);
        }
        points.splice(range, replacement.iter().copied());
        set(self, "points", json!(points));
        set(self, "polylineCurveControls", Value::Null);
        set(self, "cloudFit", Value::Null);
        Ok(())
    }

    pub fn split_curve(&mut self, segment: usize, fraction: f64) -> Result<()> {
        if self.string("type") != "polyline"
            || self.field("polylineCurved") != Some(&Value::Bool(true))
            || !(0.0 < fraction && fraction < 1.0)
        {
            return Err(Error::InvalidInput);
        }
        let mut vertices = render::points(self)?;
        let mut segments =
            super::paths::polyline_spline(&vertices, self.field("polylineCurveControls"));
        let c = *segments.get(segment).ok_or(Error::InvalidInput)?;
        let (first, second) = c.split(fraction);
        vertices.insert(segment + 1, first.end);
        segments.splice(segment..=segment, [first, second]);
        let controls: Vec<_> = segments
            .into_iter()
            .map(|c| {
                let [ox, oy] = sub(c.first, c.start);
                let [ix, iy] = sub(c.second, c.end);
                json!({"outX": ox, "outY": oy, "inX": ix, "inY": iy})
            })
            .collect();
        set(self, "points", json!(vertices));
        set(self, "polylineCurveControls", json!(controls));
        Ok(())
    }

    pub fn set_curve_handles(
        &mut self,
        segment: usize,
        outgoing: Point,
        incoming: Point,
    ) -> Result<()> {
        let vertices = render::points(self)?;
        if self.string("type") != "polyline"
            || self.field("polylineCurved") != Some(&Value::Bool(true))
            || segment >= vertices.len().saturating_sub(1)
            || !valid(outgoing)
            || !valid(incoming)
        {
            return Err(Error::InvalidInput);
        }
        let mut segments =
            super::paths::polyline_spline(&vertices, self.field("polylineCurveControls"));
        segments[segment].first = add(segments[segment].start, outgoing);
        segments[segment].second = add(segments[segment].end, incoming);
        let controls: Vec<_> = segments
            .into_iter()
            .map(|c| {
                let [ox, oy] = sub(c.first, c.start);
                let [ix, iy] = sub(c.second, c.end);
                json!({"outX": ox, "outY": oy, "inX": ix, "inY": iy})
            })
            .collect();
        set(self, "polylineCurveControls", json!(controls));
        Ok(())
    }

    /// Adds an elliptical eraser gesture in the ink mark's local coordinates.
    pub fn cut_ink(&mut self, path: &[Point], size: Point) -> Result<()> {
        if !self.editable()
            || !matches!(self.string("type"), "freehand" | "highlighter")
            || path.is_empty()
            || !path.iter().copied().all(valid)
            || !valid(size)
            || size.into_iter().any(|axis| axis <= 0.0)
        {
            return Err(Error::InvalidInput);
        }
        let mut cuts = self
            .field("inkCuts")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        cuts.push(json!({"points":path,"width":size[0],"height":size[1]}));
        set(self, "inkCuts", Value::Array(cuts));
        Ok(())
    }

    fn group_id(&self) -> Option<u64> {
        self.field("group").and_then(Value::as_u64)
    }
}

impl Project {
    pub fn pick(&self, point: Point, tolerance: f64) -> Result<Option<usize>> {
        let mut top = None;
        let mut z = f64::NEG_INFINITY;
        for (index, mark) in self.schema.annotations.iter().enumerate() {
            let level = mark.number("z", 0.0);
            if mark.editable() && level >= z && mark.hit(point, tolerance)? {
                top = Some(index);
                z = level;
            }
        }
        Ok(top)
    }

    pub fn select(&self, current: &[usize], hits: &[usize], additive: bool) -> Vec<usize> {
        let marks = &self.schema.annotations;
        let mut selected = vec![false; marks.len()];
        for &i in current.iter().filter(|_| additive) {
            if let Some(slot) = selected.get_mut(i) {
                *slot = true;
            }
        }
        let mut visited = vec![false; marks.len()];
        for &index in hits {
            let Some(mark) = marks.get(index).filter(|mark| mark.editable()) else {
                continue;
            };
            if visited[index] {
                continue;
            }
            let enabled = !selected[index];
            for (i, other) in marks.iter().enumerate() {
                if other.editable()
                    && (i == index
                        || mark
                            .group_id()
                            .is_some_and(|id| other.group_id() == Some(id)))
                {
                    selected[i] = enabled;
                    visited[i] = true;
                }
            }
        }
        selected
            .into_iter()
            .enumerate()
            .filter_map(|(i, selected)| selected.then_some(i))
            .collect()
    }

    pub fn marquee(&self, start: Point, end: Point) -> Result<Vec<usize>> {
        let [x, y] = [start[0].min(end[0]), start[1].min(end[1])];
        let [w, h] = [(end[0] - start[0]).abs(), (end[1] - start[1]).abs()];
        let mut hits = Vec::new();
        for (i, mark) in self
            .schema
            .annotations
            .iter()
            .enumerate()
            .filter(|(_, mark)| mark.editable())
        {
            let Some([a, b, c, d]) = mark.bounds()? else {
                continue;
            };
            let hit = if start[0] <= end[0] {
                rect_contains([x, y, w, h], [a, b]) && rect_contains([x, y, w, h], [a + c, b + d])
            } else {
                x <= a + c && a <= x + w && y <= b + d && b <= y + h
            };
            if hit {
                hits.push(i);
            }
        }
        Ok(self.select(&[], &hits, false))
    }

    pub fn lasso(&self, path: &[Point]) -> Result<Vec<usize>> {
        if path.len() < 3 || !path.iter().copied().all(valid) {
            return Err(Error::InvalidInput);
        }
        let mut hits = Vec::new();
        for (i, mark) in self
            .schema
            .annotations
            .iter()
            .enumerate()
            .filter(|(_, mark)| mark.editable())
        {
            let Some([x, y, w, h]) = mark.bounds()? else {
                continue;
            };
            if render::contains(path, [x + w / 2.0, y + h / 2.0]) {
                hits.push(i);
            }
        }
        Ok(self.select(&[], &hits, false))
    }

    /// Number a series in creation order, keeping z-order and other series intact.
    /// Alphabetic series use spreadsheet-style letters (A through Z, then AA).
    pub fn renumber_counters(&mut self, series: &str, start: u32, alphabetic: bool) -> Result<()> {
        if start == 0 {
            return Err(Error::InvalidInput);
        }
        let marks = &mut self.schema.annotations;
        let mut order: Vec<_> = marks
            .iter()
            .enumerate()
            .filter_map(|(i, mark)| {
                (matches!(mark.string("type"), "counter" | "step")
                    && mark.string("seriesId") == series)
                    .then_some(i)
            })
            .collect();
        start
            .checked_add(order.len().saturating_sub(1) as u32)
            .ok_or(Error::Limit)?;
        order.sort_by_key(|&i| {
            marks[i]
                .field("createdAt")
                .and_then(Value::as_i64)
                .unwrap_or_default()
        });
        for (ordinal, i) in order.into_iter().enumerate() {
            let number = start + ordinal as u32;
            let label = if alphabetic {
                let mut n = number;
                let mut label = Vec::new();
                while n != 0 {
                    n -= 1;
                    label.push(char::from(b'A' + (n % 26) as u8));
                    n /= 26;
                }
                label.into_iter().rev().collect()
            } else {
                number.to_string()
            };
            let mark = &mut marks[i];
            set(mark, "number", json!(number));
            set(mark, "seriesStart", json!(start));
            set(mark, "counterLabel", json!(label));
        }
        Ok(())
    }

    pub fn set_locked(&mut self, indices: &[usize], locked: bool) {
        for &index in indices {
            if let Some(mark) = self
                .schema
                .annotations
                .get_mut(index)
                .filter(|m| !m.is_guide())
            {
                set(mark, "locked", Value::Bool(locked));
            }
        }
    }

    pub fn group(&mut self, indices: &[usize], grouped: bool) -> Result<()> {
        let indices = self.select(&[], indices, false);
        let marks = &mut self.schema.annotations;
        let id = if grouped {
            let id = marks
                .iter()
                .filter_map(Annotation::group_id)
                .max()
                .unwrap_or_default();
            Value::from(id.checked_add(1).ok_or(Error::Limit)?)
        } else {
            Value::Null
        };
        for i in indices {
            set(&mut marks[i], "group", id.clone());
        }
        Ok(())
    }

    pub fn move_marks(&mut self, indices: &[usize], delta: Point) -> Result<()> {
        self.place_marks(indices, [0.0; 2], delta, 0.0)
    }

    pub fn rotate_marks(
        &mut self,
        indices: &[usize],
        pivot: Point,
        degrees: f64,
        snap: Option<f64>,
    ) -> Result<()> {
        let degrees = match snap {
            Some(step) if step.is_finite() && step > 0.0 => (degrees / step).round() * step,
            Some(_) => return Err(Error::InvalidInput),
            None => degrees,
        };
        self.place_marks(indices, pivot, [0.0; 2], degrees)
    }

    fn place_marks(
        &mut self,
        indices: &[usize],
        pivot: Point,
        delta: Point,
        angle: f64,
    ) -> Result<()> {
        if !valid(pivot) || !valid(delta) || !angle.is_finite() {
            return Err(Error::InvalidInput);
        }
        let (sin, cos) = angle.rem_euclid(360.0).to_radians().sin_cos();
        let [x, y] = add(sub(pivot, rotate(pivot, sin, cos)), delta);
        let transform = super::transform::Affine([cos, sin, -sin, cos, x, y]);
        let mut staged = Vec::new();
        for i in self.select(&[], indices, false) {
            let mut mark = self.schema.annotations[i].clone();
            super::transform::Affine::of(&mark)
                .then(transform)
                .put(&mut mark)?;
            staged.push((i, mark));
        }
        for (i, mark) in staged {
            self.schema.annotations[i] = mark;
        }
        Ok(())
    }

    pub fn erase_ink(&mut self, point: Point, tolerance: f64) -> Result<bool> {
        let mut candidate = None;
        for (i, mark) in self.schema.annotations.iter().enumerate() {
            if mark.editable()
                && matches!(mark.string("type"), "freehand" | "highlighter")
                && mark.hit(point, tolerance)?
                && candidate.is_none_or(|(_, z)| mark.number("z", 0.0) >= z)
            {
                candidate = Some((i, mark.number("z", 0.0)));
            }
        }
        Ok(candidate.is_some_and(|(i, _)| self.delete_selected(&[i]) == 1))
    }
}
