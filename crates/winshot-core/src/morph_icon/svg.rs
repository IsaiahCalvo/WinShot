use super::{MAX_STROKES, Point};
use crate::{Error, Result};
use std::f64::consts::{PI, TAU};

pub(super) const MAX_PATH_BYTES: usize = 65_536;
const MAX_FLAT_POINTS: usize = 65_536;

pub(super) struct Polyline {
    pub points: Vec<Point>,
    pub closed: bool,
}

pub(super) fn parse(path: &str) -> Result<Vec<Polyline>> {
    if path.len() > MAX_PATH_BYTES {
        return Err(Error::Limit);
    }
    let mut input = Input {
        rest: path.as_bytes(),
    };
    let mut lines = Vec::new();
    let mut points = Vec::new();
    let mut budget = MAX_FLAT_POINTS;
    let mut current = Point::ZERO;
    let mut start = current;
    let mut control = current;
    let mut command = 0;
    let mut previous = 0;

    loop {
        input.space();
        let Some(first) = input.peek() else { break };
        let explicit = first.is_ascii_alphabetic();
        if explicit {
            command = first;
            input.take();
        }
        let kind = command.to_ascii_uppercase();
        if (previous == 0 && kind != b'M') || (!explicit && kind == b'Z') {
            return Err(Error::InvalidData);
        }
        if kind == b'Z' {
            if !points.is_empty() {
                append(&mut points, &mut budget, start)?;
                finish(&mut lines, &mut points, true)?;
            }
            current = start;
            previous = kind;
            continue;
        }

        let base = if command.is_ascii_lowercase() {
            current
        } else {
            Point::ZERO
        };
        let end = match kind {
            b'M' | b'L' => input.point(base, !explicit)?,
            b'H' => Point::new(base.x + input.number(!explicit)?, current.y),
            b'V' => Point::new(current.x, base.y + input.number(!explicit)?),
            b'C' | b'S' => {
                let first = if kind == b'C' {
                    input.point(base, !explicit)?
                } else if matches!(previous, b'C' | b'S') {
                    current * 2.0 - control
                } else {
                    current
                };
                control = input.point(base, kind == b'C' || !explicit)?;
                let end = input.point(base, true)?;
                begin(&mut points, &mut budget, current)?;
                cubic(&mut points, &mut budget, [current, first, control, end], 0)?;
                end
            }
            b'Q' | b'T' => {
                control = if kind == b'Q' {
                    input.point(base, !explicit)?
                } else if matches!(previous, b'Q' | b'T') {
                    current * 2.0 - control
                } else {
                    current
                };
                let end = input.point(base, kind == b'Q' || !explicit)?;
                let first = current + (control - current) * (2.0 / 3.0);
                let second = end + (control - end) * (2.0 / 3.0);
                begin(&mut points, &mut budget, current)?;
                cubic(&mut points, &mut budget, [current, first, second, end], 0)?;
                end
            }
            b'A' => {
                let radii = input.point(Point::ZERO, !explicit)?;
                let angle = input.number(true)?;
                let large = input.flag()?;
                let sweep = input.flag()?;
                let end = input.point(base, true)?;
                begin(&mut points, &mut budget, current)?;
                arc(
                    &mut points,
                    &mut budget,
                    current,
                    end,
                    radii,
                    angle,
                    [large, sweep],
                )?;
                end
            }
            _ => return Err(Error::InvalidData),
        };
        match kind {
            b'M' => {
                finish(&mut lines, &mut points, false)?;
                start = end;
                append(&mut points, &mut budget, end)?;
                command = if command == b'm' { b'l' } else { b'L' };
            }
            b'L' | b'H' | b'V' => {
                begin(&mut points, &mut budget, current)?;
                append(&mut points, &mut budget, end)?;
            }
            _ => {}
        }
        current = end;
        previous = kind;
    }
    finish(&mut lines, &mut points, false)?;
    Ok(lines)
}

fn finish(lines: &mut Vec<Polyline>, points: &mut Vec<Point>, closed: bool) -> Result<()> {
    if points.len() < 2 {
        points.clear();
        return Ok(());
    }
    if lines.len() == MAX_STROKES {
        return Err(Error::Limit);
    }
    lines.push(Polyline {
        points: std::mem::take(points),
        closed,
    });
    Ok(())
}

fn begin(points: &mut Vec<Point>, budget: &mut usize, point: Point) -> Result<()> {
    if points.is_empty() {
        append(points, budget, point)?;
    }
    Ok(())
}

fn append(points: &mut Vec<Point>, budget: &mut usize, point: Point) -> Result<()> {
    if *budget == 0 {
        return Err(Error::Limit);
    }
    *budget -= 1;
    points.push(point);
    Ok(())
}

fn cubic(
    points: &mut Vec<Point>,
    budget: &mut usize,
    [a, b, c, d]: [Point; 4],
    depth: u8,
) -> Result<()> {
    let polygon = (b - a).length() + (c - b).length() + (d - c).length();
    if depth == 8 || polygon - (d - a).length() <= polygon * 0.0001 {
        return append(points, budget, d);
    }
    let ab = (a + b) * 0.5;
    let bc = (b + c) * 0.5;
    let cd = (c + d) * 0.5;
    let abc = (ab + bc) * 0.5;
    let bcd = (bc + cd) * 0.5;
    let middle = (abc + bcd) * 0.5;
    cubic(points, budget, [a, ab, abc, middle], depth + 1)?;
    cubic(points, budget, [middle, bcd, cd, d], depth + 1)
}

fn arc(
    points: &mut Vec<Point>,
    budget: &mut usize,
    from: Point,
    to: Point,
    radii: Point,
    degrees: f64,
    [large, sweep]: [bool; 2],
) -> Result<()> {
    if from == to {
        return Ok(());
    }
    let (mut rx, mut ry) = (radii.x.abs(), radii.y.abs());
    if rx == 0.0 || ry == 0.0 {
        return append(points, budget, to);
    }
    // SVG endpoint-to-center conversion in ellipse-local coordinates.
    let (sin, cos) = (degrees % 360.0).to_radians().sin_cos();
    let half = ((from - to) * 0.5).rotate(-sin, cos);
    let mut unit = Point::new(half.x / rx, half.y / ry);
    let mut norm = unit.length();
    if norm > 1.0 {
        rx *= norm;
        ry *= norm;
        unit = unit * (1.0 / norm);
        norm = 1.0;
    }
    if norm == 0.0 {
        return append(points, budget, to);
    }
    let side = if large == sweep { -1.0 } else { 1.0 };
    let offset = Point::new(unit.y, -unit.x) * (side * (1.0 - norm * norm).sqrt() / norm);
    let center = (from + to) * 0.5 + Point::new(rx * offset.x, ry * offset.y).rotate(sin, cos);
    let first = unit - offset;
    let last = Point::ZERO - unit - offset;
    let start = first.y.atan2(first.x);
    let mut delta = first.cross(last).atan2(first.dot(last));
    if sweep && delta < 0.0 {
        delta += TAU;
    } else if !sweep && delta > 0.0 {
        delta -= TAU;
    }
    if large && delta == 0.0 {
        delta = if sweep { TAU } else { -TAU };
    }
    let steps = (delta.abs() / (PI / 32.0)).ceil() as usize;
    for i in 1..steps {
        let (y, x) = (start + delta * i as f64 / steps as f64).sin_cos();
        let point = center + Point::new(rx * x, ry * y).rotate(sin, cos);
        if !point.x.is_finite() || !point.y.is_finite() || point.length() > super::MAX_COORDINATE {
            return Err(Error::Limit);
        }
        append(points, budget, point)?;
    }
    append(points, budget, to)
}

struct Input<'a> {
    rest: &'a [u8],
}

impl Input<'_> {
    fn peek(&self) -> Option<u8> {
        self.rest.first().copied()
    }

    fn take(&mut self) {
        self.rest = &self.rest[1..];
    }

    fn space(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\t' | b'\r' | b'\n')) {
            self.take();
        }
    }

    fn separator(&mut self, comma: bool) {
        self.space();
        if comma && self.peek() == Some(b',') {
            self.take();
            self.space();
        }
    }

    fn sign(&mut self) -> bool {
        let negative = self.peek() == Some(b'-');
        if negative || self.peek() == Some(b'+') {
            self.take();
        }
        negative
    }

    fn digit(&mut self) -> Option<u8> {
        let byte = self.peek()?;
        if !byte.is_ascii_digit() {
            return None;
        }
        self.take();
        Some(byte - b'0')
    }

    fn number(&mut self, comma: bool) -> Result<f64> {
        self.separator(comma);
        let negative = self.sign();
        let mut value = 0_u64;
        let mut exponent = 0_i32;
        let mut fractional = false;
        let mut has_digit = false;
        loop {
            if let Some(digit) = self.digit() {
                has_digit = true;
                // Seventeen significant digits are more than the frame's f32
                // precision. Track any remaining integer digits in the exponent.
                if value < 10_000_000_000_000_000 {
                    value = value * 10 + u64::from(digit);
                    exponent -= i32::from(fractional);
                } else {
                    exponent += i32::from(!fractional);
                }
            } else if !fractional && self.peek() == Some(b'.') {
                self.take();
                fractional = true;
            } else {
                break;
            }
        }
        if !has_digit {
            return Err(Error::InvalidData);
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.take();
            let negative_exponent = self.sign();
            let mut explicit = i32::from(self.digit().ok_or(Error::InvalidData)?);
            while let Some(digit) = self.digit() {
                explicit = (explicit * 10 + i32::from(digit)).min(MAX_PATH_BYTES as i32 + 100);
            }
            exponent += if negative_exponent {
                -explicit
            } else {
                explicit
            };
        }
        if value == 0 || exponent < -64 {
            return Ok(0.0);
        }
        if exponent > 12 {
            return Err(Error::Limit);
        }
        let value = value as f64 * 10_f64.powi(exponent);
        if value > super::MAX_COORDINATE {
            return Err(Error::Limit);
        }
        Ok(if value as f32 == 0.0 {
            0.0
        } else if negative {
            -value
        } else {
            value
        })
    }

    fn point(&mut self, base: Point, comma: bool) -> Result<Point> {
        Ok(base + Point::new(self.number(comma)?, self.number(true)?))
    }

    fn flag(&mut self) -> Result<bool> {
        self.separator(true);
        match self.peek() {
            Some(flag @ (b'0' | b'1')) => {
                self.take();
                Ok(flag == b'1')
            }
            _ => Err(Error::InvalidData),
        }
    }
}
