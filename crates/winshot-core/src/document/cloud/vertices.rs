use super::{
    CloudGeometry, K, add, cloud_arc, coordinates, cross, dot, edge_crowns, intersection, length,
    mix, round_strokes, smooth, split,
};
use crate::document::{Cubic, Point};

#[derive(Clone, Debug)]
pub struct CloudVertexFit {
    pub angles: Vec<f64>,
    pub bends: Vec<f64>,
    pub clearance: Vec<f64>,
    pub side: i32,
}

#[derive(Clone)]
struct Lobe {
    curves: Vec<Cubic>,
    base: Point,
}

impl Lobe {
    fn arc(start: Point, end: Point, depth: f64, side: i32) -> Self {
        Self {
            curves: cloud_arc(start, end, depth, side).to_vec(),
            base: end,
        }
    }

    fn corner(point: Point, angle: f64, size: f64, depth: f64, side: i32) -> Self {
        let axis = direction(angle);
        let normal = [axis[1] * f64::from(side), -axis[0] * f64::from(side)];
        let center = add(point, normal, -depth);
        Self::arc(
            add(center, axis, -size / 2.0),
            add(center, axis, size / 2.0),
            depth,
            side,
        )
    }

    fn map(&mut self, transform: impl Fn(Point) -> Point) {
        self.base = transform(self.base);
        for curve in &mut self.curves {
            *curve = cubic(coordinates(*curve).map(&transform));
        }
    }
}

fn cubic([start, first, second, end]: [Point; 4]) -> Cubic {
    Cubic {
        start,
        first,
        second,
        end,
    }
}

fn direction(angle: f64) -> Point {
    [angle.cos(), angle.sin()]
}

fn delta(a: Point, b: Point) -> Point {
    add(a, b, -1.0)
}

fn distance(a: Point, b: Point) -> f64 {
    length(delta(a, b))
}

fn heading([x, y]: Point) -> f64 {
    y.atan2(x)
}

fn quarters(curves: &[Cubic]) -> [Cubic; 5] {
    let (a, b) = split(coordinates(curves[0]), 0.5);
    let (c, d) = split(coordinates(curves[1]), 0.5);
    [cubic(a), cubic(b), cubic(c), cubic(d), curves[2]]
}

fn blend(a: Cubic, b: Cubic, weight: f64) -> Cubic {
    cubic([
        mix(a.start, b.start, weight),
        mix(a.first, b.first, weight),
        mix(a.second, b.second, weight),
        mix(a.end, b.end, weight),
    ])
}

fn corner(point: Point, angle: f64, bend: f64, size: f64, depth: f64, side: i32) -> Vec<Lobe> {
    let convex = Lobe::corner(point, angle, size, depth, side);
    let turn = bend * f64::from(side);
    if turn >= 0.24 {
        return vec![convex];
    }
    let mut incoming = Lobe::arc(
        add(point, direction(angle - bend / 2.0), -size),
        point,
        depth,
        side,
    );
    incoming.curves.truncate(2);
    let mut outgoing = Lobe::arc(
        point,
        add(point, direction(angle + bend / 2.0), size),
        depth,
        side,
    );
    let crossing = incoming.curves.iter().enumerate().find_map(|(i, &a)| {
        outgoing
            .curves
            .iter()
            .enumerate()
            .rev()
            .find_map(|(j, &b)| {
                intersection(a, b, [1.0, 0.0], false).map(|(t, u)| (i, j, a, b, t, u))
            })
    });
    if let Some((i, j, a, b, t, u)) = crossing {
        let left = split(coordinates(a), t).0;
        let mut right = split(coordinates(b), u).1;
        right[0] = left[3];
        incoming.curves.truncate(i);
        incoming.curves.push(cubic(left));
        outgoing.curves.drain(..j);
        outgoing.curves[0] = cubic(right);
    }
    let shift = delta(point, incoming.curves.last().unwrap().end);
    incoming.map(|p| add(p, shift, 1.0));
    outgoing.map(|p| add(p, shift, 1.0));
    if turn > -0.48 && incoming.curves.len() + outgoing.curves.len() == 5 {
        let weight = smooth(-turn / 0.48);
        let curves = quarters(&convex.curves)
            .into_iter()
            .zip(incoming.curves.into_iter().chain(outgoing.curves))
            .map(|(a, b)| blend(a, b, weight))
            .collect();
        return vec![Lobe {
            curves,
            base: mix(convex.base, outgoing.base, weight),
        }];
    }
    vec![incoming, outgoing]
}

fn controls(lobes: &[Lobe]) -> Vec<Point> {
    lobes
        .iter()
        .flat_map(|lobe| &lobe.curves)
        .flat_map(|c| [c.first, c.second, c.end])
        .collect()
}

fn dock(
    corners: &mut [Vec<Lobe>],
    points: &[Point],
    bends: &[f64],
    size: f64,
    depth: f64,
    side: i32,
    closed: bool,
) {
    let count = points.len();
    for i in usize::from(!closed)..count - 2 * usize::from(!closed) {
        let j = (i + 1) % count;
        let (a, b) = (points[i], points[j]);
        let span = distance(a, b);
        let weight = if closed {
            smooth((2.4 * size - span) / (1.2 * size))
        } else {
            smooth((2.0 * size - span) / (0.8 * size))
        };
        if weight == 0.0 {
            continue;
        }
        let (mut left, mut right) = (controls(&corners[i]), controls(&corners[j]));
        let (ai, bi) = match (left.len(), right.len()) {
            (9 | 15, 9 | 15) => (
                if left.len() == 9 { 2 } else { 5 },
                if right.len() == 9 { 2 } else { 5 },
            ),
            _ => continue,
        };
        if distance(left[ai], a) > 1e-6 || distance(right[bi], b) > 1e-6 {
            continue;
        }
        let axis = delta(b, a).map(|v| v / if span == 0.0 { 1.0 } else { span });
        let normal = [axis[1] * f64::from(side), -axis[0] * f64::from(side)];
        let ta = delta(left[ai + 1], a);
        let tb = delta(b, right[bi - 1]);
        let facing = |d| dot(d, axis) / length(d).max(1e-9);
        let bow_scale = 0.15 + 0.85 * smooth(facing(ta).min(facing(tb)) / 0.5);
        let tangent =
            |d| (dot(d, normal) / dot(d, axis).max(0.2 * length(d)).max(1e-9)).clamp(-1.0, 1.0);
        let bow = (0.35 * span).min(1.35 * depth);
        let sign = if closed {
            1.0
        } else {
            (3.0 * (bends[i] + bends[j]) * f64::from(side)).tanh()
        };
        let (front, back) = split(
            [
                a,
                add(
                    add(a, axis, span / 3.0),
                    normal,
                    sign * bow_scale * bow.max(tangent(ta) * span / 3.0),
                ),
                add(
                    add(b, axis, -span / 3.0),
                    normal,
                    sign * bow_scale * bow.max(-tangent(tb) * span / 3.0),
                ),
                b,
            ],
            0.5,
        );
        let midpoint = front[3];
        let half_controls = |half: [Point; 4], double| {
            if double {
                let (a, b) = split(half, 0.5);
                [a[1..].to_vec(), b[1..].to_vec()].concat()
            } else {
                half[1..].to_vec()
            }
        };
        let body_end = left.len() - 3;
        let front = half_controls(front, (body_end - ai - 1) / 3 == 2);
        for (k, p) in left.iter_mut().enumerate().skip(ai + 1) {
            *p = mix(
                *p,
                if k < body_end {
                    front[k - ai - 1]
                } else {
                    midpoint
                },
                weight,
            );
        }
        let back = half_controls(back, bi == 5);
        for (p, q) in right.iter_mut().zip(back) {
            *p = mix(*p, q, weight);
        }
        let left_start = corners[i][0].curves[0].start;
        let right_start = mix(corners[j][0].curves[0].start, midpoint, weight);
        repack(&mut corners[i], left, left_start);
        repack(&mut corners[j], right, right_start);
        let last = corners[i].last_mut().unwrap();
        last.base = mix(last.base, midpoint, weight);
    }
}

fn repack(lobes: &mut [Lobe], controls: Vec<Point>, mut start: Point) {
    for (curve, points) in lobes
        .iter_mut()
        .flat_map(|lobe| &mut lobe.curves)
        .zip(controls.chunks_exact(3))
    {
        *curve = cubic([start, points[0], points[1], points[2]]);
        start = points[2];
    }
}

fn folded_corners(
    corners: &mut [Vec<Lobe>],
    points: &[Point],
    docks: &[(Point, Point)],
    bends: &[f64],
    scales: &[f64],
    size: f64,
    depth: f64,
    side: i32,
) -> Vec<(Point, Point)> {
    let count = points.len();
    let mut shifts = vec![([0.0; 2], [0.0; 2]); count];
    for i in 1..count - 1 {
        let pa = delta(points[i], points[i - 1]);
        let pb = delta(points[i + 1], points[i]);
        let (la, lb) = (length(pa), length(pb));
        let (ua, ub) = (pa.map(|v| v / la.max(1e-9)), pb.map(|v| v / lb.max(1e-9)));
        let fold = dot(ua, ub).clamp(-1.0, 1.0).acos();
        let before = if i == 1 {
            points[i - 1]
        } else {
            docks[i - 1].1
        };
        let after = if i == count - 2 {
            points[i + 1]
        } else {
            docks[i + 1].0
        };
        let room = distance(before, docks[i].0).min(distance(docks[i].1, after));
        let weight = smooth(room / (0.5 * size))
            * smooth((fold - 2.0) / 0.6)
            * smooth(bends[i].abs() / 0.48)
            * (la.min(lb) / (0.1 * size)).clamp(0.0, 1.0);
        if weight == 0.0 {
            continue;
        }
        let turn = if bends[i] == 0.0 {
            side
        } else {
            bends[i].signum() as i32
        };
        let d = delta(ua, ub);
        let angle = (d[0] * f64::from(turn)).atan2(-d[1] * f64::from(turn));
        let mut target = Lobe::corner(points[i], angle, size * scales[i], depth * scales[i], turn);
        let original: Vec<_> = corners[i]
            .iter()
            .flat_map(|lobe| lobe.curves.iter().copied())
            .collect();
        if original.len() == 5 {
            target.curves = quarters(&target.curves).to_vec();
        }
        if original.len() != target.curves.len() {
            continue;
        }
        for (curve, old) in target.curves.iter_mut().zip(original) {
            *curve = blend(old, *curve, weight);
        }
        target.base = mix(docks[i].1, target.base, weight);
        shifts[i] = (
            delta(target.curves[0].start, docks[i].0),
            delta(target.base, docks[i].1),
        );
        corners[i] = vec![target];
    }
    shifts
}

fn warp(row: &mut CloudGeometry, start: Point, end: Point, a: Point, b: Point, size: f64) {
    if length(a) + length(b) <= 1e-9 {
        return;
    }
    let axis = delta(end, start);
    let span = length(axis);
    let range = (3.0 * size).min(span);
    round_strokes(&mut row.strokes);
    for curve in row.strokes.iter_mut().chain(&mut row.lobes).flatten() {
        *curve = cubic(coordinates(*curve).map(|p| {
            let q = dot(delta(p, start), axis) / span;
            add(
                add(p, a, smooth(1.0 - q / range)),
                b,
                smooth(1.0 - (span - q) / range),
            )
        }));
    }
}

fn bridge(
    row: &mut Lobe,
    incoming: &mut Lobe,
    outgoing: &Lobe,
    start: Point,
    end: Point,
    size: f64,
    cap: f64,
) {
    let Some(base) = incoming
        .curves
        .iter()
        .position(|curve| distance(curve.end, incoming.base) < 1e-8)
    else {
        return;
    };
    let span = distance(start, end);
    let axis = delta(end, start).map(|v| v / span);
    let ta = delta(incoming.base, incoming.curves[base].second);
    let tb = delta(outgoing.curves[0].first, outgoing.curves[0].start);
    let (a, b) = (dot(ta, axis), dot(tb, axis));
    let forward = (a / length(ta).max(1e-9)).min(b / length(tb).max(1e-9));
    let weight = cap * smooth((0.8 - span / size.max(0.5)) / 0.3) * smooth((forward - 0.6) / 0.2);
    if weight <= 0.0 {
        return;
    }
    let (a, b) = split(
        [
            start,
            add(start, ta, span / (3.0 * a)),
            add(end, tb, -span / (3.0 * b)),
            end,
        ],
        0.5,
    );
    for (curve, target) in row.curves.iter_mut().zip([a, b, [end; 4]]) {
        *curve = blend(*curve, cubic(target), weight);
    }
    for curve in &mut incoming.curves[base + 1..] {
        *curve = blend(*curve, cubic([incoming.base; 4]), weight);
    }
}

fn align_branch(
    corner: &mut [Lobe],
    previous: &CloudGeometry,
    scope: f64,
    bend: f64,
    a: Point,
    b: Point,
    size: f64,
) {
    if corner.len() != 2 || scope == 0.0 {
        return;
    }
    let Some(from) = previous.lobes.last().filter(|lobe| lobe.len() == 3) else {
        return;
    };
    let next = &mut corner[0].curves[0];
    if distance(from[1].end, next.start) > 1e-5 {
        return;
    }
    let ta = delta(from[1].second, from[1].end);
    let tb = delta(next.first, next.start);
    let (la, lb) = (length(ta), length(tb));
    if la.min(lb) < 1e-8 {
        return;
    }
    let (along, across) = (length(a), length(b));
    let fold = (dot(a, b) / (along * across).max(1e-12))
        .clamp(-1.0, 1.0)
        .acos();
    let weight = scope
        * smooth((dot(ta, tb) / (la * lb) - 0.85) / 0.1)
        * smooth((-bend - 0.48) / 0.24)
        * smooth((2.0 - fold) / 0.3)
        * smooth(along.min(across) / size);
    next.first = mix(next.first, add(next.start, ta, lb / la), weight);
}

fn short_row(start: Point, end: Point, size: f64, depth: f64, side: i32, cap: f64) -> Lobe {
    let span = distance(start, end);
    let axis = delta(end, start).map(|v| v / span);
    let center = mix(start, end, 0.5);
    let full = Lobe::arc(
        add(center, axis, -size / 2.0),
        add(center, axis, size / 2.0),
        depth,
        side,
    );
    let (mut lo, mut hi) = (0.0, 1.0);
    for _ in 0..40 {
        let t = (lo + hi) / 2.0;
        let a = 1.0 - t;
        let x = -a * a * a - 3.0 * a * a * t - 3.0 * K * a * t * t;
        if x < -span / size {
            lo = t;
        } else {
            hi = t;
        }
    }
    let t = (lo + hi) / 2.0;
    let a = split(coordinates(full.curves[0]), t).1;
    let b = split(coordinates(full.curves[1]), 1.0 - t).0;
    let shift = delta(start, a[0]);
    let a = a.map(|p| add(p, shift, 1.0));
    let b = b.map(|p| add(p, shift, 1.0));
    let tail = coordinates(full.curves[2]).map(|p| {
        add(
            end,
            delta(p, full.base),
            smooth((span / size - 0.75) / 0.25),
        )
    });
    let cap_curves = [
        cubic(a),
        cubic([a[3], b[1], b[2], end]),
        cubic([end, tail[1], tail[2], tail[3]]),
    ];
    let mut result = Lobe::arc(start, end, depth * span / size, side);
    let weight = cap * smooth((1.0 - span / size) / 0.2);
    for (curve, cap) in result.curves.iter_mut().zip(cap_curves) {
        *curve = blend(*curve, cap, weight);
    }
    result
}

/// One open stroke figure per crown. Use a saved fit to replay edited vertices.
pub fn vertex_cloud(
    points: &[Point],
    closed: bool,
    intensity: f64,
    fit: Option<&CloudVertexFit>,
) -> Vec<Vec<Cubic>> {
    vertex_geometry(points, closed, intensity, fit).strokes
}

pub(in crate::document) fn vertex_geometry(
    points: &[Point],
    closed: bool,
    intensity: f64,
    fit: Option<&CloudVertexFit>,
) -> CloudGeometry {
    let count = points.len();
    if count < 2 + usize::from(closed)
        || count > 4096
        || !intensity.is_finite()
        || points
            .iter()
            .flatten()
            .any(|v| !v.is_finite() || v.abs() > f64::from(i32::MAX) / 2.0)
    {
        return CloudGeometry::default();
    }
    let fit = fit.filter(|f| {
        matches!(f.side, -1 | 1)
            && [&f.angles, &f.bends, &f.clearance]
                .into_iter()
                .all(|v| v.len() == count && v.iter().all(|x| x.is_finite()))
    });
    let area: f64 = (0..count)
        .map(|i| cross(points[i], points[(i + 1) % count]))
        .sum();
    let side = fit.map_or(if closed && area < 0.0 { -1 } else { 1 }, |f| f.side);
    let size = (intensity.round_ties_even().clamp(1.0, 20.0) * 14.0).min(80.0);
    let depth = size * (0.24 + 0.4 * (12.0 / 40.0));
    let scale = |d: f64| (d / (3.0 * (size / 2.0 + depth))).clamp(0.0, 1.0);
    let mut corners = Vec::with_capacity(count);
    let mut bends = Vec::with_capacity(count);
    let mut scales = Vec::with_capacity(count);
    for (i, &p) in points.iter().enumerate() {
        let incoming = delta(p, points[(i + count - 1) % count]);
        let outgoing = delta(points[(i + 1) % count], p);
        let (a, b) = (heading(incoming), heading(outgoing));
        let mid = add(direction(a), direction(b), 1.0);
        let (angle, bend, room) = if let Some(fit) = fit {
            (fit.angles[i], fit.bends[i], fit.clearance[i])
        } else {
            let angle = if !closed && i == count - 1 {
                a
            } else if (!closed && i == 0) || length(mid) < 1e-6 {
                b
            } else {
                heading(mid)
            };
            let room = if !closed && i == 0 {
                length(outgoing)
            } else if !closed && i == count - 1 {
                length(incoming)
            } else {
                length(incoming).min(length(outgoing))
            };
            (angle, heading(direction(b - a)), room)
        };
        let scale = scale(room);
        bends.push(bend);
        scales.push(scale);
        corners.push(corner(p, angle, bend, size * scale, depth * scale, side));
    }
    dock(&mut corners, points, &bends, size, depth, side, closed);
    let docks: Vec<_> = corners
        .iter()
        .map(|lobes| (lobes[0].curves[0].start, lobes.last().unwrap().base))
        .collect();
    let shifts = if closed {
        Vec::new()
    } else {
        folded_corners(
            &mut corners,
            points,
            &docks,
            &bends,
            &scales,
            size,
            depth,
            side,
        )
    };
    let mut rows: Vec<CloudGeometry> = Vec::with_capacity(count);
    let mut total = 0;
    for i in 0..count - usize::from(!closed) {
        let j = (i + 1) % count;
        let start = if !closed && i == 0 {
            points[i]
        } else {
            docks[i].1
        };
        let open_end = !closed && j == count - 1;
        let end = if open_end { points[j] } else { docks[j].0 };
        let row_scale = (scales[i] * scales[j])
            .sqrt()
            .max(scale(distance(points[i], points[j])));
        let span = distance(start, end);
        let cap = |i: usize| {
            let bend = bends[i] * f64::from(side);
            smooth((bend - 0.24) / 0.24) * smooth((std::f64::consts::PI - bend.abs()) / 0.4)
        };
        let weight = if closed { cap(i) * cap(j) } else { 0.0 };
        let row_size = (size * row_scale).max(0.5);
        let mut row = if span >= 1e-8 && span < row_size && weight > 0.0 {
            let mut lobe = short_row(start, end, row_size, depth * row_scale, side, weight);
            let outgoing = corners[j][0].clone();
            bridge(
                &mut lobe,
                corners[i].last_mut().unwrap(),
                &outgoing,
                start,
                end,
                row_size,
                weight,
            );
            CloudGeometry {
                strokes: vec![lobe.curves.clone()],
                lobes: vec![lobe.curves],
            }
        } else {
            edge_crowns(
                start,
                end,
                size * row_scale,
                depth * row_scale,
                side,
                false,
                open_end,
            )
        };
        if !closed && !row.strokes.is_empty() {
            let from = if i == 0 { [0.0; 2] } else { shifts[i].1 };
            let to = if open_end { [0.0; 2] } else { shifts[j].0 };
            warp(&mut row, start, end, from, to, size);
        }
        total += row.strokes.len();
        if total > 20_000 {
            return CloudGeometry::default();
        }
        rows.push(row);
    }
    if !closed {
        for i in 1..count - 1 {
            let scope = smooth(length(shifts[i - 1].1) / (0.1 * size));
            align_branch(
                &mut corners[i],
                &rows[i - 1],
                scope,
                bends[i] * f64::from(side),
                delta(points[i], points[i - 1]),
                delta(points[i + 1], points[i]),
                size,
            );
        }
    }
    let mut result = CloudGeometry::default();
    for (i, (corner, row)) in corners.into_iter().zip(rows).enumerate() {
        if closed || i > 0 {
            for lobe in corner {
                result.strokes.push(lobe.curves.clone());
                result.lobes.push(lobe.curves);
            }
        }
        result.strokes.extend(row.strokes);
        result.lobes.extend(row.lobes);
    }
    round_strokes(&mut result.strokes);
    result
}
