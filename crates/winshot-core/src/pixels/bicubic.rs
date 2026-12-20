use super::{Image, Result, View};

const TILE: usize = 256;
const CACHE_ROWS: usize = 8;
type Sample = [f64; 4];

struct Filter {
    center: f64,
    scale: f64,
    first: isize,
    last: isize,
    length: usize,
    cached: [f64; 8],
}

impl Filter {
    fn new(pixel: usize, source: usize, target: usize) -> Self {
        let ratio = source as f64 / target as f64;
        let center = (pixel as f64 + 0.5) * ratio - 0.5;
        let scale = ratio.max(1.0);
        let first = (center - 2.0 * scale).ceil() as isize;
        let last = (center + 2.0 * scale).floor() as isize;
        let mut filter = Self {
            center,
            scale,
            first,
            last,
            length: source,
            cached: [0.0; 8],
        };
        if last - first < filter.cached.len() as isize {
            for tap in first..=last {
                filter.cached[(tap - first) as usize] = filter.weight(tap);
            }
        }
        filter
    }

    fn weight(&self, tap: isize) -> f64 {
        let x = ((tap as f64 - self.center) / self.scale).abs();
        if x < 1.0 {
            ((1.5 * x - 2.5) * x) * x + 1.0
        } else if x < 2.0 {
            ((-0.5 * x + 2.5) * x - 4.0) * x + 2.0
        } else {
            0.0
        }
    }

    fn taps(&self) -> impl Iterator<Item = (usize, f64)> + '_ {
        let cached = self.last - self.first < self.cached.len() as isize;
        (self.first..=self.last).map(move |tap| {
            let index = tap.clamp(0, self.length as isize - 1) as usize;
            let weight = if cached {
                self.cached[(tap - self.first) as usize]
            } else {
                self.weight(tap)
            };
            (index, weight)
        })
    }
}

fn horizontal(source: &[[u8; 4]], filters: &[Filter], output: &mut [Sample]) {
    for (filter, sample) in filters.iter().zip(output) {
        let mut sum = [0.0; 4];
        let mut total = 0.0;
        for (x, weight) in filter.taps() {
            let [b, g, r, a] = source[x].map(f64::from);
            let alpha = a * weight;
            sum[0] += b * alpha;
            sum[1] += g * alpha;
            sum[2] += r * alpha;
            sum[3] += alpha;
            total += weight;
        }
        *sample = sum.map(|v| v / total);
    }
}

pub(super) fn resize(source: View<'_>, width: u32, height: u32) -> Result<Image> {
    let mut image = Image::new(width, height)?;
    let mut cache = vec![[0.0; 4]; CACHE_ROWS * TILE];
    let mut accumulated = [[0.0; 4]; TILE];
    for left in (0..width as usize).step_by(TILE) {
        let right = (left + TILE).min(width as usize);
        let columns: Vec<_> = (left..right)
            .map(|x| Filter::new(x, source.width(), width as usize))
            .collect();
        let mut cached_rows = [usize::MAX; CACHE_ROWS];
        for y in 0..height as usize {
            let vertical = Filter::new(y, source.height(), height as usize);
            let summed = &mut accumulated[..columns.len()];
            summed.fill([0.0; 4]);
            let mut total = 0.0;
            for (sy, weight) in vertical.taps().filter(|&(_, weight)| weight != 0.0) {
                let slot = sy % CACHE_ROWS;
                let row = &mut cache[slot * TILE..][..columns.len()];
                if cached_rows[slot] != sy {
                    horizontal(source.row(sy).as_chunks::<4>().0, &columns, row);
                    cached_rows[slot] = sy;
                }
                for (sum, pixel) in summed.iter_mut().zip(row) {
                    for channel in 0..4 {
                        sum[channel] += pixel[channel] * weight;
                    }
                }
                total += weight;
            }
            let pixels = image.row_mut(y).as_chunks_mut::<4>().0;
            for (out, &[b, g, r, a]) in pixels[left..right].iter_mut().zip(summed.iter()) {
                let alpha = (a / total).round() as u8;
                if alpha > 0 {
                    *out = [
                        (b / a).round() as u8,
                        (g / a).round() as u8,
                        (r / a).round() as u8,
                        alpha,
                    ];
                }
            }
        }
    }
    Ok(image)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn gray(values: &[u8]) -> Image {
        let pixels = values.iter().flat_map(|&v| [v, v, v, 255]).collect();
        Image::from_bgra(values.len() as u32, 1, pixels).unwrap()
    }

    #[test]
    fn upscale_samples_pixel_centers() {
        let source = gray(&[0, 255]);
        assert_eq!(
            resize(source.view(), 4, 1).unwrap(),
            gray(&[0, 52, 203, 255])
        );
    }

    #[test]
    fn downscale_filters_high_frequencies() {
        let source = gray(&[0, 255, 0, 255, 0, 255, 0, 255]);
        assert_eq!(resize(source.view(), 2, 1).unwrap(), gray(&[106, 149]));
    }

    #[test]
    fn filters_premultiplied_alpha_and_zeros_invisible_pixels() {
        let source = Image::from_bgra(2, 1, vec![255, 0, 0, 0, 0, 0, 255, 255]).unwrap();
        let actual = resize(source.view(), 4, 1).unwrap();
        assert_eq!(
            actual.data,
            &[0, 0, 0, 0, 0, 0, 255, 52, 0, 0, 255, 203, 0, 0, 255, 255],
        );
    }

    #[test]
    fn handles_both_axes_and_strided_input() {
        let source = Image::from_bgra(
            3,
            2,
            vec![
                0, 0, 0, 255, 255, 255, 255, 255, 9, 9, 9, 9, 255, 255, 255, 255, 255, 255, 255,
                255, 9, 9, 9, 9,
            ],
        )
        .unwrap();
        let clipped = source
            .view()
            .subview(super::super::Rect {
                x: 0,
                y: 0,
                width: 2,
                height: 2,
            })
            .unwrap();
        let actual = resize(clipped, 4, 4).unwrap();
        assert_eq!(actual.view().pixel(1, 1), [93, 93, 93, 255]);
        assert_eq!(actual.view().pixel(2, 2), [244, 244, 244, 255]);
    }

    #[test]
    fn constant_color_survives_reduction_and_tile_boundary() {
        let mut source = Image::new(2, 20).unwrap();
        source.fill(source.view().bounds(), [17, 91, 250, 127]);
        let actual = resize(source.view(), 257, 2).unwrap();
        assert!(
            actual
                .data
                .as_chunks::<4>()
                .0
                .iter()
                .all(|p| *p == [17, 91, 250, 127])
        );
    }
}
