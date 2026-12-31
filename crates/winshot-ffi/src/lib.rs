#![deny(unsafe_op_in_unsafe_fn)]
//! The safety contracts for exported functions are in include/winshot_core.h.

mod morph_icon;
mod native;
pub use morph_icon::*;
pub use native::*;

use std::{ffi::c_char, ptr, slice};
use winshot_core::{
    Error, Result,
    color::{self, Rgba},
    document::{Annotation, Project, Schema},
    geometry::{self, Rect},
    pixels::{self, Image, View},
    qr, scroll,
    timeline::{self, GifOptions},
};

#[repr(C)]
pub struct Buffer {
    data: *mut u8,
    len: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Bgra {
    data: *const u8,
    len: usize,
    width: u32,
    height: u32,
    stride: usize,
}

#[repr(C)]
pub struct Raster {
    width: u32,
    height: u32,
    stride: usize,
    buffer: Buffer,
}

pub struct ProjectHandle(Project);
pub struct ScrollHandle(scroll::Session);

const EMPTY: Buffer = Buffer {
    data: ptr::null_mut(),
    len: 0,
};

#[inline(never)]
fn buffer(bytes: Vec<u8>) -> Buffer {
    if bytes.is_empty() {
        return EMPTY;
    }
    let len = bytes.len();
    let data = Box::into_raw(bytes.into_boxed_slice()).cast::<u8>();
    Buffer { data, len }
}

#[inline(never)]
fn raster(image: Image) -> Raster {
    let view = image.view();
    let (width, height) = (view.width() as u32, view.height() as u32);
    Raster {
        width,
        height,
        stride: width as usize * 4,
        buffer: buffer(image.into_bytes()),
    }
}

fn status(f: impl FnOnce() -> Result<()>) -> i32 {
    match f() {
        Ok(()) => 0,
        Err(Error::InvalidInput) => 1,
        Err(Error::InvalidData) => 2,
        Err(Error::Unsupported) => 3,
        Err(Error::Limit) => 4,
        Err(Error::Ambiguous) => 5,
        Err(Error::NotFound) => 6,
    }
}

unsafe fn input<'a, T>(data: *const T, len: usize) -> Result<&'a [T]> {
    if len == 0 {
        return Ok(&[]);
    }
    if data.is_null() || !data.is_aligned() || len > isize::MAX as usize / size_of::<T>() {
        return Err(Error::InvalidInput);
    }
    // The caller provides a live, readable allocation for the duration of the call.
    Ok(unsafe { slice::from_raw_parts(data, len) })
}

#[inline(never)]
unsafe fn view<'a>(image: Bgra) -> Result<View<'a>> {
    View::new(
        unsafe { input(image.data, image.len)? },
        image.width,
        image.height,
        image.stride,
    )
}

fn destination<T>(out: *mut T) -> Result<*mut T> {
    if out.is_null() || !out.is_aligned() {
        return Err(Error::InvalidInput);
    }
    Ok(out)
}

unsafe fn write<T>(out: *mut T, value: T) {
    // The caller provides a live and exclusively writable destination.
    unsafe {
        ptr::write(out, value);
    }
}

unsafe fn handle<'a, T>(value: *const T) -> Result<&'a T> {
    if value.is_null() || !value.is_aligned() {
        return Err(Error::InvalidInput);
    }
    Ok(unsafe { &*value })
}

unsafe fn handle_mut<'a, T>(value: *mut T) -> Result<&'a mut T> {
    if value.is_null() || !value.is_aligned() {
        return Err(Error::InvalidInput);
    }
    Ok(unsafe { &mut *value })
}

#[unsafe(no_mangle)]
pub extern "C" fn winshot_core_abi_version() -> u32 {
    1
}

#[unsafe(no_mangle)]
pub extern "C" fn winshot_core_abi_version_string() -> *const c_char {
    c"1".as_ptr()
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct RectF64 {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_geometry_crop_aspect(
    region: RectF64,
    ratio: f64,
    out: *mut RectF64,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let RectF64 {
            x,
            y,
            width,
            height,
        } = region;
        let [x, y, width, height] =
            geometry::crop_aspect([x, y, width, height], ratio).ok_or(Error::InvalidInput)?;
        let result = RectF64 {
            x,
            y,
            width,
            height,
        };
        unsafe {
            write(out, result);
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_buffer_free(value: Buffer) {
    if !value.data.is_null() && value.len != 0 {
        let allocation = ptr::slice_from_raw_parts_mut(value.data, value.len);
        unsafe {
            drop(Box::from_raw(allocation));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_geometry_intersect(a: Rect, b: Rect, out: *mut Rect) -> i32 {
    status(|| {
        let out = destination(out)?;
        let result = a.intersect(b).ok_or(Error::NotFound)?;
        unsafe {
            write(out, result);
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_geometry_recording_aspect(
    region: Rect,
    bounds: Rect,
    index: u32,
    out: *mut Rect,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let result =
            geometry::fit_aspect(region, bounds, index as usize).ok_or(Error::InvalidInput)?;
        unsafe {
            write(out, result);
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_color_parse(data: *const u8, len: usize, out: *mut Rgba) -> i32 {
    status(|| {
        let out = destination(out)?;
        let text =
            std::str::from_utf8(unsafe { input(data, len)? }).map_err(|_| Error::InvalidInput)?;
        let result = Rgba::parse(text).ok_or(Error::InvalidInput)?;
        unsafe {
            write(out, result);
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_color_convert(
    operation: u32,
    values: *const f64,
    out: *mut f64,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let values = unsafe { input(values, 4)? };
        let [r, g, b, a] = <[f64; 4]>::try_from(values).map_err(|_| Error::InvalidInput)?;
        if !values.iter().all(|v| v.is_finite()) {
            return Err(Error::InvalidInput);
        }
        let triple = [r, g, b];
        let [x, y, z] = match operation {
            0 => color::rgb_to_hsl(triple),
            1 => color::hsl_to_rgb(triple),
            2 => {
                unsafe {
                    write(out.cast::<[f64; 4]>(), color::rgb_to_cmyk(triple));
                }
                return Ok(());
            }
            3 => color::cmyk_to_rgb([r, g, b, a]),
            4 => color::srgb_to_p3(triple),
            5 => color::p3_to_srgb(triple),
            6 => [color::luminance(triple), 0.0, 0.0],
            _ => return Err(Error::InvalidInput),
        };
        unsafe {
            write(out.cast::<[f64; 4]>(), [x, y, z, 0.0]);
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_project_new(bgra: Bgra, out: *mut *mut ProjectHandle) -> i32 {
    status(|| {
        let out = destination(out)?;
        let view = unsafe { view(bgra)? };
        let project = Project::new(view.crop(view.bounds())?);
        unsafe {
            write(out, Box::into_raw(Box::new(ProjectHandle(project))));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_project_load(
    data: *const u8,
    len: usize,
    out: *mut *mut ProjectHandle,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let project = Project::load(unsafe { input(data, len)? })?;
        unsafe {
            write(out, Box::into_raw(Box::new(ProjectHandle(project))));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_project_free(project: *mut ProjectHandle) {
    if !project.is_null() {
        unsafe {
            drop(Box::from_raw(project));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_project_save(
    project: *const ProjectHandle,
    out: *mut Buffer,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let project = unsafe { handle(project)? };
        unsafe {
            write(out, buffer(project.0.save()?));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_project_schema(
    project: *const ProjectHandle,
    out: *mut Buffer,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let project = unsafe { handle(project)? };
        let bytes = serde_json::to_vec(&project.0.schema).map_err(|_| Error::InvalidData)?;
        unsafe {
            write(out, buffer(bytes));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_project_set_schema(
    project: *mut ProjectHandle,
    data: *const u8,
    len: usize,
) -> i32 {
    status(|| {
        let project = unsafe { handle_mut(project)? };
        if len > 16 * 1024 * 1024 {
            return Err(Error::Limit);
        }
        let schema: Schema =
            serde_json::from_slice(unsafe { input(data, len)? }).map_err(|_| Error::InvalidData)?;
        project.0.set_schema(schema)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_project_add_image(
    project: *mut ProjectHandle,
    image: Bgra,
    out: *mut u32,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let project = unsafe { handle_mut(project)? };
        let view = unsafe { view(image)? };
        let index = project.0.add_image(view.crop(view.bounds())?)?;
        unsafe {
            write(out, index as u32);
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_project_flatten(
    project: *const ProjectHandle,
    expand: u32,
    out: *mut Buffer,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let project = unsafe { handle(project)? };
        let flattened = project.0.flatten(expand != 0)?;
        unsafe {
            write(out, buffer(pixels::encode_png(flattened.view())?));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_annotation_cloud_paths(
    data: *const u8,
    len: usize,
    filled: u32,
    out: *mut Buffer,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        if len > 16 * 1024 * 1024 {
            return Err(Error::Limit);
        }
        let mark: Annotation =
            serde_json::from_slice(unsafe { input(data, len)? }).map_err(|_| Error::InvalidData)?;
        let paths = mark
            .revision_cloud_paths(filled != 0)?
            .ok_or(Error::NotFound)?;
        let bytes = serde_json::to_vec(&paths).map_err(|_| Error::InvalidData)?;
        unsafe { write(out, buffer(bytes)) };
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_pixels_effect(
    image: Bgra,
    area: Rect,
    kind: u32,
    parameter: u32,
    seed: i32,
    out: *mut Raster,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let view = unsafe { view(image)? };
        let mut image = view.crop(view.bounds())?;
        match kind {
            0 => image.box_blur(area, parameter)?,
            1 => image.gaussian_blur(area, parameter)?,
            2 => image.pixelate(area, parameter, None)?,
            3 => image.pixelate(area, parameter, Some(seed))?,
            4 => image.fill(
                area,
                [
                    (parameter >> 16) as u8,
                    (parameter >> 8) as u8,
                    parameter as u8,
                    255,
                ],
            ),
            _ => return Err(Error::InvalidInput),
        }
        unsafe {
            write(out, raster(image));
        }
        Ok(())
    })
}

unsafe fn image_rect_effect(
    image: Bgra,
    rects: *const Rect,
    count: usize,
    out: *mut Raster,
    apply: impl FnOnce(&mut Image, &[Rect]) -> Result<()>,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let rects = unsafe { input(rects, count)? };
        let source = unsafe { view(image)? };
        let mut image = source.crop(source.bounds())?;
        apply(&mut image, rects)?;
        unsafe {
            write(out, raster(image));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_image_erase_rects(
    image: Bgra,
    rects: *const Rect,
    count: usize,
    out: *mut Raster,
) -> i32 {
    unsafe { image_rect_effect(image, rects, count, out, Image::erase_regions) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_image_blur_rects(
    image: Bgra,
    rects: *const Rect,
    count: usize,
    radius: u32,
    out: *mut Raster,
) -> i32 {
    unsafe {
        image_rect_effect(image, rects, count, out, |image, rects| {
            image.blur_regions(rects, radius)
        })
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_image_pixelate_rects(
    image: Bgra,
    rects: *const Rect,
    count: usize,
    block_size: u32,
    seed: u64,
    out: *mut Raster,
) -> i32 {
    unsafe {
        image_rect_effect(image, rects, count, out, |image, rects| {
            image.pixelate_regions(rects, block_size, Some(seed))
        })
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_pixels_encode(image: Bgra, format: u32, out: *mut Buffer) -> i32 {
    status(|| {
        let out = destination(out)?;
        let view = unsafe { view(image)? };
        let bytes = match format {
            0 => pixels::encode_png(view)?,
            1 => pixels::encode_webp(view)?,
            _ => return Err(Error::Unsupported),
        };
        unsafe {
            write(out, buffer(bytes));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_pixels_decode(
    data: *const u8,
    len: usize,
    format: u32,
    out: *mut Raster,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let bytes = unsafe { input(data, len)? };
        let image = match format {
            0 => pixels::decode_png(bytes)?,
            1 => pixels::decode_webp(bytes)?,
            _ => return Err(Error::Unsupported),
        };
        unsafe {
            write(out, raster(image));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_scroll_begin(
    first: Bgra,
    axis: u32,
    budget: usize,
    out: *mut *mut ScrollHandle,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let axis = match axis {
            0 => scroll::Axis::Vertical,
            1 => scroll::Axis::Horizontal,
            _ => return Err(Error::InvalidInput),
        };
        let session = scroll::Session::begin(axis, unsafe { view(first)? }, budget)?;
        unsafe {
            write(out, Box::into_raw(Box::new(ScrollHandle(session))));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_scroll_feed(
    session: *mut ScrollHandle,
    next: Bgra,
    out_offset: *mut i32,
) -> i32 {
    status(|| {
        let out = destination(out_offset)?;
        let session = unsafe { handle_mut(session)? };
        let measurement = session.0.feed(unsafe { view(next)? })?;
        unsafe {
            write(out, measurement.offset);
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_scroll_preview(
    session: *const ScrollHandle,
    max_cross: u32,
    out: *mut Raster,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let image = unsafe { handle(session)? }.0.preview(max_cross)?;
        unsafe { write(out, raster(image)) };
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_scroll_replaced_rows(session: *const ScrollHandle) -> usize {
    unsafe { handle(session) }.map_or(0, |session| session.0.replaced_rows())
}

/// Return the signed extent removed by the last feed.
///
/// # Safety
/// A non-null session must remain live and unmodified during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_scroll_retracted_rows(session: *const ScrollHandle) -> i32 {
    unsafe { handle(session) }.map_or(0, |session| session.0.retracted_rows())
}

/// Return the pending content and fixed column flags for the current canvas.
///
/// # Safety
/// A non-null session must remain live and unmodified during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_scroll_review_flags(session: *const ScrollHandle) -> u32 {
    unsafe { handle(session) }.map_or(0, |session| session.0.review_flags())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_scroll_finish(
    session: *mut ScrollHandle,
    out: *mut Raster,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        destination(session)?;
        let owned = unsafe { Box::from_raw(session) };
        unsafe {
            write(out, raster(owned.0.finish_complete()?));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_scroll_finish_partial(
    session: *mut ScrollHandle,
    out: *mut Raster,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        destination(session)?;
        let owned = unsafe { Box::from_raw(session) };
        unsafe {
            write(out, raster(owned.0.finish()?));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_scroll_free(session: *mut ScrollHandle) {
    if !session.is_null() {
        unsafe {
            drop(Box::from_raw(session));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_qr_decode(
    image: Bgra,
    deep: u32,
    out_text: *mut Buffer,
    out_bounds: *mut Rect,
) -> i32 {
    status(|| {
        let out_text = destination(out_text)?;
        let out_bounds = destination(out_bounds)?;
        let view = unsafe { view(image)? };
        let hit = if deep == 0 {
            qr::decode_fast(view)
        } else {
            qr::decode_deep(view)
        }
        .ok_or(Error::NotFound)?;
        unsafe {
            write(out_text, buffer(hit.text.into_bytes()));
            write(out_bounds, hit.bounds);
        }
        Ok(())
    })
}

#[repr(C)]
pub struct GifConfig {
    fps: u32,
    speed_num: u32,
    speed_den: u32,
    ping_pong: u32,
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_gif_timeline(
    delays: *const u16,
    len: usize,
    first: u32,
    last: u32,
    options: GifConfig,
    out: *mut Buffer,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let frames = timeline::gif_plan(
            unsafe { input(delays, len)? },
            first,
            last,
            GifOptions {
                fps: options.fps,
                speed_num: options.speed_num,
                speed_den: options.speed_den,
                ping_pong: options.ping_pong != 0,
                ..GifOptions::default()
            },
        )?;
        let mut bytes = Vec::with_capacity(frames.len() * 6);
        for frame in frames {
            bytes.extend(frame.index.to_le_bytes());
            bytes.extend(frame.delay_cs.to_le_bytes());
        }
        unsafe {
            write(out, buffer(bytes));
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests;

#[cfg(test)]
#[path = "../tests/conformance_evals/mod.rs"]
mod conformance_evals;
