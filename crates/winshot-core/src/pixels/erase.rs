use super::{Image, View, clipped_regions, region_bounds};
use crate::{Result, geometry::Rect};

pub(super) fn apply(image: &mut Image, rects: &[Rect]) -> Result<()> {
    let source = image.view();
    let rects = clipped_regions(source.bounds(), rects)?;
    let Some(area) = region_bounds(&rects) else {
        return Ok(());
    };
    let stride = area.width as usize;
    let index = |x: i32, y: i32| (y - area.y) as usize * stride + (x - area.x) as usize;
    let mut mask = vec![false; stride * area.height as usize];
    for rect in &rects {
        for y in rect.y..rect.y + rect.height {
            let start = index(rect.x, y);
            mask[start..start + rect.width as usize].fill(true);
        }
    }
    let available =
        |x, y| source.bounds().contains(x, y) && !(area.contains(x, y) && mask[index(x, y)]);

    // Fit every model before the first write. No fill can become another
    // rectangle's background, even when two rectangles share an edge.
    let models: Vec<_> = rects
        .iter()
        .map(|&r| Background::fit(source, r, available))
        .collect();
    for (rect, model) in rects.into_iter().zip(models) {
        for y in 0..rect.height {
            let start = index(rect.x, rect.y + y);
            let row = image.row_mut((rect.y + y) as usize);
            let x0 = rect.x as usize * 4;
            let pixels = row[x0..x0 + rect.width as usize * 4].as_chunks_mut::<4>().0;
            let pending = &mut mask[start..start + pixels.len()];
            for (x, (pixel, pending)) in pixels.iter_mut().zip(pending).enumerate() {
                if std::mem::take(pending) {
                    *pixel = model.color(x as i32, y);
                }
            }
        }
    }
    Ok(())
}

type Color = [f64; 4];

#[derive(Clone, Copy)]
struct Sample {
    x: f64,
    y: f64,
    color: Color,
}

struct Background {
    uniform: Color,
    model: Model,
}

enum Model {
    Uniform,
    Plane {
        center: Sample,
        dx: Color,
        dy: Color,
    },
    Across {
        first: Vec<Option<Sample>>,
        last: Vec<Option<Sample>>,
        horizontal: bool,
    },
}

impl Background {
    fn fit(source: View<'_>, rect: Rect, available: impl Fn(i32, i32) -> bool) -> Self {
        let (w, h) = (rect.width, rect.height);
        let mut training = Vec::new();
        let mut held_out = Vec::new();
        let mut perimeter = Vec::new();
        let mut edge = |len, position: &dyn Fn(i32, i32) -> (i32, i32)| {
            (0..len)
                .map(|offset| {
                    let mut ring = [None; 3];
                    let mut count = 0;
                    for depth in 1..=3 {
                        let (x, y) = position(offset, depth);
                        let (sx, sy) = (rect.x + x, rect.y + y);
                        if available(sx, sy) {
                            ring[count] = Some(Sample {
                                x: f64::from(x),
                                y: f64::from(y),
                                color: source.pixel(sx as usize, sy as usize).map(f64::from),
                            });
                            count += 1;
                        }
                    }
                    let full = robust_sample(ring);
                    perimeter.extend(full);
                    if count > 1 {
                        // Alternate inner and outer validation points so the fit
                        // sees both depths. Keep isolated samples for training.
                        let test = if offset % 2 == 0 { 0 } else { count - 1 };
                        held_out.push(ring[test].take().unwrap());
                    }
                    let sample = robust_sample(ring);
                    training.extend(sample);
                    (sample, full)
                })
                .unzip::<_, _, Vec<_>, Vec<_>>()
        };
        let (top, full_top) = edge(w, &|x, depth| (x, -depth));
        let (bottom, full_bottom) = edge(w, &|x, depth| (x, h - 1 + depth));
        let (left, full_left) = edge(h, &|y, depth| (-depth, y));
        let (right, full_right) = edge(h, &|y, depth| (w - 1 + depth, y));
        let mut values = Vec::with_capacity(training.len());
        let uniform = ring_color(&training, &mut values);

        let mut model = Model::Uniform;
        if training.len() >= 4 && held_out.len() >= 4 {
            // Give minority colors a vote so a thin divider isn't drowned out
            // by many identical samples from the surrounding background.
            held_out.sort_unstable_by_key(color_group);
            let mut groups = Vec::new();
            let across = |first: Vec<Option<Sample>>, last: Vec<Option<Sample>>, horizontal| {
                (first.iter().any(Option::is_some) && last.iter().any(Option::is_some)).then_some(
                    Model::Across {
                        first,
                        last,
                        horizontal,
                    },
                )
            };
            let mut score = model.error(uniform, &held_out, &mut values, &mut groups);
            for candidate in [
                Model::plane(&training),
                across(left, right, true),
                across(top, bottom, false),
            ]
            .into_iter()
            .flatten()
            {
                let error = candidate.error(uniform, &held_out, &mut values, &mut groups);
                if error + 1e-9 < score {
                    (model, score) = (candidate, error);
                }
            }
        }
        // Refit the winner on the full ring so each profile can use all
        // three observations to reject a stray edge pixel.
        let model = match model {
            Model::Uniform => model,
            Model::Plane { .. } => Model::plane(&perimeter).unwrap_or(model),
            Model::Across { horizontal, .. } => {
                let (first, last) = if horizontal {
                    (full_left, full_right)
                } else {
                    (full_top, full_bottom)
                };
                Model::Across {
                    first,
                    last,
                    horizontal,
                }
            }
        };
        Self {
            uniform: ring_color(&perimeter, &mut values),
            model,
        }
    }

    fn color(&self, x: i32, y: i32) -> [u8; 4] {
        self.model
            .at(f64::from(x), f64::from(y), self.uniform)
            .map(|channel| channel.round() as u8)
    }
}

fn ring_color(samples: &[Sample], values: &mut Vec<f64>) -> Color {
    if samples.is_empty() {
        return [0.0, 0.0, 0.0, 255.0];
    }
    std::array::from_fn(|c| {
        values.clear();
        values.extend(samples.iter().map(|sample| sample.color[c]));
        median(values)
    })
}

fn robust_sample(ring: [Option<Sample>; 3]) -> Option<Sample> {
    let mut samples = ring.into_iter().flatten();
    let first = samples.next()?;
    let Some(second) = samples.next() else {
        return Some(first);
    };
    let third = samples.next();
    let mid = |a, b, c| match c {
        Some(c) => median(&mut [a, b, c]),
        None => (a + b) / 2.0,
    };
    Some(Sample {
        x: mid(first.x, second.x, third.map(|s| s.x)),
        y: mid(first.y, second.y, third.map(|s| s.y)),
        color: std::array::from_fn(|c| {
            mid(first.color[c], second.color[c], third.map(|s| s.color[c]))
        }),
    })
}

impl Model {
    fn plane(samples: &[Sample]) -> Option<Self> {
        let n = samples.len() as f64;
        let center = Sample {
            x: samples.iter().map(|s| s.x).sum::<f64>() / n,
            y: samples.iter().map(|s| s.y).sum::<f64>() / n,
            color: std::array::from_fn(|c| samples.iter().map(|s| s.color[c]).sum::<f64>() / n),
        };
        let (mut xx, mut yy, mut xy) = (0.0, 0.0, 0.0);
        let (mut xc, mut yc) = ([0.0; 4], [0.0; 4]);
        for sample in samples {
            let (x, y) = (sample.x - center.x, sample.y - center.y);
            xx += x * x;
            yy += y * y;
            xy += x * y;
            for c in 0..4 {
                let offset = sample.color[c] - center.color[c];
                xc[c] += x * offset;
                yc[c] += y * offset;
            }
        }
        let det = xx * yy - xy * xy;
        if det <= xx * yy * 1e-10 {
            return None;
        }
        Some(Self::Plane {
            center,
            dx: std::array::from_fn(|c| (yy * xc[c] - xy * yc[c]) / det),
            dy: std::array::from_fn(|c| (xx * yc[c] - xy * xc[c]) / det),
        })
    }

    fn at(&self, x: f64, y: f64, uniform: Color) -> Color {
        match self {
            Self::Uniform => uniform,
            Self::Plane { center, dx, dy } => std::array::from_fn(|c| {
                center.color[c] + (x - center.x) * dx[c] + (y - center.y) * dy[c]
            }),
            Self::Across {
                first,
                last,
                horizontal,
            } => {
                let (along, across) = if *horizontal { (y, x) } else { (x, y) };
                let coordinate = |s: Sample| if *horizontal { s.x } else { s.y };
                let i = (along as usize).min(first.len() - 1);
                match (first[i], last[i]) {
                    (Some(a), Some(b)) => {
                        let t = ((across - coordinate(a)) / (coordinate(b) - coordinate(a)))
                            .clamp(0.0, 1.0);
                        std::array::from_fn(|c| a.color[c] + t * (b.color[c] - a.color[c]))
                    }
                    (Some(sample), None) | (None, Some(sample)) => sample.color,
                    (None, None) => uniform,
                }
            }
        }
    }

    fn error(
        &self,
        uniform: Color,
        held_out: &[Sample],
        errors: &mut Vec<f64>,
        groups: &mut Vec<f64>,
    ) -> f64 {
        groups.clear();
        for group in held_out.chunk_by(|a, b| color_group(a) == color_group(b)) {
            errors.clear();
            for sample in group {
                let color = self.at(sample.x, sample.y, uniform);
                let error: f64 = (0..3)
                    .map(|c| (color[c].clamp(0.0, 255.0) - sample.color[c]).abs())
                    .sum();
                errors.push(error / 3.0);
            }
            groups.push(median(errors));
        }
        median(groups)
    }
}

fn color_group(sample: &Sample) -> [u8; 3] {
    std::array::from_fn(|c| (sample.color[c] as u8) >> 3)
}

fn median(values: &mut [f64]) -> f64 {
    let len = values.len();
    let (lower, upper, _) = values.select_nth_unstable_by(len / 2, f64::total_cmp);
    if len % 2 == 0 {
        (lower.iter().copied().fold(f64::NEG_INFINITY, f64::max) + *upper) / 2.0
    } else {
        *upper
    }
}
