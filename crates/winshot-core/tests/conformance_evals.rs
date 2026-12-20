use serde::de::DeserializeOwned;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
    fs,
    io::Cursor,
    path::{Path, PathBuf},
};
use winshot_core::{
    Error,
    color::{self, Rgba},
    document::{History, Project},
    geometry::{self, Display, NudgeKey, Rect},
    naming,
    pixels::{self, GifEncoder, Image},
    qr,
    scroll::{Axis, Session},
    timeline::{self, GifOptions},
};

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../evals/fixtures")
}

fn value<T: DeserializeOwned>(v: &Value) -> T {
    serde_json::from_value(v.clone()).unwrap()
}

fn string(v: &Value) -> &str {
    v.as_str().unwrap()
}

fn bytes(path: &Value) -> Vec<u8> {
    fs::read(root().join(string(path))).unwrap()
}

fn json(path: &str) -> Value {
    serde_json::from_slice(&fs::read(root().join(path)).unwrap()).unwrap()
}

fn rect(v: &Value) -> Rect {
    let [x, y, width, height] = value(v);
    Rect {
        x,
        y,
        width,
        height,
    }
}

fn ratio(v: &Value) -> f64 {
    let [a, b]: [f64; 2] = value(v);
    a / b
}

fn sha(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn fixture_image(spec: &Value) -> Image {
    let data = bytes(&spec["path"]);
    assert_eq!(sha(&data), string(&spec["png_sha256"]));
    let image = pixels::decode_png(&data).unwrap();
    let shape: [usize; 2] = value(&spec["size"]);
    assert_eq!([image.view().width(), image.view().height()], shape);
    let rgb: Vec<_> = (0..shape[1])
        .flat_map(|y| image.view().row(y).chunks_exact(4))
        .flat_map(|p| [p[2], p[1], p[0]])
        .collect();
    assert_eq!(sha(&rgb), string(&spec["rgb_sha256"]));
    image
}

fn cases(
    path: &str,
    expected_count: usize,
    check: impl Fn(&Value, &Value) + std::panic::RefUnwindSafe,
) {
    let vectors = json(path);
    assert_eq!(vectors["schema_version"], 1);
    let rows = vectors["cases"].as_array().unwrap();
    assert_eq!(rows.len(), expected_count);
    let mut ids = BTreeSet::new();
    let mut failed = Vec::new();
    for row in rows {
        let id = string(&row["id"]);
        assert!(ids.insert(id), "duplicate fixture {id}");
        if std::panic::catch_unwind(|| check(row, &vectors)).is_err() {
            failed.push(id);
        }
    }
    assert_eq!(
        failed,
        [] as [&str; 0],
        "{path}: {}/{expected_count} passed",
        expected_count - failed.len()
    );
    println!("{path}: {expected_count}/{expected_count} passed");
}

#[test]
fn geometry_32() {
    cases("geometry-vectors.json", 32, |c, _| {
        match string(&c["operation"]) {
            "monitor-crop" => assert_eq!(
                geometry::desktop_to_bitmap(
                    rect(&c["desktop_crop_xywh"]),
                    rect(&c["desktop_xywh"])
                ),
                Some(rect(&c["expect_bitmap_xywh"]))
            ),
            "monitor-logical-to-physical" => {
                let [x, y] = value(&c["monitor_origin_px"]);
                let monitor = Display {
                    pixels: Rect {
                        x,
                        y,
                        ..Rect::default()
                    },
                    scale: ratio(&c["scale"]),
                };
                let [x, y, w, h]: [f64; 4] = value(&c["local_logical_xywh"]);
                let (left, top) = monitor.local_points_to_pixels(x, y).unwrap();
                let (right, bottom) = monitor.local_points_to_pixels(x + w, y + h).unwrap();
                assert_eq!(
                    Rect {
                        x: left,
                        y: top,
                        width: right - left,
                        height: bottom - top
                    },
                    rect(&c["expect_desktop_px_xywh"])
                );
            }
            "downscale" => {
                let size = value(&c["source_size"]);
                let result = geometry::downscale_size(size, ratio(&c["scale"])).unwrap();
                assert_eq!(result, value::<[i32; 2]>(&c["expect_size"]));
                assert_eq!(result != size, value::<bool>(&c["expect_changed"]));
            }
            "crop" => {
                let src: Vec<Vec<u8>> = value(&c["source"]);
                let mut image = Image::new(src[0].len() as u32, src.len() as u32).unwrap();
                for (y, row) in src.iter().enumerate() {
                    for (x, &n) in row.iter().enumerate() {
                        image.set(x, y, [n, 0, 0, 255]);
                    }
                }
                let crop = image.view().crop(rect(&c["crop_xywh"])).unwrap();
                let actual: Vec<Vec<u8>> = (0..crop.view().height())
                    .map(|y| crop.view().row(y).chunks_exact(4).map(|p| p[0]).collect())
                    .collect();
                assert_eq!(actual, value::<Vec<Vec<u8>>>(&c["expect_pixels"]));
            }
            "nudge" => {
                let key = match string(&c["key"]) {
                    "Left" => NudgeKey::Left,
                    "Right" => NudgeKey::Right,
                    "Up" => NudgeKey::Up,
                    "Down" => NudgeKey::Down,
                    "[" => NudgeKey::Shrink,
                    "]" => NudgeKey::Grow,
                    key => panic!("unknown key {key}"),
                };
                assert_eq!(
                    geometry::selection_nudge(
                        rect(&c["region_xywh"]),
                        rect(&c["bounds_xywh"]),
                        key,
                        value(&c["shift"]),
                        value(&c["control"])
                    ),
                    Some(rect(&c["expect_xywh"]))
                );
            }
            "recording-aspect" => {
                let index = geometry::RECORDING_RATIOS
                    .iter()
                    .position(|p| p.0 == c["preset"])
                    .unwrap();
                let actual = geometry::RECORDING_RATIOS[index].1;
                assert_eq!(actual, (!c["ratio"].is_null()).then(|| ratio(&c["ratio"])));
                assert_eq!(
                    geometry::fit_aspect(rect(&c["region_xywh"]), rect(&c["bounds_xywh"]), index),
                    Some(rect(&c["expect_xywh"]))
                );
            }
            op => panic!("unknown geometry operation {op}"),
        }
    });
}

#[test]
fn color_12() {
    cases("color-vectors.json", 12, |c, suite| {
        let in_rgb = value(&c["input_components"]);
        let encoded = color::DisplaySample::new(in_rgb, c["input_space"] == "display-p3");
        assert_eq!(
            encoded.input,
            value::<[f64; 3]>(&c["expect_preserved_input_components"])
        );
        let expected: [f64; 3] = value(&c["expect_srgb_encoded"]);
        let tol = suite["srgb_encoded_tolerance"].as_f64().unwrap();
        for (actual, want) in encoded.srgb.into_iter().zip(expected) {
            assert!((actual - want).abs() <= tol, "{actual} vs {want}");
        }
        let rgba = encoded.rgba();
        assert_eq!(
            [rgba.r, rgba.g, rgba.b],
            value::<[u8; 3]>(&c["expect_rgb8"])
        );
        assert_eq!(rgba.hex(), string(&c["expect_hex"]));
        assert_eq!(rgba.rgb_text(), string(&c["expect_rgb"]));
        assert_eq!(rgba.hsl_text(), string(&c["expect_hsl"]));
        assert_eq!(
            rgba.cmyk_percent(),
            value::<[u8; 4]>(&c["expect_cmyk_percent"])
        );
        assert_eq!(rgba.cmyk_text(), string(&c["expect_cmyk"]));
        assert_eq!(Rgba::parse(string(&c["expect_hex"])), Some(rgba));
    });
}

#[test]
fn filenames_10() {
    cases("filename-template-vectors.json", 10, |c, suite| {
        let (date, time) = string(&suite["local_time"]).split_once('T').unwrap();
        let time = time.replace(':', ".");
        let ext = string(&c["extension"]);
        let mut counter = c["counter"].as_i64().unwrap_or(0) as i32;
        let op = string(&c["operation"]);
        let stem = if op == "explicit-unique" {
            string(&c["base_name"]).to_owned()
        } else {
            naming::expand(
                string(&c["template"]),
                date,
                &time,
                c["app"].as_str().unwrap_or(""),
                c["title"].as_str().unwrap_or(""),
                &mut counter,
            )
        };
        let name = if op == "template" {
            format!("{stem}.{}", ext.trim_start_matches('.'))
        } else {
            assert!(matches!(op, "templated-unique" | "explicit-unique"));
            // The virtual directory gives the production suffix selection exactly the listed collisions.
            let existing: Vec<String> = value(&c["existing"]);
            naming::unique_name(&stem, ext, op == "explicit-unique", |name| {
                Ok(existing.iter().any(|old| old.eq_ignore_ascii_case(name)))
            })
            .unwrap()
        };
        assert_eq!(name, string(&c["expect_name"]));
        if !c["expect_counter"].is_null() {
            assert_eq!(counter, value::<i32>(&c["expect_counter"]));
        }
    });
}

#[test]
fn gif_15() {
    cases("gif-timing-vectors.json", 15, |c, _| {
        let op = string(&c["operation"]);
        match op {
            "ping-pong" | "trim" => {
                let (first, last): (u32, u32) = (value(&c["first"]), value(&c["last"]));
                let opts = GifOptions {
                    ping_pong: op == "ping-pong",
                    ..GifOptions::default()
                };
                let frames =
                    timeline::gif_plan(&vec![10; last as usize + 2], first, last, opts).unwrap();
                assert_eq!(
                    frames.iter().map(|f| f.index).collect::<Vec<_>>(),
                    value::<Vec<u32>>(&c["expect_order"])
                );
                assert_eq!(frames.len(), value::<usize>(&c["expect_count"]));
            }
            "crop-scale" => {
                let [w, h] = value(&c["source_size"]);
                let (crop, size) =
                    timeline::gif_dimensions(w, h, ratio(&c["ratio"]), value(&c["scale"])).unwrap();
                assert_eq!(crop, rect(&c["expect_crop_xywh"]));
                assert_eq!(size, value::<[i32; 2]>(&c["expect_size"]));
            }
            "loop" => {
                let repeats = value::<bool>(&c["loop"]).then(|| value(&c["repeats"]));
                let gif = GifEncoder::new(1, 1, repeats).unwrap().finish();
                let marker = b"NETSCAPE2.0";
                let data = gif
                    .windows(marker.len())
                    .position(|p| p == marker)
                    .map(|i| {
                        let start = i + marker.len();
                        assert_eq!(gif[start], 3);
                        assert_eq!(gif[start + 4], 0);
                        gif[start + 1..start + 4].to_vec()
                    });
                assert_eq!(data, value::<Option<Vec<u8>>>(&c["expect_netscape_data"]));
            }
            "encode-delay" => {
                let fps = value(&c["fps"]);
                let speed: f64 = value(&c["speed"]);
                let expected: Vec<u16> = value(&c["expect_cs"]);
                let source: Vec<u16> = if fps != 0 {
                    vec![10; expected.len()]
                } else {
                    value(&c["source_cs"])
                };
                let order: Option<Vec<u32>> = value(&c["order"]);
                let options = GifOptions {
                    fps,
                    speed_num: (speed * 2.0) as u32,
                    speed_den: 2,
                    ping_pong: order.as_ref().is_some_and(|v| v.len() > source.len()),
                    ..GifOptions::default()
                };
                let plan =
                    timeline::gif_plan(&source, 0, source.len() as u32 - 1, options).unwrap();
                if let Some(order) = order {
                    assert_eq!(plan.iter().map(|f| f.index).collect::<Vec<_>>(), order);
                }
                let image = Image::new(1, 1).unwrap();
                let mut encoder = GifEncoder::new(1, 1, None).unwrap();
                for frame in &plan {
                    encoder.frame(image.view(), frame.delay_cs).unwrap();
                }
                let output = encoder.finish();
                let encoded: Vec<_> = output
                    .windows(6)
                    .filter(|w| w[..4] == [0x21, 0xf9, 4, 4])
                    .map(|w| u16::from_le_bytes([w[4], w[5]]))
                    .collect();
                assert_eq!(
                    plan.iter().map(|f| f.delay_cs).collect::<Vec<_>>(),
                    expected
                );
                assert_eq!(encoded, expected);
                assert_eq!(
                    encoded.iter().map(|&n| u32::from(n)).sum::<u32>(),
                    value::<u32>(&c["expect_total_cs"])
                );
            }
            _ => panic!("unknown GIF operation {op}"),
        }
    });
}

#[test]
fn qr_5() {
    cases("qr-vectors/vectors.json", 5, |c, _| {
        let image = fixture_image(&c["image"]);
        let text = c["expect_text"].as_str();
        for hit in [qr::decode_fast(image.view()), qr::decode_deep(image.view())] {
            assert_eq!(hit.as_ref().map(|q| q.text.as_str()), text);
            if let Some(hit) = hit {
                assert_eq!(
                    hit.bounds.intersect(image.view().bounds()),
                    Some(hit.bounds)
                );
            }
        }
    });
}

#[test]
fn scroll_9() {
    cases("scroll-vectors/vectors.json", 9, |c, _| {
        let horizontal = c["axis"] == "horizontal";
        let axis = if horizontal {
            Axis::Horizontal
        } else {
            Axis::Vertical
        };
        let viewport = rect(&c["moving_content_rect_xywh"]);
        let frames: Vec<_> = c["frames"]
            .as_array()
            .unwrap()
            .iter()
            .map(|spec| {
                let image = fixture_image(spec);
                let bounds = image.view().bounds();
                // Retain fixed bands along the scroll axis for detection and output.
                let pane = if horizontal {
                    Rect {
                        y: viewport.y,
                        height: viewport.height,
                        ..bounds
                    }
                } else {
                    Rect {
                        x: viewport.x,
                        width: viewport.width,
                        ..bounds
                    }
                };
                image.view().crop(pane).unwrap()
            })
            .collect();
        let mut session = Session::begin(axis, frames[0].view(), pixels::IMAGE_BUDGET).unwrap();
        let displacements: Result<Vec<_>, _> = frames[1..]
            .iter()
            .map(|frame| session.feed(frame.view()).map(|m| m.offset))
            .collect();
        match string(&c["expect_outcome"]) {
            "refused-ambiguous" => {
                assert_eq!(displacements, Err(Error::Ambiguous));
                assert_eq!(session.finish_complete(), Err(Error::Ambiguous));
            }
            "complete" => {
                let shifts = displacements.unwrap();
                assert_eq!(
                    shifts,
                    value::<Vec<i32>>(&c["expect_relative_displacements"])
                );
                assert_eq!(shifts[0].is_positive(), c["initial_direction"] == "forward");
                let expected_offsets: Vec<i32> = value(&c["expect_offsets"]);
                let mut offsets = vec![0];
                for shift in shifts {
                    offsets.push(offsets.last().unwrap() + shift);
                }
                let origin = *offsets.iter().min().unwrap();
                assert_eq!(
                    offsets.iter().map(|n| n - origin).collect::<Vec<_>>(),
                    expected_offsets
                );
                assert_eq!(
                    session.finish_complete().unwrap(),
                    fixture_image(&c["expect_stitched"])
                );
            }
            outcome => panic!("unknown scroll outcome {outcome}"),
        }
    });
}

#[test]
fn scroll_strict_finish_refuses_a_truncated_capture() {
    let vectors = json("scroll-vectors/vectors.json");
    let frames = vectors["cases"][0]["frames"].as_array().unwrap();
    let first = fixture_image(&frames[0]);
    let second = fixture_image(&frames[1]);
    let budget = first.view().width() * first.view().height() * 4;
    let mut session = Session::begin(Axis::Vertical, first.view(), budget).unwrap();
    assert_eq!(session.feed(second.view()), Err(Error::Limit));
    assert_eq!(session.finish_complete(), Err(Error::Limit));
}

#[test]
fn project_3() {
    cases("project-v1-vectors.json", 3, |c, suite| {
        let archive = &suite["archive"];
        let blob = bytes(&archive["path"]);
        assert_eq!(sha(&blob), string(&archive["sha256"]));
        let zip = zip::ZipArchive::new(Cursor::new(&blob)).unwrap();
        assert_eq!(
            zip.file_names()
                .map(|name| name.unwrap().into_owned())
                .collect::<BTreeSet<_>>(),
            value::<BTreeSet<String>>(&archive["entries"])
        );
        let schema = json(string(&suite["annotations"]));
        let source = fixture_image(&suite["source"]);
        let embedded: Vec<_> = suite["embedded"]
            .as_array()
            .unwrap()
            .iter()
            .map(fixture_image)
            .collect();
        let project = Project::load(&blob).unwrap();
        assert_eq!(*project.source, source);
        assert!(
            project
                .images
                .iter()
                .map(|i| i.as_ref())
                .eq(embedded.iter())
        );
        match string(&c["operation"]) {
            "load-save-reload" => {
                assert_eq!(c["expect_json_semantics"], "exact");
                for p in [&project, &Project::load(&project.save().unwrap()).unwrap()] {
                    assert_eq!(serde_json::to_value(&p.schema).unwrap(), schema);
                    assert_eq!(*p.source, source);
                    assert!(p.images.iter().map(|i| i.as_ref()).eq(embedded.iter()));
                    let marks = &p.schema.annotations;
                    assert_eq!(
                        marks
                            .iter()
                            .map(|m| m.field("type").unwrap().as_str().unwrap())
                            .collect::<Vec<_>>(),
                        value::<Vec<String>>(&c["expect_annotation_types"])
                    );
                    assert_eq!(
                        marks
                            .iter()
                            .map(|m| m.field("z").unwrap().as_u64().unwrap())
                            .collect::<Vec<_>>(),
                        value::<Vec<u64>>(&c["expect_z_order"])
                    );
                    assert_eq!(
                        marks
                            .iter()
                            .filter_map(|m| m.field("image").and_then(Value::as_u64))
                            .collect::<Vec<_>>(),
                        value::<Vec<u64>>(&c["expect_image_indices"])
                    );
                    let sample = &c["expect_editable_redact_source_sample"];
                    let [x, y] = value(&sample["xy"]);
                    let [b, g, r, _] = p.source.view().pixel(x, y);
                    assert_eq!([r, g, b], value::<[u8; 3]>(&sample["rgb"]));
                }
            }
            "open-delete-last-undo-redo" => {
                let mut history = History::new(project, 8);
                let mut actual = vec![history.current().canvas_bounds().unwrap()];
                history
                    .apply(|p| {
                        p.schema.annotations.pop().unwrap();
                        Ok(())
                    })
                    .unwrap();
                actual.push(history.current().canvas_bounds().unwrap());
                assert!(history.undo());
                actual.push(history.current().canvas_bounds().unwrap());
                assert!(history.redo());
                actual.push(history.current().canvas_bounds().unwrap());
                assert_eq!(
                    actual,
                    c["expect_canvas_sequence_xywh"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(rect)
                        .collect::<Vec<_>>()
                );
                let bounds = history.current().source.view().bounds();
                assert_eq!(
                    [bounds.x, bounds.y],
                    value::<[i32; 2]>(&c["expect_origin_unchanged"])
                );
            }
            "flatten-source-with-only-redact-mark" => {
                let mut p = project;
                p.schema
                    .annotations
                    .retain(|mark| mark.field("z") == Some(&c["redact_z"]));
                let mask = rect(&c["expect_blackout_xywh"]);
                let alpha = value(&c["expect_alpha"]);
                let flat = p.flatten(false).unwrap();
                assert_eq!(flat, fixture_image(&c["expect_image"]));
                for y in mask.y..mask.y + mask.height {
                    for x in mask.x..mask.x + mask.width {
                        assert_eq!(flat.view().pixel(x as usize, y as usize), [0, 0, 0, alpha]);
                    }
                }
                let png = pixels::encode_png(flat.view()).unwrap();
                assert_eq!(pixels::decode_png(&png).unwrap(), flat);
                let mut next = &png[8..];
                loop {
                    let n = u32::from_be_bytes(next[..4].try_into().unwrap()) as usize;
                    assert!(matches!(&next[4..8], b"IHDR" | b"IDAT" | b"IEND"));
                    let end = &next[4..8] == b"IEND";
                    next = &next[12 + n..];
                    if end {
                        assert!(next.is_empty());
                        break;
                    }
                }
                let mut history = History::new(p, 8);
                history.flatten_destructively(false).unwrap();
                assert!(!history.undo());
                assert!(history.current().schema.annotations.is_empty());
                assert!(history.current().images.is_empty());
                assert_eq!(*history.current().source, flat);
            }
            op => panic!("unknown project operation {op}"),
        }
    });
}

#[test]
fn stored_project_detects_corruption_and_keeps_deflated_legacy_support() {
    use std::io::Write;
    let blob = fs::read(root().join("project-v1-sample/annotation-suite.winshot")).unwrap();
    let project = Project::load(&blob).unwrap();
    let saved = project.save().unwrap();
    let mut archive = zip::ZipArchive::new(Cursor::new(&saved)).unwrap();
    let mut corrupt = saved.clone();
    let start = archive.by_name("source.png").unwrap().data_start().unwrap() as usize;
    corrupt[start + 1] ^= 0x40;
    assert!(matches!(Project::load(&corrupt), Err(Error::InvalidData)));

    for zip64 in [false, true] {
        let mut legacy = zip::ZipWriter::new(Cursor::new(Vec::new()));
        let deflated = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Deflated)
            .large_file(zip64);
        for path in ["source.png", "annotations.json", "images/0.png"] {
            let mut entry = archive.by_name(path).unwrap();
            legacy.start_file(path, deflated).unwrap();
            std::io::copy(&mut entry, &mut legacy).unwrap();
        }
        legacy.flush().unwrap();
        let reload = Project::load(&legacy.finish().unwrap().into_inner()).unwrap();
        assert_eq!(project.schema, reload.schema);
        assert_eq!(project.source, reload.source);
        assert_eq!(project.images, reload.images);
    }
}
