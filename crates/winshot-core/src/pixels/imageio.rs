use super::{IMAGE_BUDGET, Image, image_len};
use crate::{Error, Result};
use std::{ffi::c_void, ptr};

type Cf = *const c_void;
type Context = *mut c_void;

#[repr(C)]
struct Rect {
    origin: [f64; 2],
    size: [f64; 2],
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRelease(object: Cf);
    fn CFDataCreate(allocator: Cf, bytes: *const u8, size: isize) -> Cf;
    fn CFDataCreateMutable(allocator: Cf, capacity: isize) -> Cf;
    fn CFDataGetLength(data: Cf) -> isize;
    fn CFDataGetBytePtr(data: Cf) -> *const u8;
    fn CFStringCreateWithCString(allocator: Cf, text: *const i8, encoding: u32) -> Cf;
}

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGColorSpaceCreateDeviceRGB() -> Cf;
    fn CGBitmapContextCreate(
        data: *mut u8,
        w: usize,
        h: usize,
        bits: usize,
        stride: usize,
        space: Cf,
        info: u32,
    ) -> Context;
    fn CGBitmapContextCreateImage(context: Context) -> Cf;
    fn CGContextDrawImage(context: Context, rect: Rect, image: Cf);
    fn CGImageGetWidth(image: Cf) -> usize;
    fn CGImageGetHeight(image: Cf) -> usize;
}

#[link(name = "ImageIO", kind = "framework")]
unsafe extern "C" {
    fn CGImageDestinationCreateWithData(data: Cf, kind: Cf, count: usize, options: Cf) -> Cf;
    fn CGImageDestinationAddImage(destination: Cf, image: Cf, properties: Cf);
    fn CGImageDestinationFinalize(destination: Cf) -> bool;
    fn CGImageSourceCreateWithData(data: Cf, options: Cf) -> Cf;
    fn CGImageSourceCreateImageAtIndex(source: Cf, index: usize, options: Cf) -> Cf;
}

struct Owned(Cf);
impl Owned {
    fn new(value: Cf) -> Result<Self> {
        if value.is_null() {
            Err(Error::InvalidData)
        } else {
            Ok(Self(value))
        }
    }
}
impl Drop for Owned {
    fn drop(&mut self) {
        // All Owned references come from Create functions.
        unsafe { CFRelease(self.0) };
    }
}

struct Bitmap<'a> {
    handle: Owned,
    _storage: &'a mut [u8],
}
impl<'a> Bitmap<'a> {
    fn new(bytes: &'a mut [u8], width: usize, height: usize) -> Result<Self> {
        // This borrow keeps the backing buffer alive until the context is released.
        debug_assert_eq!(bytes.len(), width * height * 4);
        let handle = unsafe {
            let space = Owned::new(CGColorSpaceCreateDeviceRGB())?;
            // 32-bit little-endian with premultiplied alpha first in the pixel word is BGRA.
            Owned::new(CGBitmapContextCreate(
                bytes.as_mut_ptr(),
                width,
                height,
                8,
                width * 4,
                space.0,
                0x2002,
            ))?
        };
        Ok(Self {
            handle,
            _storage: bytes,
        })
    }

    fn ptr(&self) -> Context {
        self.handle.0.cast_mut()
    }
}

pub(super) fn encode_jpeg(image: Image) -> Result<Vec<u8>> {
    let (width, height) = (image.view().width(), image.view().height());
    let mut bytes = image.into_bytes();
    let bitmap = Bitmap::new(&mut bytes, width, height)?;
    // The destination and all referenced objects stay alive through finalization.
    unsafe {
        let data = Owned::new(CFDataCreateMutable(ptr::null(), 0))?;
        let kind = Owned::new(CFStringCreateWithCString(
            ptr::null(),
            c"public.jpeg".as_ptr(),
            0x08000100,
        ))?;
        let destination = Owned::new(CGImageDestinationCreateWithData(
            data.0,
            kind.0,
            1,
            ptr::null(),
        ))?;
        let image = Owned::new(CGBitmapContextCreateImage(bitmap.ptr()))?;
        CGImageDestinationAddImage(destination.0, image.0, ptr::null());
        if !CGImageDestinationFinalize(destination.0) {
            return Err(Error::InvalidData);
        }
        let length = usize::try_from(CFDataGetLength(data.0)).map_err(|_| Error::InvalidData)?;
        if length == 0 || length > IMAGE_BUDGET {
            return Err(Error::Limit);
        }
        Ok(std::slice::from_raw_parts(CFDataGetBytePtr(data.0), length).to_vec())
    }
}

pub(super) fn decode_jpeg(bytes: &[u8]) -> Result<Image> {
    if bytes.len() > IMAGE_BUDGET {
        return Err(Error::Limit);
    }
    // CFData copies the bytes, and the source remains live while the image is drawn.
    unsafe {
        let data = Owned::new(CFDataCreate(
            ptr::null(),
            bytes.as_ptr(),
            bytes.len() as isize,
        ))?;
        let source = Owned::new(CGImageSourceCreateWithData(data.0, ptr::null()))?;
        let image = Owned::new(CGImageSourceCreateImageAtIndex(source.0, 0, ptr::null()))?;
        let width = u32::try_from(CGImageGetWidth(image.0)).map_err(|_| Error::Limit)?;
        let height = u32::try_from(CGImageGetHeight(image.0)).map_err(|_| Error::Limit)?;
        let mut bytes = vec![0; image_len(width, height)?];
        let bitmap = Bitmap::new(&mut bytes, width as usize, height as usize)?;
        CGContextDrawImage(
            bitmap.ptr(),
            Rect {
                origin: [0.0; 2],
                size: [width as f64, height as f64],
            },
            image.0,
        );
        drop(bitmap);
        Image::from_bgra(width, height, bytes)
    }
}
