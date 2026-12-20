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
        let x0 = cross * lane / lanes;
        let x1 = cross * (lane + 1) / lanes;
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
        if last >= 4 && evidence >= 2 { last } else { 0 }
    };
    (find(false), find(true))
}

fn display_pixels_match(a: [u8; 4], b: [u8; 4]) -> bool {
    (a[3] == b[3])
        & (a[0].abs_diff(b[0]) <= 2)
        & (a[1].abs_diff(b[1]) <= 2)
        & (a[2].abs_diff(b[2]) <= 2)
}

fn measure_display_noise(
    before: View<'_>,
    after: View<'_>,
    axis: Axis,
    (leading, trailing): (usize, usize),
    exact: Match,
) -> Match {
    let (length, cross) = axis.dimensions(before);
    let end = length - trailing;
    let max_shift = end.saturating_sub(leading + MIN_OVERLAP) as i32;
    let columns = cross.min(48);
    let samples = |view| {
        (leading..end)
            .flat_map(|y| {
                (0..columns).map(move |x| axis.pixel(view, y, (2 * x + 1) * cross / (2 * columns)))
            })
            .collect::<Vec<_>>()
    };
    // The usual path verifies the exact match directly. Build the dense
    // sample grids only when we need to search offsets with display noise.
    let rows = end - leading;
    if exact.offset != 0 {
        let shift = exact.offset.unsigned_abs() as usize;
        let overlap = rows - shift;
        let (ay, by) = (
            exact.offset.max(0) as usize,
            (-exact.offset).max(0) as usize,
        );
        let step = rows.div_ceil(64);
        let allowed = columns * overlap.div_ceil(step) / 100;
        let mut mismatched = 0;
        let mut moving_rows = 0;
        for y in (0..overlap).step_by(step) {
            let mut moving = false;
            for x in 0..columns {
                let x = (2 * x + 1) * cross / (2 * columns);
                let a = axis.pixel(before, leading + y + ay, x);
                let b = axis.pixel(after, leading + y + by, x);
                mismatched += usize::from(a != b);
                if a == b && !moving {
                    let other_a = axis.pixel(after, leading + y + ay, x);
                    let other_b = axis.pixel(before, leading + y + by, x);
                    moving = !display_pixels_match(a, other_a) || !display_pixels_match(b, other_b);
                }
            }
            if mismatched > allowed {
                break;
            }
            moving_rows += usize::from(moving);
        }
        if mismatched <= allowed && moving_rows >= 6 {
            return exact;
        }
    }
    let a = samples(before);
    let b = samples(after);
    let row = |y| y * columns..(y + 1) * columns;
    let moving: Vec<_> = a
        .iter()
        .zip(&b)
        .map(|(&a, &b)| !display_pixels_match(a, b))
        .collect();
    let fits = |shift: i32, line_step: usize| {
        let overlap = rows - shift.unsigned_abs() as usize;
        let (ay, by) = (shift.max(0) as usize, (-shift).max(0) as usize);
        let count = columns * overlap.div_ceil(line_step);
        let mut mismatched = 0;
        let mut moving_rows = 0;
        for y in (0..overlap).step_by(line_step) {
            let (ar, br) = (row(y + ay), row(y + by));
            let mut moving_match = false;
            for (i, j) in ar.zip(br) {
                let matches = display_pixels_match(a[i], b[j]);
                mismatched += usize::from(!matches);
                moving_match |= matches && (moving[i] || moving[j]);
            }
            if mismatched * 100 > count {
                return false;
            }
            moving_rows += usize::from(moving_match);
        }
        // Demand broad agreement and motion on several rows. White margins alone are not evidence.
        moving_rows >= 6
    };
    let mut offsets = (-max_shift..=max_shift).filter(|&shift| {
        let overlap = rows - shift.unsigned_abs() as usize;
        shift != 0 && fits(shift, overlap.div_ceil(64)) && fits(shift, 1)
    });
    match (offsets.next(), offsets.next()) {
        (Some(offset), None) => Match {
            offset,
            votes: 1,
            candidates: 1,
            ambiguous: false,
        },
        (Some(_), Some(_)) => Match {
            ambiguous: true,
            ..Match::default()
        },
        _ => exact,
    }
}

/// Prove a clean vertical overlap before falling back to lane voting. The
/// fingerprints only select candidates. A single byte mismatch, multiple
/// plausible offsets, or sampled stationary content uses the normal matcher.
fn clean_vertical_overlap(before: View<'_>, after: View<'_>) -> Option<Match> {
    let older = before.packed_bytes()?;
    let newer = after.packed_bytes()?;
    let (width, height) = (before.width(), before.height());
    if height <= MIN_OVERLAP || width < 12 {
        return None;
    }
    let stride = width * 4;
    let signature = |frame: &[u8], y| {
        let row = &frame[y * stride..][..stride].as_chunks::<4>().0;
        [row[width / 7], row[width / 2], row[width * 6 / 7]]
    };
    let mut winner = None;
    let mut candidates = 0;
    for (left, right, direction) in [(older, newer, 1), (newer, older, -1)] {
        let anchors = [
            signature(right, 0),
            signature(right, 11),
            signature(right, 23),
        ];
        for shift in 1..=height - MIN_OVERLAP {
            if signature(left, shift) != anchors[0]
                || signature(left, shift + 11) != anchors[1]
                || signature(left, shift + 23) != anchors[2]
            {
                continue;
            }
            candidates += 1;
            if candidates > 4 {
                return None;
            }
            if left[shift * stride..] == right[..(height - shift) * stride] {
                if winner.is_some() {
                    return None;
                }
                winner = Some((shift, direction));
            }
        }
    }
    let (shift, direction) = winner?;
    // Demand motion across several sampled rows, as the noisy matcher does.
    let moving = (0..height)
        .step_by(height.div_ceil(64))
        .filter(|&y| signature(older, y) != signature(newer, y))
        .take(6)
        .count();
    (moving == 6).then_some(Match {
        offset: shift as i32 * direction,
        votes: 1,
        candidates: 1,
        ambiguous: false,
    })
}

fn measure_overlap(before: View<'_>, after: View<'_>, axis: Axis, bands: (usize, usize)) -> Match {
    let exact = measure(before, after, axis, bands.0, bands.1);
    measure_display_noise(before, after, axis, bands, exact)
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
        Ok(Self {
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
        })
    }

    pub fn feed(&mut self, frame: View<'_>) -> Result<Match> {
        let result = self.feed_frame(frame);
        match result {
            Err(error @ (Error::Ambiguous | Error::Limit)) => self.incomplete = Some(error),
            Ok(matched) if matched.offset != 0 => self.incomplete = None,
            _ => {}
        }
        result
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
        let mut bands = self.bands;
        let provisional = if self.tiles.is_empty() {
            fixed_bands(previous, frame, self.axis, 0)
        } else {
            bands
        };
        let clean_overlap =
            if self.tiles.is_empty() && self.axis == Axis::Vertical && provisional == (0, 0) {
                clean_vertical_overlap(previous, frame)
            } else {
                None
            };
        let mut measurement = clean_overlap
            .unwrap_or_else(|| measure_overlap(previous, frame, self.axis, provisional));
        if measurement.offset == 0 && provisional != bands {
            measurement = measure_overlap(previous, frame, self.axis, bands);
        }
        if measurement.offset == 0 {
            return Err(Error::Ambiguous);
        }
        let shift = measurement.offset.unsigned_abs() as usize;
        if self.tiles.is_empty() {
            bands = if measurement.offset > 0 {
                fixed_bands(previous, frame, self.axis, shift)
            } else {
                fixed_bands(frame, previous, self.axis, shift)
            };
            if length.saturating_sub(bands.0 + bands.1 + shift) < MIN_OVERLAP {
                return Err(Error::Ambiguous);
            }
            if bands != provisional && bands != (0, 0) {
                let verified = measure_overlap(previous, frame, self.axis, bands);
                if verified.offset != measurement.offset {
                    return Err(Error::Ambiguous);
                }
                measurement = verified;
            }
        }
        let position = self
            .offset
            .checked_add(measurement.offset)
            .ok_or(Error::Limit)?;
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
            if clean_overlap.is_some_and(|exact| exact.offset == measurement.offset)
                || same_pixels(old_overlap, new_overlap)
            {
                let strip = frame.subview(self.axis.rect(frame, overlap, shift))?;
                Arc::make_mut(&mut self.previous).append_rows(strip)?;
                self.offset = position;
                self.limit = position;
                self.extent = extent;
                self.direction = direction;
                self.joined_first_pair = true;
                return Ok(measurement);
            }
        }
        let next = Arc::new(frame.crop(frame.bounds())?);
        let edge = if self.direction > 0 {
            self.tiles.back_mut()
        } else {
            self.tiles.front_mut()
        };
        if let Some(tile) = edge.filter(|tile| Arc::ptr_eq(&tile.frame, &self.previous)) {
            let view = tile.view();
            if tile.rect != self.previous.view().bounds() {
                let image = view.crop(view.bounds())?;
                tile.rect = image.view().bounds();
                tile.frame = Arc::new(image);
            }
        }
        if self.tiles.is_empty() {
            let start = if direction > 0 { 0 } else { bands.0 };
            let count = length - if direction > 0 { bands.1 } else { bands.0 };
            self.tiles.push_back(Tile {
                frame: Arc::clone(&self.previous),
                rect: self.axis.rect(previous, start, count),
            });
        }
        if growth > 0 {
            let start = if direction > 0 {
                length - bands.1 - growth
            } else {
                bands.0
            };
            let tile = Tile {
                frame: Arc::clone(&next),
                rect: self.axis.rect(frame, start, growth),
            };
            if direction > 0 {
                self.tiles.push_back(tile);
            } else {
                self.tiles.push_front(tile);
            }
            self.limit = position;
            self.extent = extent;
        }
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
        let (length, cross) = self.axis.dimensions(view);
        let (w, h) = match self.axis {
            Axis::Vertical => (cross, self.extent),
            Axis::Horizontal => (self.extent, cross),
        };
        if self.axis == Axis::Vertical {
            let count = if self.direction > 0 {
                self.bands.1
            } else {
                self.bands.0
            };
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
            let append_band = |bytes: &mut Vec<u8>| {
                let start = if self.direction > 0 {
                    length - count
                } else {
                    0
                };
                for row in start..start + count {
                    bytes.extend_from_slice(view.row(row));
                }
            };
            if self.direction < 0 {
                append_band(&mut bytes);
            }
            for tile in self.tiles {
                let tile = tile.view();
                bytes.extend_from_slice(
                    tile.packed_bytes()
                        .expect("vertical tiles contain complete rows"),
                );
            }
            if self.direction > 0 {
                append_band(&mut bytes);
            }
            return Image::from_bgra(w as u32, h as u32, bytes);
        }
        let mut output = Image::new(w as u32, h as u32)?;
        let mut offset = if self.direction < 0 { self.bands.0 } else { 0 };
        let mut place = |tile: View<'_>, offset| {
            let (x, y) = match self.axis {
                Axis::Vertical => (0, offset),
                Axis::Horizontal => (offset, 0),
            };
            output.blit(tile, x as i32, y as i32);
        };
        for tile in &self.tiles {
            place(tile.view(), offset);
            offset += self.axis.dimensions(tile.view()).0;
        }
        let count = if self.direction > 0 {
            self.bands.1
        } else {
            self.bands.0
        };
        if count > 0 {
            let start = if self.direction > 0 {
                length - count
            } else {
                0
            };
            let band = view.subview(self.axis.rect(view, start, count))?;
            place(band, if self.direction > 0 { offset } else { 0 });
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
