//! Apply the same document-space repairs to a full export or a sampled preview.
use super::{Axis, Image, Rect, Result, Session, View};
use std::ops::Range;

pub(super) trait Canvas {
    fn blit(&mut self, src: View<'_>, x: i32, y: i32);
    fn extend(&mut self, src: View<'_>, x: i32, y: i32, axis: Axis, count: usize);
    fn erase(&mut self, rect: Rect, ink: View<'_>, color: [u8; 4]);
    fn restore(&mut self, x: usize, y: usize, ink: &[u8], clean: &[u8]);
}

impl Canvas for Image {
    fn blit(&mut self, src: View<'_>, x: i32, y: i32) {
        self.blit(src, x, y);
    }
    fn extend(&mut self, src: View<'_>, x: i32, y: i32, axis: Axis, count: usize) {
        for i in 0..count as i32 {
            match axis {
                Axis::Vertical => self.blit(src, x, y + i),
                Axis::Horizontal => self.blit(src, x + i, y),
            }
        }
    }
    fn erase(&mut self, rect: Rect, ink: View<'_>, color: [u8; 4]) {
        if let Ok(region) = self.view().subview(rect)
            && super::same_pixels(region, ink)
        {
            self.fill(rect, color);
        }
    }
    fn restore(&mut self, x: usize, y: usize, ink: &[u8], clean: &[u8]) {
        let row = &mut self.row_mut(y)[4 * x..4 * x + ink.len()];
        if row == ink {
            row.copy_from_slice(clean);
        }
    }
}

// One sampling grid for the whole document. Rounding each tile separately
// loses thin slices and shifts the overlays after a long series of wheels.
struct Grid(Vec<usize>);
impl Grid {
    fn new(length: usize, scale: f64) -> Self {
        let size = ((length as f64 * scale) as usize).max(1);
        Self(
            (0..size)
                .map(|i| ((2 * i + 1) as u64 * length as u64 / (2 * size) as u64) as usize)
                .collect(),
        )
    }
    fn span(&self, start: usize, length: usize) -> Range<usize> {
        self.0.partition_point(|&p| p < start)..self.0.partition_point(|&p| p < start + length)
    }
}

struct Preview {
    image: Image,
    x: Grid,
    y: Grid,
}

impl Preview {
    fn copy(&mut self, src: View<'_>, x: usize, y: usize, w: usize, h: usize) {
        let cols = self.x.span(x, w);
        for j in self.y.span(y, h) {
            let source = src
                .row((self.y.0[j] - y).min(src.height() - 1))
                .as_chunks::<4>()
                .0;
            let row = self.image.row_mut(j).as_chunks_mut::<4>().0;
            for (pixel, &sx) in row[cols.clone()].iter_mut().zip(&self.x.0[cols.clone()]) {
                *pixel = source[(sx - x).min(src.width() - 1)];
            }
        }
    }

    fn fill(&mut self, r: Rect, color: [u8; 4]) {
        let cols = self.x.span(r.x as usize, r.width as usize);
        for j in self.y.span(r.y as usize, r.height as usize) {
            self.image.row_mut(j).as_chunks_mut::<4>().0[cols.clone()].fill(color);
        }
    }
}

impl Canvas for Preview {
    fn blit(&mut self, src: View<'_>, x: i32, y: i32) {
        self.copy(src, x as usize, y as usize, src.width(), src.height());
    }
    fn extend(&mut self, src: View<'_>, x: i32, y: i32, axis: Axis, count: usize) {
        let (w, h) = match axis {
            Axis::Vertical => (src.width(), count),
            Axis::Horizontal => (count, src.height()),
        };
        self.copy(src, x as usize, y as usize, w, h);
    }
    fn erase(&mut self, r: Rect, ink: View<'_>, color: [u8; 4]) {
        let cols = self.x.span(r.x as usize, r.width as usize);
        for j in self.y.span(r.y as usize, r.height as usize) {
            if cols.clone().any(|i| {
                self.image.view().pixel(i, j)
                    != ink.pixel(self.x.0[i] - r.x as usize, self.y.0[j] - r.y as usize)
            }) {
                return;
            }
        }
        self.fill(r, color);
    }
    fn restore(&mut self, x: usize, y: usize, ink: &[u8], clean: &[u8]) {
        for j in self.y.span(y, 1) {
            let row = self.image.row_mut(j).as_chunks_mut::<4>().0;
            let cols = self.x.span(x, ink.len() / 4);
            if cols
                .clone()
                .all(|i| row[i] == ink.as_chunks::<4>().0[self.x.0[i] - x])
            {
                for i in cols {
                    row[i] = clean.as_chunks::<4>().0[self.x.0[i] - x];
                }
            }
        }
    }
}

impl Session {
    pub(super) fn render_preview(&self, max_cross: u32) -> Result<Image> {
        let extra = (self.high - self.low) as usize;
        let (mut w, mut h) = (self.bounds.width as usize, self.bounds.height as usize);
        let cross = match self.axis {
            Axis::Vertical => {
                h += extra;
                w
            }
            Axis::Horizontal => {
                w += extra;
                h
            }
        };
        // 1.5 MiB of BGRA plus at most 64 KiB of coordinates, even for
        // arbitrarily long thin captures or an unbounded caller request.
        let limit = if max_cross == 0 { 408 } else { max_cross };
        let scale = (limit as f64 / cross as f64)
            .min((393216.0 / (w * h) as f64).sqrt())
            .min(4096.0 / w.max(h) as f64)
            .min(1.);
        let x = Grid::new(w, scale);
        let y = Grid::new(h, scale);
        let image = Image::new(x.0.len() as u32, y.0.len() as u32)?;
        let mut out = Preview { image, x, y };
        let (mut left, mut top) = (0, 0);
        for tile in &self.tiles {
            out.blit(tile.view(), left, top);
            if extra > 0
                && let Some(thumb) = tile.thumb
                && self.scrollbar.matches(self.axis, thumb)
                && let Some(patch) = thumb.clip(tile.rect)
            {
                let mut r = patch.rect;
                r.x += left;
                r.y += top;
                out.fill(r, patch.background);
            }
            match self.axis {
                Axis::Vertical => top += tile.rect.height,
                Axis::Horizontal => left += tile.rect.width,
            }
        }
        if extra > 0 {
            if self.axis == Axis::Vertical {
                self.widgets
                    .paint(&mut out, self.low, self.high, self.bounds.height);
                if let Some(caret) = &self.caret {
                    caret.paint(&mut out, extra);
                }
            }
            for rail in &self.rails {
                rail.paint(&mut out, self.bands, extra);
            }
        }
        Ok(out.image)
    }
}
