use crate::{
    Error, Result,
    geometry::Rect,
    pixels::{IMAGE_BUDGET, Image, View},
};
use std::{
    collections::{HashMap, VecDeque},
    sync::Arc,
};

const MIN_OVERLAP: usize = 24;
const PRIME: u64 = 1_099_511_628_211;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Axis {
    Vertical,
    Horizontal,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Match {
    /// Positive displacement means pixels in the new frame move up or left.
    pub offset: i32,
    pub votes: u32,
    pub candidates: u32,
    pub ambiguous: bool,
}

impl Axis {
    fn dimensions(self, view: View<'_>) -> (usize, usize) {
        match self {
            Self::Vertical => (view.height(), view.width()),
            Self::Horizontal => (view.width(), view.height()),
        }
    }
    fn pixel(self, view: View<'_>, line: usize, cross: usize) -> [u8; 4] {
        match self {
            Self::Vertical => view.pixel(cross, line),
            Self::Horizontal => view.pixel(line, cross),
        }
    }
    fn rect(self, view: View<'_>, start: usize, count: usize) -> Rect {
        match self {
            Self::Vertical => Rect {
                y: start as i32,
                height: count as i32,
                ..view.bounds()
            },
            Self::Horizontal => Rect {
                x: start as i32,
                width: count as i32,
                ..view.bounds()
            },
        }
    }
}

pub fn measure(
    before: View<'_>,
    after: View<'_>,
    axis: Axis,
    leading: usize,
    trailing: usize,
) -> Match {
    if before.bounds() != after.bounds() {
        return Match::default();
    }
    let (length, cross) = axis.dimensions(before);
    let start = leading.min(length);
    let end = length - trailing.min(length - start);
    if end - start <= MIN_OVERLAP || cross < 3 {
        return Match::default();
    }
    let lanes = (cross / 64).clamp(3, 24);
    let mut first = vec![0u64; length];
    let mut second = first.clone();
    let mut anchors =
        HashMap::with_capacity_and_hasher(end - start, foldhash::fast::RandomState::default());
    let mut counts = vec![0u32; 2 * (end - start) + 1];
    let center = (end - start) as i32;
    let mut votes: Vec<(i32, u32)> = Vec::with_capacity(lanes);
    let mut candidates = 0;
    let mut changed = false;
    for lane in 0..lanes {
        let margin = side_margin(cross);
        let x0 = margin + (cross - 2 * margin) * lane / lanes;
        let x1 = margin + (cross - 2 * margin) * (lane + 1) / lanes;
        let step = ((x1 - x0) / 20).max(1);
        for (view, rows) in [(before, &mut first), (after, &mut second)] {
            for (line, output) in rows.iter_mut().enumerate().take(end).skip(start) {
                let fold = |hash: u64, pixel: [u8; 4]| {
                    (hash ^ u64::from(u32::from_le_bytes(pixel))).wrapping_mul(PRIME)
                };
                let seed = 14_695_981_039_346_656_037;
                *output = match axis {
                    Axis::Vertical => {
                        let row = &view.row(line).as_chunks::<4>().0[x0..x1];
                        row.iter()
                            .step_by(step)
                            .fold(seed, |hash, &p| fold(hash, p))
                    }
                    Axis::Horizontal => (x0..x1)
                        .step_by(step)
                        .fold(seed, |hash, x| fold(hash, view.pixel(line, x))),
                };
            }
        }
        if first[start..end] == second[start..end] {
            continue;
        }
        changed = true;
        let patch = |rows: &[u64], i: usize| {
            (rows[i].wrapping_mul(PRIME) ^ rows[i - 2]).wrapping_mul(PRIME) ^ rows[i - 4]
        };
        anchors.clear();
        for y in start + 4..end {
            anchors
                .entry(patch(&second, y))
                .and_modify(|at| *at = usize::MAX)
                .or_insert(y);
        }
        counts.fill(0);
        let mut best = center as usize;
        let mut total = 0;
        for y in start + 4..end {
            let key = patch(&first, y);
            // A patch that also matches at rest belongs to fixed content.
            if key == patch(&second, y) {
                continue;
            }
            let Some(&at) = anchors.get(&key) else {
                continue;
            };
            if at == usize::MAX || y.abs_diff(at) > end - start - MIN_OVERLAP {
                continue;
            }
            let index = (center + y as i32 - at as i32) as usize;
            counts[index] += 1;
            total += 1;
            if counts[index] > counts[best] {
                best = index;
            }
        }
        if counts[best] < 6 {
            continue;
        }
        let offset = best as i32 - center;
        let shift = offset.unsigned_abs() as usize;
        let (mut run, mut longest, mut matched) = (0, 0, 0);
        for y in start..end - shift {
            if first[y + offset.max(0) as usize] == second[y + (-offset).max(0) as usize] {
                run += 1;
                matched += 1;
                longest = longest.max(run);
            } else {
                run = 0;
            }
        }
        if longest < MIN_OVERLAP || matched * 2 < end - start - shift {
            continue;
        }
        candidates += 1;
        if counts[best] > 2 * (total - counts[best]) {
            if let Some((_, count)) = votes.iter_mut().find(|(key, _)| *key == offset) {
                *count += 1;
            } else {
                votes.push((offset, 1));
            }
        }
    }
    let best = votes
        .iter()
        .max_by_key(|&&(d, n)| (n, std::cmp::Reverse(d.unsigned_abs()), d));
    if let Some(&(offset, _)) = best {
        let support: u32 = votes
            .iter()
            .filter(|(key, _)| key.abs_diff(offset) <= 1)
            .map(|&(_, count)| count)
            .sum();
        if support >= 2 && support * 2 > candidates {
            return Match {
                offset,
                votes: support,
                candidates,
                ambiguous: false,
            };
        }
    }
    Match {
        offset: 0,
        votes: 0,
        candidates,
        ambiguous: changed,
    }
}

fn fixed_bands(before: View<'_>, after: View<'_>, axis: Axis, offset: usize) -> (usize, usize) {
    let (length, cross) = axis.dimensions(before);
    let maximum = length / 3;
    let samples = cross.div_ceil(4);
    let find = |trailing: bool| {
        let mut last = 0;
        let mut evidence = 0;
        let mut gap = 0;
        let mut prior = 0;
        let mut needs_border = false;
        let similar = |a: [u8; 4], b: [u8; 4]| {
            (a[0].abs_diff(b[0]) <= 12) & (a[1].abs_diff(b[1]) <= 12) & (a[2].abs_diff(b[2]) <= 12)
        };
        fn read_line(view: View<'_>, axis: Axis, index: usize) -> Option<&[[u8; 4]]> {
            match axis {
                Axis::Vertical => Some(view.row(index).as_chunks::<4>().0),
                Axis::Horizontal => None,
            }
        }
        for distance in 0..=maximum {
            let index = if trailing {
                length - 1 - distance
            } else {
                distance
            };
            let shifted = if offset == 0 {
                None
            } else if trailing {
                index.checked_sub(offset)
            } else {
                (index + offset < length).then_some(index + offset)
            };
            let (mut same, mut edges, mut sum) = (0, 0, 0i32);
            let mut luma_before: Option<i32> = None;
            let before_row = read_line(before, axis, index);
            let after_row = read_line(after, axis, index);
            let current = |x| before_row.map_or_else(|| axis.pixel(before, index, x), |row| row[x]);
            let next = |x| after_row.map_or_else(|| axis.pixel(after, index, x), |row| row[x]);
            for x in (0..cross).step_by(4) {
                let b = next(x);
                same += usize::from(similar(current(x), b));
                let luma =
                    (i32::from(b[2]) * 77 + i32::from(b[1]) * 151 + i32::from(b[0]) * 28) >> 8;
                sum += luma;
                edges += usize::from(luma_before.is_some_and(|value| (value - luma).abs() >= 16));
                luma_before = Some(luma);
            }
            let mut moved = 0;
            if let Some(line) = shifted.filter(|_| same * 100 >= 75 * samples) {
                let shifted_view = if trailing { after } else { before };
                let shifted_row = read_line(shifted_view, axis, line);
                for x in (0..cross).step_by(4) {
                    let moved_pixel =
                        shifted_row.map_or_else(|| axis.pixel(shifted_view, line, x), |row| row[x]);
                    let fixed_pixel = if trailing { current(x) } else { next(x) };
                    moved += usize::from(similar(moved_pixel, fixed_pixel));
                }
            }
            let border = distance > 0 && (sum - prior).unsigned_abs() as usize >= 4 * samples;
            if needs_border && border {
                evidence += 1;
            }
            if distance == maximum {
                break;
            }
            prior = sum;
            needs_border = false;
            let advantage = same.saturating_sub(moved) * 100;
            if (same * 100 >= 88 * samples && (shifted.is_none() || advantage >= 8 * samples))
                || (shifted.is_some() && same * 100 >= 75 * samples && advantage >= 60 * samples)
            {
                gap = 0;
                last = distance + 1;
                if offset == 0 || shifted.is_some() {
                    if edges >= (samples / 100).max(1) || border {
                        evidence += 1;
                    } else {
                        needs_border = true;
                    }
                }
            } else {
                gap += 1;
                if gap > (maximum / 20).clamp(2, 8) {
                    break;
                }
            }
        }
        if last >= 4 && evidence >= 1 { last } else { 0 }
    };
    (find(false), find(true))
}

fn side_margin(cross: usize) -> usize {
    (cross / 20).max(50).min(cross / 3)
}

const ENERGY_FLOOR: f32 = 1.5;
const MIN_INFORMATIVE: usize = 8;
const PEAK_ZONE: i32 = 4;
const PEAK_MARGIN: f64 = 0.05;

#[derive(Clone, Copy, Default)]
struct Strip {
    hash: u64,
    mean: f32,
    energy: f32,
}

type Row = [Strip; 3];

/// Sample the same columns on every frame. Keep edges out of the position
/// estimate, but retain every pixel in the exported tiles.
fn profile(view: View<'_>, axis: Axis) -> Vec<Row> {
    let (length, cross) = axis.dimensions(view);
    let margin = side_margin(cross);
    let span = cross - 2 * margin;
    let mut prior = vec![0i32; span];
    (0..length)
        .map(|y| {
            std::array::from_fn(|s| {
                let start = span * s / 3;
                let end = span * (s + 1) / 3;
                let step = (end - start).div_ceil(96).max(1);
                let mut hash = 14_695_981_039_346_656_037u64;
                let (mut sum, mut gradient) = (0, 0);
                for x in (start..end).step_by(step) {
                    let p = axis.pixel(view, y, margin + x);
                    hash = (hash ^ u64::from(u32::from_le_bytes(p))).wrapping_mul(PRIME);
                    let luma =
                        (77 * i32::from(p[2]) + 151 * i32::from(p[1]) + 28 * i32::from(p[0])) >> 8;
                    sum += luma;
                    // Suppress the display noise floor before averaging over blank margins.
                    if y != 0 {
                        gradient += ((luma - prior[x]).abs() - 4).max(0);
                    }
                    prior[x] = luma;
                }
                let n = (end - start).div_ceil(step).max(1) as f32;
                Strip {
                    hash,
                    mean: sum as f32 / n,
                    energy: gradient as f32 / n,
                }
            })
        })
        .collect()
}

#[derive(Default)]
struct Correlation {
    x: f64,
    y: f64,
    xx: f64,
    yy: f64,
    xy: f64,
    error: f64,
    informative: usize,
}

impl Correlation {
    fn add(&mut self, a: Strip, b: Strip) {
        let (x, y) = (f64::from(a.energy), f64::from(b.energy));
        self.x += x;
        self.y += y;
        self.xx += x * x;
        self.yy += y * y;
        self.xy += x * y;
        self.error += f64::from((a.mean - b.mean).abs());
        self.informative += usize::from(a.energy.min(b.energy) > ENERGY_FLOOR);
    }

    fn ncc(&self, n: f64) -> f64 {
        let variance = (n * self.xx - self.x * self.x) * (n * self.yy - self.y * self.y);
        if variance <= 1e-8 {
            return 0.0;
        }
        (n * self.xy - self.x * self.y) / variance.sqrt()
    }
}

/// A short overlap of tall, solid stripes can have few gradients but
/// several independently identifiable exact colors. Never count a static
/// sidebar or a pair of alternating background/divider colors as evidence.
fn exact_overlap(a: &[Row], b: &[Row], moving: &[usize]) -> bool {
    let mut distinct = [[0; 3]; 4];
    let (mut colors, mut informative) = (0, 0);
    for (left, right) in a.iter().zip(b).skip(1) {
        let mut key = [0; 3];
        let mut energy = 0.0;
        for &s in moving {
            if left[s].hash != right[s].hash {
                return false;
            }
            key[s] = left[s].hash;
            energy += left[s].energy;
        }
        informative += usize::from(energy > ENERGY_FLOOR * moving.len() as f32);
        if colors < distinct.len() && !distinct[..colors].contains(&key) {
            distinct[colors] = key;
            colors += 1;
        }
    }
    colors == distinct.len() && informative >= 3
}

/// Browser text can be re-rasterized between frames. Confirm the gradient
/// peak with the mean luma and independent votes from the nonblank strips.
fn measure_display_noise(a: &[Row], b: &[Row], moving: &[usize]) -> Option<f64> {
    let n = (a.len() - 1) as f64;
    let mut strips: [Correlation; 3] = Default::default();
    let mut combined = Correlation::default();
    let mut min_edge = f32::MAX;
    let mut max_edge = 0.0f32;
    // The first gradient refers to a row outside the overlap.
    for (left, right) in a[1..].iter().zip(&b[1..]) {
        let (mut x, mut y) = (Strip::default(), Strip::default());
        for &s in moving {
            let (l, r) = (left[s], right[s]);
            strips[s].add(l, r);
            x.energy += l.energy;
            y.energy += r.energy;
            x.mean += l.mean;
            y.mean += r.mean;
        }
        let count = moving.len() as f32;
        x.energy /= count;
        y.energy /= count;
        x.mean /= count;
        y.mean /= count;
        if y.energy > ENERGY_FLOOR {
            min_edge = min_edge.min(y.energy);
            max_edge = max_edge.max(y.energy);
        }
        combined.add(x, y);
        if combined.error > 3.0 * n {
            return None;
        }
    }
    // Repeated rules with the same edge strength can leave just one
    // apparent peak when the next period falls below the overlap cutoff.
    if combined.informative < MIN_INFORMATIVE || max_edge - min_edge < 0.5 {
        return None;
    }
    let score = combined.ncc(n);
    if score < 0.70 {
        return None;
    }
    let votes = moving
        .iter()
        .filter(|&&s| {
            let c = &strips[s];
            c.informative >= MIN_INFORMATIVE && c.error <= 3.0 * n && c.ncc(n) >= 0.50
        })
        .count();
    let active = moving
        .iter()
        .filter(|&&s| strips[s].informative >= MIN_INFORMATIVE)
        .count();
    (votes >= 2 || (active == 1 && votes == 1 && score >= 0.95)).then_some(score)
}

#[derive(Default)]
struct CanvasProfile {
    rows: Vec<Row>,
}

impl CanvasProfile {
    /// A position is relative to the *original* viewport, even after prepends.
    /// Never infer it by integrating pairwise offsets after a missed frame.
    fn locate(
        &self,
        frame: &[Row],
        previous: &[Row],
        bands: (usize, usize),
        origin: i32,
    ) -> Result<Option<i32>> {
        let body = |len| bands.0..len - bands.1;
        let canvas = &self.rows[body(self.rows.len())];
        let incoming = &frame[body(frame.len())];
        let prior = &previous[body(previous.len())];
        let height = incoming.len();
        let minimum = MIN_OVERLAP.max(height / 5);
        if height < minimum {
            return Ok(None);
        }
        let mut moving = Vec::with_capacity(3);
        for s in 0..3 {
            let changed = prior
                .iter()
                .zip(incoming)
                .filter(|(a, b)| a[s].hash != b[s].hash)
                .count();
            if changed * 20 > height {
                moving.push(s);
            }
        }
        if moving.is_empty() {
            return Ok(None);
        }
        let mut peaks = Vec::new();
        for pos in -((height - minimum) as i32)..=(canvas.len() - minimum) as i32 {
            let a = &canvas[pos.max(0) as usize..];
            let b = &incoming[(-pos).max(0) as usize..];
            let len = a.len().min(b.len());
            // Reject implausible positions cheaply, before doing all the strip math.
            let mut bad = 0;
            for i in (1..len).step_by(len.div_ceil(32)) {
                if moving
                    .iter()
                    .any(|&s| (a[i][s].mean - b[i][s].mean).abs() > 7.0)
                {
                    bad += 1;
                    if bad > 3 {
                        break;
                    }
                }
            }
            if bad > 3 {
                continue;
            }
            if exact_overlap(&a[..len], &b[..len], &moving) {
                peaks.push((pos, 1.0));
            } else if let Some(score) = measure_display_noise(&a[..len], &b[..len], &moving) {
                peaks.push((pos, score));
            }
        }
        let Some(&(pos, score)) = peaks.iter().max_by(|a, b| a.1.total_cmp(&b.1)) else {
            return Ok(None);
        };
        if peaks.iter().any(|&(p, v)| {
            p != pos
                && (v >= score - 1e-6 || ((pos - p).abs() > PEAK_ZONE && score - v < PEAK_MARGIN))
        }) {
            return Err(Error::Ambiguous);
        }
        // A peak halfway between rows is a compositor animation frame.
        // Wait for the next sample instead of accumulating rounding error.
        let neighbor = |p| peaks.iter().find(|v| v.0 == p).map_or(0.0, |v| v.1);
        let (l, r) = (neighbor(pos - 1), neighbor(pos + 1));
        let fraction = 0.5 * (l - r) / (l + r - 2.0 * score);
        if score < 0.999 && fraction.abs() > 0.35 {
            return Err(Error::Ambiguous);
        }
        Ok(pos.checked_add(origin))
    }

    fn extend(&mut self, frame: &[Row], growth: usize, direction: i32, replace: usize) {
        if growth == 0 {
            return;
        }
        if direction > 0 {
            self.rows.truncate(self.rows.len() - replace);
            self.rows
                .extend_from_slice(&frame[frame.len() - growth - replace..]);
        } else {
            self.rows
                .splice(..replace, frame[..growth + replace].iter().copied());
        }
    }
}

struct Tile {
    frame: Arc<Image>,
    rect: Rect,
}

impl Tile {
    fn view(&self) -> View<'_> {
        // Tile ranges are checked against their own frame at construction.
        self.frame
            .view()
            .subview(self.rect)
            .expect("scroll tile within its frame")
    }
}

pub struct Session {
    axis: Axis,
    budget: usize,
    previous: Arc<Image>,
    tiles: VecDeque<Tile>,
    bands: (usize, usize),
    offset: i32,
    limit: i32,
    extent: usize,
    direction: i32,
    incomplete: Option<Error>,
    joined_first_pair: bool,
    replaced: usize,
    canvas: CanvasProfile,
    last: Vec<Row>,
}

impl Session {
    pub fn begin(axis: Axis, first: View<'_>, budget: usize) -> Result<Self> {
        let (extent, cross) = axis.dimensions(first);
        let budget = budget.min(IMAGE_BUDGET);
        if extent * cross * 4 > budget {
            return Err(Error::Limit);
        }
        let previous = if axis == Axis::Vertical {
            let bytes = extent * cross * 4;
            // Reserve space for one more frame up front. A vertical stitch can
            // append its strips to the first frame's storage at finish.
            let mut data = Vec::with_capacity(bytes.saturating_mul(2).min(budget));
            if let Some(packed) = first.packed_bytes() {
                data.extend_from_slice(packed);
            } else {
                for y in 0..extent {
                    data.extend_from_slice(first.row(y));
                }
            }
            Image::from_bgra(cross as u32, extent as u32, data)?
        } else {
            first.crop(first.bounds())?
        };
        let last = profile(first, axis);
        Ok(Self {
            canvas: CanvasProfile { rows: last.clone() },
            last,
            axis,
            budget,
            previous: Arc::new(previous),
            tiles: VecDeque::new(),
            bands: (0, 0),
            offset: 0,
            limit: 0,
            extent,
            direction: 0,
            incomplete: None,
            joined_first_pair: false,
            replaced: 0,
        })
    }

    pub fn feed(&mut self, frame: View<'_>) -> Result<Match> {
        self.replaced = 0;
        let result = self.feed_frame(frame);
        match result {
            Err(error @ (Error::Ambiguous | Error::Limit)) => self.incomplete = Some(error),
            Ok(_) if self.incomplete == Some(Error::Ambiguous) => self.incomplete = None,
            Ok(matched) if matched.offset != 0 => self.incomplete = None,
            _ => {}
        }
        result
    }

    /// Previously displayed rows overwritten at the advancing edge on the last feed.
    pub fn replaced_rows(&self) -> usize {
        self.replaced
    }

    fn feed_frame(&mut self, frame: View<'_>) -> Result<Match> {
        if self.joined_first_pair {
            // A third feed needs the normal tile state. Retain the stitched
            // pixels and recover the previous viewport from its bottom rows.
            let stitched = self.previous.view();
            let shift = self.offset as usize;
            let last = self.axis.rect(stitched, shift, self.extent - shift);
            let previous = Arc::new(stitched.crop(last)?);
            let rect = stitched.bounds();
            let stitched = std::mem::replace(&mut self.previous, previous);
            self.tiles.push_back(Tile {
                frame: stitched,
                rect,
            });
            self.joined_first_pair = false;
        }
        let previous = self.previous.view();
        if frame.bounds() != previous.bounds() {
            return Err(Error::InvalidInput);
        }
        if same_pixels(frame, previous) {
            if repeated_view(frame, self.axis, self.bands) {
                return Err(Error::Ambiguous);
            }
            return Ok(Match::default());
        }
        let (length, cross) = self.axis.dimensions(frame);
        let incoming = profile(frame, self.axis);
        let locate = |bands| {
            self.canvas
                .locate(&incoming, &self.last, bands, self.limit.min(0))
        };
        let detect = |delta: i32| {
            let shift = delta.unsigned_abs() as usize;
            if delta >= 0 {
                fixed_bands(previous, frame, self.axis, shift)
            } else {
                fixed_bands(frame, previous, self.axis, shift)
            }
        };
        let mut bands = self.bands;
        let position = if let Some(position) = locate(bands)? {
            position
        } else {
            // Only a lack of evidence allows retry with different bands. A
            // competing peak or fractional frame must never be retried as a
            // smaller, seemingly unambiguous overlap.
            let proposed = measure(previous, frame, self.axis, 0, 0).offset;
            let candidate = detect(proposed);
            if candidate == bands
                || (proposed == 0 && (candidate.0 == length / 3 || candidate.1 == length / 3))
            {
                return Err(Error::Ambiguous);
            }
            bands = candidate;
            locate(bands)?.ok_or(Error::Ambiguous)?
        };
        let delta = position - self.offset;
        if delta == 0 {
            return Ok(Match::default());
        }
        let shift = delta.unsigned_abs() as usize;
        if shift < length {
            let detected = detect(delta);
            if detected != bands && detected != (0, 0) && locate(detected) == Ok(Some(position)) {
                bands = detected;
            }
        }
        let measurement = Match {
            offset: delta,
            votes: 1,
            candidates: 1,
            ambiguous: false,
        };
        let direction = if self.direction == 0 {
            measurement.offset.signum()
        } else {
            self.direction
        };
        let beyond_start = position * direction < 0;
        // Retain a single edge frame for chrome. Refuse a change of growth direction.
        if beyond_start {
            return Err(Error::Ambiguous);
        }
        let growth = if direction > 0 {
            position.saturating_sub(self.limit)
        } else {
            self.limit.saturating_sub(position)
        }
        .max(0) as usize;
        let extent = self.extent.checked_add(growth).ok_or(Error::Limit)?;
        if extent.checked_mul(cross * 4).ok_or(Error::Limit)? > self.budget {
            return Err(Error::Limit);
        }
        if self.axis == Axis::Vertical && self.tiles.is_empty() && bands == (0, 0) && direction > 0
        {
            let overlap = length - shift;
            let old_overlap = previous.subview(self.axis.rect(previous, shift, overlap))?;
            let new_overlap = frame.subview(self.axis.rect(frame, 0, overlap))?;
            if same_pixels(old_overlap, new_overlap) {
                let strip = frame.subview(self.axis.rect(frame, overlap, shift))?;
                Arc::make_mut(&mut self.previous).append_rows(strip)?;
                self.canvas.extend(&incoming, growth, direction, 0);
                self.last = incoming;
                self.offset = position;
                self.limit = position;
                self.extent = extent;
                self.direction = direction;
                self.joined_first_pair = true;
                return Ok(measurement);
            }
        }
        let next = Arc::new(frame.crop(frame.bounds())?);
        if self.tiles.is_empty() {
            self.tiles.push_back(Tile {
                frame: Arc::clone(&self.previous),
                rect: previous.bounds(),
            });
        }
        if growth > 0 {
            // The old edge can contain a sticky toolbar or a rounded window
            // corner. Replace it from inside the verified overlap. The tiles
            // always cover exactly the canvas, even if a fixed band changes
            // size or we finish while looking at the middle of the page.
            let band = if direction > 0 { bands.1 } else { bands.0 };
            let guard = (length / 16).min(40);
            let overlap = length - growth;
            if overlap < bands.0 + bands.1 {
                return Err(Error::Ambiguous);
            }
            let replace = band + guard.min(overlap - bands.0 - bands.1);
            let mut trim = replace;
            while trim > 0 {
                let tile = if direction > 0 {
                    self.tiles.back_mut()
                } else {
                    self.tiles.front_mut()
                }
                .expect("replacement lies inside the canvas");
                let size = self.axis.dimensions(tile.view()).0;
                if size <= trim {
                    trim -= size;
                    if direction > 0 {
                        self.tiles.pop_back();
                    } else {
                        self.tiles.pop_front();
                    }
                } else {
                    let (start, count) = (if direction > 0 { 0 } else { trim }, size - trim);
                    let from = if self.axis == Axis::Vertical {
                        tile.rect.y
                    } else {
                        tile.rect.x
                    };
                    tile.rect = self
                        .axis
                        .rect(tile.frame.view(), from as usize + start, count);
                    break;
                }
            }
            // Retain only the new strip, not an entire viewport per scroll tick.
            let count = growth + replace;
            let start = if direction > 0 { length - count } else { 0 };
            let strip = frame.crop(self.axis.rect(frame, start, count))?;
            let tile = Tile {
                rect: strip.view().bounds(),
                frame: Arc::new(strip),
            };
            if direction > 0 {
                self.tiles.push_back(tile);
            } else {
                self.tiles.push_front(tile);
            }
            self.canvas.extend(&incoming, growth, direction, replace);
            self.replaced = replace;
            self.limit = position;
            self.extent = extent;
        }
        self.last = incoming;
        self.previous = next;
        self.bands = bands;
        self.offset = position;
        self.direction = direction;
        Ok(measurement)
    }

    /// Finish a complete capture. An unresolved ambiguity or size limit refuses the export.
    pub fn finish_complete(self) -> Result<Image> {
        if let Some(error) = self.incomplete {
            return Err(error);
        }
        self.finish()
    }

    /// Return the best image captured so far, including after a refused feed.
    pub fn finish(mut self) -> Result<Image> {
        if self.tiles.is_empty() {
            return Ok(Arc::unwrap_or_clone(self.previous));
        }
        let view = self.previous.view();
        let (_, cross) = self.axis.dimensions(view);
        let (w, h) = match self.axis {
            Axis::Vertical => (cross, self.extent),
            Axis::Horizontal => (self.extent, cross),
        };
        if self.axis == Axis::Vertical {
            let mut bytes = Vec::new();
            if self.direction > 0
                && self.tiles.front().is_some_and(|tile| {
                    tile.rect == tile.frame.view().bounds() && Arc::strong_count(&tile.frame) == 1
                })
            {
                let first = self.tiles.pop_front().unwrap();
                bytes = Arc::unwrap_or_clone(first.frame).into_bytes();
            }
            bytes.reserve_exact(w * h * 4 - bytes.len());
            for tile in self.tiles {
                let tile = tile.view();
                bytes.extend_from_slice(
                    tile.packed_bytes()
                        .expect("vertical tiles contain complete rows"),
                );
            }

            return Image::from_bgra(w as u32, h as u32, bytes);
        }
        let mut output = Image::new(w as u32, h as u32)?;
        let mut offset = 0;
        for tile in &self.tiles {
            output.blit(tile.view(), offset, 0);
            offset += tile.rect.width;
        }
        Ok(output)
    }
}

fn same_pixels(first: View<'_>, second: View<'_>) -> bool {
    match (first.packed_bytes(), second.packed_bytes()) {
        (Some(a), Some(b)) => a == b,
        _ => (0..first.height()).all(|y| first.row(y) == second.row(y)),
    }
}

/// An unchanged view can also be a jump across repeated content. Require two
/// exact nonzero overlaps before treating it as ambiguous instead of a pause.
fn repeated_view(view: View<'_>, axis: Axis, (leading, trailing): (usize, usize)) -> bool {
    let (length, cross) = axis.dimensions(view);
    let end = length - trailing;
    let count = end - leading;
    if count <= MIN_OVERLAP + 1 {
        return false;
    }
    let step = (cross / 16).max(1);
    let fingerprints: Vec<_> = (leading..end)
        .map(|line| {
            (0..cross)
                .step_by(step)
                .fold(14_695_981_039_346_656_037u64, |hash, x| {
                    (hash ^ u64::from(u32::from_le_bytes(axis.pixel(view, line, x))))
                        .wrapping_mul(PRIME)
                })
        })
        .collect();
    (1..=count - MIN_OVERLAP)
        .filter(|&shift| fingerprints[..count - shift] == fingerprints[shift..])
        .filter(|&shift| match axis {
            Axis::Vertical => (leading..end - shift).all(|y| view.row(y) == view.row(y + shift)),
            Axis::Horizontal => (0..cross).all(|y| {
                let row = view.row(y);
                row[4 * leading..4 * (end - shift)] == row[4 * (leading + shift)..4 * end]
            }),
        })
        .take(2)
        .count()
        == 2
}
