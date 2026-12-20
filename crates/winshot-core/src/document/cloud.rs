use super::{Cubic, Point, cloud_arc};

mod vertices;
pub(super) use vertices::vertex_geometry;
pub use vertices::{CloudVertexFit, vertex_cloud};

const K: f64 = 0.5522847498307936;

fn add(a: Point, b: Point, scale: f64) -> Point {
    [a[0] + b[0] * scale, a[1] + b[1] * scale]
}

fn mix(a: Point, b: Point, t: f64) -> Point {
    add(a, add(b, a, -1.0), t)
}

fn length([x, y]: Point) -> f64 {
    let max = x.abs().max(y.abs());
    if max == 0.0 {
        return 0.0;
    }
    let (x, y) = (x / max, y / max);
    (x * x + y * y).sqrt() * max
}

fn smooth(value: f64) -> f64 {
    let t = value.clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

fn split([a, b, c, d]: [Point; 4], t: f64) -> ([Point; 4], [Point; 4]) {
    let (ab, bc, cd) = (mix(a, b, t), mix(b, c, t), mix(c, d, t));
    let (left, right) = (mix(ab, bc, t), mix(bc, cd, t));
    let mid = mix(left, right, t);
    ([a, ab, left, mid], [mid, right, cd, d])
}

fn cut(lobe: &[Cubic; 3], from: f64, to: f64) -> Vec<Cubic> {
    let mut result = Vec::with_capacity(3);
    for (index, &curve) in lobe.iter().enumerate() {
        let lo = (from - index as f64).clamp(0.0, 1.0);
        let hi = (to - index as f64).clamp(0.0, 1.0);
        if hi - lo < 1e-9 {
            continue;
        }
        let mut points = [curve.start, curve.first, curve.second, curve.end];
        if hi < 1.0 {
            points = split(points, hi).0;
        }
        if lo > 0.0 {
            points = split(points, lo / hi).1;
        }
        let [start, first, second, end] = points;
        result.push(Cubic {
            start,
            first,
            second,
            end,
        });
    }
    result
}

fn replacement_tail(
    lobe: &[Cubic; 3],
    crossing: f64,
    gap: f64,
    axis: Point,
    inside: Option<Point>,
) -> Option<[Cubic; 2]> {
    let start = lobe[0].start;
    let end = lobe[1].end;
    let apex = lobe[0].end;
    let center = mix(start, end, 0.5);
    let width = length(add(end, start, -1.0));
    let inward = add(center, apex, -1.0);
    let depth = length(inward);
    let ratio = gap / width;
    if ratio <= 1e-8 || ratio >= 0.88 || depth <= 1e-8 {
        return None;
    }
    let native = cut(lobe, crossing, 3.0);
    let [first, second] = native[..] else {
        return None;
    };
    let alpha = smooth((ratio - 0.65) / 0.23);
    let extent = 0.75 * depth * smooth((ratio - 0.12) / 0.2);
    let slope = (1.0 - ratio * ratio).max(0.0).sqrt() / (2.0 * (depth / width) * ratio.max(1e-9));
    let bend = (0.4 * extent)
        .min(0.25 * slope * extent)
        .min(0.08 * width)
        .min(gap * 0.2);
    let normal = inside.unwrap_or_else(|| inward.map(|v| v / depth));
    let start = first.start;
    let synthetic = [
        start,
        add(add(start, axis, 0.3 * bend), normal, 0.2 * extent),
        add(add(start, axis, bend), normal, 0.6 * extent),
        add(add(start, axis, bend), normal, extent),
    ];
    let (left, right) = split(synthetic, 0.5);
    let control = |a: [Point; 4], b: Cubic, start| Cubic {
        start,
        first: mix(a[1], b.first, alpha),
        second: mix(a[2], b.second, alpha),
        end: mix(a[3], b.end, alpha),
    };
    let first = control(left, first, start);
    Some([first, control(right, second, first.end)])
}

#[derive(Default)]
pub(super) struct CloudGeometry {
    pub(super) strokes: Vec<Vec<Cubic>>,
    lobes: Vec<Vec<Cubic>>,
}

fn edge_crowns(
    start: Point,
    end: Point,
    size: f64,
    depth: f64,
    side: i32,
    rectangle: bool,
    open_end: bool,
) -> CloudGeometry {
    let delta = add(end, start, -1.0);
    let span_length = length(delta);
    if span_length < 1e-8 {
        return CloudGeometry::default();
    }
    let axis = delta.map(|v| v / span_length);
    let target = size.max(0.5);
    let width = target
        .min(span_length)
        .max(span_length / (1.0 + 2047.0 * 0.88));
    let pitch = 0.88 * width;
    let span = (span_length - width).max(0.0);
    let count = (span / pitch + 1e-9).floor() as usize + 1;
    let fraction = (span / pitch - (count - 1) as f64).max(0.0);
    let eased = fraction.powi(3) * (10.0 + fraction * (-15.0 + 6.0 * fraction));
    let raw = (fraction - eased) * pitch;
    let correction = if rectangle && count == 2 {
        raw / length([1.0, raw / (0.08 * width)])
    } else {
        raw
    };
    let group = 3.min(count - 1);
    let mut offsets: Vec<_> = (0..count)
        .map(|i| {
            let progress = if group == 0 {
                0.0
            } else {
                i.saturating_sub(count - 1 - group) as f64 / group as f64
            };
            i as f64 * pitch + correction * progress
        })
        .collect();
    if span - offsets[count - 1] > 1e-7 {
        offsets.push(span);
    }
    let n = offsets.len();
    if n > 2 {
        let neighbors = 5.min(n - 2);
        let first = n - 2 - neighbors;
        let phase = (std::f64::consts::PI * fraction).sin().powi(2);
        let mut step = (0.04 * width * phase)
            .min((pitch - (offsets[n - 1] - offsets[n - 2])).max(0.0) / neighbors as f64);
        for i in first + 1..n - 1 {
            step = step.min((offsets[i] - offsets[i - 1] - 0.831 * width).max(0.0));
        }
        for (i, offset) in offsets[first + 1..n - 1].iter_mut().enumerate() {
            *offset -= step * (i + 1) as f64;
        }
    }
    let lobes: Vec<_> = offsets
        .iter()
        .map(|&offset| {
            cloud_arc(
                add(start, axis, offset),
                add(start, axis, offset + width),
                depth * width / target,
                side,
            )
        })
        .collect();
    let mut from = 0.0;
    let mut output = Vec::with_capacity(n);
    for (index, lobe) in lobes.iter().enumerate() {
        let mut to = if open_end && index + 1 == n { 2.0 } else { 3.0 };
        let mut next_from = 0.0;
        let mut tail = None;
        if let Some(next) = lobes.get(index + 1) {
            let [dx, dy] = add(next[0].start, lobe[0].start, -1.0);
            let gap = dx * axis[0] + dy * axis[1];
            let next_width = length(add(next[1].end, next[0].start, -1.0));
            let target = (1.0 - gap / next_width).clamp(0.0, 1.0);
            let mut t = target.sqrt();
            if target > 1e-12 {
                for _ in 0..7 {
                    let value = 3.0 * (1.0 - K) * t * t + (3.0 * K - 2.0) * t * t * t;
                    let derivative = 6.0 * (1.0 - K) * t + 3.0 * (3.0 * K - 2.0) * t * t;
                    t = (t - (value - target) / derivative.max(1e-12)).clamp(0.0, 1.0);
                }
            }
            next_from = t;
            let crossing = 2.0 - t;
            to = crossing + (to - crossing) * smooth((gap / next_width - 0.65) / 0.23);
            tail = replacement_tail(lobe, crossing, gap, axis, None);
            if tail.is_some() {
                to = crossing;
            }
        }
        let mut stroke = cut(lobe, from, to);
        stroke.extend(tail.into_iter().flatten());
        output.push(stroke);
        from = next_from;
    }
    let mut lobes: Vec<_> = lobes.into_iter().map(|lobe| lobe.to_vec()).collect();
    if open_end {
        lobes.last_mut().unwrap().truncate(2);
    }
    CloudGeometry {
        strokes: output,
        lobes,
    }
}

/// Independent stroke figures for a rectangular revision cloud. Bounds are the
/// native fitter's input rectangle after any editor layout inset.
pub fn rectangle_cloud([x, y, w, h]: [f64; 4], intensity: f64) -> Vec<Vec<Cubic>> {
    rectangle_geometry([x, y, w, h], intensity).strokes
}

pub(super) fn rectangle_geometry([x, y, w, h]: [f64; 4], intensity: f64) -> CloudGeometry {
    if ![x, y, w, h, intensity, x + w, y + h]
        .iter()
        .all(|v| v.is_finite())
        || w.min(h) < 0.001
    {
        return CloudGeometry::default();
    }
    let size = (intensity.round_ties_even().clamp(1.0, 20.0) * 14.0).min(80.0);
    let depth = size * (0.24 + 0.4 * (12.0 / 40.0));
    let fit = size.min(w.min(h) / (2.0_f64.sqrt() * (0.5 + depth / size) + 1.0));
    let fit_depth = depth * fit / size;
    let points = [[x, y], [x + w, y], [x + w, y + h], [x, y + h]];
    let diagonal = std::f64::consts::FRAC_1_SQRT_2;
    let axes = [
        [diagonal, -diagonal],
        [diagonal, diagonal],
        [-diagonal, diagonal],
        [-diagonal, -diagonal],
    ];
    let corners = std::array::from_fn::<_, 4, _>(|i| {
        let u = axes[i];
        let center = add(points[i], [u[1], -u[0]], -fit_depth);
        cloud_arc(
            add(center, u, -fit / 2.0),
            add(center, u, fit / 2.0),
            fit_depth,
            1,
        )
    });
    let mut geometry = CloudGeometry::default();
    for i in 0..4 {
        let corner = corners[i];
        let next = corners[(i + 1) % 4];
        geometry.strokes.push(corner.to_vec());
        geometry.lobes.push(corner.to_vec());
        let edge = edge_crowns(corner[1].end, next[0].start, fit, fit_depth, 1, true, false);
        geometry.strokes.extend(edge.strokes);
        geometry.lobes.extend(edge.lobes);
    }
    round_strokes(&mut geometry.strokes);
    geometry
}

fn round_strokes(strokes: &mut [Vec<Cubic>]) {
    for curve in strokes.iter_mut().flatten() {
        let round = |point: Point| point.map(|n| (n * 100_000.0).round() / 100_000.0);
        curve.start = round(curve.start);
        curve.first = round(curve.first);
        curve.second = round(curve.second);
        curve.end = round(curve.end);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rectangular_cloud_controls_match_csharp_strokes() {
        assert_strokes(
            rectangle_cloud([0.0, 0.0, 90.0, 60.0], 2.0),
            include_str!("../../tests/fixtures/cloud_rectangle_csharp.txt"),
        );
    }

    #[test]
    fn elliptical_cloud_controls_match_csharp_strokes() {
        assert_strokes(
            ellipse_cloud([0.0, 0.0, 90.0, 60.0], 2.0),
            include_str!("../../tests/fixtures/cloud_ellipse_csharp.txt"),
        );
    }

    #[test]
    fn polygon_and_polyline_join_controls_match_csharp() {
        assert_strokes(
            vertex_cloud(
                &[[10., 10.], [100., 10.], [100., 90.], [60., 50.], [10., 90.]],
                true,
                2.,
                None,
            ),
            include_str!("../../tests/fixtures/cloud_polygon_csharp.txt"),
        );
        assert_strokes(
            vertex_cloud(
                &[[10., 10.], [100., 10.], [100., 90.], [45., 110.]],
                false,
                2.,
                None,
            ),
            include_str!("../../tests/fixtures/cloud_polyline_csharp.txt"),
        );
    }

    #[test]
    fn moved_polyline_replays_csharp_saved_vertex_fit() {
        let value = serde_json::from_str(include_str!("../../tests/fixtures/cloud_moved_fit.json"))
            .unwrap();
        let fit = super::super::render::cloud_fit(&value).unwrap();
        assert_strokes(
            vertex_cloud(
                &[[10., 10.], [95., 25.], [100., 90.], [45., 110.]],
                false,
                2.,
                Some(&fit),
            ),
            include_str!("../../tests/fixtures/cloud_moved_csharp.txt"),
        );
    }

    #[test]
    fn folded_and_docked_clouds_match_csharp_controls() {
        assert_strokes(
            vertex_cloud(
                &[[15., 80.], [100., 35.], [25., 82.], [15., 115.]],
                false,
                2.,
                None,
            ),
            include_str!("../../tests/fixtures/cloud_folded_csharp.txt"),
        );
        assert_strokes(
            vertex_cloud(
                &[[10., 10.], [36., 10.], [36., 35.], [10., 35.]],
                true,
                2.,
                None,
            ),
            include_str!("../../tests/fixtures/cloud_docked_csharp.txt"),
        );
    }

    fn assert_strokes(actual: Vec<Vec<Cubic>>, expected: &str) {
        let mut commands = Vec::new();
        for stroke in actual {
            commands.push([stroke[0].start, [0.0; 2], [0.0; 2]]);
            for cubic in stroke {
                commands.push([cubic.first, cubic.second, cubic.end]);
            }
        }
        assert_eq!(commands.len(), expected.lines().count());
        for (index, (actual, line)) in commands.iter().zip(expected.lines()).enumerate() {
            let digits: Vec<f64> = line
                .split_whitespace()
                .skip(1)
                .map(|word| word.parse().unwrap())
                .collect();
            let expected = [
                [digits[0], digits[1]],
                [digits[2], digits[3]],
                [digits[4], digits[5]],
            ];
            assert_eq!(*actual, expected, "C# stroke command {}", index + 1);
        }
    }
}

fn dot([x, y]: Point, [u, v]: Point) -> f64 {
    x * u + y * v
}

fn cross([x, y]: Point, [u, v]: Point) -> f64 {
    x * v - y * u
}

fn coordinates(curve: Cubic) -> [Point; 4] {
    [curve.start, curve.first, curve.second, curve.end]
}

fn tangent([a, b, c, d]: [Point; 4], t: f64) -> Point {
    let ab = add(b, a, -1.0);
    let bc = add(c, b, -1.0);
    let cd = add(d, c, -1.0);
    mix(mix(ab, bc, t), mix(bc, cd, t), t).map(|v| v * 3.0)
}

fn intersection(a: Cubic, b: Cubic, axis: Point, canonical: bool) -> Option<(f64, f64)> {
    let (a, b) = (coordinates(a), coordinates(b));
    let origin = a[0];
    let normal = [axis[1], -axis[0]];
    let separated = |direction| {
        let bounds = |points: [Point; 4]| {
            points
                .into_iter()
                .map(|p| dot(add(p, origin, -1.0), direction))
                .fold([f64::INFINITY, f64::NEG_INFINITY], |[lo, hi], value| {
                    [lo.min(value), hi.max(value)]
                })
        };
        let ([alo, ahi], [blo, bhi]) = (bounds(a), bounds(b));
        alo > bhi + 1e-9 || blo > ahi + 1e-9
    };
    if separated(axis) || separated(normal) {
        return None;
    }
    let at = |curve, t| split(curve, t).0[3];
    let refine = |mut t: f64, mut u: f64, passes, strict| {
        for _ in 0..passes {
            let delta = add(at(b, u), at(a, t), -1.0);
            let (da, db) = (tangent(a, t), tangent(b, u));
            let det = cross(da, db);
            if det.abs() < 1e-12 {
                if strict {
                    return None;
                }
                break;
            }
            t += cross(delta, db) / det;
            u += cross(delta, da) / det;
            if strict && (!(-0.5..=1.5).contains(&t) || !(-0.5..=1.5).contains(&u)) {
                return None;
            }
        }
        let inner = |x| x > 1e-7 && x < 1.0 - 1e-7;
        let epsilon = if strict { 1e-8 } else { 1e-5 };
        (inner(t) && inner(u) && length(add(at(a, t), at(b, u), -1.0)) < epsilon).then_some((t, u))
    };
    if canonical {
        let forward = |points: [Point; 4], direction| {
            points
                .windows(2)
                .all(|p| dot(add(p[1], p[0], -1.0), direction) >= -1e-12)
        };
        let (a0, a1) = split(a, 0.5);
        let (b0, _) = split(b, 0.5);
        if forward(a, axis)
            && forward(b, axis)
            && dot(a0[3], axis) < dot(b[0], axis)
            && dot(b0[3], axis) > dot(a[3], axis)
            && forward(a1, normal.map(|v| -v))
            && forward(b0, normal)
            && let Some(hit) = refine(0.75, 0.25, 5, true)
        {
            return Some(hit);
        }
    }
    const N: usize = 16;
    let ap = std::array::from_fn::<_, { N + 1 }, _>(|i| at(a, i as f64 / N as f64));
    let bp = std::array::from_fn::<_, { N + 1 }, _>(|i| at(b, i as f64 / N as f64));
    for (i, p) in ap.windows(2).enumerate() {
        let r = add(p[1], p[0], -1.0);
        for (j, q) in bp.windows(2).enumerate() {
            let v = add(q[1], q[0], -1.0);
            let den = cross(r, v);
            if den.abs() < 1e-10 {
                continue;
            }
            let d = add(q[0], p[0], -1.0);
            let (x, y) = (cross(d, v) / den, cross(d, r) / den);
            if (0.0..=1.0).contains(&x)
                && (0.0..=1.0).contains(&y)
                && let Some(hit) = refine(
                    (i as f64 + x) / N as f64,
                    (j as f64 + y) / N as f64,
                    10,
                    false,
                )
            {
                return Some(hit);
            }
        }
    }
    None
}

fn trim_ellipse(lobes: &[[Cubic; 3]]) -> Vec<Vec<Cubic>> {
    let n = lobes.len();
    let mut limits = vec![(0.0, 3.0, None); n];
    for (i, next) in lobes.iter().enumerate() {
        let j = (i + n - 1) % n;
        let previous = &lobes[j];
        let delta = add(previous[1].end, previous[0].start, -1.0);
        let axis = delta.map(|v| v / length(delta));
        let hit = previous.iter().enumerate().rev().find_map(|(a, &p)| {
            next.iter().enumerate().find_map(|(b, &q)| {
                intersection(p, q, axis, a == 1 && b == 0).map(|(t, u)| (a, b, t, u))
            })
        });
        let Some((a, b, t, u)) = hit else { continue };
        let from = b as f64 + u;
        let crossing = a as f64 + t;
        limits[i].0 = from;
        let pc = mix(previous[0].start, previous[1].end, 0.5);
        let nc = mix(next[0].start, next[1].end, 0.5);
        let gap = length(add(pc, nc, -1.0));
        let width = length(add(next[1].end, next[0].start, -1.0));
        limits[j].1 = crossing + (limits[j].1 - crossing) * smooth((gap / width - 0.65) / 0.23);
        if a == 1 && b == 0 {
            let pn = add(pc, previous[0].end, -1.0);
            let nn = add(nc, next[0].end, -1.0);
            let normal = add(pn.map(|v| v / length(pn)), nn, 1.0 / length(nn));
            let norm = length(normal);
            if norm > 1.0
                && let Some(mut tail) = replacement_tail(
                    previous,
                    crossing,
                    gap,
                    axis,
                    Some(normal.map(|v| v / norm)),
                )
            {
                tail[0].start = cut(previous, 0.0, crossing).last().unwrap().end;
                let trimmed_next = cut(next, from, 3.0);
                if !tail.iter().any(|&p| {
                    trimmed_next
                        .iter()
                        .any(|&q| intersection(p, q, axis, false).is_some())
                }) {
                    limits[j].1 = crossing;
                    limits[j].2 = Some(tail);
                }
            }
        }
    }
    lobes
        .iter()
        .zip(limits)
        .map(|(lobe, (from, to, tail))| {
            let mut stroke = cut(lobe, from, to);
            stroke.extend(tail.into_iter().flatten());
            stroke
        })
        .collect()
}

/// Independent stroke figures for an elliptical revision cloud.
pub fn ellipse_cloud([x, y, w, h]: [f64; 4], intensity: f64) -> Vec<Vec<Cubic>> {
    ellipse_geometry([x, y, w, h], intensity).strokes
}

pub(super) fn ellipse_geometry([x, y, w, h]: [f64; 4], intensity: f64) -> CloudGeometry {
    if ![x, y, w, h, intensity, x + w, y + h]
        .iter()
        .all(|v| v.is_finite())
        || w < 0.0
        || h < 0.0
    {
        return CloudGeometry::default();
    }
    const SAMPLES: usize = 2048;
    let size = (intensity.round_ties_even().clamp(1.0, 20.0) * 14.0).min(80.0);
    let depth = size * (0.24 + 0.4 * (12.0 / 40.0));
    let (rx, ry) = ((w / 2.0).max(0.01), (h / 2.0).max(0.01));
    let center = [x + rx, y + ry];
    let optical = size * (w.min(h) / (3.0 * (size / 2.0 + depth))).min(1.0);
    let target = optical.max(0.5);
    let curvature = rx.min(ry).powi(2) / rx.max(ry);
    let mut radius = (optical * 0.5 - curvature).max(0.0);
    let mut samples = vec![[0.0; 2]; SAMPLES + 1];
    let mut lengths = vec![0.0; SAMPLES + 1];
    let pitch_for = |total: f64| (total / SAMPLES as f64).max((target * 0.88).min(total / 4.0));
    let mut total = 0.0;
    for _ in 0..=4 {
        let (ex, ey) = ((rx - radius).max(0.0001), (ry - radius).max(0.0001));
        total = 0.0;
        for i in 0..=SAMPLES {
            let angle = i as f64 / SAMPLES as f64 * std::f64::consts::PI * 2.0;
            let (sin, cos) = angle.sin_cos();
            let mut point = [center[0] + ex * cos, center[1] + ey * sin];
            if radius != 0.0 {
                let [nx, ny] = [cos / ex, sin / ey];
                let norm = length([nx, ny]);
                point[0] += radius * nx / norm;
                point[1] += radius * ny / norm;
            }
            samples[i] = point;
            if i != 0 {
                total += length(add(samples[i - 1], point, -1.0));
                lengths[i] = total;
            }
        }
        let next = (pitch_for(total) / 0.88 * 0.5 - curvature).max(0.0);
        if (next - radius).abs() < 1e-7 {
            break;
        }
        radius = next;
    }
    if !total.is_finite() || total <= 0.0 {
        return CloudGeometry::default();
    }
    let at = |fraction: f64| {
        let want = fraction * total;
        let hi = lengths.partition_point(|&n| n < want).clamp(1, SAMPLES);
        let lo = hi - 1;
        let span = lengths[hi] - lengths[lo];
        mix(
            samples[lo],
            samples[hi],
            (want - lengths[lo]) / if span == 0.0 { 1.0 } else { span },
        )
    };
    let pitch = pitch_for(total);
    let width = pitch / 0.88;
    let count = ((total / pitch + 1e-9).floor() as usize).max(4);
    let fraction = (total / pitch - count as f64).max(0.0);
    let eased = fraction.powi(3) * (10.0 + fraction * (-15.0 + 6.0 * fraction));
    let correction = (fraction - eased) * pitch;
    let mut offsets: Vec<_> = (0..count)
        .map(|i| i as f64 * pitch + correction * ((i as f64 - (count - 3) as f64) / 3.0).max(0.0))
        .collect();
    if fraction > 1e-8 {
        offsets.push(count as f64 * pitch + correction);
    }
    let n = offsets.len();
    let neighbors = 5.min(n - 1);
    let first = n - 1 - neighbors;
    let phase = (std::f64::consts::PI * fraction).sin().powi(2);
    let mut step =
        (0.04 * width * phase).min((pitch - (total - offsets[n - 1])).max(0.0) / neighbors as f64);
    for i in first + 1..n {
        step = step.min((offsets[i] - offsets[i - 1] - 0.831 * width).max(0.0));
    }
    for (i, offset) in offsets[first + 1..].iter_mut().enumerate() {
        *offset -= step * (i + 1) as f64;
    }
    let lobes: Vec<_> = offsets
        .into_iter()
        .map(|offset| {
            let f = offset / total;
            let (a, b) = (
                at((f - pitch / (2.0 * total) + 1.0) % 1.0),
                at((f + pitch / (2.0 * total)) % 1.0),
            );
            let center = mix(a, b, 0.5);
            let d = add(b, a, -1.0);
            let axis = d.map(|v| v / length(d).max(1e-10));
            cloud_arc(
                add(center, axis, -width / 2.0),
                add(center, axis, width / 2.0),
                depth * width / size,
                1,
            )
        })
        .collect();
    let mut strokes = trim_ellipse(&lobes);
    round_strokes(&mut strokes);
    CloudGeometry {
        strokes,
        lobes: lobes.into_iter().map(|lobe| lobe.to_vec()).collect(),
    }
}

impl CloudGeometry {
    /// Fill the scalloped body with a nonzero winding rule. Trim each
    /// divider where the next crown starts, then add the native crown
    /// patches and the vertex ring with the same winding direction.
    pub(super) fn fill(&self, ring: &[Point], intensity: f64) -> Vec<Vec<Cubic>> {
        let mut contour = Vec::new();
        let tolerance = (intensity.round_ties_even().clamp(1.0, 20.0) * 14.0).min(80.0) * 0.01;
        let crowns: Vec<_> = self.strokes.iter().filter(|s| !s.is_empty()).collect();
        for (i, crown) in crowns.iter().enumerate() {
            let next = crowns[(i + 1) % crowns.len()][0].start;
            let (index, time, distance) = closest_point(crown, next);
            if distance > tolerance * tolerance {
                contour.extend_from_slice(crown);
            } else if index != 0 || time >= 1e-6 {
                contour.extend_from_slice(&crown[..index]);
                let [start, first, second, end] = split(coordinates(crown[index]), time).0;
                contour.push(Cubic {
                    start,
                    first,
                    second,
                    end,
                });
            }
        }
        if contour.is_empty() {
            return Vec::new();
        }
        let negative = chain_area(&contour) < 0.0;
        let mut figures = vec![contour];
        for lobe in &self.lobes {
            if lobe.len() < 2 {
                continue;
            }
            let (a, b) = (lobe[0], lobe[1]);
            let area = chain_area(&[a, b]);
            if area.abs() >= 0.25 {
                let reverse = |Cubic {
                                   start,
                                   first,
                                   second,
                                   end,
                               }| Cubic {
                    start: end,
                    first: second,
                    second: first,
                    end: start,
                };
                figures.push(if (area < 0.0) == negative {
                    vec![a, b]
                } else {
                    vec![reverse(b), reverse(a)]
                });
            }
        }
        if ring.len() >= 3 {
            let mut ring = ring.to_vec();
            let area: f64 = ring
                .iter()
                .zip(ring.iter().cycle().skip(1))
                .map(|(&a, &b)| cross(a, b))
                .sum();
            if (area < 0.0) != negative {
                ring.reverse();
            }
            figures.push(
                ring.windows(2)
                    .map(|pair| Cubic {
                        start: pair[0],
                        first: pair[0],
                        second: pair[1],
                        end: pair[1],
                    })
                    .collect(),
            );
        }
        figures
    }
}

fn closest_point(crown: &[Cubic], target: Point) -> (usize, f64, f64) {
    let distance = |curve: Cubic, t| {
        let d = add(curve.at(t), target, -1.0);
        dot(d, d)
    };
    let (mut index, mut time, mut best) = (0, 0.0f64, f64::INFINITY);
    for (i, &curve) in crown.iter().enumerate() {
        for step in 0..=24 {
            let t = f64::from(step) / 24.0;
            let d = distance(curve, t);
            if d < best {
                (index, time, best) = (i, t, d);
            }
        }
    }
    let (mut lo, mut hi) = ((time - 1.0 / 24.0).max(0.0), (time + 1.0 / 24.0).min(1.0));
    for _ in 0..40 {
        let left = lo + (hi - lo) / 3.0;
        let right = hi - (hi - lo) / 3.0;
        if distance(crown[index], left) < distance(crown[index], right) {
            hi = right;
        } else {
            lo = left;
        }
    }
    time = (hi + lo) / 2.0;
    (index, time, distance(crown[index], time))
}

fn chain_area(chain: &[Cubic]) -> f64 {
    let start = chain[0].start;
    let mut cursor = start;
    let mut area = 0.0;
    for &curve in chain {
        area += cross(cursor, curve.start);
        cursor = curve.start;
        for i in 1..=4 {
            let next = curve.at(f64::from(i) / 4.0);
            area += cross(cursor, next);
            cursor = next;
        }
    }
    (area + cross(cursor, start)) / 2.0
}
