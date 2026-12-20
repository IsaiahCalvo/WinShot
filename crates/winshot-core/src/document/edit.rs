use super::{Annotation, Project};
use crate::{Error, Result};

#[derive(Clone, Copy, Debug)]
pub enum LayerMove {
    Forward,
    Front,
    Backward,
    Back,
}

fn set_number(mark: &mut Annotation, field: &str, value: f64) {
    let key = mark
        .0
        .keys()
        .find(|key| key.eq_ignore_ascii_case(field))
        .cloned()
        .unwrap_or_else(|| field.into());
    mark.0.insert(key, serde_json::Value::from(value));
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RedactionStyle {
    Blackout,
    Pixelate,
    SecureBlur,
    SmoothBlur,
}

impl RedactionStyle {
    pub fn is_visual_effect(self) -> bool {
        self == Self::SmoothBlur
    }
}

impl Annotation {
    pub fn redaction_style(&self) -> Result<RedactionStyle> {
        if self.string("type") != "redact" {
            return Err(Error::InvalidInput);
        }
        match self.string("style") {
            "BlackOut" => Ok(RedactionStyle::Blackout),
            "Pixelate" | "" => Ok(RedactionStyle::Pixelate),
            "BlurSecure" => Ok(RedactionStyle::SecureBlur),
            "BlurSmooth" => Ok(RedactionStyle::SmoothBlur),
            _ => Err(Error::Unsupported),
        }
    }

    pub(super) fn is_guide(&self) -> bool {
        self.string("type").eq_ignore_ascii_case("guide")
    }

    pub(super) fn editable(&self) -> bool {
        !self.is_guide()
            && !self
                .field("locked")
                .and_then(serde_json::Value::as_bool)
                .unwrap_or(false)
    }
}

impl Project {
    /// Selection indices refer to the annotation list before the operation.
    pub fn reorder(&mut self, selected: &[usize], movement: LayerMove) {
        let marks = &mut self.schema.annotations;
        let selected = selection(marks, selected);
        if !selected.iter().any(|x| *x) {
            return;
        }
        let mut order: Vec<_> = (0..marks.len()).collect();
        order.sort_by(|&a, &b| {
            marks[a]
                .number("z", 0.0)
                .total_cmp(&marks[b].number("z", 0.0))
        });
        match movement {
            LayerMove::Front => order.sort_by_key(|&i| selected[i]),
            LayerMove::Back => order.sort_by_key(|&i| !selected[i]),
            LayerMove::Forward => {
                for i in (1..order.len()).rev() {
                    if selected[order[i - 1]] && !selected[order[i]] {
                        order.swap(i - 1, i);
                    }
                }
            }
            LayerMove::Backward => {
                for i in 1..order.len() {
                    if selected[order[i]] && !selected[order[i - 1]] {
                        order.swap(i - 1, i);
                    }
                }
            }
        }
        for (z, i) in order.into_iter().enumerate() {
            set_number(&mut marks[i], "z", z as f64);
        }
    }

    /// Copies geometry and style and puts the copies above the existing marks.
    /// Embedded images are immutable and can safely share their asset index.
    pub fn duplicate(
        &mut self,
        selected: &[usize],
        offset: [f64; 2],
    ) -> Result<std::ops::Range<usize>> {
        let marks = &mut self.schema.annotations;
        let first = marks.len();
        if !offset.iter().all(|v| v.is_finite()) {
            return Err(Error::InvalidInput);
        }
        let mut indices = selected.to_vec();
        indices.sort_unstable();
        indices.dedup();
        indices.retain(|&i| marks.get(i).is_some_and(|mark| !mark.is_guide()));
        indices.sort_by(|&a, &b| {
            marks[a]
                .number("z", 0.0)
                .total_cmp(&marks[b].number("z", 0.0))
        });
        let mut copies = Vec::with_capacity(indices.len());
        for i in indices {
            let mut mark = marks[i].clone();
            let x = mark.number("tx", 0.0) + offset[0];
            let y = mark.number("ty", 0.0) + offset[1];
            if [x, y]
                .iter()
                .any(|v| !v.is_finite() || v.abs() > f64::from(i32::MAX) / 2.0)
            {
                return Err(Error::Limit);
            }
            if mark.field("pageTransform").is_some() {
                use super::transform::Affine;
                Affine::of(&mark)
                    .then(Affine([1.0, 0.0, 0.0, 1.0, offset[0], offset[1]]))
                    .put(&mut mark)?;
            } else {
                set_number(&mut mark, "tx", x);
                set_number(&mut mark, "ty", y);
            }
            copies.push(mark);
        }
        if !copies.is_empty() {
            let mut order: Vec<_> = (0..first).collect();
            order.sort_by(|&a, &b| {
                marks[a]
                    .number("z", 0.0)
                    .total_cmp(&marks[b].number("z", 0.0))
            });
            for (z, i) in order.into_iter().enumerate() {
                set_number(&mut marks[i], "z", z as f64);
            }
            for (i, mark) in copies.iter_mut().enumerate() {
                set_number(mark, "z", (first + i) as f64);
            }
            marks.extend(copies);
        }
        Ok(first..marks.len())
    }

    pub fn delete_selected(&mut self, selected: &[usize]) -> usize {
        let marks = &mut self.schema.annotations;
        let before = marks.len();
        let mut flags = selection(marks, selected).into_iter();
        marks.retain(|_| !flags.next().unwrap());
        before - marks.len()
    }
}

fn selection(marks: &[Annotation], selected: &[usize]) -> Vec<bool> {
    let mut flags = vec![false; marks.len()];
    for &i in selected {
        if let Some(mark) = marks.get(i) {
            flags[i] = mark.editable();
        }
    }
    flags
}

#[derive(Clone, Copy, Debug)]
pub enum SourceTransform {
    Clockwise,
    CounterClockwise,
    FlipHorizontal,
    FlipVertical,
}

impl Project {
    pub fn set_page_bounds(&mut self, bounds: Option<crate::geometry::Rect>) -> Result<()> {
        if let Some(area) = bounds {
            super::checked_page(area)?;
            self.schema.extra.insert(
                "pageBounds".into(),
                serde_json::json!([area.x, area.y, area.width, area.height]),
            );
        } else {
            self.schema.extra.remove("pageBounds");
        }
        Ok(())
    }

    /// Transform only the underlying image. Marks stay in page coordinates.
    pub fn transform_source(&mut self, transform: SourceTransform) -> Result<()> {
        let (turns, flip_x, flip_y) = match transform {
            SourceTransform::Clockwise => (1, false, false),
            SourceTransform::CounterClockwise => (3, false, false),
            SourceTransform::FlipHorizontal => (0, true, false),
            SourceTransform::FlipVertical => (0, false, true),
        };
        self.source = std::sync::Arc::new(self.source.view().transform(turns, flip_x, flip_y)?);
        Ok(())
    }
}
