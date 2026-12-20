use super::{Image, View, WindowsResample, image_len};
use crate::geometry::Rect;
use crate::{Error, Result};
use std::{
    ffi::c_void,
    marker::PhantomData,
    ptr::{null, null_mut},
};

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

fn runtime() -> Result<Runtime> {
    let mut token = 0;
    let options = Startup {
        version: 1,
        debug: null(),
        suppress_background_thread: 0,
        suppress_external_codecs: 1,
    };
    // The startup input uses the flat GDI+ ABI and stays live until startup returns.
    check(unsafe { GdiplusStartup(&mut token, &options, null_mut()) })?;
    Ok(Runtime(token))
}

fn draw(
    destination: &mut Bitmap<'_>,
    target: Rect,
    source: &Bitmap<'_>,
    area: Rect,
    interpolation: i32,
    resize: bool,
    source_copy: bool,
) -> Result<()> {
    let graphics = Graphics::new(destination)?;
    // All handles and rectangles stay valid throughout the synchronous draw.
    unsafe {
        check(GdipSetInterpolationMode(graphics.0, interpolation))?;
        check(GdipSetPixelOffsetMode(graphics.0, 4))?; // Half
        if resize {
            check(GdipSetSmoothingMode(graphics.0, 2))?; // HighQuality
        }
        if source_copy {
            check(GdipSetCompositingMode(graphics.0, 1))?; // SourceCopy
        }
        check(GdipDrawImageRectRectI(
            graphics.0,
            source.0,
            target.x,
            target.y,
            target.width,
            target.height,
            area.x,
            area.y,
            area.width,
            area.height,
            2,
            null(),
            null(),
            null(),
        ))
    }
}

pub(super) fn resize(
    view: View<'_>,
    area: Rect,
    width: u32,
    height: u32,
    mode: WindowsResample,
    mosaic: bool,
) -> Result<Image> {
    let bytes = image_len(width, height)?;
    let (w, h) = (width as i32, height as i32);
    let (sw, sh) = (view.width() as i32, view.height() as i32);
    let mut source_bytes = view.crop(view.bounds())?.into_bytes();
    let _runtime = runtime()?;
    let source = Bitmap::new(sw, sh, Some(&mut source_bytes))?;
    let mut destination = Bitmap::new(w, h, None)?;
    let interpolation = match mode {
        WindowsResample::HighQualityBilinear => 6,
        WindowsResample::HighQualityBicubic => 7,
    };
    draw(
        &mut destination,
        Rect {
            x: 0,
            y: 0,
            width: w,
            height: h,
        },
        &source,
        area,
        interpolation,
        !mosaic,
        !mosaic,
    )?;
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

pub(super) fn paint_mosaic(image: &mut Image, area: Rect, small: &mut Image) -> Result<()> {
    let _runtime = runtime()?;
    let small_area = small.view().bounds();
    let source = Bitmap::new(small_area.width, small_area.height, Some(&mut small.data))?;
    let (width, height) = (image.width as i32, image.height as i32);
    let mut destination = Bitmap::new(width, height, Some(image.as_bytes_mut()))?;
    draw(&mut destination, area, &source, small_area, 5, false, true) // NearestNeighbor
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_seeded_mosaic_matches_system_drawing_on_clipped_alpha_region() {
        let mut image =
            Image::from_bgra(8, 6, (0..192).map(|i| (i * 23 + 19) as u8).collect()).unwrap();
        image
            .pixelate_with(
                Rect {
                    x: 1,
                    y: 1,
                    width: 6,
                    height: 4,
                },
                2,
                Some(-271),
                super::super::Resample::Windows(WindowsResample::HighQualityBilinear),
            )
            .unwrap();
        let expected = "132A41586F869DB4CBE2F910273E556C839AB1C8DFF60D243B52698097AEC5DCF30A21386B788C8A6B788C8A6C7F8C766C7F8C766F8883726F888372778EA5BCD3EA01186B788C8A6B788C8A6C7F8C766C7F8C766F8883726F888372576E859CB3CAE1F88595A77E8595A77E7787967A7787967A8696986E8696986E374E657C93AAC1D88595A77E8595A77E7787967A7787967A8696986E8696986E172E455C738AA1B8CFE6FD142B425970879EB5CCE3FA11283F566D849BB2C9E0F70E253C";
        let actual: String = image
            .into_bytes()
            .iter()
            .map(|b| format!("{b:02X}"))
            .collect();
        assert_eq!(actual, expected);
    }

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

#[repr(C)]
struct Guid(u32, u16, u16, [u8; 8]);
const JPEG_ENCODER: Guid = Guid(
    0x557cf401,
    0x1a04,
    0x11d3,
    [0x9a, 0x73, 0, 0, 0xf8, 0x1e, 0xf3, 0x2e],
);

#[link(name = "gdiplus")]
unsafe extern "system" {
    fn GdipSaveImageToStream(
        image: *mut c_void,
        stream: *mut Stream,
        codec: *const Guid,
        params: *const c_void,
    ) -> i32;
    fn GdipLoadImageFromStream(stream: *mut Stream, image: *mut *mut c_void) -> i32;
    fn GdipGetImageWidth(image: *mut c_void, width: *mut u32) -> i32;
    fn GdipGetImageHeight(image: *mut c_void, height: *mut u32) -> i32;
}

#[repr(C)]
struct Stream {
    table: *const StreamTable,
}

#[repr(C)]
struct StreamTable {
    query_interface: unsafe extern "system" fn(*mut Stream, *const Guid, *mut *mut c_void) -> i32,
    add_ref: unsafe extern "system" fn(*mut Stream) -> u32,
    release: unsafe extern "system" fn(*mut Stream) -> u32,
    read: unsafe extern "system" fn(*mut Stream, *mut u8, u32, *mut u32) -> i32,
    write: unsafe extern "system" fn(*mut Stream, *const u8, u32, *mut u32) -> i32,
    seek: unsafe extern "system" fn(*mut Stream, i64, u32, *mut u64) -> i32,
}

#[link(name = "shlwapi")]
unsafe extern "system" {
    fn SHCreateMemStream(bytes: *const u8, length: u32) -> *mut Stream;
}

struct MemoryStream(*mut Stream);
impl MemoryStream {
    fn new(bytes: &[u8]) -> Result<Self> {
        let length = bytes.len().try_into().map_err(|_| Error::Limit)?;
        // SHCreateMemStream copies the supplied bytes before returning.
        let stream = unsafe { SHCreateMemStream(bytes.as_ptr(), length) };
        if stream.is_null() {
            Err(Error::Limit)
        } else {
            Ok(Self(stream))
        }
    }
    fn bytes(&self) -> Result<Vec<u8>> {
        let mut len = 0;
        // A live IStream owns the vtable. Seek and read into a checked allocation.
        unsafe {
            let table = &*(*self.0).table;
            if (table.seek)(self.0, 0, 2, &mut len) < 0
                || (table.seek)(self.0, 0, 0, null_mut()) < 0
            {
                return Err(Error::InvalidData);
            }
            if len > super::IMAGE_BUDGET as u64 {
                return Err(Error::Limit);
            }
            let mut bytes = vec![0; len as usize];
            let mut read = 0;
            if (table.read)(self.0, bytes.as_mut_ptr(), len as u32, &mut read) < 0
                || u64::from(read) != len
            {
                return Err(Error::InvalidData);
            }
            Ok(bytes)
        }
    }
}
impl Drop for MemoryStream {
    fn drop(&mut self) {
        // The stream owns a single reference returned by SHCreateMemStream.
        unsafe { ((*(*self.0).table).release)(self.0) };
    }
}

pub(super) fn encode_jpeg(image: Image) -> Result<Vec<u8>> {
    let bounds = image.view().bounds();
    let mut bytes = image.into_bytes();
    let _runtime = runtime()?;
    let stream = MemoryStream::new(&[])?;
    let bitmap = Bitmap::new(bounds.width, bounds.height, Some(&mut bytes))?;
    // Both objects remain live and the registered codec GUID has static storage.
    check(unsafe { GdipSaveImageToStream(bitmap.0, stream.0, &JPEG_ENCODER, null()) })?;
    stream.bytes()
}

pub(super) fn decode_jpeg(bytes: &[u8]) -> Result<Image> {
    if bytes.len() > super::IMAGE_BUDGET {
        return Err(Error::Limit);
    }
    let _runtime = runtime()?;
    let stream = MemoryStream::new(bytes)?;
    let mut handle = null_mut();
    // Keep the backing stream alive through disposal of the decoded image.
    check(unsafe { GdipLoadImageFromStream(stream.0, &mut handle) })?;
    let bitmap = Bitmap(handle, PhantomData);
    let (mut width, mut height) = (0, 0);
    check(unsafe { GdipGetImageWidth(bitmap.0, &mut width) })?;
    check(unsafe { GdipGetImageHeight(bitmap.0, &mut height) })?;
    let mut bytes = vec![0; image_len(width, height)?];
    let mut data = BitmapData {
        width: 0,
        height: 0,
        stride: 0,
        format: 0,
        scan: null(),
        reserved: 0,
    };
    let area = [0, 0, width as i32, height as i32];
    check(unsafe { GdipBitmapLockBits(bitmap.0, &area, 1, ARGB32, &mut data) })?;
    // LockBits guarantees one accessible row at each signed stride until unlock.
    for (y, row) in bytes.chunks_exact_mut(width as usize * 4).enumerate() {
        unsafe {
            let source = data.scan.offset(y as isize * data.stride as isize);
            row.copy_from_slice(std::slice::from_raw_parts(source, row.len()));
        }
    }
    check(unsafe { GdipBitmapUnlockBits(bitmap.0, &mut data) })?;
    Image::from_bgra(width, height, bytes)
}
