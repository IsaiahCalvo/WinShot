use crate::{Error, Result, geometry::Rect};

mod bicubic;
#[cfg(windows)]
#[allow(unsafe_code)]
mod gdiplus;
mod gif;
#[derive(Clone, Copy, Debug)]
pub enum WindowsResample {
    HighQualityBilinear,
    HighQualityBicubic,
}

#[derive(Clone, Copy, Debug, Default)]
pub enum Resample {
    #[default]
    Portable,
    PortableBicubic,
    Windows(WindowsResample),
}
mod erase;
mod export;
#[cfg(target_os = "macos")]
#[allow(unsafe_code)]
mod imageio;
mod random;
mod webp;
pub use export::{ImageFormat, decode_image};
pub use gif::GifEncoder;
pub use webp::{decode_webp, encode_webp};

pub const IMAGE_BUDGET: usize = 512 * 1024 * 1024;

#[derive(Clone, Copy)]
pub struct View<'a> {
    data: &'a [u8],
    width: usize,
    height: usize,
    stride: usize,
}

impl<'a> View<'a> {
    pub fn new(data: &'a [u8], width: u32, height: u32, stride: usize) -> Result<Self> {
        let row = image_len(width, 1)?;
        image_len(width, height)?;
        let needed = stride
            .checked_mul(height as usize - 1)
            .and_then(|n| n.checked_add(row))
            .ok_or(Error::Limit)?;
        if stride < row || data.len() < needed {
            return Err(Error::InvalidInput);
        }
        Ok(Self {
            data,
            width: width as usize,
            height: height as usize,
            stride,
        })
    }

    pub fn width(self) -> usize {
        self.width
    }
    pub fn height(self) -> usize {
        self.height
    }

    pub fn row(self, y: usize) -> &'a [u8] {
        &self.data[y * self.stride..y * self.stride + self.width * 4]
    }

    pub fn pixel(self, x: usize, y: usize) -> [u8; 4] {
        self.row(y)[x * 4..x * 4 + 4].try_into().unwrap()
    }

    pub fn bounds(self) -> Rect {
        Rect {
            x: 0,
            y: 0,
            width: self.width as i32,
            height: self.height as i32,
        }
    }

    pub(crate) fn packed_bytes(self) -> Option<&'a [u8]> {
        (self.stride == self.width * 4).then(|| &self.data[..self.stride * self.height])
    }

    pub fn crop(self, rect: Rect) -> Result<Image> {
        let area = self.subview(rect)?;
        let bytes = area.width * area.height * 4;
        let data = if area.stride == area.width * 4 {
            area.data[..bytes].to_vec()
        } else {
            let mut data = Vec::with_capacity(bytes);
            for y in 0..area.height {
                data.extend_from_slice(area.row(y));
            }
            data
        };
        Image::from_bgra(area.width as u32, area.height as u32, data)
    }

    pub fn subview(self, rect: Rect) -> Result<Self> {
        let rect = self.bounds().intersect(rect).ok_or(Error::InvalidInput)?;
        Ok(Self {
            data: &self.data[rect.y as usize * self.stride + rect.x as usize * 4..],
            width: rect.width as usize,
            height: rect.height as usize,
            stride: self.stride,
        })
    }

    pub fn resize(self, width: u32, height: u32) -> Result<Image> {
        let mut output = Image::new(width, height)?;
        winshot_kernels::resize_bilinear(
            self.data,
            [self.width, self.height, self.stride],
            &mut output.data,
            [width as usize, height as usize],
        );
        Ok(output)
    }

    /// Select the portable filter or require the native Windows editor filter.
    pub fn resize_with(self, width: u32, height: u32, mode: Resample) -> Result<Image> {
        match mode {
            Resample::Portable => self.resize(width, height),
            Resample::PortableBicubic => bicubic::resize(self, width, height),
            #[cfg(windows)]
            Resample::Windows(mode) => self.resize_windows(width, height, mode),
            #[cfg(not(windows))]
            Resample::Windows(_) => Err(Error::Unsupported),
        }
    }

    /// Resample with the same Windows GDI+ modes and pixel offset as the editor.
    #[cfg(windows)]
    pub fn resize_windows(self, width: u32, height: u32, mode: WindowsResample) -> Result<Image> {
        gdiplus::resize(self, self.bounds(), width, height, mode, false)
    }

    pub fn transform(self, turns: u32, flip_x: bool, flip_y: bool) -> Result<Image> {
        let (w, h) = if turns % 2 == 0 {
            (self.width, self.height)
        } else {
            (self.height, self.width)
        };
        let mut output = Image::new(w as u32, h as u32)?;
        for y in 0..self.height {
            for x in 0..self.width {
                let (xx, yy) = match turns % 4 {
                    0 => (x, y),
                    1 => (w - 1 - y, x),
                    2 => (w - 1 - x, h - 1 - y),
                    _ => (y, h - 1 - x),
                };
                output.set(
                    if flip_x { w - 1 - xx } else { xx },
                    if flip_y { h - 1 - yy } else { yy },
                    self.pixel(x, y),
                );
            }
        }
        Ok(output)
    }
}

fn image_len(width: u32, height: u32) -> Result<usize> {
    if width == 0 || height == 0 {
        return Err(Error::InvalidInput);
    }
    let bytes = u64::from(width)
        .checked_mul(u64::from(height))
        .and_then(|n| n.checked_mul(4))
        .ok_or(Error::Limit)?;
    if bytes > IMAGE_BUDGET as u64 {
        return Err(Error::Limit);
    }
    Ok(bytes as usize)
}

pub struct Image {
    width: u32,
    height: u32,
    data: Vec<u8>,
    project_png: std::sync::OnceLock<Box<[u8]>>,
}

impl PartialEq for Image {
    fn eq(&self, other: &Self) -> bool {
        self.width == other.width && self.height == other.height && self.data == other.data
    }
}
impl Eq for Image {}

impl std::fmt::Debug for Image {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Image")
            .field("width", &self.width)
            .field("height", &self.height)
            .field("data", &self.data)
            .finish()
    }
}

impl Clone for Image {
    fn clone(&self) -> Self {
        #[cfg(windows)]
        let data = winshot_kernels::clone_pixels(
            &self.data,
            workers_for(self.data.len(), self.height as usize, 4 * 1024 * 1024, 6),
        );
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        let data = winshot_kernels::clone_pixels(
            &self.data,
            workers_for(self.data.len(), self.height as usize, 8 * 1024 * 1024, 2),
        );
        #[cfg(not(any(windows, all(target_os = "macos", target_arch = "aarch64"))))]
        let data = self.data.clone();
        Self {
            width: self.width,
            height: self.height,
            data,
            project_png: Default::default(),
        }
    }
}

impl Image {
    pub fn new(width: u32, height: u32) -> Result<Self> {
        Ok(Self {
            width,
            height,
            data: vec![0; image_len(width, height)?],
            project_png: Default::default(),
        })
    }

    pub fn from_bgra(width: u32, height: u32, data: Vec<u8>) -> Result<Self> {
        if data.len() != image_len(width, height)? {
            return Err(Error::InvalidInput);
        }
        Ok(Self {
            width,
            height,
            data,
            project_png: Default::default(),
        })
    }

    pub fn view(&self) -> View<'_> {
        View {
            data: &self.data,
            width: self.width as usize,
            height: self.height as usize,
            stride: self.width as usize * 4,
        }
    }

    pub fn row_mut(&mut self, y: usize) -> &mut [u8] {
        let stride = self.width as usize * 4;
        &mut self.as_bytes_mut()[y * stride..(y + 1) * stride]
    }

    pub fn set(&mut self, x: usize, y: usize, pixel: [u8; 4]) {
        self.row_mut(y)[4 * x..4 * x + 4].copy_from_slice(&pixel);
    }

    pub fn as_bytes_mut(&mut self) -> &mut [u8] {
        self.project_png.take();
        &mut self.data
    }

    pub(crate) fn cached_project_png(&self) -> Option<&[u8]> {
        self.project_png.get().map(Box::as_ref)
    }

    pub(crate) fn cache_project_png(&self, png: &[u8]) {
        // Annotation-only edits share their source images. Retain small encodings
        // without doubling storage for poorly compressible or large images.
        if png.len() <= (self.data.len() / 8).clamp(512, 256 * 1024) {
            let _ = self.project_png.get_or_init(|| png.into());
        }
    }

    pub(crate) fn append_rows(&mut self, rows: View<'_>) -> Result<()> {
        if rows.width != self.width as usize {
            return Err(Error::InvalidInput);
        }
        let height = self
            .height
            .checked_add(rows.height as u32)
            .ok_or(Error::Limit)?;
        image_len(self.width, height)?;
        self.project_png.take();
        if let Some(packed) = rows.packed_bytes() {
            self.data.extend_from_slice(packed);
        } else {
            for y in 0..rows.height {
                self.data.extend_from_slice(rows.row(y));
            }
        }
        self.height = height;
        Ok(())
    }

    pub fn into_bytes(self) -> Vec<u8> {
        self.data
    }

    pub fn fill(&mut self, rect: Rect, pixel: [u8; 4]) {
        if let Some(r) = self.view().bounds().intersect(rect) {
            for y in r.y..r.y + r.height {
                for p in self.row_mut(y as usize)[r.x as usize * 4..(r.x + r.width) as usize * 4]
                    .chunks_exact_mut(4)
                {
                    p.copy_from_slice(&pixel);
                }
            }
        }
    }

    pub fn blit(&mut self, source: View<'_>, x: i32, y: i32) {
        let target = Rect {
            x,
            y,
            ..source.bounds()
        };
        if let Some(inside) = target.intersect(self.view().bounds()) {
            let from = (inside.x - x) as usize * 4;
            let to = inside.x as usize * 4;
            let count = inside.width as usize * 4;
            for dy in inside.y..inside.y + inside.height {
                self.row_mut(dy as usize)[to..to + count]
                    .copy_from_slice(&source.row((dy - y) as usize)[from..from + count]);
            }
        }
    }

    fn fast_blur(&mut self, rect: Rect, radius: usize, passes: usize) -> Result<()> {
        let (width, height) = (rect.width as usize, rect.height as usize);
        let workers = workers_for(
            width * height * 4,
            height,
            512 * 1024,
            if cfg!(windows) { 6 } else { 12 },
        );
        let stride = self.width as usize * 4;
        winshot_kernels::blur(
            self.as_bytes_mut(),
            stride,
            [rect.x as usize, rect.y as usize, width, height],
            radius,
            passes,
            workers,
        );
        Ok(())
    }

    pub fn box_blur(&mut self, rect: Rect, radius: u32) -> Result<()> {
        if radius == 0 {
            return Ok(());
        }
        if radius > 32768 {
            return Err(Error::Limit);
        }
        let Some(r) = self.view().bounds().intersect(rect) else {
            return Ok(());
        };
        if radius <= 126 {
            return self.fast_blur(r, radius as usize, 1);
        }
        let (w, h) = (r.width as usize, r.height as usize);
        let mut scratch = Image::new(r.width as u32, r.height as u32)?;
        let radius = radius as usize;
        for y in 0..h {
            let row = self.view().row(y + r.y as usize);
            let offset = r.x as usize * 4;
            let row = &row[offset..offset + 4 * w];
            blur_line(
                w,
                radius,
                |x| row[x * 4..x * 4 + 4].try_into().unwrap(),
                |x, pixel| scratch.set(x, y, pixel),
            );
        }
        let radius = radius.min(h - 1);
        let mut sums = vec![[0u32; 4]; w];
        let accumulate = |sums: &mut [[u32; 4]], row: &[u8], add: bool| {
            for (sum, pixel) in sums.iter_mut().zip(row.chunks_exact(4)) {
                for c in 0..4 {
                    if add {
                        sum[c] += u32::from(pixel[c]);
                    } else {
                        sum[c] -= u32::from(pixel[c]);
                    }
                }
            }
        };
        let source = scratch.view();
        for y in 0..=radius {
            accumulate(&mut sums, source.row(y), true);
        }
        let x = r.x as usize * 4;
        for y in 0..h {
            let count = (y + radius).min(h - 1) - y.saturating_sub(radius) + 1;
            let dst = &mut self.row_mut(y + r.y as usize)[x..x + w * 4];
            for (sum, pixel) in sums.iter().zip(dst.chunks_exact_mut(4)) {
                pixel.copy_from_slice(&mean(*sum, count));
            }
            if y + radius + 1 < h {
                accumulate(&mut sums, source.row(y + radius + 1), true);
            }
            if y >= radius {
                accumulate(&mut sums, source.row(y - radius), false);
            }
        }
        Ok(())
    }

    pub fn gaussian_blur(&mut self, rect: Rect, radius: u32) -> Result<()> {
        if radius == 0 {
            return Ok(());
        }
        if radius <= 126 {
            if let Some(rect) = self.view().bounds().intersect(rect) {
                return self.fast_blur(rect, radius as usize, 3);
            }
            return Ok(());
        }
        for _ in 0..3 {
            self.box_blur(rect, radius)?;
        }
        Ok(())
    }

    /// Blur a union of rectangles with one filter, using neighboring source
    /// pixels at mask boundaries. Only pixels inside the union are written.
    pub fn blur_regions(&mut self, rects: &[Rect], radius: u32) -> Result<()> {
        let rects = clipped_regions(self.view().bounds(), rects)?;
        let Some(area) = region_bounds(&rects) else {
            return Ok(());
        };
        let radius = radius.clamp(1, 64);
        // Three box passes have a combined support of three radii.
        let halo = 3 * radius as i32;
        let work = self
            .view()
            .bounds()
            .intersect(Rect {
                x: area.x - halo,
                y: area.y - halo,
                width: area.width + 2 * halo,
                height: area.height + 2 * halo,
            })
            .unwrap();
        let mut filtered = self.view().crop(work)?;
        filtered.gaussian_blur(filtered.view().bounds(), radius)?;
        for rect in rects {
            let local = Rect {
                x: rect.x - work.x,
                y: rect.y - work.y,
                ..rect
            };
            self.blit(filtered.view().subview(local)?, rect.x, rect.y);
        }
        Ok(())
    }

    /// Pixelate the mask on one canvas-aligned grid. Each block uses the
    /// immutable source and optional deterministic RGB jitter.
    pub fn pixelate_regions(
        &mut self,
        rects: &[Rect],
        block_size: u32,
        seed: Option<u64>,
    ) -> Result<()> {
        let bounds = self.view().bounds();
        let rects = clipped_regions(bounds, rects)?;
        let Some(area) = region_bounds(&rects) else {
            return Ok(());
        };
        let cell = block_size.clamp(2, 64) as i32;
        let (right, bottom) = area.edges().unwrap();
        let first_x = area.x / cell;
        let first_y = area.y / cell;
        let columns = ((right - 1) / cell - first_x + 1) as usize;
        let rows = ((bottom - 1) / cell - first_y + 1) as usize;
        let mut colors = vec![None; columns * rows];
        let source = self.view();
        for rect in &rects {
            let (right, bottom) = rect.edges().unwrap();
            for by in rect.y / cell..=(bottom - 1) / cell {
                for bx in rect.x / cell..=(right - 1) / cell {
                    let index = (by - first_y) as usize * columns + (bx - first_x) as usize;
                    colors[index].get_or_insert_with(|| {
                        let x = bx * cell;
                        let y = by * cell;
                        let x1 = (x + cell).min(bounds.width);
                        let y1 = (y + cell).min(bounds.height);
                        let mut sum = [0u32; 4];
                        for yy in y..y1 {
                            for pixel in source.row(yy as usize)[x as usize * 4..x1 as usize * 4]
                                .chunks_exact(4)
                            {
                                for c in 0..4 {
                                    sum[c] += u32::from(pixel[c]);
                                }
                            }
                        }
                        let mut color = mean(sum, ((x1 - x) * (y1 - y)) as usize);
                        if let Some(seed) = seed {
                            let key = seed ^ (bx as u64).rotate_left(32) ^ by as u64;
                            let mut rng = random::SeededRandom::new(mosaic_seed(key));
                            let shift = rng.next(-26, 27);
                            for channel in &mut color[..3] {
                                *channel = (i32::from(*channel) + shift + rng.next(-12, 13))
                                    .clamp(0, 255) as u8;
                            }
                        }
                        color
                    });
                }
            }
        }
        for rect in rects {
            let (right, bottom) = rect.edges().unwrap();
            for y in rect.y..bottom {
                let offset = (y / cell - first_y) as usize * columns;
                let row = self.row_mut(y as usize);
                for bx in rect.x / cell..=(right - 1) / cell {
                    let start = (bx * cell).max(rect.x) as usize * 4;
                    let end = ((bx + 1) * cell).min(right) as usize * 4;
                    let color = colors[offset + (bx - first_x) as usize].unwrap();
                    row[start..end].as_chunks_mut::<4>().0.fill(color);
                }
            }
        }
        Ok(())
    }

    pub fn erase_region(&mut self, rect: Rect) -> Result<()> {
        self.erase_regions(&[rect])
    }

    /// Reconstruct backgrounds from the original, unmasked perimeter pixels.
    pub fn erase_regions(&mut self, rects: &[Rect]) -> Result<()> {
        erase::apply(self, rects)
    }

    pub fn pixelate(&mut self, rect: Rect, cell: u32, seed: Option<i32>) -> Result<()> {
        self.pixelate_with(rect, cell, seed, Resample::Portable)
    }

    /// Select the sampling mode for the seeded mosaic.
    pub fn pixelate_with(
        &mut self,
        rect: Rect,
        cell: u32,
        seed: Option<i32>,
        mode: Resample,
    ) -> Result<()> {
        if !matches!(mode, Resample::Portable) && seed.is_none() {
            return Err(Error::InvalidInput);
        }
        if cell == 0 {
            return Err(Error::InvalidInput);
        }
        let Some(r) = self.view().bounds().intersect(rect) else {
            return Ok(());
        };
        if let Some(seed) = seed {
            if r.width < 2 || r.height < 2 {
                return Ok(());
            }
            let dimension = |size| {
                (f64::from(size) / f64::from(cell))
                    .round_ties_even()
                    .max(1.0) as u32
            };
            let (w, h) = (dimension(r.width), dimension(r.height));
            let mut small = match mode {
                Resample::Portable | Resample::PortableBicubic => {
                    self.view().subview(r)?.resize_with(w, h, mode)?
                }
                #[cfg(windows)]
                Resample::Windows(mode) => gdiplus::resize(self.view(), r, w, h, mode, true)?,
                #[cfg(not(windows))]
                Resample::Windows(_) => return Err(Error::Unsupported),
            };
            let mut rng = random::SeededRandom::new(seed);
            for pixel in small.data.chunks_exact_mut(4) {
                let shift = rng.next(-26, 27);
                let mut jitter = |channel: u8| {
                    (i32::from(channel) + shift + rng.next(-12, 13)).clamp(0, 255) as u8
                };
                pixel[2] = jitter(pixel[2]);
                pixel[1] = jitter(pixel[1]);
                pixel[0] = jitter(pixel[0]);
            }
            #[cfg(windows)]
            if matches!(mode, Resample::Windows(_)) {
                return gdiplus::paint_mosaic(self, r, &mut small);
            }
            let span = r.width as usize;
            // The nearest-neighbor source index is monotonic. Record each
            // cell's end once, then write whole runs when a new row is needed.
            let columns: Vec<_> = (0..w as usize)
                .map(|x| ((2 * (x + 1) as u64 * span as u64).div_ceil(u64::from(w)) / 2) as usize)
                .collect();
            let x0 = r.x as usize * 4;
            let x1 = x0 + r.width as usize * 4;
            let stride = self.width as usize * 4;
            let y0 = r.y as usize;
            let height = r.height as usize;
            let target = &mut self.as_bytes_mut()[y0 * stride..(y0 + height) * stride];
            let workers = workers_for(span * height * 4, height, 2 * 1024 * 1024, 4);
            let rows = height.div_ceil(workers);
            let small = small.view();
            let paint = |part: &mut [u8], top| {
                let mut previous = usize::MAX;
                let mut expanded = &[][..];
                for (index, row) in part.chunks_exact_mut(stride).enumerate() {
                    let y = top + index;
                    let sy = ((2 * y as u64 + 1) * u64::from(h) / (2 * height as u64)) as usize;
                    let dst = &mut row[x0..x1];
                    if sy == previous {
                        dst.copy_from_slice(expanded);
                        continue;
                    }
                    let (src, _) = small.row(sy).as_chunks::<4>();
                    let (pixels, _) = dst.as_chunks_mut::<4>();
                    let mut start = 0;
                    for (&pixel, &end) in src.iter().zip(&columns) {
                        pixels[start..end].fill(pixel);
                        start = end;
                    }
                    expanded = dst;
                    previous = sy;
                }
            };
            winshot_kernels::run_stripes(target, rows * stride, &|stripe, index| {
                paint(stripe, index * rows);
            });
            return Ok(());
        }
        let cell = i32::try_from(cell).unwrap_or(i32::MAX);
        let (right, bottom) = r.edges().ok_or(Error::InvalidInput)?;
        let mut y = r.y;
        while y < bottom {
            let y1 = y.saturating_add(cell).min(bottom);
            let mut x = r.x;
            while x < right {
                let x1 = x.saturating_add(cell).min(right);
                let pixel = average(self.view(), x, y, x1, y1);
                self.fill(
                    Rect {
                        x,
                        y,
                        width: x1 - x,
                        height: y1 - y,
                    },
                    pixel,
                );
                x = x1;
            }
            y = y1;
        }
        Ok(())
    }
}

fn clipped_regions(bounds: Rect, rects: &[Rect]) -> Result<Vec<Rect>> {
    let mut clipped = Vec::new();
    for &rect in rects {
        rect.edges().ok_or(Error::InvalidInput)?;
        clipped.extend(bounds.intersect(rect));
    }
    // A stable spatial order also makes erase's choice in overlaps independent
    // of the order in which OCR or the caller supplied the rectangles.
    clipped.sort_unstable_by_key(|r| (r.y, r.x, -r.height, -r.width));
    clipped.dedup();
    Ok(clipped)
}

fn region_bounds(rects: &[Rect]) -> Option<Rect> {
    let x = rects.iter().map(|r| r.x).min()?;
    let y = rects.iter().map(|r| r.y).min()?;
    let right = rects.iter().map(|r| r.x + r.width).max()?;
    let bottom = rects.iter().map(|r| r.y + r.height).max()?;
    Some(Rect {
        x,
        y,
        width: right - x,
        height: bottom - y,
    })
}

// Mix the full 64-bit seed and block coordinates before using the legacy RNG.
fn mosaic_seed(key: u64) -> i32 {
    let mixed = (key ^ (key >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    let mixed = (mixed ^ (mixed >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    (mixed ^ (mixed >> 31)) as i32
}

fn workers_for(bytes: usize, rows: usize, stripe_bytes: usize, max_workers: usize) -> usize {
    use std::sync::OnceLock;
    static AVAILABLE: OnceLock<usize> = OnceLock::new();
    let available =
        *AVAILABLE.get_or_init(|| std::thread::available_parallelism().map_or(1, usize::from));
    (bytes / stripe_bytes)
        .clamp(1, available.min(max_workers))
        .min(rows)
}

fn average(view: View<'_>, x: i32, y: i32, right: i32, bottom: i32) -> [u8; 4] {
    let mut sum = [0u64; 3];
    for yy in y..bottom {
        for pixel in view.row(yy as usize)[x as usize * 4..right as usize * 4].chunks_exact(4) {
            for c in 0..3 {
                sum[c] += u64::from(pixel[c]);
            }
        }
    }
    let n = (right - x) as u64 * (bottom - y) as u64;
    [
        (sum[0] / n) as u8,
        (sum[1] / n) as u8,
        (sum[2] / n) as u8,
        255,
    ]
}

fn blur_line(
    length: usize,
    radius: usize,
    read: impl Fn(usize) -> [u8; 4],
    mut write: impl FnMut(usize, [u8; 4]),
) {
    let mut left = 0;
    let mut right = 0;
    let mut sum = [0u32; 4];
    for pos in 0..length {
        let end = pos.saturating_add(radius).min(length - 1);
        while right <= end {
            let pixel = read(right);
            for c in 0..4 {
                sum[c] += u32::from(pixel[c]);
            }
            right += 1;
        }
        while left < pos.saturating_sub(radius) {
            let pixel = read(left);
            for c in 0..4 {
                sum[c] -= u32::from(pixel[c]);
            }
            left += 1;
        }
        write(pos, mean(sum, right - left));
    }
}

fn mean(sum: [u32; 4], length: usize) -> [u8; 4] {
    let n = length as u32;
    if n <= 256 {
        let scale = (1u32 << 24).div_ceil(n);
        sum.map(|v| ((v * scale) >> 24) as u8)
    } else {
        sum.map(|v| (v / n) as u8)
    }
}

pub fn encode_png(view: View<'_>) -> Result<Vec<u8>> {
    let mut bytes = Vec::new();
    write_png(view, &mut bytes)?;
    Ok(bytes)
}

pub(crate) fn write_png(view: View<'_>, output: &mut dyn std::io::Write) -> Result<()> {
    let mut rows = (0..view.height).map(|y| view.row(y));
    winshot_kernels::write_png(view.width, view.height, &mut rows, output)
        .map_err(|_| Error::InvalidData)
}

pub fn decode_png(bytes: &[u8]) -> Result<Image> {
    if let Some(dimensions) = bytes.get(16..24) {
        let width = u32::from_be_bytes(dimensions[..4].try_into().unwrap());
        let height = u32::from_be_bytes(dimensions[4..].try_into().unwrap());
        if image_len(width, height).is_ok() {
            if let Some(data) =
                winshot_kernels::read_project_png(bytes, width as usize, height as usize)
            {
                return Image::from_bgra(width, height, data);
            }
        }
    }
    decode_other_png(bytes)
}

#[cold]
fn decode_other_png(bytes: &[u8]) -> Result<Image> {
    let mut decoder = png::Decoder::new(std::io::Cursor::new(bytes));
    decoder.set_transformations(png::Transformations::normalize_to_color8());
    decoder.ignore_checksums(false);
    let mut reader = decoder.read_info().map_err(|_| Error::InvalidData)?;
    let (width, height) = (reader.info().width, reader.info().height);
    image_len(width, height)?;
    let mut data = vec![0; reader.output_buffer_size().ok_or(Error::Limit)?];
    let info = reader
        .next_frame(&mut data)
        .map_err(|_| Error::InvalidData)?;
    if (info.width, info.height) != (width, height) {
        return Err(Error::Unsupported);
    }
    if info.color_type == png::ColorType::Rgba {
        data.truncate(info.buffer_size());
        winshot_kernels::swap_red_blue_in_place(&mut data);
        return Image::from_bgra(width, height, data);
    }
    let mut output = Image::new(width, height)?;
    for (from, to) in data[..info.buffer_size()]
        .chunks_exact(info.color_type.samples())
        .zip(output.data.chunks_exact_mut(4))
    {
        let pixel = match from {
            [r, g, b] => [*b, *g, *r, 255],
            [v, a] => [*v, *v, *v, *a],
            [v] => [*v, *v, *v, 255],
            _ => return Err(Error::InvalidData),
        };
        to.copy_from_slice(&pixel);
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn project_png_fast_path_matches_general_decoder() {
        let (width, height) = (517, 173);
        let mut image = Image::new(width, height).unwrap();
        for y in 0..height as usize {
            // Incompressible rows test split IDAT chunks and widths with SIMD
            // tails. The repeated rows exercise PNG Up and transparent BGRA.
            let group = y as u32 / 2;
            for (x, pixel) in image
                .row_mut(y)
                .as_chunks_mut::<4>()
                .0
                .iter_mut()
                .enumerate()
            {
                let seed = group * width + x as u32;
                let mixed = seed.wrapping_mul(0x9e3779b9).rotate_left(seed % 31);
                *pixel = mixed.to_le_bytes();
            }
        }
        let encoded = encode_png(image.view()).unwrap();
        assert!(encoded.len() > 65_536);
        let decoded = winshot_kernels::read_project_png(&encoded, width as usize, height as usize);
        assert_eq!(decoded.as_deref(), Some(image.data.as_slice()));
        assert_eq!(decode_other_png(&encoded).unwrap(), image);
    }

    #[test]
    fn project_png_up_filter_handles_nonzero_overlapping_rows() {
        let (width, height) = (19, 41);
        let rgba: Vec<_> = (0..width * height * 4)
            .map(|i| (i * 137 + i / 7) as u8)
            .collect();
        let mut encoded = Vec::new();
        {
            let mut encoder = png::Encoder::new(&mut encoded, width, height);
            encoder.set_color(png::ColorType::Rgba);
            encoder.set_filter(png::Filter::Up);
            encoder
                .write_header()
                .unwrap()
                .write_image_data(&rgba)
                .unwrap();
        }
        let expected = decode_other_png(&encoded).unwrap();
        let decoded = winshot_kernels::read_project_png(&encoded, width as usize, height as usize);
        assert_eq!(decoded.as_deref(), Some(expected.data.as_slice()));
    }

    #[test]
    fn png_rejects_wrong_adler_even_with_valid_chunk_crc() {
        let image = Image::from_bgra(2, 1, vec![33; 8]).unwrap();
        let mut png = encode_png(image.view()).unwrap();
        assert_eq!(&png[37..41], b"IDAT");
        let size = u32::from_be_bytes(png[33..37].try_into().unwrap()) as usize;
        let end = 41 + size;
        png[end - 1] ^= 1;
        let crc = crc32fast::hash(&png[37..end]);
        png[end..end + 4].copy_from_slice(&crc.to_be_bytes());
        assert_eq!(decode_png(&png), Err(Error::InvalidData));
    }

    #[test]
    fn seeded_mosaic_matches_per_pixel_reference_on_clipped_strided_regions() {
        let bytes: Vec<_> = (0..53 * 41 * 4)
            .map(|i| ((i * 8191 + i / 13) & 255) as u8)
            .collect();
        let source = Image::from_bgra(53, 41, bytes).unwrap();
        let requested = Rect {
            x: 9,
            y: -3,
            width: 58,
            height: 37,
        };
        let rect = source.view().bounds().intersect(requested).unwrap();
        for cell in [1, 2, 7, 14, 30] {
            let (w, h) = (rect.width as usize, rect.height as usize);
            let dimension =
                |n: usize| (n as f64 / f64::from(cell)).round_ties_even().max(1.0) as u32;
            let (sw, sh) = (dimension(w), dimension(h));
            let crop = source.view().crop(rect).unwrap();
            let mut small = crop.view().resize(sw, sh).unwrap();
            let mut rng = random::SeededRandom::new(-47);
            for pixel in small.as_bytes_mut().chunks_exact_mut(4) {
                let shift = rng.next(-26, 27);
                for channel in [2, 1, 0] {
                    pixel[channel] =
                        (i32::from(pixel[channel]) + shift + rng.next(-12, 13)).clamp(0, 255) as u8;
                }
            }
            let mut expected = source.clone();
            for y in 0..h {
                for x in 0..w {
                    let sx = (2 * x + 1) * sw as usize / (2 * w);
                    let sy = (2 * y + 1) * sh as usize / (2 * h);
                    expected.set(
                        x + rect.x as usize,
                        y + rect.y as usize,
                        small.view().pixel(sx, sy),
                    );
                }
            }
            let mut actual = source.clone();
            actual.pixelate(requested, cell, Some(-47)).unwrap();
            assert_eq!(actual, expected, "mosaic cell {cell}");
        }
    }
}
