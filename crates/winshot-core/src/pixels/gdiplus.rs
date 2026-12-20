use super::{Image, View, image_len};
use crate::{Error, Result};
use std::{
    ffi::c_void,
    marker::PhantomData,
    ptr::{null, null_mut},
};

#[derive(Clone, Copy, Debug)]
pub enum WindowsResample {
    HighQualityBilinear,
    HighQualityBicubic,
}

const ARGB32: i32 = 0x26200a;

#[repr(C)]
struct Startup {
    version: u32,
    debug: *const c_void,
    suppress_background_thread: i32,
    suppress_external_codecs: i32,
}

#[repr(C)]
struct BitmapData {
    width: u32,
    height: u32,
    stride: i32,
    format: i32,
    scan: *const u8,
    reserved: usize,
}

#[link(name = "gdiplus")]
unsafe extern "system" {
    fn GdiplusStartup(token: *mut usize, input: *const Startup, output: *mut c_void) -> i32;
    fn GdiplusShutdown(token: usize);
    fn GdipCreateBitmapFromScan0(
        w: i32,
        h: i32,
        stride: i32,
        format: i32,
        scan: *mut u8,
        bitmap: *mut *mut c_void,
    ) -> i32;
    fn GdipDisposeImage(image: *mut c_void) -> i32;
    fn GdipGetImageGraphicsContext(image: *mut c_void, graphics: *mut *mut c_void) -> i32;
    fn GdipDeleteGraphics(graphics: *mut c_void) -> i32;
    fn GdipSetInterpolationMode(graphics: *mut c_void, mode: i32) -> i32;
    fn GdipSetPixelOffsetMode(graphics: *mut c_void, mode: i32) -> i32;
    fn GdipSetSmoothingMode(graphics: *mut c_void, mode: i32) -> i32;
    fn GdipSetCompositingMode(graphics: *mut c_void, mode: i32) -> i32;
    fn GdipDrawImageRectRectI(
        graphics: *mut c_void,
        source: *mut c_void,
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        sx: i32,
        sy: i32,
        sw: i32,
        sh: i32,
        unit: i32,
        attributes: *const c_void,
        callback: *const c_void,
        data: *const c_void,
    ) -> i32;
    fn GdipBitmapLockBits(
        bitmap: *mut c_void,
        rect: *const [i32; 4],
        flags: u32,
        format: i32,
        data: *mut BitmapData,
    ) -> i32;
    fn GdipBitmapUnlockBits(bitmap: *mut c_void, data: *mut BitmapData) -> i32;
}

fn check(status: i32) -> Result<()> {
    match status {
        0 => Ok(()),
        3 => Err(Error::Limit),
        _ => Err(Error::InvalidData),
    }
}

struct Runtime(usize);
impl Drop for Runtime {
    fn drop(&mut self) {
        // The startup token outlives every object created for this operation.
        unsafe { GdiplusShutdown(self.0) };
    }
}

struct Bitmap<'a>(*mut c_void, PhantomData<&'a mut [u8]>);
impl<'a> Bitmap<'a> {
    fn new(w: i32, h: i32, storage: Option<&'a mut [u8]>) -> Result<Self> {
        let mut image = null_mut();
        let (stride, scan) = storage.map_or((0, null_mut()), |bytes| (w * 4, bytes.as_mut_ptr()));
        // A supplied buffer is exactly w*h*4 bytes and stays exclusively borrowed
        // until the bitmap is disposed. A null scan requests GDI+-owned storage.
        check(unsafe { GdipCreateBitmapFromScan0(w, h, stride, ARGB32, scan, &mut image) })?;
        Ok(Self(image, PhantomData))
    }
}
impl Drop for Bitmap<'_> {
    fn drop(&mut self) {
        // The handle came from a successful GdipCreateBitmapFromScan0 call.
        unsafe { GdipDisposeImage(self.0) };
    }
}

struct Graphics<'a>(*mut c_void, PhantomData<&'a mut c_void>);
impl<'a> Graphics<'a> {
    fn new(bitmap: &'a mut Bitmap<'_>) -> Result<Self> {
        let mut graphics = null_mut();
        // Keep an exclusive borrow of the destination until graphics is disposed.
        check(unsafe { GdipGetImageGraphicsContext(bitmap.0, &mut graphics) })?;
        Ok(Self(graphics, PhantomData))
    }
}
impl Drop for Graphics<'_> {
    fn drop(&mut self) {
        // The handle came from a successful GdipGetImageGraphicsContext call.
        unsafe { GdipDeleteGraphics(self.0) };
    }
}

pub(super) fn resize(
    view: View<'_>,
    width: u32,
    height: u32,
    mode: WindowsResample,
) -> Result<Image> {
    let bytes = image_len(width, height)?;
    let (w, h) = (width as i32, height as i32);
    let (sw, sh) = (view.width() as i32, view.height() as i32);
    let mut source_bytes = view.crop(view.bounds())?.into_bytes();
    let mut token = 0;
    let options = Startup {
        version: 1,
        debug: null(),
        suppress_background_thread: 0,
        suppress_external_codecs: 1,
    };
    // The startup input uses the flat GDI+ ABI and stays live until startup returns.
    check(unsafe { GdiplusStartup(&mut token, &options, null_mut()) })?;
    let _runtime = Runtime(token);
    let source = Bitmap::new(sw, sh, Some(&mut source_bytes))?;
    let mut destination = Bitmap::new(w, h, None)?;
    {
        let graphics = Graphics::new(&mut destination)?;
        let interpolation = match mode {
            WindowsResample::HighQualityBilinear => 6,
            WindowsResample::HighQualityBicubic => 7,
        };
        // All handles and rectangles stay valid throughout the synchronous draw.
        unsafe {
            check(GdipSetInterpolationMode(graphics.0, interpolation))?;
            check(GdipSetPixelOffsetMode(graphics.0, 4))?; // Half
            check(GdipSetSmoothingMode(graphics.0, 2))?; // HighQuality
            check(GdipSetCompositingMode(graphics.0, 1))?; // SourceCopy
            check(GdipDrawImageRectRectI(
                graphics.0,
                source.0,
                0,
                0,
                w,
                h,
                0,
                0,
                sw,
                sh,
                2,
                null(),
                null(),
                null(),
            ))?;
        }
    }
    let mut output = Vec::with_capacity(bytes);
    let mut data = BitmapData {
        width: 0,
        height: 0,
        stride: 0,
        format: 0,
        scan: null(),
        reserved: 0,
    };
    // Lock the whole image for reading and copy each row before unlocking.
    unsafe {
        check(GdipBitmapLockBits(
            destination.0,
            &[0, 0, w, h],
            1,
            ARGB32,
            &mut data,
        ))?;
        if data.scan.is_null() || data.stride.unsigned_abs() < width * 4 {
            GdipBitmapUnlockBits(destination.0, &mut data);
            return Err(Error::InvalidData);
        }
        for y in 0..h {
            let row = data.scan.offset(y as isize * data.stride as isize);
            output.extend_from_slice(std::slice::from_raw_parts(row, width as usize * 4));
        }
        check(GdipBitmapUnlockBits(destination.0, &mut data))?;
    }
    Image::from_bgra(width, height, output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_resize_matches_system_drawing_pixels() {
        let unhex = |text: &str| -> Vec<u8> {
            text.as_bytes()
                .chunks_exact(2)
                .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
                .collect()
        };
        let source = Image::from_bgra(
            3,
            2,
            unhex("1020D0FFE040807F00E0FF0040D010FF503090FF80802040"),
        )
        .unwrap();
        use WindowsResample::*;
        // System.Drawing Graphics.DrawImage reference, Format32bppArgb,
        // SourceCopy, Half pixel offset, and HighQuality smoothing.
        for (w, h, mode, hex) in [
            (
                5,
                4,
                HighQualityBilinear,
                "1827C487452DB592A538925ED7418227AA2A5506225297B7464B92D28540889798437A4B8C663F1434974BB9467561E761457FC26E44756F766937293EBE1F8B468A47B551487CA25C457163756F3427",
            ),
            (
                5,
                4,
                HighQualityBicubic,
                "0A14DD984720C2ACCA3C8E5DFE584E1A000000001B5299E24C50A1FF8D3C89B8A13D704F917F120E309E46E1538B76FF623F83F071337D808A830E2342E001964FA74AC04D4180C05D3181728A830E23",
            ),
            (2, 1, HighQualityBilinear, "436278967B4A773E"),
            (2, 1, HighQualityBicubic, "456179C5863E754A"),
        ] {
            let result = source.view().resize_windows(w, h, mode).unwrap();
            assert_eq!(result.into_bytes(), unhex(hex), "{w}x{h} {mode:?}");
        }
    }
}
