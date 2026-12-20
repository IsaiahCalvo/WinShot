use super::{Image, Point, Project, render};
use crate::{Error, Result, geometry::Rect};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Fit {
    Actual,
    Page,
    Width,
    Height,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Viewport {
    scale: f64,
    origin: Point,
}

impl Viewport {
    pub fn fit(page: Rect, window: Point, fit: Fit) -> Result<Self> {
        page.edges().ok_or(Error::InvalidInput)?;
        if !window.into_iter().all(|n| n.is_finite() && n > 0.0) {
            return Err(Error::InvalidInput);
        }
        let width = window[0] / f64::from(page.width);
        let height = window[1] / f64::from(page.height);
        let scale = match fit {
            Fit::Actual => 1.0,
            Fit::Page => width.min(height),
            Fit::Width => width,
            Fit::Height => height,
        };
        Ok(Self {
            scale,
            origin: [
                (window[0] - f64::from(page.width) * scale) / 2.0 - f64::from(page.x) * scale,
                (window[1] - f64::from(page.height) * scale) / 2.0 - f64::from(page.y) * scale,
            ],
        })
    }

    pub fn scale(self) -> f64 {
        self.scale
    }

    pub fn to_screen(self, [x, y]: Point) -> Point {
        [
            self.origin[0] + x * self.scale,
            self.origin[1] + y * self.scale,
        ]
    }

    pub fn to_page(self, [x, y]: Point) -> Point {
        [
            (x - self.origin[0]) / self.scale,
            (y - self.origin[1]) / self.scale,
        ]
    }

    pub fn zoom_at(&mut self, anchor: Point, scale: f64) -> Result<()> {
        if !scale.is_finite()
            || !(0.01..=128.0).contains(&scale)
            || !anchor.into_iter().all(f64::is_finite)
        {
            return Err(Error::InvalidInput);
        }
        let [x, y] = self.to_page(anchor);
        self.scale = scale;
        self.origin = [anchor[0] - x * scale, anchor[1] - y * scale];
        Ok(())
    }

    pub fn pan(&mut self, delta: Point) -> Result<()> {
        let origin = [self.origin[0] + delta[0], self.origin[1] + delta[1]];
        if !origin.into_iter().all(f64::is_finite) {
            return Err(Error::InvalidInput);
        }
        self.origin = origin;
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Handle {
    pub center: Point,
    pub radius: f64,
}

impl Handle {
    pub fn hit(self, [x, y]: Point) -> bool {
        (x - self.center[0]).abs() <= self.radius && (y - self.center[1]).abs() <= self.radius
    }
}

/// Eight resize targets and one rotation target in screen coordinates.
pub fn selection_handles(view: Viewport, [x, y, w, h]: [f64; 4], window: Point) -> [Handle; 9] {
    let [l, t] = view.to_screen([x, y]);
    let [r, b] = view.to_screen([x + w, y + h]);
    let [cx, cy] = [(l + r) / 2.0, (t + b) / 2.0];
    let rotation = if t >= 29.0 {
        [cx, t - 24.0]
    } else if b + 29.0 <= window[1] {
        [cx, b + 24.0]
    } else if r + 29.0 <= window[0] {
        [r + 24.0, cy]
    } else {
        [
            (l - 24.0).max(5.0),
            cy.clamp(5.0, window[1].max(10.0) - 5.0),
        ]
    };
    [
        [l, t],
        [cx, t],
        [r, t],
        [r, cy],
        [r, b],
        [cx, b],
        [l, b],
        [l, cy],
        rotation,
    ]
    .map(|center| Handle {
        center,
        radius: 5.0,
    })
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Snap {
    pub delta: Point,
    pub guides: [Option<f64>; 2],
}

/// Snap left/top, center, or right/bottom to the nearest corresponding axis line.
pub fn snap_bounds(rect: [f64; 4], targets: &[[f64; 4]], tolerance: Option<f64>) -> Snap {
    let mut snap = Snap {
        delta: [0.0; 2],
        guides: [None; 2],
    };
    let Some(tolerance) = tolerance.filter(|t| t.is_finite() && *t >= 0.0) else {
        return snap;
    };
    for axis in 0..2 {
        let mut distance = f64::INFINITY;
        for target in targets {
            for candidate in [0.0, 0.5, 1.0] {
                let moving = rect[axis] + rect[axis + 2] * candidate;
                for alignment in [0.0, 0.5, 1.0] {
                    let guide = target[axis] + target[axis + 2] * alignment;
                    let shift = guide - moving;
                    if shift.abs() <= tolerance && shift.abs() < distance {
                        distance = shift.abs();
                        snap.delta[axis] = shift;
                        snap.guides[axis] = Some(guide);
                    }
                }
            }
        }
    }
    snap
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub enum BackdropFill {
    Solid([u8; 4]),
    Gradient { top: [u8; 4], bottom: [u8; 4] },
    Wallpaper { image: usize },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct Backdrop {
    pub fill: BackdropFill,
    pub padding: u32,
    pub inset: u32,
    pub frame: [u8; 4],
    pub shadow_radius: u32,
}

impl Project {
    pub fn set_backdrop(&mut self, backdrop: Backdrop) -> Result<()> {
        self.backdrop_size(backdrop, self.source.view().bounds())?;
        self.schema.extra.insert(
            "backdrop".into(),
            serde_json::to_value(backdrop).map_err(|_| Error::InvalidData)?,
        );
        Ok(())
    }

    pub fn backdrop(&self) -> Result<Option<Backdrop>> {
        self.schema
            .extra
            .get("backdrop")
            .map(|value| serde_json::from_value(value.clone()).map_err(|_| Error::InvalidData))
            .transpose()
    }

    fn backdrop_size(&self, backdrop: Backdrop, page: Rect) -> Result<(u32, u32, u32)> {
        if let BackdropFill::Wallpaper { image } = backdrop.fill {
            self.images.get(image).ok_or(Error::InvalidData)?;
        }
        let offset = backdrop
            .padding
            .checked_add(backdrop.inset)
            .ok_or(Error::Limit)?;
        let border = offset.checked_mul(2).ok_or(Error::Limit)?;
        let width = (page.width as u32)
            .checked_add(border)
            .ok_or(Error::Limit)?;
        let height = (page.height as u32)
            .checked_add(border)
            .ok_or(Error::Limit)?;
        if u64::from(width) * u64::from(height) > (crate::pixels::IMAGE_BUDGET / 4) as u64 {
            return Err(Error::Limit);
        }
        Ok((width, height, offset))
    }

    pub fn compose_backdrop(&self, backdrop: Backdrop, expand: bool) -> Result<Image> {
        let page = self.flatten(expand)?;
        let source = page.view();
        let (width, height, offset) = self.backdrop_size(backdrop, source.bounds())?;
        let mut output = Image::new(width, height)?;
        let wallpaper = match backdrop.fill {
            BackdropFill::Wallpaper { image } => Some(self.images[image].view()),
            _ => None,
        };
        let start = backdrop.padding;
        let right = width - start;
        let bottom = height - start;
        for y in 0..height {
            let row = match backdrop.fill {
                BackdropFill::Solid(color) => color,
                BackdropFill::Gradient { top, bottom } => {
                    let d = height.saturating_sub(1).max(1);
                    std::array::from_fn(|i| {
                        ((u64::from(top[i]) * u64::from(d - y.min(d))
                            + u64::from(bottom[i]) * u64::from(y)
                            + u64::from(d / 2))
                            / u64::from(d)) as u8
                    })
                }
                BackdropFill::Wallpaper { .. } => [0; 4],
            };
            for x in 0..width {
                let pixel = wallpaper.map_or(row, |wallpaper| {
                    wallpaper.pixel(
                        (x as usize * wallpaper.width() / width as usize)
                            .min(wallpaper.width() - 1),
                        (y as usize * wallpaper.height() / height as usize)
                            .min(wallpaper.height() - 1),
                    )
                });
                output.set(x as usize, y as usize, pixel);
                let dx = start.saturating_sub(x).max(x.saturating_sub(right - 1));
                let dy = start.saturating_sub(y).max(y.saturating_sub(bottom - 1));
                let distance = f64::from(dx).hypot(f64::from(dy));
                let radius = f64::from(backdrop.shadow_radius);
                if distance > 0.0 && distance < radius {
                    let alpha = (100.0 * (1.0 - distance / radius).powi(2)).round() as u8;
                    render::blend(&mut output, x as i32, y as i32, [0, 0, 0, alpha]);
                }
                if dx == 0 && dy == 0 {
                    render::blend(&mut output, x as i32, y as i32, backdrop.frame);
                }
            }
        }
        for y in 0..source.height() {
            for x in 0..source.width() {
                render::blend(
                    &mut output,
                    x as i32 + offset as i32,
                    y as i32 + offset as i32,
                    source.pixel(x, y),
                );
            }
        }
        Ok(output)
    }
}
