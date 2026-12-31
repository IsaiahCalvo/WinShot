//! Output repairs. Never feed modified pixels into displacement matching.
use super::{Axis, Image, Rect, View, preview::Canvas};

#[derive(Clone, Copy)]
pub(super) struct Patch {
    pub(super) rect: Rect,
    pub(super) background: [u8; 4],
}

impl Patch {
    pub(super) fn clip(mut self, tile: Rect) -> Option<Self> {
        self.rect = self.rect.intersect(tile)?;
        self.rect.x -= tile.x;
        self.rect.y -= tile.y;
        Some(self)
    }

    pub(super) fn paint(self, tile: &mut Image) {
        tile.fill(self.rect, self.background);
    }

    // A thumb has a solid core, possibly rounded ends, and flat margins
    // on both sides. Reject tracks crossing text, rules or other artwork.
    pub(super) fn thumb(axis: Axis, view: View<'_>) -> Option<Self> {
        let (n, width) = axis.dimensions(view);
        if width < 160 || n < 128 {
            return None;
        }
        // A narrow overlay track can sit directly beside a rounded
        // inspector. The usual 32-pixel probe then crosses the card.
        Self::gutter(axis, view, 32).or_else(|| Self::gutter(axis, view, 16))
    }

    fn gutter(axis: Axis, view: View<'_>, gutter: usize) -> Option<Self> {
        let (n, width) = axis.dimensions(view);
        let pixel = |y, d| axis.pixel(view, y, width - 1 - d);
        let bg = pixel(n / 2, 0);
        let flat = |y| pixel(y, 0) == bg && pixel(y, gutter - 1) == bg;
        // Bound the gutter independently of the text-based header estimate.
        if !(n / 3..2 * n / 3).step_by(16).all(flat) {
            return None;
        }
        // Most frames have no thumb. Sample a few cache lines before
        // walking the full height of a large, often cold, Retina buffer.
        let blank = [bg; 32];
        if !(0..n).step_by(16).any(|y| {
            flat(y)
                && match axis {
                    Axis::Vertical => {
                        view.row(y)[(width - gutter) * 4..] != *blank[..gutter].as_flattened()
                    }
                    Axis::Horizontal => (1..gutter - 1).any(|d| pixel(y, d) != bg),
                }
        }) {
            return None;
        }
        let top = (0..n / 2).rev().find(|&y| !flat(y)).map_or(0, |y| y + 1);
        let end = (n / 2..n).find(|&y| !flat(y)).unwrap_or(n);
        let mut first = end;
        let mut last = top;
        let mut left = gutter - 1;
        let mut right = 0;
        for y in (top..end).step_by(8) {
            for d in 1..gutter - 1 {
                if pixel(y, d) != bg {
                    first = first.min(y);
                    last = y;
                    left = left.min(d);
                    right = right.max(d);
                }
            }
            if right >= left + 18 {
                return None;
            }
        }
        if first >= last || last - first < 16 || last - first > n / 2 || right < left + 2 {
            return None;
        }
        let mid = (left + right) / 2;
        while first > top && pixel(first - 1, mid) != bg {
            first -= 1;
        }
        while last + 1 < end && pixel(last + 1, mid) != bg {
            last += 1;
        }
        let core = pixel((first + last) / 2, mid);
        if core == bg
            || (first..=last).any(|y| {
                !flat(y)
                    || pixel(y, left - 1) != bg
                    || pixel(y, right + 1) != bg
                    || (y >= first + 10
                        && y + 10 <= last
                        && (left + 1..right).any(|d| pixel(y, d) != core))
            })
        {
            return None;
        }
        let x = (width - 1 - right) as i32;
        let y = first as i32;
        let w = (right + 1 - left) as i32;
        let h = (last + 1 - first) as i32;
        let rect = match axis {
            Axis::Vertical => Rect {
                x,
                y,
                width: w,
                height: h,
            },
            Axis::Horizontal => Rect {
                x: y,
                y: x,
                width: h,
                height: w,
            },
        };
        Some(Self {
            rect,
            background: bg,
        })
    }

    fn track(self, axis: Axis) -> (i32, i32, i32, i32) {
        let r = self.rect;
        match axis {
            Axis::Vertical => (r.x, r.width, r.y, r.height),
            Axis::Horizontal => (r.y, r.height, r.x, r.width),
        }
    }
}

#[derive(Default)]
pub(super) struct Scrollbar {
    sample: Option<(Patch, i32)>,
    confirmed: bool,
}

impl Scrollbar {
    // A document marker moves by -delta. A scrollbar moves independently.
    pub(super) fn observe(&mut self, axis: Axis, patch: Option<Patch>, origin: i32) {
        let Some(next) = patch else { return };
        let Some((prev, pos)) = self.sample else {
            self.sample = Some((next, origin));
            return;
        };
        let (x, w, y, h) = prev.track(axis);
        let (nx, nw, ny, nh) = next.track(axis);
        if (x, w) == (nx, nw)
            && h.abs_diff(nh) <= 1
            && y != ny
            && (pos + y).abs_diff(origin + ny) > 2
        {
            self.confirmed = true;
        }
    }

    pub(super) fn start(&self, axis: Axis) -> Option<usize> {
        let (patch, _) = self.sample?;
        self.confirmed.then(|| patch.track(axis).0 as usize)
    }

    pub(super) fn matches(&self, axis: Axis, patch: Patch) -> bool {
        self.confirmed
            && self.sample.is_some_and(|(first, _)| {
                let (x, w, _, h) = first.track(axis);
                let (nx, nw, _, nh) = patch.track(axis);
                x == nx && w == nw && nh <= h + 1
            })
    }
}

// The only change in an otherwise identical fixed band must be a thin
// vertical stroke. Save its actual pixels so later edits cannot be erased.
pub(super) struct Caret {
    patch: Patch,
    ink: Image,
    trailing: bool,
}

impl Caret {
    pub(super) fn detect(a: View<'_>, b: View<'_>, bands: (usize, usize)) -> Option<Self> {
        for (start, end) in [(0, bands.0), (a.height() - bands.1, a.height())] {
            let mut x = a.width();
            let mut right = 0;
            let mut top = end;
            let mut bottom = 0;
            // The band estimate can include a few blank rows in the body.
            // Inspect from the outside and stop after the first changed run.
            for d in 0..end - start {
                let y = if start == 0 { d } else { end - 1 - d };
                if a.row(y) == b.row(y) {
                    if top != end {
                        break;
                    }
                    continue;
                }
                for col in 0..a.width() {
                    if a.pixel(col, y) != b.pixel(col, y) {
                        x = x.min(col);
                        right = right.max(col);
                        top = top.min(y);
                        bottom = bottom.max(y);
                    }
                }
                if right >= x + 6 {
                    break;
                }
            }
            if right >= x + 6
                || x == 0
                || right + 1 >= a.width()
                || bottom < top + 8
                || bottom > top + 80
            {
                continue;
            }
            let rect = Rect {
                x: x as i32,
                y: top as i32,
                width: (right + 1 - x) as i32,
                height: (bottom + 1 - top) as i32,
            };
            for (clean, ink) in [(a, b), (b, a)] {
                let background = clean.pixel(x, top);
                if (top..=bottom).all(|y| {
                    (x - 1..=right + 1).all(|i| clean.pixel(i, y) == background)
                        && (x..=right).any(|i| ink.pixel(i, y) != background)
                }) {
                    return Some(Self {
                        patch: Patch { rect, background },
                        ink: ink.crop(rect).ok()?,
                        trailing: start != 0,
                    });
                }
            }
        }
        None
    }

    pub(super) fn paint(&self, output: &mut impl Canvas, extra: usize) {
        let mut r = self.patch.rect;
        if self.trailing {
            r.y += extra as i32;
        }
        output.erase(r, self.ink.view(), self.patch.background);
    }
}

/// Resolve an inset card that straddles the regular matching lanes (for
/// example beside a thread list). Look for a shared top edge across at
/// least a quarter of the window, with moving pixels on either side. The
/// card may start above a small scrolling gap at the bottom of the view.
pub(super) fn inset_footer(axis: Axis, old: View<'_>, new: View<'_>) -> usize {
    let (n, width) = axis.dimensions(old);
    if n < 128 || width < 128 {
        return 0;
    }
    const COLS: usize = 32;
    let mut runs = [0; COLS];
    let mut moving = 0u32;
    let mut best = 0;
    for d in 0..n / 2 {
        let y = n - 1 - d;
        let mut edge = 0u32;
        for (i, run) in runs.iter_mut().enumerate() {
            let x = (2 * i + 1) * width / (2 * COLS);
            let p = axis.pixel(new, y, x);
            if axis.pixel(old, y, x) != p {
                *run = 0;
                moving |= 1 << i;
                continue;
            }
            *run += 1;
            if *run >= n / 10 && d + 1 - *run <= n / 10 {
                let above = axis.pixel(new, y - 1, x);
                if p.iter().zip(above).any(|(&a, b)| a.abs_diff(b) > 6) {
                    edge |= 1 << i;
                }
            }
        }
        if edge.count_ones() < 7 {
            continue;
        }
        for i in 1..COLS - 8 {
            let span = 255u32 << i;
            if (edge & span).count_ones() >= 7
                && moving & ((1u32 << i) - 1) != 0
                && moving >> (i + 8) != 0
            {
                best = d + 1;
            }
        }
    }
    if best == 0 {
        0
    } else {
        (best + n / 12).min(n / 2)
    }
}

// A rail is a fixed prefix/suffix. Small controls may repaint in place.
// Retain its original pixels. Later wide paragraphs can only shrink it.
pub(super) struct Rail {
    axis: Axis,
    right: bool,
    rect: Rect,
    original: Image,
    split: usize,
    background: Image,
}

impl Rail {
    fn close(a: [u8; 4], b: [u8; 4]) -> bool {
        a == b || a.iter().zip(b).all(|(&x, y)| x.abs_diff(y) <= 3)
    }

    fn extent(
        axis: Axis,
        old: View<'_>,
        new: View<'_>,
        right: bool,
        mut width: usize,
        offset: i32,
        matches: impl Fn([u8; 4], [u8; 4]) -> bool,
    ) -> usize {
        let (length, cross) = axis.dimensions(new);
        let original = axis.dimensions(old).1;
        let mut changed = vec![(0usize, false); width];
        for y in 0..length {
            if width < 12 {
                return 0;
            }
            let a = if right { original - width } else { 0 };
            let b = if right { cross - width } else { 0 };
            if axis == Axis::Vertical
                && old.row(y)[4 * a..4 * (a + width)] == new.row(y)[4 * b..4 * (b + width)]
            {
                continue;
            }
            for (i, (count, body)) in changed.iter_mut().enumerate().take(width) {
                let x = if right { original - 1 - i } else { i };
                let z = if right { cross - 1 - i } else { i };
                let before = axis.pixel(old, y, x);
                let after = axis.pixel(new, y, z);
                if matches(before, after) {
                    continue;
                }
                *count += 1;
                // A title bar may repaint across the whole window. Only
                // use body pixels to refine the inner document boundary.
                if (length / 16..length - length / 16).contains(&y) {
                    *body = true;
                }
                // Sparse text can occupy far less than 8% of a column. Look
                // for a translated edge with changes at both ends, not just
                // a match against the many identical background pixels.
                let source = y.wrapping_add_signed(offset as isize);
                let moves = source < length
                    && matches(axis.pixel(old, source, x), after)
                    && !matches(axis.pixel(new, source, z), after)
                    && [1, -1].into_iter().any(|dy| {
                        let from = source.wrapping_add_signed(dy);
                        let to = y.wrapping_add_signed(dy);
                        from < length
                            && to < length
                            && !matches(axis.pixel(old, from, x), after)
                            && matches(axis.pixel(old, from, x), axis.pixel(new, to, z))
                    });
                if *count > length * 2 / 25 || moves {
                    width = i;
                    break;
                }
            }
        }
        // The last frame can reveal a wider line below the original
        // viewport. Don't trim the tip of a line joined to the document.
        while width > 0 && changed[width - 1].1 {
            width -= 1;
        }
        // A browser scrollbar can be the entire fixed strip. A small
        // first step changes only the two ends of its thumb. Keep the
        // strict match for a track-sized strip, on either scroll axis.
        if width <= 32 && changed[..width].iter().any(|&(_, body)| body) {
            return 0;
        }
        width
    }

    // Extend a real background scanline. A long empty gap before a bottom
    // control separates it from the top list. A full list stays intact.
    fn background(axis: Axis, view: View<'_>) -> Option<(usize, Image)> {
        let (n, w) = axis.dimensions(view);
        let mut counts = std::collections::HashMap::new();
        let mut hashes = Vec::with_capacity(n);
        let mut smooth = Vec::new();
        let mut fewest = 9;
        let mut detailed = 0;
        for y in 0..n {
            let mut previous = axis.pixel(view, y, 0);
            let mut edges = 0;
            let hash = (0..w).fold(0u64, |h, x| {
                let pixel = axis.pixel(view, y, x);
                edges += usize::from(!Self::close(pixel, previous));
                previous = pixel;
                (h ^ u32::from_le_bytes(pixel) as u64).wrapping_mul(super::PRIME)
            });
            hashes.push(hash);
            if (n / 8..n - n / 8).contains(&y) {
                if edges < fewest {
                    fewest = edges;
                    smooth.clear();
                }
                if edges == fewest {
                    smooth.push(y);
                }
                if edges >= 16 {
                    detailed += 1;
                }
            }
            // An icon or the stems of list labels can occur more frequently
            // than the background. Prefer the body over toolbar margins.
            if edges <= 2 {
                *counts
                    .entry((!(n / 10..n - n / 10).contains(&y), edges, hash))
                    .or_insert(0usize) += 1;
            }
        }
        let Some((&(_, _, bg), &count)) =
            counts.iter().filter(|&(_, count)| *count >= 4).max_by_key(
                |&(&(outer, edges, hash), &count)| (!outer, std::cmp::Reverse(edges), count, hash),
            )
        else {
            // Translucent sidebars can have no byte-identical scanline.
            // Stretch a quiet interior gap without resampling its labels.
            if fewest > 8 || detailed < 16 || smooth.len() < n / 10 {
                return None;
            }
            // Short quiet runs between tightly packed labels can still
            // contain card outlines. Only extend a substantial gap.
            let gap = (n / 12).max(5);
            let rows = smooth
                .windows(gap)
                .rev()
                .find(|w| w[gap - 1] == w[0] + gap - 1)?;
            let row = rows[gap / 2];
            if rows.iter().any(|&i| {
                (0..w).any(|x| !Self::close(axis.pixel(view, row, x), axis.pixel(view, i, x)))
            }) {
                return None;
            }
            return Some((row, view.crop(axis.rect(view, row, 1)).ok()?));
        };
        if count < 4 || hashes.iter().filter(|&&h| h != bg).count() < 6 {
            return None;
        }
        let mut changes = 0;
        let mut start = 0;
        let mut best = 0;
        let mut split = 0;
        let mut gap = None;
        for (i, &hash) in hashes.iter().enumerate() {
            if i > 0 && hashes[i - 1] != hash {
                changes += 1;
            }
            if hash != bg {
                start = i + 1;
                continue;
            }
            split = i;
            if i + 1 >= 2 * n / 3 && i + 1 - start >= n / 12 && i + 1 - start > best {
                best = i + 1 - start;
                gap = Some(i);
            }
        }
        if changes < 4 {
            return None;
        }
        Some((gap.unwrap_or(n), view.crop(axis.rect(view, split, 1)).ok()?))
    }
    // Dense lists have no empty scanline. Sample their margins, avoiding
    // the divider itself. Require a common color and real vertical detail
    // so that a blank or noisy document gutter does not become a rail.
    fn dense_background(axis: Axis, view: View<'_>, right: bool) -> Option<(usize, Image)> {
        let (n, w) = axis.dimensions(view);
        let mut colors = std::collections::HashMap::new();
        let mut detail = 0;
        for y in 0..n {
            for x in [2, 3, w - 4, w - 3] {
                *colors.entry(axis.pixel(view, y, x)).or_insert(0usize) += 1;
            }
            if y > 0
                && (0..w).any(|x| !Self::close(axis.pixel(view, y, x), axis.pixel(view, y - 1, x)))
            {
                detail += 1;
            }
        }
        let (color, count) = colors
            .into_iter()
            .max_by_key(|&(color, count)| (count, color))?;
        if detail < 6 || count < n {
            return None;
        }
        let mut line = view.crop(axis.rect(view, 0, 1)).ok()?;
        line.fill(line.view().bounds(), color);
        // Continue the one-pixel divider if it spans the whole viewport.
        let edge = if right { 0 } else { w - 1 };
        let border = axis.pixel(view, 0, edge);
        if (1..n).all(|i| axis.pixel(view, i, edge) == border) {
            line.fill(Self::across(axis).rect(line.view(), edge, 1), border);
        }
        Some((n, line))
    }

    fn across(axis: Axis) -> Axis {
        if axis == Axis::Vertical {
            Axis::Horizontal
        } else {
            Axis::Vertical
        }
    }
    pub(super) fn detect(
        axis: Axis,
        old: View<'_>,
        new: View<'_>,
        delta: i32,
        track: Option<usize>,
    ) -> crate::Result<(Vec<Self>, bool)> {
        let mut rails = Vec::new();
        let mut needs_review = false;
        let cross = axis.dimensions(old).1;
        for right in [false, true] {
            // Leave the independently moving thumb to the tile patches.
            let end = if right { track.unwrap_or(cross) } else { cross };
            let crop = Self::across(axis).rect(old, 0, end);
            let (old, new) = (old.subview(crop)?, new.subview(crop)?);
            let width = Self::extent(axis, old, new, right, cross / 2, delta, Self::close);
            if width < 12 {
                continue;
            }
            let bounds = |w| Self::across(axis).rect(old, if right { end - w } else { 0 }, w);
            let view = old.subview(bounds(width))?;
            // A jittering page margin can pass the dither tolerance but spoil
            // every background row. Retry just the byte-stable edge, keeping
            // the same displacement and stripe checks for either candidate.
            let (view, background) = match Self::background(axis, view) {
                Some(bg) => (view, bg),
                None => {
                    let exact = Self::extent(axis, old, new, right, width, delta, |a, b| a == b);
                    let edge = if (12..width).contains(&exact) {
                        old.subview(bounds(exact))?
                    } else {
                        view
                    };
                    let Some(bg) = Self::background(axis, edge)
                        .or_else(|| Self::dense_background(axis, edge, right))
                    else {
                        continue;
                    };
                    (edge, bg)
                }
            };
            let (split, background) = background;
            let (n, width) = axis.dimensions(view);
            // A blank margin can include a sliver of a rounded prompt.
            // Ignore the window outline and require at least a rail's
            // width of detail before treating the margin as a sidebar.
            let varied = |&x: &usize| {
                (2..n.saturating_sub(1))
                    .any(|y| !Self::close(axis.pixel(view, 1, x), axis.pixel(view, y, x)))
            };
            if (0..width).filter(varied).take(12).count() < 12 {
                continue;
            }
            // Repeated list avatars can be invariant at exactly one line
            // pitch. They also match the document displacement, unlike a rail.
            let shift = delta.unsigned_abs() as usize;
            // Use the same dither tolerance as extent. Otherwise repeated
            // terminal prefixes can look fixed but fail the alignment check.
            let aligned = |y| {
                (0..width)
                    .all(|x| Self::close(axis.pixel(view, y, x), axis.pixel(view, y - shift, x)))
            };
            // Pinned headers can disagree even when the repeated body
            // (for example, a column of "Row" labels) matches perfectly.
            // A blank middle is not evidence against a top-only inspector.
            let margin = n / 6;
            let interior = margin + shift..n - margin;
            if (shift..n).all(aligned)
                || (interior.len() >= super::MIN_OVERLAP
                    && interior.clone().all(aligned)
                    && interior
                        .filter(|&y| {
                            (0..width).any(|x| {
                                !Self::close(axis.pixel(view, y, x), axis.pixel(view, y - 1, x))
                            })
                        })
                        .take(4)
                        .count()
                        == 4)
            {
                continue;
            }
            // Full-width repeating stripes have no identifiable gutter
            // between labels. Stretching a stripe would invent a gap.
            if (0..n).all(|y| {
                let first = axis.pixel(view, y, 0);
                (1..width).all(|x| axis.pixel(view, y, x) == first)
            }) && super::repeated_view(view, axis, (0, 0))
            {
                needs_review = true;
                continue;
            }
            let rect = bounds(width);
            rails.push(Self {
                axis,
                right,
                rect,
                original: old.crop(rect)?,
                split,
                background,
            });
        }
        Ok((rails, needs_review))
    }
    pub(super) fn observe(&mut self, frame: View<'_>, position: i32) -> bool {
        let axis = self.axis;
        let old = self.original.view();
        let frame = if self.right {
            let end = match axis {
                Axis::Vertical => self.rect.x + self.rect.width,
                Axis::Horizontal => self.rect.y + self.rect.height,
            };
            frame
                .subview(Self::across(axis).rect(frame, 0, end as usize))
                .unwrap()
        } else {
            frame
        };
        let width = Self::extent(
            axis,
            old,
            frame,
            self.right,
            axis.dimensions(old).1,
            position,
            Self::close,
        );
        if width == axis.dimensions(old).1 {
            return true;
        }
        if width < 12 {
            return false;
        }
        let start = |v| {
            if self.right {
                axis.dimensions(v).1 - width
            } else {
                0
            }
        };
        let slice = Self::across(axis).rect(old, start(old), width);
        let edge = old.subview(slice).unwrap();
        let Some((split, background)) =
            Self::background(axis, edge).or_else(|| Self::dense_background(axis, edge, self.right))
        else {
            return false;
        };
        self.rect = Self::across(axis).rect(frame, start(frame), width);
        self.original = old.crop(slice).unwrap();
        self.split = split;
        self.background = background;
        true
    }
    pub(super) fn paint(&self, out: &mut impl Canvas, bands: (usize, usize), extra: usize) {
        let v = self.original.view();
        let n = self.axis.dimensions(v).0;
        let (x, y) = (self.rect.x, self.rect.y);
        let at = |i: usize| {
            if self.axis == Axis::Vertical {
                (x, i as i32)
            } else {
                (i as i32, y)
            }
        };
        // Keep the stitched endpoints of pinned toolbars. Their badges
        // can depend on the scroll position at either end of the capture.
        let top = bands.0.min(self.split);
        if top < self.split {
            let (x, y) = at(top);
            out.blit(
                v.subview(self.axis.rect(v, top, self.split - top)).unwrap(),
                x,
                y,
            );
        }
        let line = self.background.view();
        let (x, y) = at(self.split);
        out.extend(line, x, y, self.axis, extra);
        let end = (n - bands.1).max(self.split);
        if self.split == end {
            return;
        }
        let (x, y) = at(self.split + extra);
        out.blit(
            v.subview(self.axis.rect(v, self.split, end - self.split))
                .unwrap(),
            x,
            y,
        );
    }
}

// Only invariant 8x8 cells can seed a component. Refine its boundary to
// individual pixels, then discard it permanently on any subsequent change.
// This stores narrow strips of actual document pixels, never whole frames.
#[derive(Default)]
pub(super) struct Widgets {
    items: Vec<Widget>,
    bands: (usize, usize),
    positions: Vec<i32>,
}

struct Widget {
    rect: Rect,
    ink: Image,
    clean: std::collections::VecDeque<Option<Vec<u8>>>,
    first: i32,
}

impl Widgets {
    pub(super) fn detect(
        a: View<'_>,
        b: View<'_>,
        bands: (usize, usize),
        rails: &[Rail],
    ) -> crate::Result<Self> {
        const CELL: usize = 8;
        let (w, h) = (a.width(), a.height());
        let (cols, rows) = (w / CELL, h / CELL);
        let mut map = vec![false; cols * rows];
        let left = rails
            .iter()
            .find(|r| !r.right)
            .map_or(0, |r| r.rect.width as usize);
        let right = rails
            .iter()
            .find(|r| r.right)
            .map_or(w, |r| r.rect.x as usize);
        let equal =
            |y: usize, x: usize, end: usize| a.row(y)[4 * x..4 * end] == b.row(y)[4 * x..4 * end];
        for y in bands.0.div_ceil(CELL)..(h - bands.1) / CELL {
            for x in left.div_ceil(CELL)..right / CELL {
                map[y * cols + x] =
                    (y * CELL..(y + 1) * CELL).all(|i| equal(i, x * CELL, (x + 1) * CELL));
            }
        }
        let mut result = Self {
            bands,
            ..Self::default()
        };
        let mut stack = Vec::new();
        for seed in 0..map.len() {
            if !std::mem::take(&mut map[seed]) {
                continue;
            }
            let (mut x, mut y) = (seed % cols, seed / cols);
            let (mut end, mut bottom) = (x + 1, y + 1);
            stack.push(seed);
            while let Some(i) = stack.pop() {
                let (u, v) = (i % cols, i / cols);
                x = x.min(u);
                y = y.min(v);
                end = end.max(u + 1);
                bottom = bottom.max(v + 1);
                for j in [i.saturating_sub(cols), i + cols, i.saturating_sub(1), i + 1] {
                    if j < map.len() && (j % cols).abs_diff(u) <= 1 && std::mem::take(&mut map[j]) {
                        stack.push(j);
                    }
                }
            }
            // A blank run beside a button can touch one row of the
            // component. Keep its rectangular core and refine all edges
            // against actual pixels, including non-cell-aligned borders.
            let column_fixed =
                |u: usize| (y * CELL..bottom * CELL).all(|i| equal(i, u * CELL, (u + 1) * CELL));
            while x < end && !column_fixed(x) {
                x += 1;
            }
            while x < end && !column_fixed(end - 1) {
                end -= 1;
            }
            if x == end {
                continue;
            }
            x *= CELL;
            y *= CELL;
            end *= CELL;
            bottom *= CELL;
            if end - x > w / 3
                || bottom - y > h / 4
                || x <= left
                || end >= right
                || y <= bands.0
                || bottom >= h - bands.1
                || !(y..bottom).all(|i| equal(i, x, end))
            {
                continue;
            }
            while x > left && (y..bottom).all(|i| equal(i, x - 1, x)) {
                x -= 1;
            }
            while end < right && (y..bottom).all(|i| equal(i, end, end + 1)) {
                end += 1;
            }
            while y > bands.0 && equal(y - 1, x, end) {
                y -= 1;
            }
            while bottom < h - bands.1 && equal(bottom, x, end) {
                bottom += 1;
            }
            if end - x > w / 3
                || bottom - y > h / 4
                || end - x < 12
                || bottom - y < 10
                || !(y..bottom).any(|i| {
                    a.row(i)[4 * x..4 * end]
                        .as_chunks::<4>()
                        .0
                        .iter()
                        .any(|&p| p != a.pixel(x, y))
                })
            {
                continue;
            }
            let rect = Rect {
                x: x as i32,
                y: y as i32,
                width: (end - x) as i32,
                height: (bottom - y) as i32,
            };
            result.items.push(Widget {
                rect,
                ink: a.crop(rect)?,
                clean: Default::default(),
                first: 0,
            });
            if result.items.len() == 16 {
                break;
            }
        }
        result.observe(a, 0);
        Ok(result)
    }

    pub(super) fn observe(&mut self, frame: View<'_>, pos: i32) {
        self.items
            .retain(|item| super::same_pixels(item.ink.view(), frame.subview(item.rect).unwrap()));
        if self.items.is_empty() {
            return;
        }
        let height = frame.height();
        let regions: Vec<_> = self.items.iter().map(|item| item.rect).collect();
        // Bound auxiliary storage even on very long high-resolution captures.
        let budget = (16 << 20) / self.items.len();
        self.positions.push(pos);
        self.items.retain_mut(|item| {
            let r = item.rect;
            let prefix = (item.first - pos).max(0) as usize;
            let count =
                (item.clean.len() + prefix).max((pos - item.first.min(pos)) as usize + height);
            if count * (4 * r.width as usize + 32) > budget {
                return false;
            }
            for _ in 0..prefix {
                item.clean.push_front(None);
            }
            item.first = item.first.min(pos);
            item.clean.resize_with(count, || None);
            for y in self.bands.0..height - self.bands.1 {
                let row = &mut item.clean[(pos - item.first) as usize + y];
                if row.is_some()
                    || regions.iter().any(|other| {
                        r.x < other.x + other.width
                            && other.x < r.x + r.width
                            && (other.y..other.y + other.height).contains(&(y as i32))
                    })
                {
                    continue;
                }
                row.replace(frame.row(y)[4 * r.x as usize..4 * (r.x + r.width) as usize].to_vec());
            }
            true
        });
    }

    pub(super) fn paint(&self, out: &mut impl Canvas, low: i32, high: i32, height: i32) {
        for item in &self.items {
            let r = item.rect;
            let anchor = if 2 * r.y + r.height < height {
                low
            } else {
                high
            };
            for &pos in &self.positions {
                if pos == anchor {
                    continue;
                }
                for i in 0..r.height {
                    let y = pos + r.y + i;
                    if y < low || y >= high + height {
                        continue;
                    }
                    if let Some(clean) = &item.clean[(y - item.first) as usize] {
                        out.restore(
                            r.x as usize,
                            (y - low) as usize,
                            item.ink.view().row(i as usize),
                            clean,
                        );
                    }
                }
            }
            out.blit(item.ink.view(), r.x, r.y + anchor - low);
        }
    }
}

// A browser can merge the first two wheel events. Only a thin slice of
// the list may survive, with no text to match. Use a moving scrollbar to
// bound the search, never to estimate a seam. Require a unique, pixel-exact
// overlap with a wide horizontal edge in the content beside the track.
pub(super) fn first_page_step(
    old: View<'_>,
    new: View<'_>,
    (top, bottom): (usize, usize),
) -> Option<(usize, (usize, usize))> {
    let (w, h) = (old.width(), old.height());
    if w < 320 || top < 8 || bottom < 8 || top + bottom + 160 > h {
        return None;
    }
    for x in (w / 2..w).step_by(4) {
        let a = |y| old.pixel(x, y);
        let b = |y| new.pixel(x, y);
        let y = top + 4;
        let bg = b(y);
        if a(y) == bg || a(y + 8) != a(y) || b(y + 8) != bg {
            continue;
        }
        let track = |j| a(j) == bg || b(j) == bg;
        let start = (0..y).rev().find(|&j| !track(j)).map_or(0, |j| j + 1);
        let end = (y..h).find(|&j| !track(j)).unwrap_or(h);
        if start.abs_diff(top) > 32 || end.abs_diff(h - bottom) > 32 {
            continue;
        }
        let n = end - start;
        let Some(first) = (start..end).find(|&j| a(j) != bg) else {
            continue;
        };
        let Some(last) = (first..end).find(|&j| a(j) == bg) else {
            continue;
        };
        let Some(next) = (last..end).find(|&j| b(j) != bg) else {
            continue;
        };
        let thumb = last - first;
        let travel = next - first;
        if first - start > 8
            || thumb < 16
            || travel > n / 3
            || travel.abs_diff(thumb) > 8
            || next + thumb > end
            || !(first..last).all(|j| a(j) == b(j + travel))
            || !(last..end).all(|j| a(j) == bg)
            || !(next + thumb..end).all(|j| b(j) == bg)
        {
            continue;
        }
        let left = x - w / 4;
        let range = 4 * left..4 * (x - 16);

        let mut found = None;
        for overlap in 16..=n / 8 {
            let step = n - overlap;
            // The visible thumb can be inset by a few pixels at each end.
            if !(thumb..=thumb + 16).contains(&(travel * n / step)) {
                continue;
            }
            if !(0..overlap).all(|i| {
                old.row(end - overlap + i)[range.clone()] == new.row(start + i)[range.clone()]
            }) {
                continue;
            }
            if !(1..overlap).any(|i| {
                (left..x - 16)
                    .step_by(8)
                    .filter(|&u| new.pixel(u, start + i) != new.pixel(u, start + i - 1))
                    .count()
                    >= w / 48
            }) {
                continue;
            }
            if found.is_some() {
                return None;
            }
            found = Some((step, (start, h - end)));
        }
        return found;
    }
    None
}
