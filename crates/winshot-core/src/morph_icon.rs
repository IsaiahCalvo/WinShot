//! SVG stroke morphs in the input viewBox's coordinate space.
//!
//! Build or retarget a plan on icon changes. Frame evaluation borrows the plan,
//! yields points in stroke order, and allocates nothing.

mod spring;
mod svg;
pub use spring::{Spring, SpringState};

use crate::{Error, Result};
use std::ops::{Add, Mul, Sub};

pub const DEFAULT_SAMPLES: u32 = 24;
pub const MAX_SAMPLES: u32 = 256;
pub const MAX_STROKES: usize = 64;
pub const MAX_PATH_BYTES: usize = svg::MAX_PATH_BYTES;
const MAX_COORDINATE: f64 = 1e12;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Point {
    x: f64,
    y: f64,
}

impl Point {
    const ZERO: Self = Self::new(0.0, 0.0);

    const fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }

    fn length(self) -> f64 {
        self.dot(self).sqrt()
    }

    fn dot(self, other: Self) -> f64 {
        self.x * other.x + self.y * other.y
    }

    fn cross(self, other: Self) -> f64 {
        self.x * other.y - self.y * other.x
    }

    fn rotate(self, sin: f64, cos: f64) -> Self {
        Self::new(self.x * cos - self.y * sin, self.x * sin + self.y * cos)
    }
}

impl From<[f32; 2]> for Point {
    fn from([x, y]: [f32; 2]) -> Self {
        Self::new(x.into(), y.into())
    }
}

impl From<Point> for [f32; 2] {
    fn from(point: Point) -> Self {
        [point.x as f32, point.y as f32]
    }
}

impl Add for Point {
    type Output = Self;

    fn add(self, rhs: Self) -> Self {
        Self::new(self.x + rhs.x, self.y + rhs.y)
    }
}

impl Sub for Point {
    type Output = Self;

    fn sub(self, rhs: Self) -> Self {
        Self::new(self.x - rhs.x, self.y - rhs.y)
    }
}

impl Mul<f64> for Point {
    type Output = Self;

    fn mul(self, rhs: f64) -> Self {
        Self::new(self.x * rhs, self.y * rhs)
    }
}

type Vertex = [f32; 2];

struct Stroke {
    points: Box<[Vertex]>,
    length: f64,
    closed: bool,
    alpha: f32,
}

impl Stroke {
    fn center(&self, count: usize) -> Point {
        self.points[..count]
            .iter()
            .fold(Point::ZERO, |sum, &point| sum + point.into())
            * (1.0 / count as f64)
    }

    fn centroid(&self) -> Point {
        self.center(self.points.len() - usize::from(self.closed))
    }

    fn collapsed(&self, samples: usize) -> Self {
        Self {
            points: vec![self.centroid().into(); samples].into_boxed_slice(),
            length: 0.0,
            closed: self.closed,
            alpha: 0.0,
        }
    }
}

fn sample_path(path: &str, samples: usize) -> Result<Vec<Stroke>> {
    Ok(svg::parse(path)?
        .into_iter()
        .map(|line| {
            let length: f64 = line.points.windows(2).map(|p| (p[1] - p[0]).length()).sum();
            let mut edges = line.points.windows(2);
            let mut edge = edges.next().unwrap();
            let mut edge_length = (edge[1] - edge[0]).length();
            let mut start = 0.0;
            let mut points = Vec::with_capacity(samples);
            points.push(edge[0].into());
            for index in 1..samples - 1 {
                let at = length * index as f64 / (samples - 1) as f64;
                while at > start + edge_length {
                    let Some(next) = edges.next() else { break };
                    start += edge_length;
                    edge = next;
                    edge_length = (edge[1] - edge[0]).length();
                }
                let fraction = if edge_length > 0.0 {
                    (at - start) / edge_length
                } else {
                    0.0
                };
                points.push((edge[0] + (edge[1] - edge[0]) * fraction).into());
            }
            points.push(line.points.last().copied().unwrap().into());
            Stroke {
                points: points.into_boxed_slice(),
                length,
                closed: line.closed,
                alpha: 1.0,
            }
        })
        .collect())
}

fn sample_count(samples: u32) -> Result<usize> {
    match samples {
        0 => Ok(DEFAULT_SAMPLES as usize),
        2..=MAX_SAMPLES => Ok(samples as usize),
        _ => Err(Error::InvalidInput),
    }
}

/// Minimum-cost rectangular assignment. Rows are the smaller side.
fn assign(rows: &[(Point, f64)], columns: &[(Point, f64)]) -> Vec<usize> {
    let mut row_potential = vec![0.0; rows.len() + 1];
    let mut column_potential = vec![0.0; columns.len() + 1];
    let mut matched = vec![0; columns.len() + 1];
    let mut parent = vec![0; columns.len() + 1];
    let mut distance = vec![f64::INFINITY; columns.len() + 1];
    let mut visited = vec![false; columns.len() + 1];
    for row in 1..=rows.len() {
        distance.fill(f64::INFINITY);
        visited.fill(false);
        matched[0] = row;
        let mut col = 0;
        // Extend the alternating tree along minimum reduced-cost edges.
        loop {
            visited[col] = true;
            let active = matched[col];
            let (center, length) = rows[active - 1];
            let mut delta = f64::INFINITY;
            let mut next = 0;
            for candidate in 1..=columns.len() {
                if visited[candidate] {
                    continue;
                }
                let (other, other_length) = columns[candidate - 1];
                let cost = (center - other).length() + (length - other_length).abs();
                let reduced = cost - row_potential[active] - column_potential[candidate];
                if reduced < distance[candidate] {
                    distance[candidate] = reduced;
                    parent[candidate] = col;
                }
                if distance[candidate] < delta {
                    delta = distance[candidate];
                    next = candidate;
                }
            }
            for candidate in 0..=columns.len() {
                if visited[candidate] {
                    row_potential[matched[candidate]] += delta;
                    column_potential[candidate] -= delta;
                } else {
                    distance[candidate] -= delta;
                }
            }
            col = next;
            if matched[col] == 0 {
                break;
            }
        }
        while col != 0 {
            matched[col] = matched[parent[col]];
            col = parent[col];
        }
    }
    let mut result = vec![0; rows.len()];
    for (col, &row) in matched.iter().enumerate().skip(1) {
        if row != 0 {
            result[row - 1] = col - 1;
        }
    }
    result
}

struct Pair {
    from: Stroke,
    to: Stroke,
    first: Point,
    last: Point,
    angle: f64,
}

impl Pair {
    fn new(from: Stroke, mut to: Stroke) -> Self {
        let closed = from.closed && to.closed;
        let count = from.points.len() - usize::from(closed);
        let first = from.center(count);
        let last = to.center(count);
        let mut angle: f64 = 0.0;
        if from.alpha != 0.0 && to.alpha != 0.0 {
            let mut best = f64::NEG_INFINITY;
            let mut phase = 0;
            let mut reverse = false;
            for reversed in [false, true] {
                for offset in 0..if closed { count } else { 1 } {
                    let mut dot = 0.0;
                    let mut cross = 0.0;
                    for (index, &point) in from.points[..count].iter().enumerate() {
                        let other = vertex_index(index, count, offset, reversed, closed);
                        let p = Point::from(point) - first;
                        let q = Point::from(to.points[other]) - last;
                        dot += p.dot(q);
                        cross += p.cross(q);
                    }
                    // Centered energy is invariant under reordering, so the largest
                    // covariance norm minimizes residual error after rotation (and scale).
                    let score = Point::new(dot, cross).length();
                    let rotation = if score == 0.0 { 0.0 } else { cross.atan2(dot) };
                    let tolerance = score * 1e-10;
                    if score > best + tolerance
                        || ((score - best).abs() <= tolerance && rotation.abs() < angle.abs())
                    {
                        best = score;
                        angle = rotation;
                        phase = offset;
                        reverse = reversed;
                    }
                }
            }
            if closed {
                if reverse {
                    to.points[..count].reverse();
                    phase = count - 1 - phase;
                }
                to.points[..count].rotate_left(phase);
                to.points[count] = to.points[0];
            } else if reverse {
                to.points.reverse();
            }
        }
        Self {
            from,
            to,
            first,
            last,
            angle,
        }
    }

    fn frame(&self, progress: f32) -> StrokeFrame<'_> {
        let bounded = progress.clamp(0.0, 1.0);
        let fade = bounded * bounded * (3.0 - 2.0 * bounded);
        let mut t = f64::from(progress);
        if self.from.closed != self.to.closed || self.from.alpha == 0.0 || self.to.alpha == 0.0 {
            t = f64::from(bounded);
        }
        let (from_sin, from_cos) = (t * self.angle).sin_cos();
        let (to_sin, to_cos) = ((t - 1.0) * self.angle).sin_cos();
        StrokeFrame {
            pair: self,
            t,
            closed: (self.from.closed && (t == 0.0 || self.to.closed))
                || (self.to.closed && t == 1.0),
            alpha: self.from.alpha + (self.to.alpha - self.from.alpha) * fade,
            center: self.first + (self.last - self.first) * t,
            from_rotation: (from_sin, from_cos),
            to_rotation: (to_sin, to_cos),
        }
    }
}

fn vertex_index(index: usize, count: usize, phase: usize, reverse: bool, closed: bool) -> usize {
    if closed {
        if reverse {
            (phase + count - index) % count
        } else {
            (phase + index) % count
        }
    } else if reverse {
        count - 1 - index
    } else {
        index
    }
}

/// A borrowed, per-stroke view of one frame. Closed strokes repeat the initial
/// vertex at the end, so open-to-closed morphs have continuous geometry.
pub struct StrokeFrame<'a> {
    pair: &'a Pair,
    t: f64,
    pub closed: bool,
    pub alpha: f32,
    center: Point,
    from_rotation: (f64, f64),
    to_rotation: (f64, f64),
}

impl StrokeFrame<'_> {
    pub fn points(&self) -> impl ExactSizeIterator<Item = Vertex> + '_ {
        self.vertices().map(|(&p, &q)| match self.t {
            0.0 => p,
            1.0 => q,
            t => {
                let (p, q) = self.locals(p, q);
                (self.center + p * (1.0 - t) + q * t).into()
            }
        })
    }

    fn vertices(&self) -> impl ExactSizeIterator<Item = (&Vertex, &Vertex)> {
        self.pair.from.points.iter().zip(self.pair.to.points.iter())
    }

    fn locals(&self, p: Vertex, q: Vertex) -> (Point, Point) {
        let (sin, cos) = self.from_rotation;
        let p = (Point::from(p) - self.pair.first).rotate(sin, cos);
        let (sin, cos) = self.to_rotation;
        let q = (Point::from(q) - self.pair.last).rotate(sin, cos);
        (p, q)
    }

    fn tangents(&self) -> impl Iterator<Item = Point> + '_ {
        self.vertices().map(|(&p, &q)| {
            let (p, q) = self.locals(p, q);
            let local = p * (1.0 - self.t) + q * self.t;
            self.pair.last - self.pair.first + q - p
                + Point::new(-local.y, local.x) * self.pair.angle
        })
    }
}

/// Precomputed correspondence for two SVG paths.
pub struct MorphPlan {
    pairs: Vec<Pair>,
    samples: usize,
}

impl MorphPlan {
    /// A sample count of zero selects 24. Both paths use the same coordinate space.
    pub fn new(from: &str, to: &str, samples: u32) -> Result<Self> {
        let samples = sample_count(samples)?;
        Ok(Self::from_strokes(
            sample_path(from, samples)?,
            sample_path(to, samples)?,
            samples,
        ))
    }

    fn from_strokes(from: Vec<Stroke>, to: Vec<Stroke>, samples: usize) -> Self {
        let mut mapping = vec![None; from.len()];
        if !from.is_empty() && !to.is_empty() {
            let metrics = |list: &[Stroke]| {
                list.iter()
                    .map(|stroke| (stroke.centroid(), stroke.length))
                    .collect::<Vec<_>>()
            };
            let from_metrics = metrics(&from);
            let to_metrics = metrics(&to);
            if from.len() <= to.len() {
                for (from, to) in assign(&from_metrics, &to_metrics).into_iter().enumerate() {
                    mapping[from] = Some(to);
                }
            } else {
                for (to, from) in assign(&to_metrics, &from_metrics).into_iter().enumerate() {
                    mapping[from] = Some(to);
                }
            }
        }
        let mut pairs = Vec::with_capacity(from.len().max(to.len()));
        let mut remaining: Vec<_> = to.into_iter().map(Some).collect();
        for (stroke, matched) in from.into_iter().zip(mapping) {
            let target = matched
                .and_then(|index| remaining[index].take())
                .unwrap_or_else(|| stroke.collapsed(samples));
            pairs.push(Pair::new(stroke, target));
        }
        for stroke in remaining.into_iter().flatten() {
            pairs.push(Pair::new(stroke.collapsed(samples), stroke));
        }
        Self { pairs, samples }
    }

    pub fn stroke_count(&self) -> usize {
        self.pairs.len()
    }

    pub fn samples_per_stroke(&self) -> usize {
        self.samples
    }

    /// Progress supports spring overshoot. The accepted interval is [-4, 5].
    pub fn frame(&self, progress: f32) -> Result<impl ExactSizeIterator<Item = StrokeFrame<'_>>> {
        if !(-4.0..=5.0).contains(&progress) {
            return Err(Error::InvalidInput);
        }
        Ok(self.frames(progress))
    }

    fn frames(&self, progress: f32) -> impl ExactSizeIterator<Item = StrokeFrame<'_>> {
        self.pairs.iter().map(move |pair| pair.frame(progress))
    }
}

/// A spring-driven plan that can start a new transition from the current frame.
pub struct MorphAnimation {
    plan: MorphPlan,
    state: SpringState,
    spring: Spring,
    reduced_motion: bool,
}

impl MorphAnimation {
    pub fn new(from: &str, to: &str, samples: u32, reduced_motion: bool) -> Result<Self> {
        Ok(Self {
            plan: MorphPlan::new(from, to, samples)?,
            state: SpringState {
                position: f32::from(reduced_motion),
                velocity: 0.0,
            },
            spring: Spring::default(),
            reduced_motion,
        })
    }

    pub fn progress(&self) -> f32 {
        self.state.position
    }

    pub fn plan(&self) -> &MorphPlan {
        &self.plan
    }

    pub fn step(&mut self, dt_seconds: f32) -> Result<bool> {
        self.spring.step(&mut self.state, 1.0, dt_seconds)
    }

    pub fn retarget(&mut self, target: &str) -> Result<()> {
        let samples = self.plan.samples;
        let target = sample_path(target, samples)?;
        let from = self
            .plan
            .frames(self.progress())
            .filter_map(|frame| {
                if frame.alpha == 0.0 {
                    return None;
                }
                let points: Box<[_]> = frame.points().collect();
                let length = points
                    .windows(2)
                    .map(|p| (Point::from(p[1]) - Point::from(p[0])).length())
                    .sum();
                Some(Stroke {
                    points,
                    length,
                    closed: frame.closed,
                    alpha: frame.alpha,
                })
            })
            .collect();
        let plan = MorphPlan::from_strokes(from, target, samples);
        let mut state = SpringState::default();
        if self.reduced_motion {
            state.position = 1.0;
        } else if self.state.velocity != 0.0 {
            // Project the visible vertex velocities onto the new path's start
            // tangent. A reversal initially carries momentum in its old direction.
            let old = self
                .plan
                .frames(self.progress())
                .filter(|frame| frame.alpha > 0.0);
            let (dot, energy) =
                old.zip(plan.frames(0.0))
                    .fold((0.0, 0.0), |(dot, energy), (a, b)| {
                        a.tangents().zip(b.tangents()).fold(
                            (dot, energy),
                            |(dot, energy), (p, q)| {
                                (
                                    dot + p.dot(q) * f64::from(a.alpha),
                                    energy + q.dot(q) * f64::from(a.alpha),
                                )
                            },
                        )
                    });
            if energy > 0.0 {
                state.velocity =
                    (dot * f64::from(self.state.velocity) / energy).clamp(-32.0, 32.0) as f32;
            }
        }
        self.plan = plan;
        self.state = state;
        Ok(())
    }
}

#[cfg(test)]
mod tests;
