use super::{Annotation, Point, render};
use crate::{Error, Result};
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Callout {
    pub tip: Point,
    pub knee: Point,
    pub join: Point,
    pub text_box: [f64; 4],
}

impl Callout {
    pub fn layout(tip: Point, knee: Point, [x, y, w, h]: [f64; 4]) -> Result<Self> {
        if ![tip[0], tip[1], knee[0], knee[1], x, y, w, h]
            .into_iter()
            .all(f64::is_finite)
            || w < 20.0
            || h < 20.0
        {
            return Err(Error::InvalidInput);
        }
        let (r, b) = (x + w, y + h);
        let ring = [[x, y], [r, y], [r, b], [x, b]];
        let border = |[u, v]: Point| -> Point {
            let points = [
                [x, v.clamp(y, b)],
                [r, v.clamp(y, b)],
                [u.clamp(x, r), y],
                [u.clamp(x, r), b],
            ];
            points
                .into_iter()
                .min_by(|&[a, b], &[c, d]| (a - u).hypot(b - v).total_cmp(&(c - u).hypot(d - v)))
                .unwrap()
        };
        let delta = [knee[0] - tip[0], knee[1] - tip[1]];
        let intersects = ring
            .iter()
            .copied()
            .zip(ring.into_iter().cycle().skip(1))
            .any(|(a, b)| {
                let edge = [b[0] - a[0], b[1] - a[1]];
                let gap = [a[0] - tip[0], a[1] - tip[1]];
                let cross = |[p, q]: Point, [r, s]: Point| p * s - q * r;
                let denom = cross(delta, edge);
                denom != 0.0
                    && (0.0..=1.0).contains(&(cross(gap, edge) / denom))
                    && (0.0..=1.0).contains(&(cross(gap, delta) / denom))
            });
        let (join, knee) =
            if delta[0].hypot(delta[1]) <= 2.0 || intersects || render::contains(&ring, knee) {
                let join = border(tip);
                let [dx, dy] = [tip[0] - join[0], tip[1] - join[1]];
                let len = dx.hypot(dy);
                let d = if len >= 21.0 {
                    (len / 2.0).max(10.0)
                } else {
                    (len - 11.0).max(5.5)
                };
                let knee = if len > 0.0 {
                    [join[0] + dx * d / len, join[1] + dy * d / len]
                } else {
                    join
                };
                (join, knee)
            } else {
                (border(knee), knee)
            };
        Ok(Self {
            tip,
            knee,
            join,
            text_box: [x, y, w, h],
        })
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct CounterBadge {
    pub center: Point,
    pub tip: Point,
    pub radius: f64,
    pub label: String,
}

impl Annotation {
    pub fn callout(&self) -> Result<Callout> {
        if self.string("type") != "callout" {
            return Err(Error::InvalidInput);
        }
        let points = render::points(self)?;
        let &[tip, knee] = points.first_chunk::<2>().ok_or(Error::InvalidData)?;
        Callout::layout(tip, knee, self.array("rect").ok_or(Error::InvalidData)?)
    }

    pub fn update_callout(
        &mut self,
        tip: Point,
        knee: Point,
        text_box: [f64; 4],
    ) -> Result<Callout> {
        if self.string("type") != "callout" || !self.editable() {
            return Err(Error::InvalidInput);
        }
        let layout = Callout::layout(tip, knee, text_box)?;
        let [x, y, _, _] = text_box;
        put(self, "points", json!([layout.tip, layout.knee, [x, y]]));
        put(self, "rect", json!(text_box));
        Ok(layout)
    }

    pub fn counter_badge(&self) -> Result<CounterBadge> {
        if !matches!(self.string("type"), "counter" | "step") {
            return Err(Error::InvalidInput);
        }
        let [x, y] = render::points(self)?
            .first()
            .copied()
            .ok_or(Error::InvalidData)?;
        let radius = self.number("thickness", 14.0).clamp(4.0, 512.0);
        let center = [x + radius, y + radius];
        let (sin, cos) = self.number("pointerAngle", 225.0).to_radians().sin_cos();
        let tip = [
            center[0] + 1.5 * radius * cos,
            center[1] + 1.5 * radius * sin,
        ];
        let label = self
            .field("counterLabel")
            .and_then(Value::as_str)
            .map_or_else(
                || {
                    self.field("number")
                        .and_then(Value::as_i64)
                        .unwrap_or(1)
                        .to_string()
                },
                str::to_owned,
            );
        Ok(CounterBadge {
            center,
            tip,
            radius,
            label,
        })
    }

    pub fn aim_counter(&mut self, point: Point) -> Result<()> {
        let badge = self.counter_badge()?;
        if !self.editable() || !point.into_iter().all(f64::is_finite) || point == badge.center {
            return Err(Error::InvalidInput);
        }
        let [x, y] = point;
        let [cx, cy] = badge.center;
        put(
            self,
            "pointerAngle",
            json!((y - cy).atan2(x - cx).to_degrees().rem_euclid(360.0)),
        );
        Ok(())
    }
}

pub(super) fn put(mark: &mut Annotation, field: &str, value: Value) {
    mark.0.retain(|key, _| !key.eq_ignore_ascii_case(field));
    mark.0.insert(field.into(), value);
}
