mod overlays;
use crate::{
    Error, Result,
    geometry::Rect,
    pixels::{IMAGE_BUDGET, Image, View},
};
use overlays::{Caret, Patch, Scrollbar};
use std::collections::{HashMap, VecDeque};
use winshot_kernels::scroll::{self as kernel, LANES, Row, SAMPLES, Strip};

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

// A blinking cursor or a clock can change a small part of a pinned strip.
// Require substantial stationary texture before discounting such changes:
// sparse, moving text on a blank page must still get a vote.
fn strip_is_static(a: &[Row], b: &[Row], lane: usize) -> bool {
    let mut stable = 0;
    let mut changed = 0;
    for (x, y) in a.iter().zip(b) {
        let (x, y) = (x[lane], y[lane]);
        if x.hash == y.hash {
            stable += usize::from(x.energy > ENERGY_FLOOR);
        } else if !similar(x, y) || (x.energy - y.energy).abs() > 5. {
            changed += 1;
            if changed > a.len() / 16 {
                return false;
            }
        }
    }
    changed < 3 || (stable >= 16 && stable > 3 * changed)
}

fn side_margin(cross: usize) -> usize {
    (cross / 20).max(50).min(cross / 3)
}

fn profile(view: View<'_>, axis: Axis, rows: &mut Vec<Row>) {
    let (length, cross) = axis.dimensions(view);
    let margin = side_margin(cross);
    let span = cross - 2 * margin;
    let indices = std::array::from_fn(|i| margin + (2 * i + 1) * span / (2 * SAMPLES));
    let mut prior = [0; SAMPLES];
    rows.clear();
    rows.reserve(length);
    match axis {
        Axis::Vertical if span >= SAMPLES * 8 => {
            let starts = std::array::from_fn(|s| {
                std::array::from_fn(|j| {
                    let center = margin + (2 * (4 * s + j) + 1) * span / (8 * LANES);
                    (center - 4) & !7
                })
            });
            for y in 0..length {
                #[cfg(target_arch = "aarch64")]
                if y + 3 < length {
                    kernel::prefetch_wide(view.row(y + 3).as_chunks::<4>().0, &starts);
                }
                rows.push(kernel::wide_signature(
                    view.row(y).as_chunks::<4>().0,
                    &starts,
                    &mut prior,
                ));
            }
        }
        Axis::Vertical => {
            for y in 0..length {
                rows.push(kernel::signature(
                    view.row(y).as_chunks::<4>().0,
                    &indices,
                    &mut prior,
                ));
            }
        }
        Axis::Horizontal => {
            let lines = indices.map(|y| view.row(y).as_chunks::<4>().0);
            let sequential = std::array::from_fn(|i| i);
            for (x, _) in lines[0].iter().enumerate() {
                let pixels: [_; SAMPLES] = std::array::from_fn(|i| lines[i][x]);
                rows.push(kernel::signature(&pixels, &sequential, &mut prior));
            }
        }
    }
    for strip in &mut rows[0] {
        strip.energy = 0.;
    }
}

fn similar(a: Strip, b: Strip) -> bool {
    a.hash == b.hash || ((a.mean - b.mean).abs() <= 4. && (a.texture - b.texture).abs() <= 5.)
}

/// Evidence belongs to viewport coordinates, never canvas coordinates.
/// Only matched, nonzero moves can reinforce a lane. A short repaint can
/// cost a vote without forgetting the whole composer.
#[derive(Default)]
struct StaticMask {
    votes: Vec<[u8; LANES]>,
}

impl StaticMask {
    fn observe(&mut self, old: &[Row], new: &[Row]) {
        self.votes.resize(old.len(), [0; LANES]);
        for ((votes, a), b) in self.votes.iter_mut().zip(old).zip(new) {
            for i in 0..LANES {
                votes[i] = if similar(a[i], b[i]) {
                    (votes[i] + 1).min(3)
                } else {
                    votes[i].saturating_sub(2)
                };
            }
        }
    }

    fn fixed_bands(&self, previous: &[Row], frame: &[Row]) -> (usize, usize) {
        let length = frame.len();
        let cap = length / 2;
        let still = |y: usize, i: usize| {
            similar(previous[y][i], frame[y][i]) || self.votes.get(y).is_some_and(|v| v[i] >= 2)
        };
        let find = |trailing: bool| {
            let mut last = 0;
            let mut evidence = false;
            for d in 0..=cap {
                let y = if trailing { length - 1 - d } else { d };
                if d > 0 {
                    let neighbor = if trailing { y + 1 } else { y - 1 };
                    let border = (0..LANES)
                        .filter(|&s| (frame[y][s].mean - frame[neighbor][s].mean).abs() > 6.)
                        .count();
                    evidence |= border >= 2 && last == d;
                }
                if d == cap {
                    break;
                }
                if (0..LANES).filter(|&s| still(y, s)).count() >= LANES - 1 {
                    last = d + 1;
                    evidence |= frame[y].iter().any(|s| s.texture > 2.);
                } else if d >= last + 2 {
                    break;
                }
            }
            if last >= 4 && evidence && last < cap {
                last
            } else {
                0
            }
        };
        let top = find(false);
        let mut bottom = find(true);

        // A floating composer has open corners and a gap below it. Require
        // stationary detail in the middle AND motion beside it. A long run
        // of white rows or a fixed sidebar alone does not establish a card.
        if bottom < length / 8 && length >= 128 {
            let mut run = 0;
            let mut detail = 0;
            let mut gutters = 0;
            for d in 0..cap {
                let y = length - 1 - d;
                let center = 1..LANES - 1;
                if center.clone().filter(|&i| still(y, i)).count() >= 2 {
                    run += 1;
                    detail += usize::from(center.clone().any(|i| {
                        still(y, i) && (frame[y][i].texture > 2. || frame[y][i].energy > 4.)
                    }));
                    gutters += usize::from(!still(y, 0) || !still(y, LANES - 1));
                    if run >= length / 10 && detail >= 4 && gutters >= run / 5 {
                        // Keep the translucent shadow/fade with the card. It
                        // changes with the text beneath, so is not invariant.
                        bottom = (d + 1 + length / 12).min(cap);
                    }
                } else {
                    if d > length / 10 {
                        break;
                    }
                    run = 0;
                    detail = 0;
                    gutters = 0;
                }
            }
        }
        if length - top - bottom < 64.max(length / 4).min(length / 2) {
            (0, 0)
        } else {
            (top, bottom)
        }
    }
}

const ENERGY_FLOOR: f32 = 1.5;
const MIN_INFORMATIVE: usize = 8;
const PEAK_ZONE: i32 = 4;
const PEAK_MARGIN: f64 = 0.05;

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
            return 0.;
        }
        (n * self.xy - self.x * self.y) / variance.sqrt()
    }
}

/// Score one displacement at native resolution. Exclude the first gradient,
/// which depends on a line outside this overlap. Require an independent
/// luma check even when the gradient pattern repeats at the line pitch.
fn score(a: &[Row], b: &[Row], moving: &[usize]) -> Option<f64> {
    let n = a.len() - 1;
    let mut exact = 0;
    let mut votes = 0;
    let mut active = 0;
    let mut total = 0.;
    let mut perfect = true;
    let mut residual = 0.;
    for &s in moving {
        let mut distinct = [0; 4];
        let (mut colors, mut edges, mut misses) = (0, 0, 0);
        let (mut min_edge, mut max_edge) = (f32::MAX, 0f32);
        let mut c = Correlation::default();
        let mut skipped = 0;
        let mut occluded = false;
        for (x, y) in a.iter().zip(b).skip(1) {
            let (x, y) = (x[s], y[s]);
            if x.hash != y.hash {
                misses += 1;
                perfect = false;
                residual += ((x.mean - y.mean).abs() - 2.).clamp(0., 8.)
                    + ((x.texture - y.texture).abs() - 3.).clamp(0., 8.);
            }
            // An overlay can invalidate a short run and its next gradient.
            let outlier = (x.mean - y.mean).abs() > 16.;
            let ignore = outlier || occluded;
            occluded = outlier;
            if ignore {
                skipped += 1;
                continue;
            }
            if colors < 4 && !distinct[..colors].contains(&x.hash) {
                distinct[colors] = x.hash;
                colors += 1;
            }
            if y.energy > ENERGY_FLOOR {
                edges += 1;
                min_edge = min_edge.min(y.energy);
                max_edge = max_edge.max(y.energy);
            }
            c.add(x, y);
        }
        if skipped * 5 > n {
            active += 1;
            continue;
        }
        let n = n - skipped;
        if misses == 0 && colors == 4 && edges >= 3 {
            exact += 1;
            active += 1;
            continue;
        }
        if misses == 0 || (edges < 3 && c.error <= 3. * n as f64) {
            continue;
        }
        active += 1;
        if c.informative < MIN_INFORMATIVE || max_edge - min_edge < 0.5 || c.error > 3. * n as f64 {
            continue;
        }
        let r = c.ncc(n as f64);
        if r >= 0.75 {
            votes += 1;
            total += r;
        }
    }
    let support = exact + votes;
    if support == 0 || support * 2 < active {
        return None;
    }
    let strength = (exact as f64 + total) / support as f64;
    if strength < if support == 1 { 0.94 } else { 0.82 } {
        return None;
    }
    // A unique, bit-exact overlap wins over a correlation at a different
    // line of a repeated list. Two exact periods still tie and are refused.
    if perfect {
        return Some(1. + PEAK_MARGIN + 0.01);
    }
    Some(
        strength
            - 0.09 * (active - support) as f64 / active as f64
            - 0.15 * f64::from(residual) / (n * moving.len()) as f64,
    )
}

#[derive(Default)]
struct Search {
    candidates: Vec<i32>,
    peaks: Vec<(i32, f64)>,
}

/// Independent evidence for a translation when sticky UI or late rendering
/// breaks correlation. Only textured patches unique in both views can vote.
/// Verify the same displacement against the stitched canvas before using it.
fn exact_delta(prior: &[Row], frame: &[Row], canvas: &[Row], at: usize) -> Option<i32> {
    let n = frame.len();
    if n < 96 {
        return None;
    }
    let mut counts = vec![0u32; 2 * n];
    let mut anchors = HashMap::with_capacity_and_hasher(n, foldhash::fast::RandomState::default());
    let mut lanes = vec![0u8; 2 * n];
    for lane in 0..LANES {
        if strip_is_static(prior, frame, lane) {
            continue;
        }
        let patch = |rows: &[Row], i: usize| {
            let a = &rows[i][lane];
            let b = &rows[i - 3][lane];
            let c = &rows[i - 7][lane];
            (a.hash != b.hash && b.hash != c.hash && a.energy > ENERGY_FLOOR)
                .then_some((a.hash, b.hash, c.hash))
        };
        anchors.clear();
        for i in 7..n {
            if let Some(key) = patch(prior, i) {
                anchors
                    .entry(key)
                    .and_modify(|p: &mut (usize, Option<usize>)| p.0 = usize::MAX)
                    .or_insert((i, None));
            }
        }
        for i in 7..n {
            let Some(key) = patch(frame, i) else { continue };
            let Some((_, found)) = anchors.get_mut(&key) else {
                continue;
            };
            *found = Some(if found.is_none() { i } else { usize::MAX });
        }
        for (&key, &(j, found)) in &anchors {
            let Some(i) = found else { continue };
            if i == usize::MAX || j == usize::MAX || j == i || patch(canvas, at + j) != Some(key) {
                continue;
            }
            counts[n + j - i] += 1;
            lanes[n + j - i] |= 1 << lane;
        }
    }
    let (best, &votes) = counts.iter().enumerate().max_by_key(|&(_, v)| v)?;
    if votes < 12 || lanes[best].count_ones() < 2 || counts.iter().sum::<u32>() - votes > votes / 3
    {
        return None;
    }
    let shift = best.abs_diff(n);
    if shift > n * 3 / 4 {
        return None;
    }
    let a = &prior[best.saturating_sub(n)..];
    let b = &frame[n.saturating_sub(best)..];
    let mut verified = 0;
    for lane in 0..LANES {
        if lanes[best] & (1 << lane) == 0 {
            continue;
        }
        let run = a
            .iter()
            .zip(b)
            .filter(|(x, y)| x[lane].hash == y[lane].hash)
            .count();
        if run * 2 >= n - shift {
            verified += 1;
        }
    }
    (verified >= 2).then_some(best as i32 - n as i32)
}

struct CanvasProfile {
    // Spare slots on the left amortize long runs of prepends.
    rows: Vec<Row>,
    start: usize,
}

impl CanvasProfile {
    fn locate(
        &self,
        frame: &[Row],
        previous: &[Row],
        bands: (usize, usize),
        origin: i32,
        search: &mut Search,
    ) -> Result<Option<i32>> {
        let body = |len| bands.0..len - bands.1;
        let canvas = &self.rows[self.start..];
        let canvas = &canvas[body(canvas.len())];
        let incoming = &frame[body(frame.len())];
        let prior = &previous[body(previous.len())];
        let height = incoming.len();
        if height < MIN_OVERLAP {
            return Ok(None);
        }
        let mut moving = [0; LANES];
        let mut count = 0;
        let mut strongest = 0;
        for s in 0..LANES {
            if strip_is_static(prior, incoming, s) {
                continue;
            }
            let changed = prior
                .iter()
                .zip(incoming)
                .filter(|(a, b)| !similar(a[s], b[s]) || (a[s].energy - b[s].energy).abs() > 5.)
                .count();
            if changed >= 3 {
                moving[count] = s;
                if changed > strongest {
                    moving.swap(0, count);
                    strongest = changed;
                }
                count += 1;
            }
        }
        if count == 0 {
            return Ok(None);
        }
        kernel::candidates(
            canvas,
            incoming,
            moving[0],
            MIN_OVERLAP,
            &mut search.candidates,
        );
        // An animated image may be the most active strip. Retry another
        // strip before giving up on the whole viewport.
        if search.candidates.is_empty() && count > 1 {
            kernel::candidates(
                canvas,
                incoming,
                moving[1],
                MIN_OVERLAP,
                &mut search.candidates,
            );
        }
        let peaks = &mut search.peaks;
        peaks.clear();
        for &pos in &search.candidates {
            let a = &canvas[pos.max(0) as usize..];
            let b = &incoming[(-pos).max(0) as usize..];
            let len = a.len().min(b.len());
            if let Some(value) =
                score(&a[..len], &b[..len], &moving[..count]).filter(|&v| v >= 0.72)
            {
                peaks.push((pos, value));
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
        let neighbor = |p| peaks.iter().find(|v| v.0 == p).map_or(0.0, |v| v.1);
        let (l, r) = (neighbor(pos - 1), neighbor(pos + 1));
        let fraction = 0.5 * (l - r) / (l + r - 2.0 * score);
        if score < 0.999 && fraction.abs() > 0.35 {
            return Err(Error::Ambiguous);
        }
        Ok(pos.checked_add(origin))
    }

    fn extend(&mut self, frame: &[Row], growth: usize, forward: bool, replace: usize) {
        let count = growth + replace;
        if forward {
            self.rows.truncate(self.rows.len() - replace);
            self.rows.extend_from_slice(&frame[frame.len() - count..]);
        } else {
            if self.start < growth {
                let len = self.rows.len() - self.start;
                let head = len.max(growth);
                self.rows.resize(len + head, Row::default());
                self.rows.copy_within(self.start..self.start + len, head);
                self.start = head;
            }
            self.start -= growth;
            self.rows[self.start..self.start + count].copy_from_slice(&frame[..count]);
        }
    }
}

struct Tile {
    thumb: Option<Patch>,
    frame: Image,
    rect: Rect,
}

impl Tile {
    fn view(&self) -> View<'_> {
        self.frame
            .view()
            .subview(self.rect)
            .expect("scroll tile within its frame")
    }
}

fn solid_body(row: &Row, pinned: u8) -> bool {
    let mut strips = row
        .iter()
        .enumerate()
        .filter(|(i, _)| pinned & (1 << i) == 0)
        .map(|(_, s)| s);
    let Some(first) = strips.next() else {
        return false;
    };
    first.texture < 1. && strips.all(|x| x.texture < 1. && (x.mean - first.mean).abs() < 2.)
}

fn solid(row: &Row) -> bool {
    solid_body(row, 0)
}

// Ignore the fixed composer and sidebars when checking for unloaded rows.
fn blank_tail(rows: &[Row], pinned: u8, footer: usize) -> bool {
    let n = rows.len();
    let mut run = 0;
    // The detector can include a blank placeholder above the composer in
    // the fixed band. Stop at the first textured line of that band.
    let footer = rows[n - footer..]
        .iter()
        .position(|row| !solid_body(row, pinned))
        .map_or(0, |i| footer - i);
    for row in rows[n / 2..n - footer].iter().rev() {
        if solid_body(row, pinned) {
            run += 1;
            if run >= n / 10 {
                return true;
            }
        } else {
            run = 0;
        }
    }
    false
}

fn frozen_rail(prior: &[Row], next: &[Row]) -> bool {
    let n = prior.len();
    [0, LANES - 1].into_iter().any(|lane| {
        let mut edges = 0;
        for i in n / 4..n * 3 / 4 {
            if prior[i][lane].hash != next[i][lane].hash {
                return false;
            }
            if prior[i][lane].energy > ENERGY_FLOOR {
                edges += 1;
            }
        }
        edges >= 6
    })
}

// Keep a stationary list once. Extend only a proven flat background,
// never the labels or icons. Require a persistent divider so a blank
// margin beside the rail cannot erase a later, wider paragraph.
struct Rail {
    axis: Axis,
    rect: Rect,
    image: Image,
    background: [u8; 4],
}

impl Rail {
    fn detect(axis: Axis, old: View<'_>, new: View<'_>) -> Result<Vec<Self>> {
        let (length, cross) = axis.dimensions(old);
        let mut rails = Vec::new();
        for right in [false, true] {
            let index = |d| if right { cross - 1 - d } else { d };
            let background = axis.pixel(old, 0, index(0));
            let mut texture = 0;
            let mut width = 0;
            let step = (length / 128).max(1);
            let samples = length.div_ceil(step);
            'columns: for d in 0..cross / 2 {
                let x = index(d);
                let mut ink = 0;
                let mut divider = 0;
                for y in (0..length).step_by(step) {
                    let p = axis.pixel(old, y, x);
                    if p != axis.pixel(new, y, x) {
                        break 'columns;
                    }
                    ink += usize::from(p != background);
                    divider += usize::from(
                        p == background
                            && axis.pixel(old, y, index(d + 1)) != background
                            && axis.pixel(new, y, index(d + 1)) != background,
                    );
                }
                if ink > samples / 20 {
                    texture += 1;
                }
                if d >= 32 && texture >= 12 && divider * 10 >= samples * 9 {
                    width = d + 1;
                    break;
                }
            }
            if width == 0 {
                continue;
            }
            let start = if right { cross - width } else { 0 };
            let across = if axis == Axis::Vertical {
                Axis::Horizontal
            } else {
                Axis::Vertical
            };
            let rect = across.rect(old, start, width);
            let view = old.subview(rect)?;
            if !same_pixels(view, new.subview(rect)?) {
                continue;
            }
            rails.push(Self {
                axis,
                rect,
                image: old.crop(rect)?,
                background,
            });
        }
        Ok(rails)
    }

    fn unchanged(&self, frame: View<'_>) -> bool {
        let Ok(current) = frame.subview(self.rect) else {
            return false;
        };
        let original = self.image.view();
        (0..current.height()).all(|y| current.row(y) == original.row(y))
    }

    fn paint(self, output: &mut Image) {
        let mut area = self.rect;
        if self.axis == Axis::Horizontal {
            area.width = output.view().bounds().width;
        } else {
            area.height = output.view().bounds().height;
        }
        output.fill(area, self.background);
        output.blit(self.image.view(), self.rect.x, self.rect.y);
    }
}

// A short outward move followed by a multi-frame return to the exact
// previous boundary can be rubber-banding. Never trim ordinary revisits.
struct Excursion {
    origin: i32,
    returning: bool,
}

pub struct Session {
    scrollbar: Scrollbar,
    caret: Option<Caret>,
    excursion: Option<Excursion>,
    last_growth: usize,
    last_step: i32,
    retracted: i32,
    pending_tail: bool,
    fixed_rail: bool,
    inset: usize,
    mask: StaticMask,
    pinned: u8,
    rails: Vec<Rail>,
    axis: Axis,
    budget: usize,
    bounds: Rect,
    tiles: VecDeque<Tile>,
    bands: (usize, usize),
    // All three positions are viewport origins relative to the first frame.
    offset: i32,
    low: i32,
    high: i32,
    incomplete: Option<Error>,
    replaced: usize,
    canvas: CanvasProfile,
    last: Vec<Row>,
    incoming: Vec<Row>,
    search: Search,
}

impl Session {
    pub fn begin(axis: Axis, first: View<'_>, budget: usize) -> Result<Self> {
        let (extent, cross) = axis.dimensions(first);
        let budget = budget.min(IMAGE_BUDGET);
        if extent * cross * 4 > budget {
            return Err(Error::Limit);
        }
        let initial = if axis == Axis::Vertical {
            let bytes = extent * cross * 4;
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
        let mut last = Vec::new();
        profile(first, axis, &mut last);
        Ok(Self {
            scrollbar: Scrollbar::default(),
            caret: None,
            excursion: None,
            last_growth: 0,
            last_step: 0,
            retracted: 0,
            pending_tail: false,
            fixed_rail: false,
            inset: 0,
            mask: StaticMask::default(),
            pinned: 0,
            rails: Vec::new(),
            canvas: CanvasProfile {
                rows: last.clone(),
                start: 0,
            },
            last,
            axis,
            budget,
            bounds: first.bounds(),
            tiles: VecDeque::from([Tile {
                frame: initial,
                thumb: None,
                rect: first.bounds(),
            }]),
            bands: (0, 0),
            offset: 0,
            low: 0,
            high: 0,
            incomplete: None,
            replaced: 0,
            incoming: Vec::with_capacity(extent),
            search: Search::default(),
        })
    }

    pub fn feed(&mut self, frame: View<'_>) -> Result<Match> {
        self.replaced = 0;
        self.retracted = 0;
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

    /// Signed length removed from the high (+) or low (-) edge on rebound.
    pub fn retracted_rows(&self) -> i32 {
        self.retracted
    }

    /// A fixed side column or an unfilled trailing edge needs user review.
    pub fn review_flags(&self) -> u32 {
        u32::from(self.pending_tail) | (u32::from(self.fixed_rail) << 1)
    }

    fn replace_end(&mut self, frame: View<'_>, end: bool, trim: usize) -> Result<()> {
        let length = self.incoming.len();
        let count = length / 2;
        let start = if end { length - count } else { 0 };
        let strip = frame.crop(self.axis.rect(frame, start, count))?;
        let tile = Tile {
            thumb: Patch::thumb(self.axis, frame)
                .and_then(|p| p.clip(self.axis.rect(frame, start, count))),
            rect: strip.view().bounds(),
            frame: strip,
        };
        trim_edge(&mut self.tiles, self.axis, end, trim + count);
        if end {
            self.tiles.push_back(tile);
            self.canvas.rows.truncate(self.canvas.rows.len() - trim);
            self.high -= trim as i32;
            self.retracted = trim as i32;
        } else {
            self.tiles.push_front(tile);
            self.canvas.start += trim;
            self.low += trim as i32;
            self.retracted = -(trim as i32);
        }
        self.canvas.extend(&self.incoming, 0, end, count);
        self.replaced = count;
        Ok(())
    }

    // A line number or timestamp can fall between every sampled column.
    // On rival peaks or indistinguishable samples, inspect the viewport
    // directly from the tiles. A steady step needs fewer unique witnesses,
    // but velocity alone must never choose a period.
    fn resolve_repetition(&self, frame: View<'_>, at: usize, at_rest: bool) -> Option<i32> {
        use std::hash::BuildHasher;
        let (n, cross) = self.axis.dimensions(frame);
        if n < 96 || (!at_rest && self.search.peaks.len() < 2) {
            return None;
        }
        let state = foldhash::fast::RandomState::default();
        let fingerprint = |v: View<'_>, y| match self.axis {
            Axis::Vertical => state.hash_one(v.row(y)),
            Axis::Horizontal => (0..cross).fold(0u64, |hash, x| {
                (hash ^ u64::from(u32::from_le_bytes(v.pixel(y, x)))).wrapping_mul(PRIME)
            }),
        };
        let mut old = Vec::with_capacity(n);
        let mut skip = at;
        for tile in &self.tiles {
            let v = tile.view();
            let len = self.axis.dimensions(v).0;
            if skip < len {
                old.extend((skip..len.min(skip + n - old.len())).map(|y| fingerprint(v, y)));
                if old.len() == n {
                    break;
                }
            }
            skip = skip.saturating_sub(len);
        }
        let new: Vec<_> = (0..n).map(|y| fingerprint(frame, y)).collect();
        let unique = |rows: &[u64]| {
            let mut positions = HashMap::with_capacity_and_hasher(n, state.clone());
            for (i, &key) in rows.iter().enumerate() {
                positions
                    .entry(key)
                    .and_modify(|v| *v = usize::MAX)
                    .or_insert(i);
            }
            positions
        };
        let prior = unique(&old);
        let mut votes = vec![0; 2 * n];
        for (key, i) in unique(&new) {
            if let Some(&j) = prior.get(&key) {
                if i != usize::MAX && j != usize::MAX && i != j {
                    votes[n + j - i] += 1;
                }
            }
        }
        let (peak, &count) = votes.iter().enumerate().max_by_key(|&(_, count)| count)?;
        let delta = peak as i32 - n as i32;
        let overlap = n - peak.abs_diff(n);
        if count < if delta == self.last_step { 6 } else { 12 }
            || votes.iter().sum::<usize>() > count + count / 4
            || overlap < n / 3
            || (!at_rest
                && !self
                    .search
                    .peaks
                    .iter()
                    .any(|&(p, _)| p == at as i32 + delta))
        {
            return None;
        }
        let equal = old[peak.saturating_sub(n)..]
            .iter()
            .zip(&new[n.saturating_sub(peak)..])
            .filter(|(a, b)| a == b)
            .count();
        // When samples suggest a pause, require exact agreement to the
        // last pixel across the whole overlap, including the gutter.
        (if at_rest {
            equal == overlap
        } else {
            equal * 100 >= overlap * 95
        })
        .then_some(self.offset + delta)
    }

    fn feed_frame(&mut self, frame: View<'_>) -> Result<Match> {
        if frame.bounds() != self.bounds {
            return Err(Error::InvalidInput);
        }
        let (length, cross) = self.axis.dimensions(frame);
        profile(frame, self.axis, &mut self.incoming);
        let incoming = &self.incoming;
        self.search.peaks.clear();
        let at = (self.offset - self.low) as usize;
        let sampled_pause = self
            .last
            .iter()
            .zip(incoming)
            .all(|(a, b)| a.iter().zip(b).all(|(x, y)| x.hash == y.hash));
        if self.low == self.high
            && self.axis == Axis::Vertical
            && self.last[..length / 2]
                .iter()
                .zip(incoming)
                .all(|(a, b)| a.iter().zip(b).all(|(x, y)| x.hash == y.hash))
            && self.last[..length / 2]
                .iter()
                .flatten()
                .filter(|s| s.energy > ENERGY_FLOOR)
                .take(32)
                .count()
                == 32
            && overlays::prompt_repaint(self.tiles[0].view(), frame)
            && !repeated_view(frame, self.axis, (0, length - length / 2))
        {
            return Ok(Match::default());
        }
        let mut dense = None;
        if sampled_pause {
            if repeated_view(frame, self.axis, self.bands) {
                return Err(Error::Ambiguous);
            }
            if self.low == self.high && same_pixels(frame, self.tiles[0].view()) {
                return Ok(Match::default());
            }
            dense = self.resolve_repetition(frame, at, true);
            if dense.is_none() {
                return if self.low == self.high {
                    Err(Error::Ambiguous)
                } else {
                    Ok(Match::default())
                };
            }
        }

        // An Electron overlay can alter a few pixels after the final wheel
        // event. Only ignore sparse changes after proven movement, and require
        // substantial unchanged texture, so a blank page is never a match.
        if !sampled_pause && self.low != self.high {
            let mut differences = 0;
            let mut stable = 0;
            let allowance = (length * LANES / 100).max(2);
            let mut chrome_changes = 0;
            for (i, (a, b)) in self
                .last
                .iter()
                .flatten()
                .zip(incoming.iter().flatten())
                .enumerate()
            {
                // AppKit may redither the entire surface at rest. Two
                // levels per channel allow four in a pairwise gradient.
                if a.hash != b.hash
                    && ((a.mean - b.mean).abs() > 2.
                        || (a.texture - b.texture).abs() > 4.
                        || (a.energy - b.energy).abs() > 4.)
                {
                    let y = i / LANES;
                    if (y < self.bands.0 || y >= length - self.bands.1)
                        && chrome_changes < allowance
                    {
                        chrome_changes += 1;
                        continue;
                    }
                    differences += 1;
                    if differences > allowance {
                        break;
                    }
                } else if a.energy > ENERGY_FLOOR {
                    stable += 1;
                }
            }
            if differences <= allowance && stable > 8 * differences && stable >= 32 {
                return Ok(Match::default());
            }
        }

        if self.pending_tail
            && self.offset == self.high
            && !blank_tail(incoming, self.pinned, self.bands.1)
        {
            // A late render can repair the edge without a wheel event. The
            // opposite half must still be a textured, pixel-aligned match.
            let stable = self.last[..length / 2].iter().flatten();
            if stable.clone().filter(|s| s.energy > ENERGY_FLOOR).count() >= 24
                && stable
                    .zip(incoming.iter().flatten())
                    .all(|(x, y)| x.hash == y.hash)
            {
                self.replace_end(frame, true, 0)?;
                self.pending_tail = false;
                std::mem::swap(&mut self.last, &mut self.incoming);
                return Ok(Match::default());
            }
        }

        let mut detected = self.mask.fixed_bands(&self.last, incoming);
        let inset = if self.low == self.high && detected.1 < length / 2 {
            overlays::inset_footer(self.axis, self.tiles[0].view(), frame)
        } else {
            self.inset
        };
        if detected.0 + inset + 64.max(length / 4) <= length {
            detected.1 = detected.1.max(inset);
        }
        // A repeated list can have a convincing short alias when the fixed
        // areas dominate the view. Search the moving body first.
        let mut bands = if self.low == self.high {
            detected
        } else {
            self.bands
        };
        let alternate = if bands == detected {
            self.bands
        } else {
            detected
        };
        let mut locate = |bands| {
            self.canvas
                .locate(incoming, &self.last, bands, self.low, &mut self.search)
        };
        let candidate = locate(bands).ok().flatten().or_else(|| {
            if alternate == bands {
                return None;
            }
            let pos = locate(alternate).ok().flatten()?;
            bands = alternate;
            Some(pos)
        });
        let canvas = &self.canvas.rows[self.canvas.start..];
        let checked = if candidate.is_none_or(|p| p.abs_diff(self.offset) as usize > length / 2) {
            exact_delta(&self.last, incoming, canvas, at).map(|d| self.offset + d)
        } else {
            None
        };
        let position = dense
            .or(checked)
            .or(candidate)
            .or_else(|| self.resolve_repetition(frame, at, false))
            .ok_or(Error::Ambiguous)?;
        let delta = position - self.offset;
        if delta == 0 {
            return Ok(Match::default());
        }
        // Do not lock onto a perpendicular alias in a periodic document.
        if self.low == self.high && delta.unsigned_abs() as usize > length / 2 {
            let other = if self.axis == Axis::Vertical {
                Axis::Horizontal
            } else {
                Axis::Vertical
            };
            if repeated_view(frame, other, (0, 0)) {
                let shift = delta.unsigned_abs() as usize;
                let count = length - shift;
                let first = self.tiles[0].view();
                if !same_pixels(
                    first.subview(self.axis.rect(first, delta.max(0) as usize, count))?,
                    frame.subview(self.axis.rect(frame, (-delta).max(0) as usize, count))?,
                ) {
                    return Err(Error::Ambiguous);
                }
            }
        }
        let low = self.low.min(position);
        let high = self.high.max(position);
        let forward = position > self.high;
        let growth = ((high - self.high) + (self.low - low)) as usize;
        let extent = length + (high - low) as usize;
        if extent.checked_mul(cross * 4).ok_or(Error::Limit)? > self.budget {
            return Err(Error::Limit);
        }
        if growth > 0 && bands.0 + bands.1 + MIN_OVERLAP > length - growth {
            return Err(Error::Ambiguous);
        }
        if let Some(mut trip) = self.excursion.take() {
            let outward = self.offset - trip.origin;
            if growth == 0 && delta.signum() != outward.signum() {
                if position == trip.origin && trip.returning {
                    // Replace the edge from the settled frame, including its
                    // sticky bar. The rest of the canvas is unchanged.
                    let end = outward > 0;
                    let trim = if end {
                        self.high - position
                    } else {
                        position - self.low
                    } as usize;
                    self.replace_end(frame, end, trim)?;
                } else if (position - trip.origin).signum() == outward.signum() {
                    trip.returning = true;
                    self.excursion = Some(trip);
                }
            }
        }
        if growth > 0
            && growth <= length / 12
            && growth * 2 < self.last_growth
            && delta.unsigned_abs() as usize == growth
            && bands != (0, 0)
        {
            self.excursion = Some(Excursion {
                origin: self.offset,
                returning: false,
            });
        }
        self.last_growth = growth;
        if growth > 0 {
            let incoming = &self.incoming;
            let overlap = length - growth;
            // A blank tail can hide the moving gutters on the final step.
            // The outgoing tile still contains the *previous* card, so a
            // shorter new estimate must never cut the seam through it.
            let protected = if forward {
                (detected.0, detected.1.max(self.bands.1))
            } else {
                (detected.0.max(self.bands.0), detected.1)
            };
            if detected != (0, 0) && protected.0 + protected.1 + MIN_OVERLAP <= overlap {
                bands = protected;
            }
            if self.low == self.high {
                let first = self.tiles[0].view();
                if self.axis == Axis::Vertical {
                    self.caret = Caret::detect(first, frame, bands);
                }
                let thumb = Patch::thumb(self.axis, first);
                self.scrollbar.observe(self.axis, thumb, self.offset);
                self.tiles[0].thumb = thumb;
                for lane in 0..LANES {
                    if strip_is_static(&self.last, incoming, lane) {
                        self.pinned |= 1 << lane;
                    }
                }
                if self.pinned.count_ones() as usize == LANES {
                    self.pinned = 0;
                }
                if frozen_rail(&self.last, incoming) {
                    self.rails = Rail::detect(self.axis, self.tiles[0].view(), frame)?;
                    self.fixed_rail = self.rails.is_empty();
                }
            }
            // A collapsed sidebar or a later full-width image invalidates
            // the initial boundary. Keep the observed pixels for review.
            if self.rails.iter().any(|r| !r.unchanged(frame)) {
                self.rails.clear();
                self.fixed_rail = true;
            }
            let (old, new) = if forward {
                (&self.last[growth..], &incoming[..overlap])
            } else {
                (&incoming[growth..], &self.last[..overlap])
            };
            let gained_ink = old
                .iter()
                .zip(new)
                .rev()
                .take(length / 2)
                .filter(|(a, b)| solid_body(a, self.pinned) && !solid_body(b, self.pinned))
                .count()
                > length / 32;
            if forward && !blank_tail(incoming, self.pinned, self.bands.1) {
                self.pending_tail = false;
            }
            if gained_ink
                && blank_tail(
                    if forward { incoming } else { &self.last },
                    self.pinned,
                    bands.1,
                )
                && (forward || self.low == self.high)
            {
                self.pending_tail = true;
            }
            let band = if forward { bands.1 } else { bands.0 };
            // Stay inside the verified body even on a 24-line overlap. Use
            // the interior for rounded corners and drop shadows on both sides.
            let guard = (length / 16).min(64).min((overlap - bands.0 - bands.1) / 2);
            let mut replace = band + guard;
            // Refresh a trailing placeholder once real pixels enter the
            // overlap. Stop short of the opposite sticky band.
            if forward && gained_ink && overlap > length / 2 + bands.0 {
                replace = replace.max(length / 2);
            } else if !forward && band == 0 {
                // Do not overwrite a known row with a solid overlay whose
                // leading edge sits inside the normal seam guard.
                if let Some(edge) = (growth..growth + guard)
                    .find(|&i| incoming[i..].iter().take(length / 8).all(solid))
                {
                    replace = edge - growth;
                }
            }
            // Shift the seam past a local disagreement near the outgoing
            // edge (e.g. a floating chat button). Use only the nearer half
            // of the aligned overlap so the opposite control stays outside.
            let body_overlap = overlap - bands.0 - bands.1;
            let rows = &self.canvas.rows[self.canvas.start..];
            let limit = (length / 3).min(body_overlap / 2);
            for d in (guard..limit).rev() {
                let (a, b) = if forward {
                    (
                        &rows[rows.len() - 1 - band - d],
                        &incoming[overlap - 1 - band - d],
                    )
                } else {
                    (&rows[band + d], &incoming[growth + band + d])
                };
                let changed = (0..LANES)
                    .filter(|&i| self.pinned & (1 << i) == 0 && a[i].hash != b[i].hash)
                    .count();
                if (1..=2).contains(&changed) {
                    replace = replace.max(band + (d + 8).min(limit));
                    break;
                }
            }
            let thumb = Patch::thumb(self.axis, frame);
            self.scrollbar.observe(self.axis, thumb, position);
            let first = &mut self.tiles[0];
            if self.axis == Axis::Vertical
                && self.low == self.high
                && forward
                && thumb.is_none()
                && bands == (0, 0)
                && same_pixels(
                    first
                        .frame
                        .view()
                        .subview(self.axis.rect(frame, growth, overlap))?,
                    frame.subview(self.axis.rect(frame, 0, overlap))?,
                )
            {
                // Keep the two-frame fast path without copying the viewport
                // back out on the next feed.
                first
                    .frame
                    .append_rows(frame.subview(self.axis.rect(frame, overlap, growth))?)?;
                first.rect = first.frame.view().bounds();
                replace = 0;
            } else {
                let count = growth + replace;
                let start = if forward { length - count } else { 0 };
                let strip = frame.crop(self.axis.rect(frame, start, count))?;
                let tile = Tile {
                    thumb: thumb.and_then(|p| p.clip(self.axis.rect(frame, start, count))),
                    rect: strip.view().bounds(),
                    frame: strip,
                };
                trim_edge(&mut self.tiles, self.axis, forward, replace);
                if forward {
                    self.tiles.push_back(tile);
                } else {
                    self.tiles.push_front(tile);
                }
            }
            self.canvas.extend(incoming, growth, forward, replace);
            self.replaced = replace;
            self.low = low;
            self.high = high;
        }
        self.inset = inset;
        self.mask.observe(&self.last, &self.incoming);
        std::mem::swap(&mut self.last, &mut self.incoming);
        self.bands = bands;
        self.last_step = delta;
        self.offset = position;
        Ok(Match {
            offset: delta,
            votes: 1,
            candidates: 1,
            ambiguous: false,
        })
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
        let (w, h) = (self.bounds.width as usize, self.bounds.height as usize);
        let extra = (self.high - self.low) as usize;
        if extra == 0 {
            return Ok(self.tiles.pop_front().unwrap().frame);
        }
        for tile in &mut self.tiles {
            if let Some(thumb) = tile.thumb
                && self.scrollbar.matches(self.axis, thumb)
            {
                thumb.paint(&mut tile.frame);
            }
        }
        if self.axis == Axis::Vertical {
            let mut bytes = Vec::new();
            if self.tiles[0].rect.y == 0 {
                let first = self.tiles.pop_front().unwrap();
                bytes = first.frame.into_bytes();
                bytes.truncate(w * first.rect.height as usize * 4);
            }
            bytes.reserve_exact(w * (h + extra) * 4 - bytes.len());
            for tile in self.tiles {
                bytes.extend_from_slice(
                    tile.view()
                        .packed_bytes()
                        .expect("vertical tiles contain complete rows"),
                );
            }
            let mut output = Image::from_bgra(w as u32, (h + extra) as u32, bytes)?;
            if let Some(caret) = self.caret {
                caret.paint(&mut output, extra);
            }
            for rail in self.rails {
                rail.paint(&mut output);
            }
            return Ok(output);
        }
        let mut output = Image::new((w + extra) as u32, h as u32)?;
        let mut offset = 0;
        for tile in &self.tiles {
            output.blit(tile.view(), offset, 0);
            offset += tile.rect.width;
        }
        for rail in self.rails {
            rail.paint(&mut output);
        }
        Ok(output)
    }
}

fn trim_edge(tiles: &mut VecDeque<Tile>, axis: Axis, forward: bool, mut trim: usize) {
    while trim > 0 {
        let tile = if forward {
            tiles.back_mut()
        } else {
            tiles.front_mut()
        }
        .expect("replacement lies inside the canvas");
        let size = axis.dimensions(tile.view()).0;
        if size <= trim {
            trim -= size;
            if forward {
                tiles.pop_back();
            } else {
                tiles.pop_front();
            }
        } else {
            let from = if axis == Axis::Vertical {
                tile.rect.y
            } else {
                tile.rect.x
            };
            let start = from as usize + if forward { 0 } else { trim };
            tile.rect = axis.rect(tile.frame.view(), start, size - trim);
            // Small scroll ticks can expose a single row behind a tall
            // footer. Do not retain a footer-sized backing store per tick.
            if (size - trim) * 2 < axis.dimensions(tile.frame.view()).0 {
                tile.thumb = tile.thumb.and_then(|p| p.clip(tile.rect));
                tile.frame = tile
                    .frame
                    .view()
                    .crop(tile.rect)
                    .expect("nonempty tile within image budget");
                tile.rect = tile.frame.view().bounds();
            }
            break;
        }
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
