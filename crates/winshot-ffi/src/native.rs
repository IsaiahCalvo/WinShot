use super::*;

#[repr(C)]
pub struct Canvas {
    pub data: *mut u8,
    pub len: usize,
    pub width: u32,
    pub height: u32,
    pub stride: usize,
}

pub type RenderAnnotation = unsafe extern "C" fn(
    context: *mut core::ffi::c_void,
    annotation_json: *const u8,
    json_len: usize,
    viewport: Rect,
    canvas: Canvas,
) -> i32;

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_project_flatten_with(
    project: *const ProjectHandle,
    expand: u32,
    renderer: Option<RenderAnnotation>,
    context: *mut core::ffi::c_void,
    out: *mut Buffer,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let project = unsafe { handle(project)? };
        let flattened = project.0.flatten_with(expand != 0, |image, mark, bounds| {
            let renderer = renderer.ok_or(Error::Unsupported)?;
            let bytes = serde_json::to_vec(mark).map_err(|_| Error::InvalidData)?;
            let view = image.view();
            let (width, height) = (view.width() as u32, view.height() as u32);
            let stride = width as usize * 4;
            let canvas_bytes = image.as_bytes_mut();
            let canvas = Canvas {
                data: canvas_bytes.as_mut_ptr(),
                len: canvas_bytes.len(),
                width,
                height,
                stride,
            };
            match unsafe { renderer(context, bytes.as_ptr(), bytes.len(), bounds, canvas) } {
                0 => Ok(()),
                1 => Err(Error::InvalidInput),
                2 => Err(Error::InvalidData),
                4 => Err(Error::Limit),
                _ => Err(Error::Unsupported),
            }
        })?;
        unsafe {
            write(out, buffer(pixels::encode_png(flattened.view())?));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_project_image(
    project: *const ProjectHandle,
    index: i32,
    out: *mut Raster,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let project = unsafe { handle(project)? };
        let image = if index == -1 {
            &project.0.source
        } else {
            project
                .0
                .images
                .get(usize::try_from(index).map_err(|_| Error::InvalidInput)?)
                .ok_or(Error::NotFound)?
        };
        unsafe {
            write(out, raster((**image).clone()));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_pixels_transform(
    image: Bgra,
    area: Rect,
    width: u32,
    height: u32,
    turns: u32,
    flips: u32,
    out: *mut Raster,
) -> i32 {
    unsafe { winshot_pixels_transform_with(image, area, width, height, turns, flips, 0, out) }
}

fn resample(value: u32) -> Result<pixels::Resample> {
    use pixels::{Resample, WindowsResample};
    match value {
        0 => Ok(Resample::Portable),
        1 => Ok(Resample::Windows(WindowsResample::HighQualityBilinear)),
        2 => Ok(Resample::Windows(WindowsResample::HighQualityBicubic)),
        3 => Ok(Resample::PortableBicubic),
        _ => Err(Error::InvalidInput),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_pixels_transform_with(
    image: Bgra,
    area: Rect,
    width: u32,
    height: u32,
    turns: u32,
    flips: u32,
    sampling: u32,
    out: *mut Raster,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let view = unsafe { view(image)? };
        if turns > 3 || flips > 3 {
            return Err(Error::InvalidInput);
        }
        let sampling = resample(sampling)?;
        let mut image = if width != 0 || height != 0 {
            view.subview(area)?.resize_with(width, height, sampling)?
        } else {
            view.crop(area)?
        };
        if turns != 0 || flips != 0 {
            image = image
                .view()
                .transform(turns, flips & 1 != 0, flips & 2 != 0)?;
        }
        unsafe {
            write(out, raster(image));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_pixels_seeded_mosaic(
    image: Bgra,
    area: Rect,
    cell: u32,
    seed: i32,
    sampling: u32,
    out: *mut Raster,
) -> i32 {
    status(|| {
        let out = destination(out)?;
        let view = unsafe { view(image)? };
        let mut image = view.crop(view.bounds())?;
        image.pixelate_with(area, cell, Some(seed), resample(sampling)?)?;
        unsafe {
            write(out, raster(image));
        }
        Ok(())
    })
}
