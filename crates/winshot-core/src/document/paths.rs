use super::{Cubic, Point, bezier};
use serde_json::Value;

fn mix(a: Point, b: Point, t: f64) -> Point {
    [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t]
}

fn length(a: Point, b: Point) -> f64 {
    (b[0] - a[0]).hypot(b[1] - a[1])
}

pub fn smooth_freehand(raw: &[Point]) -> Vec<Point> {
    let mut dedup = Vec::new();
    for &point in raw {
        if dedup
            .last()
            .is_none_or(|&previous| length(point, previous) > 0.5)
        {
            dedup.push(point);
        }
    }
    match dedup.len() {
        0 => return vec![[0.0; 2]],
        1 | 2 => return dedup,
        _ => (),
    }
    let mut points = dedup.clone();
    for (i, p) in points.iter_mut().enumerate().take(dedup.len() - 1).skip(1) {
        let window = &dedup[i.saturating_sub(2)..=(i + 2).min(dedup.len() - 1)];
        let sum = window
            .iter()
            .fold([0.0; 2], |[x, y], &[a, b]| [x + a, y + b]);
        *p = sum.map(|v| v / window.len() as f64);
    }
    let mut result = vec![points[0]];
    for segment in bezier(&points) {
        result.extend((1..=6).map(|i| segment.at(f64::from(i) / 6.0)));
    }
    result
}

pub(super) fn polyline_spline(corners: &[Point], controls: Option<&Value>) -> Vec<Cubic> {
    let custom = controls
        .and_then(Value::as_array)
        .filter(|list| list.len() + 1 == corners.len());
    corners
        .windows(2)
        .enumerate()
        .map(|(i, p)| {
            let [start, end] = [p[0], p[1]];
            if let Some(fields) = custom.and_then(|list| list[i].as_object()) {
                let value = |key: &str| {
                    fields
                        .get(key)
                        .or_else(|| {
                            fields
                                .iter()
                                .find(|(k, _)| k.eq_ignore_ascii_case(key))
                                .map(|(_, v)| v)
                        })
                        .and_then(Value::as_f64)
                        .unwrap_or(0.0)
                };
                return Cubic {
                    start,
                    end,
                    first: [start[0] + value("outX"), start[1] + value("outY")],
                    second: [end[0] + value("inX"), end[1] + value("inY")],
                };
            }
            if corners.len() == 2 || start == end {
                return Cubic {
                    start,
                    end,
                    first: mix(start, end, 1.0 / 3.0),
                    second: mix(start, end, 2.0 / 3.0),
                };
            }
            let left = i
                .checked_sub(1)
                .map(|j| corners[j])
                .unwrap_or_else(|| mix(end, start, 2.0));
            let right = corners
                .get(i + 2)
                .copied()
                .unwrap_or_else(|| mix(start, end, 2.0));
            let [one, two] =
                [1.0 / 3.0, 2.0 / 3.0].map(|t| interpolate(left, start, end, right, t));
            let mut first = [0.0; 2];
            let mut second = [0.0; 2];
            for c in 0..2 {
                let delta = end[c] - start[c];
                let a = ((one[c] - start[c]) * 27.0 - delta) / 6.0;
                let b = ((two[c] - start[c]) * 27.0 - delta * 8.0) / 6.0;
                first[c] = start[c] + (2.0 * a - b) / 3.0;
                second[c] = start[c] + (2.0 * b - a) / 3.0;
            }
            Cubic {
                start,
                end,
                first,
                second,
            }
        })
        .collect()
}

fn interpolate(p0: Point, p1: Point, p2: Point, p3: Point, fraction: f64) -> Point {
    let interval = |a, b| length(a, b).sqrt().max(1e-6);
    let t1 = interval(p0, p1);
    let t2 = t1 + interval(p1, p2);
    let t3 = t2 + interval(p2, p3);
    let t = t1 + (t2 - t1) * fraction;
    let at = |a, b, start, end| mix(a, b, (t - start) / (end - start));
    let a1 = at(p0, p1, 0.0, t1);
    let a2 = at(p1, p2, t1, t2);
    let a3 = at(p2, p3, t2, t3);
    at(at(a1, a2, 0.0, t2), at(a2, a3, t1, t3), t1, t2)
}

pub fn cloud_arc(start: Point, end: Point, depth: f64, side: i32) -> [Cubic; 3] {
    const K: f64 = 0.5522847498307936;
    const HOOK_COS: f64 = 0.9610554383107709;
    const HOOK_SIN: f64 = 0.27635564856411376;
    const HOOK_K: f64 = 0.09348607716267028;
    let chord = length(start, end);
    let r = chord / 2.0;
    let u = if chord > 1e-8 {
        [(end[0] - start[0]) / chord, (end[1] - start[1]) / chord]
    } else {
        [1.0, 0.0]
    };
    let n = [u[1] * f64::from(side), -u[0] * f64::from(side)];
    let add = |p: Point, v: Point, k: f64| [p[0] + v[0] * k, p[1] + v[1] * k];
    let center = mix(start, end, 0.5);
    let apex = add(center, n, depth);
    let tail = add(add(center, u, r * HOOK_COS), n, -depth * HOOK_SIN);
    [
        Cubic {
            start,
            end: apex,
            first: add(start, n, depth * K),
            second: add(apex, u, -r * K),
        },
        Cubic {
            start: apex,
            end,
            first: add(apex, u, r * K),
            second: add(end, n, depth * K),
        },
        Cubic {
            start: end,
            end: tail,
            first: add(end, n, -depth * HOOK_K),
            second: add(
                add(tail, u, r * HOOK_SIN * HOOK_K),
                n,
                depth * HOOK_COS * HOOK_K,
            ),
        },
    ]
}
