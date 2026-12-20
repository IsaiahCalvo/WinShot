use super::{Image, View, decode_png, decode_webp, encode_png, encode_webp};
use crate::Result;

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum ImageFormat {
    #[default]
    Png,
    WebP,
    Jpeg,
    Automatic,
}

impl ImageFormat {
    pub fn from_setting(value: &str) -> Self {
        match value.to_ascii_lowercase().as_str() {
            "webp" => Self::WebP,
            "jpg" | "jpeg" => Self::Jpeg,
            "auto" => Self::Automatic,
            _ => Self::Png,
        }
    }

    pub fn resolve(self, view: View<'_>) -> Self {
        if self != Self::Automatic {
            return self;
        }
        let pixels = view.width() * view.height();
        let step = ((pixels as f64 / 10_000.0).sqrt().ceil() as usize).max(1);
        let mut bins = [false; 32_768];
        let mut sampled = 0;
        let mut distinct = 0;
        for y in 0..view.height() {
            let pixels = view.row(y).as_chunks::<4>().0;
            if pixels.iter().any(|p| p[3] != 255) {
                return Self::Png;
            }
            if y % step == 0 {
                for &[b, g, r, _] in pixels.iter().step_by(step) {
                    let bucket = (usize::from(r >> 3) << 10)
                        | (usize::from(g >> 3) << 5)
                        | usize::from(b >> 3);
                    distinct += usize::from(!std::mem::replace(&mut bins[bucket], true));
                    sampled += 1;
                }
            }
        }
        if distinct * 100 >= 18 * sampled {
            Self::Jpeg
        } else {
            Self::Png
        }
    }

    /// Alpha is preserved by PNG and WebP. JPEG composites onto the supplied
    /// RGB background before handing opaque pixels to the platform codec.
    pub fn encode(self, view: View<'_>, background: [u8; 3]) -> Result<Vec<u8>> {
        match self.resolve(view) {
            Self::Png => encode_png(view),
            Self::WebP => encode_webp(view),
            Self::Jpeg => encode_jpeg(view, background),
            Self::Automatic => unreachable!(),
        }
    }
}

#[cfg(any(windows, target_os = "macos"))]
fn encode_jpeg(view: View<'_>, [r, g, b]: [u8; 3]) -> Result<Vec<u8>> {
    let mut image = view.crop(view.bounds())?;
    for pixel in image.data.chunks_exact_mut(4) {
        let a = u16::from(pixel[3]);
        for (channel, background) in pixel[..3].iter_mut().zip([b, g, r]) {
            *channel =
                ((u16::from(*channel) * a + u16::from(background) * (255 - a) + 127) / 255) as u8;
        }
        pixel[3] = 255;
    }
    #[cfg(windows)]
    return super::gdiplus::encode_jpeg(image);
    #[cfg(target_os = "macos")]
    super::imageio::encode_jpeg(image)
}

#[cfg(not(any(windows, target_os = "macos")))]
fn encode_jpeg(_: View<'_>, _: [u8; 3]) -> Result<Vec<u8>> {
    Err(crate::Error::Unsupported)
}

pub fn decode_image(bytes: &[u8]) -> Result<Image> {
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        decode_png(bytes)
    } else if bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP") {
        decode_webp(bytes)
    } else if bytes.starts_with(b"\xff\xd8") {
        #[cfg(windows)]
        return super::gdiplus::decode_jpeg(bytes);
        #[cfg(target_os = "macos")]
        return super::imageio::decode_jpeg(bytes);
        #[cfg(not(any(windows, target_os = "macos")))]
        return Err(crate::Error::Unsupported);
    } else {
        Err(crate::Error::InvalidData)
    }
}
