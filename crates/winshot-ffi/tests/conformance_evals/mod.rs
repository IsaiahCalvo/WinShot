use std::{fs, mem::MaybeUninit, path::Path, ptr, slice};

use crate::*;
use serde_json::Value;
use winshot_core::{
    geometry::Rect,
    pixels::{Image, decode_png},
};

fn fixture(path: &str) -> Vec<u8> {
    fs::read(
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../evals/fixtures")
            .join(path),
    )
    .unwrap()
}

fn vectors(path: &str) -> Value {
    serde_json::from_slice(&fixture(path)).unwrap()
}

fn image(spec: &Value) -> Image {
    decode_png(&fixture(spec["path"].as_str().unwrap())).unwrap()
}

fn raster_view(data: &[u8], size: Rect) -> Bgra {
    Bgra {
        data: data.as_ptr(),
        len: data.len(),
        width: size.width as u32,
        height: size.height as u32,
        stride: size.width as usize * 4,
    }
}

struct OwnedBuffer(Buffer);

impl OwnedBuffer {
    fn bytes(&self) -> &[u8] {
        if self.0.len == 0 {
            return &[];
        }
        // A successful FFI call owns this allocation until Drop.
        unsafe { slice::from_raw_parts(self.0.data, self.0.len) }
    }
}

impl Drop for OwnedBuffer {
    fn drop(&mut self) {
        // The ABI takes the pointer/length pair exactly once.
        unsafe {
            winshot_buffer_free(Buffer {
                data: self.0.data,
                len: self.0.len,
            });
        }
    }
}

#[test]
fn qr_rotation_and_blank_through_abi() {
    let vectors = vectors("qr-vectors/vectors.json");
    for case in vectors["cases"].as_array().unwrap() {
        let image = image(&case["image"]);
        let bounds = image.view().bounds();
        let data = image.into_bytes();
        for deep in [0, 1] {
            let mut text = MaybeUninit::uninit();
            let mut region = Rect::default();
            // The input and both output slots stay live during the call.
            let status = unsafe {
                winshot_qr_decode(
                    raster_view(&data, bounds),
                    deep,
                    text.as_mut_ptr(),
                    &mut region,
                )
            };
            if let Some(expected) = case["expect_text"].as_str() {
                assert_eq!(status, 0, "{}", case["id"]);
                let text = OwnedBuffer(unsafe { text.assume_init() });
                assert_eq!(text.bytes(), expected.as_bytes());
                assert_eq!(region.intersect(bounds), Some(region));
            } else {
                assert_eq!(status, 6);
                assert_eq!(region, Rect::default());
            }
        }
    }
}

#[test]
fn gif_timing_through_abi() {
    let vectors = vectors("gif-timing-vectors.json");
    for case in vectors["cases"].as_array().unwrap() {
        let operation = case["operation"].as_str().unwrap();
        let (delays, first, last, config) = match operation {
            "trim" | "ping-pong" => {
                let first = case["first"].as_u64().unwrap() as u32;
                let last = case["last"].as_u64().unwrap() as u32;
                (
                    vec![10; last as usize + 2],
                    first,
                    last,
                    GifConfig {
                        fps: 0,
                        speed_num: 1,
                        speed_den: 1,
                        ping_pong: u32::from(operation == "ping-pong"),
                    },
                )
            }
            "encode-delay" => {
                let fps = case["fps"].as_u64().unwrap() as u32;
                let expected = case["expect_cs"].as_array().unwrap();
                let delays: Vec<u16> = if fps == 0 {
                    serde_json::from_value(case["source_cs"].clone()).unwrap()
                } else {
                    vec![10; expected.len()]
                };
                let last = delays.len() as u32 - 1;
                let config = GifConfig {
                    fps,
                    speed_num: (case["speed"].as_f64().unwrap() * 2.0) as u32,
                    speed_den: 2,
                    ping_pong: u32::from(expected.len() > delays.len()),
                };
                (delays, 0, last, config)
            }
            "loop" | "crop-scale" => continue, // These use the core encoder and sizing APIs.
            _ => panic!("unknown GIF fixture {operation}"),
        };
        let mut output = MaybeUninit::uninit();
        // Input and the output slot are live throughout the call.
        let status = unsafe {
            winshot_gif_timeline(
                delays.as_ptr(),
                delays.len(),
                first,
                last,
                config,
                output.as_mut_ptr(),
            )
        };
        assert_eq!(status, 0, "{}", case["id"]);
        let output = OwnedBuffer(unsafe { output.assume_init() });
        let (frames, tail) = output.bytes().as_chunks::<6>();
        assert!(tail.is_empty());
        if let Some(order) = case["expect_order"]
            .as_array()
            .or_else(|| case["order"].as_array())
        {
            let indices = frames
                .iter()
                .map(|f| u32::from_le_bytes(f[..4].try_into().unwrap()));
            assert!(indices.eq(order.iter().map(|v| v.as_u64().unwrap() as u32)));
        }
        if let Some(delays) = case["expect_cs"].as_array() {
            let timing = frames.iter().map(|f| u16::from_le_bytes([f[4], f[5]]));
            assert!(timing.eq(delays.iter().map(|v| v.as_u64().unwrap() as u16)));
        }
    }
}

#[test]
fn project_round_trip_and_flatten_through_abi() {
    let vectors = vectors("project-v1-vectors.json");
    let blob = fixture(vectors["archive"]["path"].as_str().unwrap());
    let schema: Value =
        serde_json::from_slice(&fixture(vectors["annotations"].as_str().unwrap())).unwrap();
    // Handles come from the FFI allocator and are returned to its matching destructor.
    unsafe {
        let mut project = ptr::null_mut();
        assert_eq!(
            winshot_project_load(blob.as_ptr(), blob.len(), &mut project),
            0
        );
        let mut saved = MaybeUninit::uninit();
        assert_eq!(winshot_project_save(project, saved.as_mut_ptr()), 0);
        let saved = OwnedBuffer(saved.assume_init());
        winshot_project_free(project);

        assert_eq!(
            winshot_project_load(saved.bytes().as_ptr(), saved.bytes().len(), &mut project),
            0
        );
        let mut stored_schema = MaybeUninit::uninit();
        assert_eq!(
            winshot_project_schema(project, stored_schema.as_mut_ptr()),
            0
        );
        let stored_schema = OwnedBuffer(stored_schema.assume_init());
        assert_eq!(
            serde_json::from_slice::<Value>(stored_schema.bytes()).unwrap(),
            schema
        );

        let fixture = &vectors["cases"][2];
        let mut mask_only = schema;
        mask_only["annotations"]
            .as_array_mut()
            .unwrap()
            .retain(|mark| mark["z"] == fixture["redact_z"]);
        let json = serde_json::to_vec(&mask_only).unwrap();
        assert_eq!(
            winshot_project_set_schema(project, json.as_ptr(), json.len()),
            0
        );
        let mut flat = MaybeUninit::uninit();
        assert_eq!(winshot_project_flatten(project, 0, flat.as_mut_ptr()), 0);
        winshot_project_free(project);
        let output = OwnedBuffer(flat.assume_init());
        let expected = image(&fixture["expect_image"]);
        assert_eq!(decode_png(output.bytes()).unwrap(), expected);
    }
}

#[test]
fn scroll_sequences_and_ambiguous_finish_through_abi() {
    let vectors = vectors("scroll-vectors/vectors.json");
    for case in vectors["cases"].as_array().unwrap() {
        let horizontal = case["axis"] == "horizontal";
        let [x, y, width, height]: [i32; 4] =
            serde_json::from_value(case["moving_content_rect_xywh"].clone()).unwrap();
        let frames: Vec<_> = case["frames"]
            .as_array()
            .unwrap()
            .iter()
            .map(|spec| {
                let image = image(spec);
                let bounds = image.view().bounds();
                let pane = if horizontal {
                    Rect {
                        y,
                        height,
                        ..bounds
                    }
                } else {
                    Rect { x, width, ..bounds }
                };
                image.view().crop(pane).unwrap().into_bytes()
            })
            .collect();
        let bounds = image(&case["frames"][0]).view().bounds();
        let bounds = if horizontal {
            Rect { height, ..bounds }
        } else {
            Rect { width, ..bounds }
        };
        // The session copies each frame during its call, and finish consumes the handle.
        unsafe {
            let mut session = ptr::null_mut();
            assert_eq!(
                winshot_scroll_begin(
                    raster_view(&frames[0], bounds),
                    u32::from(horizontal),
                    1 << 20,
                    &mut session
                ),
                0
            );
            let displacements = case["expect_relative_displacements"].as_array();
            let mut refused = false;
            for (i, frame) in frames[1..].iter().enumerate() {
                let mut offset = i32::MIN;
                let status = winshot_scroll_feed(session, raster_view(frame, bounds), &mut offset);
                if let Some(expected) = displacements {
                    assert_eq!(status, 0, "{}", case["id"]);
                    assert_eq!(i64::from(offset), expected[i].as_i64().unwrap());
                } else if status == 5 {
                    assert_eq!(offset, i32::MIN);
                    refused = true;
                    break;
                }
            }
            let mut flat = MaybeUninit::uninit();
            let status = winshot_scroll_finish(session, flat.as_mut_ptr());
            match case["expect_outcome"].as_str().unwrap() {
                "complete" => {
                    assert_eq!(status, 0);
                    let Raster {
                        width,
                        height,
                        stride,
                        buffer,
                    } = flat.assume_init();
                    let output = OwnedBuffer(buffer);
                    let expected = image(&case["expect_stitched"]);
                    assert_eq!(
                        (width as usize, height as usize, stride),
                        (
                            expected.view().width(),
                            expected.view().height(),
                            expected.view().width() * 4
                        )
                    );
                    assert_eq!(output.bytes(), expected.into_bytes());
                }
                "refused-ambiguous" => {
                    assert!(refused);
                    assert_eq!(status, 5);
                }
                outcome => panic!("unknown outcome {outcome}"),
            }
        }
    }
}
