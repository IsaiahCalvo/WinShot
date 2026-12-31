use super::*;
use std::{ptr, slice};

fn input_bgra(bytes: &[u8], width: u32, height: u32) -> Bgra {
    Bgra {
        data: bytes.as_ptr(),
        len: bytes.len(),
        width,
        height,
        stride: width as usize * 4,
    }
}

#[test]
fn handles_own_independent_outputs_and_reject_invalid_inputs() {
    assert_eq!(winshot_core_abi_version(), 1);
    let mut original = [23, 17, 61, 255].repeat(48);
    let mut project = ptr::null_mut();
    unsafe {
        assert_eq!(
            winshot_project_new(input_bgra(&original, 8, 6), &mut project),
            0
        );
        let mut output = EMPTY;
        let annotation = br#"{"version":1,"annotations":[{"type":"redact","rect":[1,1,3,2],"style":"BlackOut"}]}"#;
        assert_eq!(
            winshot_project_set_schema(project, annotation.as_ptr(), annotation.len()),
            0
        );
        assert_eq!(winshot_project_set_schema(project, ptr::null(), 1), 1);
        assert_eq!(winshot_project_save(project, &mut output), 0);
        let mut reopened = ptr::null_mut();
        assert_eq!(
            winshot_project_load(output.data, output.len, &mut reopened),
            0
        );
        winshot_buffer_free(output);
        original.fill(0);
        let mut flattened = EMPTY;
        assert_eq!(winshot_project_flatten(reopened, 0, &mut flattened), 0);
        let bytes = slice::from_raw_parts(flattened.data, flattened.len);
        let image = pixels::decode_png(bytes).unwrap();
        assert_eq!(image.view().pixel(0, 0), [23, 17, 61, 255]);
        assert_eq!(image.view().pixel(1, 1), [0, 0, 0, 255]);
        winshot_buffer_free(flattened);
        winshot_project_free(reopened);
        winshot_project_free(project);
        winshot_project_free(ptr::null_mut());
        winshot_buffer_free(EMPTY);
    }
}

#[test]
fn ffi_codec_and_effect_buffers() {
    let original = [62, 81, 94, 255].repeat(40);
    let image = input_bgra(&original, 8, 5);
    let mut bytes = EMPTY;
    let mut image_out = Raster {
        width: 0,
        height: 0,
        stride: 0,
        buffer: EMPTY,
    };
    unsafe {
        assert_eq!(winshot_pixels_encode(image, 1, &mut bytes), 0);
        assert_eq!(
            winshot_pixels_decode(bytes.data, bytes.len, 1, &mut image_out),
            0
        );
        assert_eq!(
            (image_out.width, image_out.height, image_out.stride),
            (8, 5, 32)
        );
        assert_eq!(
            slice::from_raw_parts(image_out.buffer.data, image_out.buffer.len),
            original
        );
        winshot_buffer_free(std::mem::replace(&mut image_out.buffer, EMPTY));
        winshot_buffer_free(bytes);
        let area = Rect {
            x: 0,
            y: 0,
            width: 5,
            height: 4,
        };
        assert_eq!(
            winshot_pixels_effect(image, area, 19, 0, 0, &mut image_out),
            1
        );
        assert_eq!(
            winshot_pixels_effect(image, area, 4, 0x00_12_34_56, 0, &mut image_out),
            0
        );
        assert_eq!(
            slice::from_raw_parts(image_out.buffer.data, 4),
            [0x12, 0x34, 0x56, 255]
        );
        winshot_buffer_free(image_out.buffer);
    }
}

#[test]
fn ffi_geometry_color_and_little_endian_timeline() {
    let region = Rect {
        x: -1500,
        y: -30,
        width: 450,
        height: 250,
    };
    let display = Rect {
        x: -1920,
        y: -40,
        width: 1920,
        height: 1080,
    };
    let mut crop = Rect::default();
    let mut color = Rgba {
        r: 0,
        g: 0,
        b: 0,
        a: 0,
    };
    unsafe {
        assert_eq!(
            winshot_geometry_recording_aspect(region, display, 7, &mut crop),
            0
        );
        assert_eq!(
            (crop.x, crop.y, crop.width, crop.height),
            (-1500, -31, 450, 253)
        );
        assert_eq!(winshot_color_parse(b"#CC123456".as_ptr(), 9, &mut color), 0);
        assert_eq!(
            (color.r, color.g, color.b, color.a),
            (0x12, 0x34, 0x56, 0xcc)
        );
        let mut out = [0.0; 4];
        assert_eq!(
            winshot_color_convert(2, [1.0, 0.0, 0.0, 0.0].as_ptr(), out.as_mut_ptr()),
            0
        );
        assert_eq!(out, [0.0, 1.0, 1.0, 0.0]);

        let mut output = EMPTY;
        let options = GifConfig {
            fps: 30,
            speed_num: 1,
            speed_den: 1,
            ping_pong: 1,
        };
        assert_eq!(
            winshot_gif_timeline([8u16; 3].as_ptr(), 3, 0, 2, options, &mut output),
            0
        );
        assert_eq!(
            slice::from_raw_parts(output.data, output.len),
            [
                0, 0, 0, 0, 3, 0, 1, 0, 0, 0, 4, 0, 2, 0, 0, 0, 3, 0, 1, 0, 0, 0, 3, 0
            ]
        );
        winshot_buffer_free(output);
    }
}

#[test]
fn ffi_scroll_owns_frames_and_finish_consumes_session() {
    let mut first = Vec::new();
    let mut next = Vec::new();
    let width = 192;
    let height = 110;
    let mut state = 41u32;
    for y in 0..(height + 40) {
        for _ in 0..width {
            state ^= state << 13;
            state ^= state >> 17;
            state ^= state << 5;
            let p = state.to_le_bytes();
            if y < height {
                first.extend(p);
            }
            if y >= 40 {
                next.extend(p);
            }
        }
    }
    let mut session = ptr::null_mut();
    let mut result = Raster {
        width: 0,
        height: 0,
        stride: 0,
        buffer: EMPTY,
    };
    let mut delta = 0;
    unsafe {
        assert_eq!(
            winshot_scroll_begin(
                input_bgra(&first, width, height),
                0,
                1024 * 1024,
                &mut session
            ),
            0
        );
        assert_eq!(
            winshot_scroll_feed(session, input_bgra(&next, width, height), &mut delta),
            0
        );
        assert_eq!(delta, 40);
        assert_ne!(winshot_scroll_preview(ptr::null(), 0, &mut result), 0);
        assert_ne!(winshot_scroll_preview(session, 0, ptr::null_mut()), 0);
        for limit in [0, 16] {
            assert_eq!(winshot_scroll_preview(session, limit, &mut result), 0);
            assert_eq!(result.width, if limit == 0 { width } else { limit });
            assert_eq!(result.buffer.len, result.stride * result.height as usize);
            winshot_buffer_free(result.buffer);
            result.buffer = EMPTY;
        }
        assert_eq!(winshot_scroll_finish(session, &mut result), 0);
        assert_eq!(result.height, 150);
        assert_eq!(
            &slice::from_raw_parts(result.buffer.data, result.buffer.len)[..first.len()],
            &first
        );
        winshot_buffer_free(result.buffer);
    }
}

#[test]
fn ffi_native_renderer_receives_utf8_canvas_and_propagates_failures() {
    unsafe extern "C" fn draw(
        context: *mut core::ffi::c_void,
        json: *const u8,
        len: usize,
        area: Rect,
        canvas: Canvas,
    ) -> i32 {
        if context.is_null() || area.width != 8 || canvas.len != 192 {
            return 2;
        }
        let text = unsafe { slice::from_raw_parts(json, len) };
        if !text.windows(4).any(|bytes| bytes == b"text") {
            return 2;
        }
        let pixels = unsafe { slice::from_raw_parts_mut(canvas.data, canvas.len) };
        pixels[..4].copy_from_slice(&[0, 0, 0, 255]);
        unsafe {
            *context.cast::<u32>() += 1;
        }
        0
    }

    let original = [23, 17, 61, 255].repeat(48);
    let mut project = ptr::null_mut();
    let mut output = EMPTY;
    let mut calls = 0u32;
    let mark = br#"{"version":1,"annotations":[{"type":"text","points":[[0,0]],"text":"test"}]}"#;
    unsafe {
        assert_eq!(
            winshot_project_new(input_bgra(&original, 8, 6), &mut project),
            0
        );
        assert_eq!(
            winshot_project_set_schema(project, mark.as_ptr(), mark.len()),
            0
        );
        assert_eq!(winshot_project_flatten(project, 0, &mut output), 0);
        let portable = pixels::decode_png(slice::from_raw_parts(output.data, output.len)).unwrap();
        assert_ne!(portable.into_bytes(), original);
        winshot_buffer_free(output);
        output = EMPTY;
        assert_eq!(
            winshot_project_flatten_with(
                project,
                0,
                Some(draw),
                (&mut calls as *mut u32).cast(),
                &mut output
            ),
            0
        );
        let flattened = pixels::decode_png(slice::from_raw_parts(output.data, output.len)).unwrap();
        assert_eq!(flattened.view().pixel(0, 0), [0, 0, 0, 255]);
        assert_eq!(flattened.view().pixel(1, 0), [23, 17, 61, 255]);
        assert_eq!(calls, 1);
        winshot_buffer_free(output);
        winshot_project_free(project);
    }
}

#[test]
fn ffi_resize_and_mosaic_sampling_are_explicit() {
    let original = [23, 17, 61, 192].repeat(12);
    let input = input_bgra(&original, 4, 3);
    let area = Rect {
        x: 0,
        y: 0,
        width: 4,
        height: 3,
    };
    let mut output = Raster {
        width: 0,
        height: 0,
        stride: 0,
        buffer: EMPTY,
    };
    let expected_native = if cfg!(windows) { 0 } else { 3 };
    unsafe {
        assert_eq!(
            winshot_pixels_transform_with(input, area, 2, 2, 0, 0, 9, &mut output),
            1
        );
        assert_eq!(
            winshot_pixels_transform_with(input, area, 2, 2, 0, 0, 2, &mut output),
            expected_native
        );
        winshot_buffer_free(output.buffer);
        output.buffer = EMPTY;
        assert_eq!(
            winshot_pixels_seeded_mosaic(input, area, 2, 42, 1, &mut output),
            expected_native
        );
        winshot_buffer_free(output.buffer);
    }
}

#[test]
fn portable_bicubic_c_abi_filters_transparent_edges() {
    let pixels = [255, 0, 0, 0, 0, 0, 255, 255];
    let input = input_bgra(&pixels, 2, 1);
    let area = Rect {
        x: 0,
        y: 0,
        width: 2,
        height: 1,
    };
    let mut output = Raster {
        width: 0,
        height: 0,
        stride: 0,
        buffer: EMPTY,
    };
    unsafe {
        assert_eq!(
            winshot_pixels_transform_with(input, area, 4, 1, 0, 0, 3, &mut output),
            0
        );
        assert_eq!((output.width, output.height, output.stride), (4, 1, 16));
        assert_eq!(
            slice::from_raw_parts(output.buffer.data, output.buffer.len),
            &[0, 0, 0, 0, 0, 0, 255, 52, 0, 0, 255, 203, 0, 0, 255, 255],
        );
        winshot_buffer_free(output.buffer);
    }
}

#[test]
fn abi_string_and_fractional_centered_crop() {
    let version = unsafe { std::ffi::CStr::from_ptr(winshot_core_abi_version_string()) };
    assert_eq!(
        version.to_str().unwrap(),
        winshot_core_abi_version().to_string()
    );
    let region = RectF64 {
        x: -12.5,
        y: 24.0,
        width: 100.0,
        height: 50.0,
    };
    let mut result = region;
    unsafe {
        assert_eq!(
            winshot_geometry_crop_aspect(region, f64::NAN, &mut result),
            1
        );
        assert_eq!(result.width, 100.0);
        assert_eq!(winshot_geometry_crop_aspect(region, 1.25, &mut result), 0);
    }
    assert_eq!(
        (result.x, result.y, result.width, result.height),
        (6.25, 24.0, 62.5, 50.0)
    );
}

#[test]
fn rect_effect_abi_accepts_padded_bgra_and_overlaps() {
    let (width, height, stride) = (30, 25, 128);
    let mut pixels = vec![0x6a; height * stride];
    let regions = [
        Rect {
            x: 6,
            y: 6,
            width: 9,
            height: 6,
        },
        Rect {
            x: 13,
            y: 7,
            width: 7,
            height: 5,
        },
    ];
    let background = [70, 120, 177, 255];
    for (y, row) in pixels.chunks_exact_mut(stride).enumerate() {
        for (x, pixel) in row[..width * 4].chunks_exact_mut(4).enumerate() {
            let color = if regions.iter().any(|r| r.contains(x as i32, y as i32)) {
                [(x * 53 + y * 17) as u8, 12, 220, 255]
            } else {
                background
            };
            pixel.copy_from_slice(&color);
        }
    }
    let original = pixels.clone();
    let input = Bgra {
        stride,
        ..input_bgra(&pixels, width as u32, height as u32)
    };
    let rects = regions.as_ptr();
    let count = regions.len();
    let read = |output: Raster| unsafe {
        assert_eq!(
            (output.width, output.height, output.stride),
            (width as u32, height as u32, width * 4)
        );
        let bytes = slice::from_raw_parts(output.buffer.data, output.buffer.len).to_vec();
        winshot_buffer_free(output.buffer);
        bytes
    };
    let run = |apply: &dyn Fn(*mut Raster) -> i32| {
        let mut output = Raster {
            width: 0,
            height: 0,
            stride: 0,
            buffer: EMPTY,
        };
        assert_eq!(apply(&mut output), 0);
        read(output)
    };
    let blur = run(&|out| unsafe { winshot_image_blur_rects(input, rects, count, 4, out) });
    let blur_more = run(&|out| unsafe { winshot_image_blur_rects(input, rects, count, 12, out) });
    let erase = run(&|out| unsafe { winshot_image_erase_rects(input, rects, count, out) });
    let pixelate = |seed| {
        run(&|out| unsafe { winshot_image_pixelate_rects(input, rects, count, 5, seed, out) })
    };
    let mosaic = pixelate(73);
    assert_ne!(blur, blur_more);
    assert_ne!(mosaic, pixelate(73 + (1 << 32)));
    assert_eq!(mosaic, pixelate(73));
    assert_eq!(erase, background.repeat(width * height));
    for (y, row) in original.chunks_exact(stride).enumerate() {
        for (x, pixel) in row[..width * 4].chunks_exact(4).enumerate() {
            let i = (y * width + x) * 4;
            if !regions.iter().any(|r| r.contains(x as i32, y as i32)) {
                for effect in [&blur, &blur_more, &erase, &mosaic] {
                    assert_eq!(&effect[i..i + 4], pixel);
                }
            }
        }
    }
    assert_eq!(pixels, original);
}

#[test]
fn rect_effect_abi_rejects_bad_spans_and_preserves_output_on_error() {
    let pixels = [11, 22, 33, 255].repeat(6);
    let input = input_bgra(&pixels, 3, 2);
    let invalid = Rect {
        x: i32::MAX,
        y: 0,
        width: 1,
        height: 1,
    };
    let mut out = Raster {
        width: 99,
        height: 0,
        stride: 0,
        buffer: EMPTY,
    };
    unsafe {
        assert_eq!(
            winshot_image_erase_rects(input, ptr::null(), 1, &mut out),
            1
        );
        assert_eq!(winshot_image_blur_rects(input, &invalid, 1, 5, &mut out), 1);
        assert_eq!(
            winshot_image_pixelate_rects(input, &invalid, usize::MAX, 5, 0, &mut out),
            1
        );
        assert_eq!(
            winshot_image_erase_rects(input, ptr::null(), 0, ptr::null_mut()),
            1
        );
        assert_eq!(out.width, 99);
        assert!(out.buffer.data.is_null());
        assert_eq!(
            winshot_image_erase_rects(input, ptr::null(), 0, &mut out),
            0
        );
        assert_eq!(
            slice::from_raw_parts(out.buffer.data, out.buffer.len),
            pixels
        );
        winshot_buffer_free(out.buffer);
    }
}
