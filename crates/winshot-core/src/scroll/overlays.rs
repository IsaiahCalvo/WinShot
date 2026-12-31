//! Export-only repairs. Never feed modified pixels into displacement matching.
use super::{Axis, Image, Rect, View};

#[derive(Clone, Copy)]
pub(super) struct Patch {
    rect: Rect,
    background: [u8; 4],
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
        let pixel = |y, d| axis.pixel(view, y, width - 1 - d);
        let bg = pixel(n / 2, 0);
        let flat = |y| pixel(y, 0) == bg && pixel(y, 31) == bg;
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
                    Axis::Vertical => view.row(y)[(width - 32) * 4..] != *blank.as_flattened(),
                    Axis::Horizontal => (1..31).any(|d| pixel(y, d) != bg),
                }
        }) {
            return None;
        }
        let top = (0..n / 2).rev().find(|&y| !flat(y)).map_or(0, |y| y + 1);
        let end = (n / 2..n).find(|&y| !flat(y)).unwrap_or(n);
        let mut first = end;
        let mut last = top;
        let mut left = 31;
        let mut right = 0;
        for y in (top..end).step_by(8) {
            for d in 1..31 {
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
        if (x, w, h) == (nx, nw, nh) && y != ny && (pos + y).abs_diff(origin + ny) > 2 {
            self.confirmed = true;
        }
    }

    pub(super) fn matches(&self, axis: Axis, patch: Patch) -> bool {
        self.confirmed
            && self.sample.is_some_and(|(first, _)| {
                let (x, w, _, h) = first.track(axis);
                let (nx, nw, _, nh) = patch.track(axis);
                x == nx && w == nw && nh <= h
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

    pub(super) fn paint(mut self, output: &mut Image, extra: usize) {
        if self.trailing {
            self.patch.rect.y += extra as i32;
        }
        if let Ok(region) = output.view().subview(self.patch.rect)
            && super::same_pixels(region, self.ink.view())
        {
            self.patch.paint(output);
        }
    }
}
