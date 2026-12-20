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

fn region(x: i32, y: i32, width: i32, height: i32) -> Rect {
    Rect {
        x,
        y,
        width,
        height,
    }
}

#[test]
fn cap_005_previous_physical_region() {
    let mut previous = geometry::PreviousRegion::default();
    let original = region(-200, 10, 240, 90);
    let desktop = region(-600, 0, 1200, 900);
    assert_eq!(previous.repeat(desktop), None);
    assert_eq!(previous.accept(original), Some(()));
    assert_eq!(previous.repeat(desktop), Some(original));
    assert_eq!(
        previous.repeat(region(0, 20, 800, 800)),
        Some(region(0, 20, 40, 80))
    );
    assert_eq!(previous.repeat(region(50, 0, 800, 800)), None);
    assert_eq!(previous.accept(region(i32::MAX, 0, 2, 2)), None);
    assert_eq!(previous.repeat(desktop), Some(original));
}

#[test]
fn cap_017_all_region_edges_cross_and_clamp() {
    use geometry::RegionEdge::*;
    let screen = region(-10, -8, 100, 100);
    let initial = region(10, 10, 30, 40);
    for (edge, fixed, through, end, expected) in [
        (Left, 40, 51, i32::MAX, region(40, 10, 50, 40)),
        (Right, 10, 0, i32::MIN, region(-10, 10, 20, 40)),
        (Top, 50, 61, i32::MAX, region(10, 50, 30, 42)),
        (Bottom, 10, 0, i32::MIN, region(10, -8, 30, 18)),
    ] {
        let touching = geometry::drag_edge(initial, edge, fixed, screen).unwrap();
        assert_eq!(touching.width.min(touching.height), 1);
        let crossed = geometry::drag_edge(initial, edge, through, screen).unwrap();
        assert_eq!(crossed.intersect(expected), Some(crossed));
        let result = geometry::drag_edge(initial, edge, end, screen).unwrap();
        assert_eq!(result, expected);
        let (right, bottom) = result.edges().unwrap();
        assert!(result.contains(right - 1, bottom - 1));
        assert!(!result.contains(right, bottom - 1));
        assert!(!result.contains(right - 1, bottom));
    }
}

#[test]
fn msr_001_distance_readouts_and_units() {
    use geometry::DistanceUnit::*;
    let labels = |unit| geometry::distance_labels([-1, 2], [71, 98], unit).unwrap();
    assert_eq!(labels(Pixels), ["72 px", "96 px", "120 px"]);
    assert_eq!(labels(Dips { dpi: 144.0 }), ["48 dip", "64 dip", "80 dip"]);
    assert_eq!(
        labels(Points {
            pixels_per_point: 1.5
        }),
        ["48.00 pt", "64.00 pt", "80.00 pt"]
    );
    assert_eq!(
        labels(Inches { dpi: 96.0 }),
        ["0.75 in", "1.00 in", "1.25 in"]
    );
    assert_eq!(
        labels(Millimeters { dpi: 96.0 }),
        ["19.05 mm", "25.40 mm", "31.75 mm"]
    );
    assert_eq!(
        labels(Centimeters { dpi: 96.0 }),
        ["1.91 cm", "2.54 cm", "3.18 cm"]
    );
    assert!(geometry::distance_labels([0, 0], [1, 2], Inches { dpi: 0.0 }).is_none());
}

#[test]
fn msr_004_wcag_and_apca_measured_polarities() {
    let sample = Image::from_bgra(
        3,
        1,
        vec![0, 0, 0, 255, 255, 255, 255, 255, 30, 90, 150, 255],
    )
    .unwrap();
    let take = |x| {
        let [b, g, r, _] = sample.view().pixel(x, 0);
        [r, g, b].map(|c| f64::from(c) / 255.0)
    };
    let (black, white, other) = (take(0), take(1), take(2));
    assert_eq!(color::contrast(black, white), 21.0);
    assert_eq!(color::contrast(white, black), 21.0);
    assert_eq!(color::contrast(other, other), 1.0);
    assert_eq!(color::apca_lc(other, other), 0.0);
    assert!((color::apca_lc(black, white) - 106.04).abs() < 0.02);
    assert!((color::apca_lc(white, black) + 107.88).abs() < 0.02);
}

#[test]
fn scr_012_revisit_deduplicates_rows_and_columns() {
    // Includes both static reversal vectors with exact stitched-image checks.
    scroll_9();
    let mut all = Image::new(168, 168).unwrap();
    for y in 0i32..168 {
        for x in 0i32..168 {
            let key = ((x as u32 + (y as u32) * 168) ^ 0x59a9).wrapping_mul(0x9e37_79b1);
            let [a, b, c, _] = key.to_le_bytes();
            all.fill(region(x, y, 1, 1), [a, b, c, 255]);
        }
    }
    for axis in [Axis::Vertical, Axis::Horizontal] {
        let pane = |at, n| match axis {
            Axis::Vertical => region(0, at, 168, n),
            Axis::Horizontal => region(at, 0, n, 168),
        };
        let frame = |at| all.view().subview(pane(at, 96)).unwrap();
        let mut stitch = Session::begin(axis, frame(0), pixels::IMAGE_BUDGET).unwrap();
        for (at, shift) in [(24, 24), (48, 24), (24, -24), (0, -24), (24, 24), (72, 48)] {
            assert_eq!(stitch.feed(frame(at)).unwrap().offset, shift);
        }
        assert_eq!(stitch.finish_complete().unwrap(), all);
    }
}

#[test]
fn ocr_003_orders_words_and_lines_in_four_orientations() {
    use winshot_core::ocr::{self, Line, Orientation::*, Word};
    let page = region(0, 0, 120, 120);
    for (orientation, project) in [
        (Upright, 0),
        (Clockwise, 1),
        (UpsideDown, 2),
        (CounterClockwise, 3),
    ] {
        let rotate = |r: Rect| match project {
            0 => r,
            1 => region(120 - r.y - r.height, r.x, r.height, r.width),
            2 => region(120 - r.x - r.width, 120 - r.y - r.height, r.width, r.height),
            _ => region(r.y, 120 - r.x - r.width, r.height, r.width),
        };
        let line = |y, a: &str, b: &str| Line {
            bounds: rotate(region(10, y, 45, 10)),
            words: vec![
                Word {
                    bounds: rotate(region(32, y + 1, 15, 8)),
                    text: b.into(),
                },
                Word {
                    bounds: rotate(region(10, y, 18, 8)),
                    text: a.into(),
                },
            ],
        };
        assert_eq!(
            ocr::reading_order(
                &[line(70, "read", "second"), line(10, "read", "first")],
                page,
                orientation
            )
            .unwrap(),
            ["read first", "read second"]
        );
    }
}

#[test]
fn ocr_004_clipboard_preserves_lines_and_payloads() {
    use winshot_core::ocr::clipboard_text;
    let lines = ["alpha", "beta"];
    let codes = ["https://example.com", "asset-14"];
    assert_eq!(
        clipboard_text(&lines, &codes, false),
        "alpha\nbeta\n\nhttps://example.com\nasset-14"
    );
    assert_eq!(
        clipboard_text(&lines, &codes, true),
        "alpha beta\n\nhttps://example.com\nasset-14"
    );
    assert_eq!(
        clipboard_text(&[], &codes, false),
        "https://example.com\nasset-14"
    );
    assert_eq!(clipboard_text(&lines, &[], false), "alpha\nbeta");
    assert!(clipboard_text(&[], &[], false).is_empty());
}

#[test]
fn ocr_005_link_ranges_leave_source_text_intact() {
    use winshot_core::ocr::links;
    let text = "See (https://example.com/wiki/Example_(topic)). Then HTTP://example.org/a?q=1, or ftp://example.net.";
    let found = links(text, true);
    assert_eq!(
        found
            .iter()
            .map(|range| &text[range.clone()])
            .collect::<Vec<_>>(),
        [
            "https://example.com/wiki/Example_(topic)",
            "HTTP://example.org/a?q=1"
        ]
    );
    assert_eq!(&text[found[0].end..found[1].start], "). Then ");
    assert!(links(text, false).is_empty());
    assert!(links("https://, javascript:alert(1)", true).is_empty());
}

#[test]
fn vid_003_trim_clamps_to_ordered_timestamps() {
    use timeline::VideoRange;
    assert_eq!(
        VideoRange::clamp(-1.0, 20.0, 9.0).unwrap(),
        VideoRange {
            start: 0.0,
            end: 9.0
        }
    );
    assert_eq!(
        VideoRange::clamp(5.0, 4.0, 9.0).unwrap(),
        VideoRange {
            start: 5.0,
            end: 5.1
        }
    );
    assert_eq!(
        VideoRange::clamp(10.0, 0.0, 9.0).unwrap(),
        VideoRange {
            start: 8.9,
            end: 9.0
        }
    );
    assert_eq!(
        VideoRange::clamp(10.0, 0.0, 0.05).unwrap(),
        VideoRange {
            start: 0.0,
            end: 0.05
        }
    );
    assert_eq!(
        VideoRange::clamp(f64::NAN, f64::INFINITY, 9.0).unwrap(),
        VideoRange {
            start: 0.0,
            end: 9.0
        }
    );
    assert_eq!(VideoRange::clamp(0.0, 1.0, 0.0), Err(Error::InvalidInput));
}

#[test]
fn vid_007_video_duration_and_bitrate_estimates() {
    use timeline::{MP4_ESTIMATED_AUDIO_BPS, VideoEstimate, VideoRange};
    let range = VideoRange::clamp(3.0, 8.0, 9.0).unwrap();
    assert_eq!(
        range.estimate(4_000_000, MP4_ESTIMATED_AUDIO_BPS).unwrap(),
        VideoEstimate {
            seconds: 5.0,
            bytes: 2_620_000
        }
    );
    assert_eq!(
        range.estimate(2_000_000, 0).unwrap(),
        VideoEstimate {
            seconds: 5.0,
            bytes: 1_250_000
        }
    );
    assert_eq!(
        VideoRange::clamp(3.0, 5.5, 6.0)
            .unwrap()
            .estimate(2_000_000, 0)
            .unwrap(),
        VideoEstimate {
            seconds: 2.5,
            bytes: 625_000
        }
    );
}

fn decode_fixture_gif(gif: &[u8]) -> (usize, Vec<[u8; 3]>) {
    assert_eq!(&gif[..6], b"GIF89a");
    assert_eq!(gif[21], 0x2c);
    let palette_size = 2usize << (gif[30] & 7);
    let palette_end = 31 + 3 * palette_size;
    let palette = gif[31..palette_end].as_chunks::<3>().0;
    let minimum = gif[palette_end];
    let mut packed = Vec::new();
    let mut blocks = palette_end + 1;
    while gif[blocks] != 0 {
        let count = usize::from(gif[blocks]);
        packed.extend_from_slice(&gif[blocks + 1..blocks + 1 + count]);
        blocks += 1 + count;
    }
    assert_eq!(gif[blocks + 1], 0x3b);
    let clear = 1usize << minimum;
    let mut bit = 0;
    let mut previous = None::<Vec<u8>>;
    let mut indices = Vec::new();
    let mut dictionary = Vec::new();
    let mut width = usize::from(minimum) + 1;
    loop {
        let mut code = 0;
        for i in 0..width {
            code |= usize::from((packed[bit / 8] >> (bit % 8)) & 1) << i;
            bit += 1;
        }
        if code == clear {
            dictionary = (0..clear).map(|n| vec![n as u8]).collect::<Vec<_>>();
            dictionary.extend([Vec::new(), Vec::new()]);
            previous = None;
            width = usize::from(minimum) + 1;
        } else if code == clear + 1 {
            break;
        } else {
            let entry = if code == dictionary.len() {
                let mut entry = previous.clone().unwrap();
                entry.push(entry[0]);
                entry
            } else {
                dictionary[code].clone()
            };
            if let Some(mut prefix) = previous.take()
                && dictionary.len() < 4096
            {
                prefix.push(entry[0]);
                dictionary.push(prefix);
                if dictionary.len() == 1 << width && width < 12 {
                    width += 1;
                }
            }
            indices.extend_from_slice(&entry);
            previous = Some(entry);
        }
    }
    (
        palette_size,
        indices.into_iter().map(|i| palette[i as usize]).collect(),
    )
}

#[test]
fn gif_008_compact_exact_and_bounded_quantized_palettes() {
    let encode = |image: &Image| {
        let mut gif = GifEncoder::new(
            image.view().width() as u16,
            image.view().height() as u16,
            None,
        )
        .unwrap();
        gif.frame(image.view(), 2).unwrap();
        gif.finish()
    };
    let exact = Image::from_bgra(
        5,
        1,
        vec![
            4, 31, 99, 255, 2, 11, 33, 255, 8, 6, 5, 255, 4, 31, 99, 255, 2, 11, 33, 255,
        ],
    )
    .unwrap();
    assert_eq!(
        decode_fixture_gif(&encode(&exact)),
        (
            4,
            vec![
                [99, 31, 4],
                [33, 11, 2],
                [5, 6, 8],
                [99, 31, 4],
                [33, 11, 2]
            ]
        )
    );
    let gradient: Vec<_> = (0..1024u16)
        .flat_map(|i| [(i % 32 * 8) as u8, (i / 32 * 8) as u8, 100, 255])
        .collect();
    let image = Image::from_bgra(32, 32, gradient.clone()).unwrap();
    let encoded = encode(&image);
    let (size, decoded) = decode_fixture_gif(&encoded);
    assert!((2..=256).contains(&size) && size.is_power_of_two());
    assert_eq!(decoded.len(), 1024);
    assert_eq!(encode(&image), encoded);
    for (expected, actual) in gradient.chunks_exact(4).zip(decoded) {
        assert_eq!(actual[0], 100);
        assert!(actual[1].abs_diff(expected[1]) <= 24 && actual[2].abs_diff(expected[0]) <= 24);
    }
}

fn round5_folder() -> PathBuf {
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let parent = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target");
    fs::create_dir_all(&parent).unwrap();
    loop {
        let folder = parent.join(format!(
            "round5-fixture-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        match fs::create_dir(&folder) {
            Ok(()) => return folder,
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => panic!("{e}"),
        }
    }
}

fn capture_entry(
    name: &str,
    app: &str,
    text: &str,
    captured: u64,
) -> winshot_core::capture_history::Entry {
    winshot_core::capture_history::Entry {
        name: name.into(),
        app: app.into(),
        text: text.into(),
        captured,
        bytes: 0,
    }
}

#[test]
fn his_002_opt_out_count_and_age_respect_unrelated_files() {
    use winshot_core::capture_history::{History, Retention};
    let folder = round5_folder();
    fs::write(folder.join("outside.png"), b"keep").unwrap();
    let mut history = History::new(folder.clone());
    let mut policy = Retention {
        enabled: false,
        max_count: 2,
        max_age_seconds: 10,
    };
    let entry = |name, time| capture_entry(name, "", "", time);
    assert!(
        !history
            .record(policy, entry("private.png", 29), b"secret")
            .unwrap()
    );
    assert!(!folder.join("private.png").exists());
    policy.enabled = true;
    assert!(
        history
            .record(policy, entry("outside.png", 29), b"collision")
            .is_err()
    );
    assert!(
        history
            .record(policy, entry("../outside.png", 29), b"unsafe")
            .is_err()
    );
    for (name, time) in [
        ("old.png", 10),
        ("count.png", 24),
        ("edge.png", 25),
        ("keep.png", 30),
    ] {
        assert!(
            history
                .record(policy, entry(name, time), b"capture")
                .unwrap()
        );
    }
    history
        .prune(
            Retention {
                enabled: false,
                ..policy
            },
            100,
        )
        .unwrap();
    assert!(folder.join("old.png").exists());
    history.prune(policy, 30).unwrap();
    assert!(!folder.join("count.png").exists());
    assert!(!folder.join("old.png").exists());
    assert!(folder.join("edge.png").exists());
    history
        .prune(
            Retention {
                max_count: 100,
                ..policy
            },
            36,
        )
        .unwrap();
    assert!(!folder.join("edge.png").exists());
    assert!(folder.join("keep.png").exists());
    assert_eq!(fs::read(folder.join("outside.png")).unwrap(), b"keep");
}

#[test]
fn his_003_searches_metadata_and_preserves_sort_ties() {
    use winshot_core::capture_history::{History, Retention, SortBy::*};
    let mut history = History::new(round5_folder());
    let policy = Retention {
        enabled: true,
        max_count: 10,
        max_age_seconds: 0,
    };
    for (name, app, text, captured, data) in [
        ("Zulu.png", "Editor", "Budget draft", 5, &b"aaa"[..]),
        ("alpha.webp", "Browser", "budget approved", 5, &b"b"[..]),
        ("beta.png", "Editor", "final", 9, &b"aaa"[..]),
    ] {
        history
            .record(policy, capture_entry(name, app, text, captured), data)
            .unwrap();
    }
    let find = |query, sort, descending| {
        history
            .find(query, sort, descending)
            .into_iter()
            .map(|e| e.name.as_str())
            .collect::<Vec<_>>()
    };
    assert_eq!(find("BUDGET editor", Date, true), ["Zulu.png"]);
    assert_eq!(find("ALPHA", Date, true), ["alpha.webp"]);
    assert_eq!(find("", Date, true), ["beta.png", "Zulu.png", "alpha.webp"]);
    assert_eq!(
        find("", Name, false),
        ["alpha.webp", "beta.png", "Zulu.png"]
    );
    assert_eq!(find("", Size, true), ["Zulu.png", "beta.png", "alpha.webp"]);
    assert_eq!(
        find("", FileType, false),
        ["Zulu.png", "beta.png", "alpha.webp"]
    );
}

#[test]
fn os_010_capture_action_overrides_and_aliases() {
    use winshot_core::command::{CaptureOptions, PostCapture};
    let defaults = PostCapture {
        copy: false,
        thumbnail: true,
        ..PostCapture::default()
    };
    let parse = |query: &str| {
        CaptureOptions::parse(&format!("winshot://capture-area?{query}")).actions(defaults)
    };
    assert_eq!(
        parse("then=copy%2Csave+edit%20pin,THUMBNAIL,unknown"),
        PostCapture {
            copy: true,
            save: true,
            edit: true,
            pin: true,
            thumbnail: true,
        }
    );
    assert_eq!(
        parse("then=annotate,overlay"),
        PostCapture {
            edit: true,
            thumbnail: true,
            ..PostCapture::default()
        }
    );
    assert_eq!(
        parse("Then=save&then=unrecognized"),
        PostCapture {
            save: true,
            ..PostCapture::default()
        }
    );
    assert_eq!(parse("then=unrecognized"), defaults);
    assert_eq!(parse("then="), defaults);
}

#[test]
fn os_011_url_delay_accepts_whole_seconds_and_ignores_fragments() {
    use winshot_core::command::CaptureOptions;
    use winshot_core::settings::Settings;
    let path = round5_folder().join("settings.json");
    Settings::default().save(&path).unwrap();
    let saved = fs::read(&path).unwrap();
    for (query, expected) in [
        ("delayed=1", Some(1)),
        ("DELAY=60", Some(60)),
        ("delayed=99", Some(60)),
        ("delayed=0", None),
        ("delay=-2", None),
        ("delay=1.5", None),
        ("delay=3#&delay=9", Some(3)),
        ("future=4#?delayed=5", None),
        ("future=delay%3D5", None),
    ] {
        let options = CaptureOptions::parse(&format!("winshot://capture-area?{query}"));
        assert_eq!(options.delay_seconds, expected);
        assert!(options.then.is_none());
    }
    assert_eq!(fs::read(path).unwrap(), saved);
}

#[test]
fn set_001_persists_and_migrates_legacy_settings() {
    use winshot_core::settings::Settings;
    let path = round5_folder().join("settings.json");
    assert_eq!(Settings::open(&path).unwrap(), Settings::default());
    let old = br#"{"PostCaptureAction":"save","AutoCopyToClipboard":false,"OpenVideoEditorAfterRecording":true,
        "HistoryEnabled":false,"ImageFormat":"webp","OcrJoinLines":null,"Other":{"keep":[1,2]}}"#;
    fs::write(&path, old).unwrap();
    let snapshot = Settings::open(&path).unwrap();
    assert_eq!(fs::read(&path).unwrap(), old);
    assert!(snapshot.capture_defaults().save);
    assert!(!snapshot.capture_defaults().copy);
    for (key, value) in [
        ("RecordingOpenEditor", serde_json::json!(true)),
        ("OpenVideoEditorAfterRecording", serde_json::json!(false)),
        ("HistoryEnabled", serde_json::json!(false)),
        ("ImageFormat", serde_json::json!("webp")),
        ("OcrJoinLines", serde_json::json!(false)),
        ("Other", serde_json::json!({"keep":[1,2]})),
    ] {
        assert_eq!(snapshot.values[key], value);
    }
    snapshot.save(&path).unwrap();
    assert_eq!(Settings::open(&path).unwrap(), snapshot);
    let modern = Settings::from_json(
        br#"{"SettingsSchemaVersion":4,"ScreenshotSave":false,"PostCaptureAction":"save"}"#,
    )
    .unwrap();
    assert!(!modern.capture_defaults().save);
    assert_eq!(modern.values["SettingsSchemaVersion"], 4);
    assert!(Settings::from_json(b"corrupt").is_err());
    assert_eq!(Settings::default().values["ImageFormat"], "png");
}

#[cfg(any(windows, target_os = "macos"))]
#[test]
fn set_009_formats_preserve_alpha_or_flatten_opaque() {
    use pixels::{ImageFormat, decode_image};
    let mut image = Image::new(32, 16).unwrap();
    image.fill(region(0, 0, 16, 16), [220, 90, 50, 0]);
    image.fill(region(16, 0, 16, 16), [50, 70, 90, 128]);
    for format in [
        ImageFormat::default(),
        ImageFormat::WebP,
        ImageFormat::Automatic,
    ] {
        let bytes = format.encode(image.view(), [200, 210, 220]).unwrap();
        assert_eq!(decode_image(&bytes).unwrap(), image);
    }
    let bytes = ImageFormat::from_setting("jpg")
        .encode(image.view(), [200, 210, 220])
        .unwrap();
    assert!(bytes.starts_with(b"\xff\xd8"));
    let decoded = decode_image(&bytes).unwrap();
    assert_eq!(decoded.view().bounds(), image.view().bounds());
    for (x, expected) in [(4, [220u8, 210, 200, 255]), (27, [135, 140, 145, 255])] {
        let actual = decoded.view().pixel(x, 8);
        assert_eq!(actual[3], 255);
        assert!(
            actual
                .into_iter()
                .zip(expected)
                .all(|(a, b)| a.abs_diff(b) <= 4)
        );
    }
    let data: Vec<_> = (0..256u16)
        .flat_map(|i| [(i / 32 * 8) as u8, (i % 32 * 8) as u8, 2, 255])
        .collect();
    let photo = Image::from_bgra(16, 16, data).unwrap();
    assert_eq!(
        ImageFormat::Automatic.resolve(photo.view()),
        ImageFormat::Jpeg
    );
    assert!(
        ImageFormat::Automatic
            .encode(photo.view(), [255; 3])
            .unwrap()
            .starts_with(b"\xff\xd8")
    );
}

fn editor_mark(name: &str, z: i32) -> winshot_core::document::Annotation {
    let mut mark = winshot_core::document::Annotation::new("rectangle");
    mark.0.extend(
        serde_json::from_value::<serde_json::Map<String, Value>>(serde_json::json!({
            "name": name, "z": z, "rect": [2, 2, 5, 5], "fillColor": "#FFFF0000", "thickness": 0,
        }))
        .unwrap(),
    );
    mark
}

fn layer_names(project: &Project) -> Vec<&str> {
    let mut marks: Vec<_> = project.schema.annotations.iter().collect();
    marks.sort_by(|a, b| {
        a.0["z"]
            .as_f64()
            .unwrap()
            .total_cmp(&b.0["z"].as_f64().unwrap())
    });
    marks
        .into_iter()
        .map(|mark| mark.0["name"].as_str().unwrap())
        .collect()
}

#[test]
fn edt_054_reorders_selected_layers_stably() {
    use winshot_core::document::LayerMove::*;
    let mut base = Project::new(Image::new(10, 10).unwrap());
    base.schema.annotations = [("C", 18), ("A", -5), ("E", 20), ("B", 0), ("D", 19)]
        .map(|(name, z)| editor_mark(name, z))
        .to_vec();
    for (order, expect) in [
        (Forward, ["A", "C", "B", "E", "D"]),
        (Front, ["A", "C", "E", "B", "D"]),
        (Backward, ["B", "A", "D", "C", "E"]),
        (Back, ["B", "D", "A", "C", "E"]),
    ] {
        let mut project = base.clone();
        project.reorder(&[3, 4], order);
        assert_eq!(layer_names(&project), expect);
    }
}

#[test]
fn edt_056_duplicates_independent_marks_and_deletes_editable_selection() {
    let mut project = Project::new(Image::new(10, 10).unwrap());
    project.schema.annotations = [
        editor_mark("A", 0),
        editor_mark("B", 1),
        editor_mark("C", 2),
    ]
    .to_vec();
    project.schema.annotations[0]
        .0
        .insert("tx".into(), Value::from(3));
    project.schema.annotations[1]
        .0
        .insert("locked".into(), Value::Bool(true));
    assert_eq!(project.duplicate(&[0, 0, 90], [6.0, -4.0]).unwrap(), 3..4);
    assert_eq!(project.schema.annotations[3].0["tx"].as_f64(), Some(9.0));
    assert_eq!(project.schema.annotations[3].0["ty"].as_f64(), Some(-4.0));
    project.schema.annotations[3].0.get_mut("rect").unwrap()[0] = Value::from(80);
    assert_eq!(project.schema.annotations[0].0["rect"][0], 2);
    assert_eq!(project.delete_selected(&[1, 3, 20]), 1);
    assert_eq!(layer_names(&project), ["A", "B", "C"]);
}

#[test]
fn edt_059_undo_redo_page_styles_and_source_transforms() {
    use winshot_core::document::SourceTransform;
    let mut image = Image::new(10, 12).unwrap();
    image.fill(region(0, 0, 1, 1), [0, 255, 0, 255]);
    let mut project = Project::new(image);
    project.schema.annotations.push(editor_mark("A", 0));
    let original = project.save().unwrap();
    let initial_style = project.schema.annotations[0].clone();
    let mut edits = History::new(project, 10);
    edits
        .apply(|p| p.set_page_bounds(Some(region(-1, -2, 13, 16))))
        .unwrap();
    let page = edits.current().canvas_bounds().unwrap();
    edits
        .apply(|p| {
            p.schema.annotations[0]
                .0
                .insert("color".into(), Value::from("#FF0000FF"));
            Ok(())
        })
        .unwrap();
    let style = edits.current().schema.annotations[0].clone();
    edits
        .apply(|p| p.transform_source(SourceTransform::Clockwise))
        .unwrap();
    let transformed = edits.current().source.clone();
    assert_eq!(transformed.view().bounds(), region(0, 0, 12, 10));
    assert_eq!(transformed.view().pixel(11, 0), [0, 255, 0, 255]);
    let final_snapshot = edits.current().save().unwrap();
    assert!(edits.undo());
    assert_eq!(edits.current().source.view().bounds(), region(0, 0, 10, 12));
    assert!(edits.undo());
    assert_eq!(edits.current().schema.annotations[0], initial_style);
    assert!(edits.undo());
    assert_eq!(edits.current().save().unwrap(), original);
    assert!(!edits.undo());
    assert!(edits.redo());
    assert_eq!(edits.current().canvas_bounds().unwrap(), page);
    assert!(edits.redo());
    assert_eq!(edits.current().schema.annotations[0], style);
    assert!(edits.redo());
    assert_eq!(edits.current().save().unwrap(), final_snapshot);
    assert!(!edits.redo());
    assert_eq!(
        Project::load(&final_snapshot)
            .unwrap()
            .canvas_bounds()
            .unwrap(),
        page
    );
}

#[test]
fn edt_066_flatten_exports_source_and_marks_at_page_bounds_without_guides() {
    use pixels::{ImageFormat, decode_image};
    let mut image = Image::new(10, 10).unwrap();
    image.fill(region(0, 0, 10, 10), [8, 29, 103, 255]);
    let mut project = Project::new(image);
    project.schema.annotations.push(editor_mark("mark", 1));
    let mut guide = editor_mark("guide", 2);
    guide.0["type"] = Value::from("guide");
    guide.0["rect"] = serde_json::json!([-100, -100, 105, 105]);
    guide.0["fillColor"] = Value::from("#FF00FF00");
    project.schema.annotations.push(guide);
    assert_eq!(project.canvas_bounds().unwrap(), region(0, 0, 10, 10));
    project
        .set_page_bounds(Some(region(-2, -3, 15, 16)))
        .unwrap();
    for format in [ImageFormat::Png, ImageFormat::WebP] {
        let bytes = project.export(true, format, [255; 3]).unwrap();
        let flattened = decode_image(&bytes).unwrap();
        assert_eq!(flattened.view().bounds(), region(0, 0, 15, 16));
        assert_eq!(flattened.view().pixel(0, 0), [0, 0, 0, 0]);
        assert_eq!(flattened.view().pixel(2, 3), [8, 29, 103, 255]);
        assert_eq!(flattened.view().pixel(5, 6), [0, 0, 255, 255]);
        assert_eq!(project.schema.annotations.len(), 2);
    }
}

#[test]
fn simd_blur_matches_scalar_box_passes_at_edges_and_interior() {
    fn reference(data: &mut [u8], stride: usize, area: Rect, radius: usize, passes: usize) {
        let width = area.width as usize;
        let height = area.height as usize;
        let offset = area.y as usize * stride + area.x as usize * 4;
        let mut horizontal = vec![0u8; width * height * 4];
        for _ in 0..passes {
            for y in 0..height {
                for x in 0..width {
                    let first = x.saturating_sub(radius);
                    let last = (x + radius).min(width - 1);
                    for c in 0..4 {
                        let sum: usize = (first..=last)
                            .map(|xx| data[offset + y * stride + xx * 4 + c] as usize)
                            .sum();
                        horizontal[(y * width + x) * 4 + c] = (sum / (last - first + 1)) as u8;
                    }
                }
            }
            for y in 0..height {
                let first = y.saturating_sub(radius);
                let last = (y + radius).min(height - 1);
                for x in 0..width {
                    for c in 0..4 {
                        let sum: usize = (first..=last)
                            .map(|yy| horizontal[(yy * width + x) * 4 + c] as usize)
                            .sum();
                        data[offset + y * stride + x * 4 + c] = (sum / (last - first + 1)) as u8;
                    }
                }
            }
        }
    }
    for (width, height, radius, passes, workers) in [
        (37, 23, 0, 3, 1),
        (37, 23, 1, 2, 3),
        (39, 31, 12, 3, 4),
        (264, 31, 9, 3, 3),
        (65, 7, 127, 2, 2),
        (257, 259, 127, 1, 6),
    ] {
        let stride = (width + 6) * 4;
        let mut actual: Vec<_> = (0..stride * (height + 4))
            .map(|i| {
                let row = i / stride;
                let row = if row % 5 == 0 { row - row.min(1) } else { row };
                let n = (i % stride + row * stride) as u32;
                (n.wrapping_mul(0x85eb_ca6b) >> 10) as u8
            })
            .collect();
        let mut expected = actual.clone();
        let area = region(3, 2, width as i32, height as i32);
        reference(&mut expected, stride, area, radius, passes);
        winshot_kernels::blur(
            &mut actual,
            stride,
            [3, 2, width, height],
            radius,
            passes,
            workers,
        );
        assert_eq!(
            actual, expected,
            "{width}x{height}, radius {radius}, passes {passes}"
        );
    }
}

fn editor_pattern(width: u32, height: u32, seed: u32) -> Image {
    let mut image = Image::new(width, height).unwrap();
    let mut state = seed;
    for pixel in image.as_bytes_mut().chunks_exact_mut(4) {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        let [b, g, r, _] = state.to_le_bytes();
        pixel.copy_from_slice(&[b, g, r, 255]);
    }
    image
}

fn sample_project() -> Project {
    let mut source = Image::new(64, 48).unwrap();
    source.fill(source.view().bounds(), [200, 200, 200, 255]);
    Project::new(source)
}

fn annotation(value: Value) -> winshot_core::document::Annotation {
    serde_json::from_value(value).unwrap()
}

fn mark_project(value: Value) -> Project {
    let mut project = sample_project();
    project.schema.annotations.push(annotation(value));
    project
}

fn rendered(project: &Project, x: usize, y: usize) -> [u8; 4] {
    project.flatten(false).unwrap().view().pixel(x, y)
}

fn round_trip(project: &Project) -> Project {
    Project::load(&project.save().unwrap()).unwrap()
}

fn set_mark(project: &mut Project, key: &str, value: Value) {
    project.schema.annotations[0].0.insert(key.into(), value);
}

#[test]
fn edt_020_text_wraps_after_resizing_and_reloads_with_fill() {
    let mut project = mark_project(serde_json::json!({
        "type": "text", "rect": [4, 4, 60, 40], "text": "HI HI",
        "fontSize": 18, "fillColor": "#FF204060", "fontColor": "#FFFFFFFF"
    }));
    let wide = project.flatten(false).unwrap();
    assert_eq!(wide.view().pixel(5, 23), [96, 64, 32, 255]);
    project.resize_marks(&[0], [4.0, 4.0], [64.0, 44.0], [32.0, 44.0], false).unwrap();
    let narrow = project.flatten(false).unwrap();
    assert_eq!(narrow.view().pixel(5, 23), [255; 4]);
    assert_eq!(narrow.view().pixel(25, 40), [96, 64, 32, 255]);
    assert_eq!(narrow.view().pixel(32, 23), [200, 200, 200, 255]);
    let reopened = round_trip(&project);
    assert_eq!(reopened.schema, project.schema);
    assert_eq!(reopened.flatten(false).unwrap(), narrow);
}

#[test]
fn edt_021_text_style_and_alignment_change_export_pixels_and_round_trip() {
    let style = serde_json::json!({
        "type": "text", "rect": [4, 4, 48, 36], "text": "H", "fontSize": 18,
        "fontFamily": "Georgia", "fontColor": "#FF00A020", "align": "right",
        "verticalAlign": "bottom", "bold": true, "italic": true,
        "underline": true, "strike": true
    });
    let project = mark_project(style);
    let output = project.flatten(false).unwrap();
    assert_eq!(output.view().pixel(40, 39), [32, 160, 0, 255]);
    assert_eq!(output.view().pixel(4, 4), [200, 200, 200, 255]);
    for (key, alternative) in [
        ("fontFamily", serde_json::json!("Segoe UI")),
        ("fontColor", serde_json::json!("#FF001080")),
        ("align", serde_json::json!("center")),
        ("verticalAlign", serde_json::json!("middle")),
        ("bold", Value::Bool(false)),
        ("italic", Value::Bool(false)),
        ("underline", Value::Bool(false)),
        ("strike", Value::Bool(false)),
    ] {
        let mut changed = project.clone();
        set_mark(&mut changed, key, alternative);
        assert_ne!(changed.flatten(false).unwrap(), output, "{key}");
    }
    let reopened = round_trip(&project);
    assert_eq!(reopened.schema, project.schema);
    assert_eq!(reopened.flatten(false).unwrap(), output);
}

#[test]
fn edt_023_editable_emoji_moves_and_exports_a_visible_glyph() {
    let mut project = mark_project(serde_json::json!({
        "type": "emoji", "points": [[4, 4]], "text": "❤️", "fontSize": 20
    }));
    let red = [72, 49, 225, 255];
    assert_eq!(rendered(&project, 6, 6), red);
    assert_eq!(rendered(&project, 4, 4), [200, 200, 200, 255]);
    project.move_marks(&[0], [28.0, 14.0]).unwrap();
    let reopened = round_trip(&project);
    assert_eq!(reopened.schema, project.schema);
    let png = reopened.export(false, pixels::ImageFormat::Png, [255; 3]).unwrap();
    let output = pixels::decode_png(&png).unwrap();
    assert_eq!(output.view().pixel(34, 20), red);
    assert_eq!(output.view().pixel(6, 6), [200, 200, 200, 255]);
}

#[test]
fn edt_003_pen_smoothing_preserves_endpoints_and_changes_ink() {
    let mut project = mark_project(
        serde_json::json!({"type":"freehand","points":[[4,10],[14,24],[24,10],[34,14],[44,10]],"thickness":3}),
    );
    let original = project.flatten(false).unwrap();
    set_mark(&mut project, "smooth", Value::Bool(true));
    let smooth = project.flatten(false).unwrap();
    assert_eq!(original.view().pixel(14, 23), [0, 0, 255, 255]);
    assert_eq!(smooth.view().pixel(14, 23), [200, 200, 200, 255]);
    for x in [4, 43] {
        assert_eq!(original.view().pixel(x, 10), smooth.view().pixel(x, 10));
        assert_eq!(smooth.view().pixel(x, 10), [0, 0, 255, 255]);
    }
    assert_eq!(smooth, round_trip(&project).flatten(false).unwrap());
}

#[test]
fn edt_004_bezier_highlighter_multiplies_once_per_mark() {
    let mut project = mark_project(
        serde_json::json!({"type":"highlighter","points":[[4,12],[12,12],[20,12],[30,12]],"thickness":5,"color":"#80FF8000"}),
    );
    assert_eq!(rendered(&project, 12, 12), [100, 150, 200, 255]);
    project
        .schema
        .annotations
        .push(project.schema.annotations[0].clone());
    let reopened = round_trip(&project);
    assert_eq!(rendered(&reopened, 12, 12), [50, 112, 200, 255]);
    assert_eq!(rendered(&reopened, 12, 4), [200, 200, 200, 255]);
    set_mark(
        &mut project,
        "points",
        serde_json::json!([[4, 10], [20, 10], [20, 30], [40, 30]]),
    );
    let controls =
        winshot_core::document::bezier(&[[4.0, 10.0], [20.0, 10.0], [20.0, 30.0], [40.0, 30.0]]);
    let [x, y] = controls[0].at(0.5);
    assert_ne!(
        rendered(&project, x as usize, y as usize),
        [200, 200, 200, 255]
    );
}

#[test]
fn edt_005_and_006_whole_and_partial_erasers_preserve_other_ink() {
    use winshot_core::document::History;
    let mut project = mark_project(
        serde_json::json!({"type":"freehand","points":[[5,12],[35,12]],"thickness":6,"color":"#1234ED"}),
    );
    project.schema.annotations.push(annotation(
        serde_json::json!({"type":"freehand","points":[[5,30],[35,30]],"thickness":2}),
    ));
    let baseline = project.flatten(false).unwrap();
    let mut history = History::new(project, 4);
    history
        .apply(|p| {
            assert!(p.erase_ink([15.0, 12.0], 0.0)?);
            Ok(())
        })
        .unwrap();
    assert_eq!(rendered(history.current(), 15, 12), [200, 200, 200, 255]);
    assert_eq!(rendered(history.current(), 15, 30), [0, 0, 255, 255]);
    assert!(history.undo());
    assert_eq!(history.current().flatten(false).unwrap(), baseline);
    history
        .apply(|p| p.schema.annotations[0].cut_ink(&[[20.0, 10.0], [20.0, 14.0]], [8.0, 6.0]))
        .unwrap();
    let reopened = round_trip(history.current());
    for x in [10, 30] {
        assert_eq!(rendered(&reopened, x, 12), baseline.view().pixel(x, 12));
    }
    assert_eq!(rendered(&reopened, 20, 12), [200, 200, 200, 255]);
    assert!(history.undo());
    assert_eq!(history.current().flatten(false).unwrap(), baseline);
    assert!(history.redo());
    assert_eq!(history.current().schema, reopened.schema);
}

#[test]
fn edt_007_and_017_line_style_width_and_cloud_pixels() {
    let mut project = mark_project(
        serde_json::json!({"type":"line","points":[[4,12],[42,12]],"thickness":2,"color":"#00FF00","lineStyle":"dashed"}),
    );
    assert_eq!(rendered(&project, 6, 11), [0, 255, 0, 255]);
    assert_eq!(rendered(&project, 13, 12), [200, 200, 200, 255]);
    assert_eq!(rendered(&project, 6, 10), [200, 200, 200, 255]);
    set_mark(&mut project, "lineStyle", Value::from("dotted"));
    assert_eq!(rendered(&project, 7, 12), [200, 200, 200, 255]);
    set_mark(&mut project, "lineStyle", Value::from("solid"));
    assert_eq!(rendered(&project, 13, 12), [0, 255, 0, 255]);
    assert_eq!(rendered(&project, 43, 12), [200, 200, 200, 255]);
    project.schema.annotations[0] = annotation(
        serde_json::json!({"type":"rectangle","rect":[12,10,31,25],"thickness":2,"fill":"Quarter","lineStyle":"cloud"}),
    );
    assert_ne!(rendered(&project, 24, 23), [200, 200, 200, 255]);
    let scalloped = project.flatten(false).unwrap();
    set_mark(&mut project, "lineStyle", Value::from("solid"));
    assert_ne!(scalloped, project.flatten(false).unwrap());
}

#[test]
fn edt_008_and_010_bending_crosses_grip_and_snaps_to_straight() {
    for kind in ["line", "arrow"] {
        let mut project = mark_project(
            serde_json::json!({"type":kind,"points":[[4,10],[44,10]],"mid":[24,32],"head":"none","thickness":2}),
        );
        project = round_trip(&project);
        assert_eq!(rendered(&project, 24, 31), [0, 0, 255, 255]);
        project.schema.annotations[0]
            .bend([24.0, 24.0], 1.0)
            .unwrap();
        assert_eq!(rendered(&project, 24, 23), [0, 0, 255, 255]);
        assert_eq!(rendered(&project, 24, 31), [200, 200, 200, 255]);
        project.schema.annotations[0]
            .bend([24.0, 10.5], 1.0)
            .unwrap();
        assert_eq!(rendered(&project, 24, 9), [0, 0, 255, 255]);
        assert_eq!(rendered(&project, 24, 23), [200, 200, 200, 255]);
    }
}

#[test]
fn edt_009_arrow_heads_follow_preferences() {
    let mut project = mark_project(
        serde_json::json!({"type":"arrow","points":[[8,20],[52,20]],"thickness":4,"head":"none"}),
    );
    assert_eq!(rendered(&project, 50, 20), [0, 0, 255, 255]);
    assert_eq!(rendered(&project, 43, 16), [200, 200, 200, 255]);
    set_mark(&mut project, "head", Value::from("solidTriangle"));
    assert_eq!(rendered(&project, 43, 16), [0, 0, 255, 255]);
    assert_eq!(rendered(&project, 17, 16), [200, 200, 200, 255]);
    set_mark(&mut project, "startHead", Value::from("solidTriangle"));
    assert_eq!(rendered(&project, 17, 16), [0, 0, 255, 255]);
    set_mark(&mut project, "head", Value::from("vShape"));
    assert_eq!(rendered(&project, 41, 15), [0, 0, 255, 255]);
    assert_eq!(rendered(&project, 41, 17), [200, 200, 200, 255]);
}

#[test]
fn edt_011_rectangle_hollow_center_clicks_through() {
    let mut project =
        mark_project(serde_json::json!({"type":"rectangle","rect":[8,8,26,24],"thickness":2}));
    let p = [18.0, 18.0];
    assert!(!project.schema.annotations[0].hit(p, 0.0).unwrap());
    assert!(project.schema.annotations[0].hit([8.0, 18.0], 0.0).unwrap());
    assert_eq!(rendered(&project, 18, 18), [200, 200, 200, 255]);
    set_mark(&mut project, "fill", Value::from("Solid"));
    assert_eq!(project.pick(p, 0.0).unwrap(), Some(0));
    assert_eq!(rendered(&project, 18, 18), [0, 0, 255, 255]);
}

#[test]
fn edt_012_ellipse_resizes_with_fill_and_stroke() {
    let mut project = mark_project(
        serde_json::json!({"type":"ellipse","rect":[10,10,20,20],"thickness":2,"color":"#0000FF","fillColor":"#00FF00"}),
    );
    project
        .resize_marks(&[0], [10.0, 10.0], [30.0, 30.0], [50.0, 40.0], true)
        .unwrap();
    let [_, _, w, h] = project.schema.annotations[0].bounds().unwrap().unwrap();
    assert!((w - h).abs() < 1e-8);
    project
        .resize_marks(&[0], [10.0, 10.0], [40.0, 40.0], [50.0, 32.0], false)
        .unwrap();
    let [_, _, w, h] = project.schema.annotations[0].bounds().unwrap().unwrap();
    assert!(w > h);
    assert_eq!(rendered(&project, 30, 20), [0, 255, 0, 255]);
    assert_eq!(rendered(&project, 10, 20), [255, 0, 0, 255]);
    assert_eq!(rendered(&project, 11, 11), [200, 200, 200, 255]);
}

#[test]
fn edt_013_and_014_vertex_edits_keep_ring_closed_and_polyline_open() {
    for kind in ["polygon", "polyline"] {
        let mut project = mark_project(
            serde_json::json!({"type":kind,"points":[[8,8],[42,8],[42,36],[8,36]],"thickness":2,"fill":"Solid"}),
        );
        project.schema.annotations[0]
            .splice_vertices(1..2, &[[38.0, 9.0], [45.0, 19.0]])
            .unwrap();
        project.schema.annotations[0]
            .splice_vertices(2..3, &[])
            .unwrap();
        let reopened = round_trip(&project);
        assert_eq!(reopened.schema, project.schema);
        let expected = if kind == "polygon" {
            [0, 0, 255, 255]
        } else {
            [200, 200, 200, 255]
        };
        assert_eq!(rendered(&reopened, 24, 20), expected);
        assert_eq!(rendered(&reopened, 8, 20), expected);
        assert_eq!(rendered(&reopened, 20, 35), [0, 0, 255, 255]);
    }
}

#[test]
fn edt_015_split_curves_preserves_path_and_undoes_tangents() {
    use winshot_core::document::{Cubic, History};
    let mut project = mark_project(
        serde_json::json!({"type":"polyline","points":[[4,20],[52,20]],"polylineCurved":true,"polylineCurveControls":[{"outX":10,"outY":-12,"inX":-10,"inY":12}],"thickness":2}),
    );
    let old = Cubic {
        start: [4.0, 20.0],
        first: [14.0, 8.0],
        second: [42.0, 32.0],
        end: [52.0, 20.0],
    };
    project.schema.annotations[0].split_curve(0, 0.5).unwrap();
    let [x, y] = old.at(0.5);
    assert_eq!(
        project.schema.annotations[0].field("points").unwrap()[1],
        serde_json::json!([x, y])
    );
    let controls = project.schema.annotations[0]
        .field("polylineCurveControls")
        .unwrap();
    let points = [[4.0, 20.0], [x, y], [52.0, 20.0]];
    for i in 0..2 {
        let entry = &controls[i];
        let segment = Cubic {
            start: points[i],
            end: points[i + 1],
            first: [
                points[i][0] + entry["outX"].as_f64().unwrap(),
                points[i][1] + entry["outY"].as_f64().unwrap(),
            ],
            second: [
                points[i + 1][0] + entry["inX"].as_f64().unwrap(),
                points[i + 1][1] + entry["inY"].as_f64().unwrap(),
            ],
        };
        for n in 0..=20 {
            let t = f64::from(n) / 20.0;
            let expected = old.at((i as f64 + t) / 2.0);
            assert!(
                segment
                    .at(t)
                    .iter()
                    .zip(expected)
                    .all(|(a, b)| (a - b).abs() < 1e-10)
            );
        }
    }
    let original = project.flatten(false).unwrap();
    let mut history = History::new(project, 3);
    history
        .apply(|p| p.schema.annotations[0].set_curve_handles(0, [4.0, 25.0], [-6.0, 20.0]))
        .unwrap();
    assert_ne!(history.current().flatten(false).unwrap(), original);
    assert!(history.undo());
    assert_eq!(history.current().flatten(false).unwrap(), original);
}

#[test]
fn edt_016_cloud_intensity_round_trips_and_changes_fit() {
    let mut project = mark_project(
        serde_json::json!({"type":"rectangle","rect":[7,8,51,34],"lineStyle":"cloud","cloudIntensity":1,"fill":"Quarter"}),
    );
    let baseline = project.flatten(false).unwrap();
    set_mark(&mut project, "cloudIntensity", Value::from(8));
    let changed = project.flatten(false).unwrap();
    assert!(baseline != changed);
    let reopened = round_trip(&project);
    assert_eq!(changed, reopened.flatten(false).unwrap());
    assert_eq!(
        reopened.schema.annotations[0].field("cloudIntensity"),
        Some(&Value::from(8))
    );
}

#[test]
fn edt_018_stroke_width_and_opacity_change_export_blends() {
    let mut project = mark_project(
        serde_json::json!({"type":"line","points":[[5,12],[30,12]],"thickness":2,"opacity":0.5,"color":"#0000FF"}),
    );
    project.schema.annotations.push(annotation(serde_json::json!({"type":"line","points":[[5,24],[30,24]],"thickness":4,"opacity":0.25,"color":"#0000FF"})));
    assert_eq!(rendered(&project, 14, 11), [228, 100, 100, 255]);
    assert_eq!(rendered(&project, 14, 13), [200, 200, 200, 255]);
    assert_eq!(rendered(&project, 14, 25), [214, 150, 150, 255]);
}

#[test]
fn edt_019_transparent_solid_and_quarter_fills_change_hit_policy() {
    let mut project = mark_project(
        serde_json::json!({"type":"rectangle","rect":[4,4,30,24],"fillColor":"#0000FF00","fill":"Solid"}),
    );
    assert_eq!(project.pick([12.0, 12.0], 0.0).unwrap(), None);
    assert_eq!(rendered(&project, 12, 12), [200, 200, 200, 255]);
    set_mark(&mut project, "fillColor", Value::Null);
    assert_eq!(rendered(&project, 12, 12), [0, 0, 255, 255]);
    set_mark(&mut project, "fill", Value::from("Quarter"));
    assert_eq!(project.pick([12.0, 12.0], 0.0).unwrap(), Some(0));
    assert_eq!(rendered(&project, 12, 12), [151, 151, 214, 255]);
}

#[test]
fn edt_025_counter_series_order_start_and_undo() {
    use winshot_core::document::History;
    let mut project = mark_project(
        serde_json::json!({"type":"step","seriesId":"one","number":1,"createdAt":30,"z":1}),
    );
    for (series, created, z) in [("one", 10, 2), ("two", 20, 3), ("one", 20, 4)] {
        project.schema.annotations.push(annotation(serde_json::json!({"type":"step","seriesId":series,"number":1,"createdAt":created,"z":z})));
    }
    let mut history = History::new(project, 4);
    history
        .apply(|p| {
            p.renumber_counters("one", 25, true)?;
            p.renumber_counters("two", 8, false)
        })
        .unwrap();
    let reopened = round_trip(history.current());
    let marks = &reopened.schema.annotations;
    let labels: Vec<_> = marks
        .iter()
        .map(|m| m.field("counterLabel").unwrap().as_str().unwrap())
        .collect();
    assert_eq!(labels, ["AA", "Y", "8", "Z"]);
    assert_eq!(marks[0].field("seriesStart"), Some(&Value::from(25)));
    assert_eq!(marks[0].field("z"), Some(&Value::from(1)));
    assert!(history.undo());
    assert!(
        history
            .current()
            .schema
            .annotations
            .iter()
            .all(|m| m.field("number") == Some(&Value::from(1)))
    );
}

#[test]
fn edt_026_to_029_redaction_presets_preserve_outside_pixels() {
    let area = region(15, 10, 24, 21);
    let mut project = Project::new(editor_pattern(64, 48, 21));
    project.schema.annotations.push(annotation(serde_json::json!({"type":"redact","rect":[15,10,24,21],"style":"Pixelate","strength":45,"seed":42})));
    let original = project.source.as_ref().clone();
    let mut mosaic = original.clone();
    mosaic.pixelate(area, 15, Some(42)).unwrap();
    assert_eq!(project.flatten(false).unwrap(), mosaic);
    project.move_marks(&[0], [-4.0, 2.0]).unwrap();
    project
        .resize_marks(&[0], [11.0, 12.0], [35.0, 33.0], [41.0, 33.0], false)
        .unwrap();
    let reopened = round_trip(&project);
    assert_eq!(project.schema, reopened.schema);
    assert_eq!(
        reopened.schema.annotations[0].bounds().unwrap(),
        Some([11.0, 12.0, 30.0, 21.0])
    );
    assert_eq!(
        project.flatten(false).unwrap(),
        reopened.flatten(false).unwrap()
    );
    let area = region(11, 12, 30, 21);

    let mut secure = original.clone();
    secure.pixelate(area, 15, Some(42)).unwrap();
    secure.gaussian_blur(area, 6).unwrap();
    set_mark(&mut project, "style", Value::from("BlurSecure"));
    assert_eq!(project.flatten(false).unwrap(), secure);

    let mut smooth = original.clone();
    smooth.gaussian_blur(area, 12).unwrap();
    set_mark(&mut project, "style", Value::from("BlurSmooth"));
    assert_eq!(project.flatten(false).unwrap(), smooth);
    assert!(
        round_trip(&project).schema.annotations[0]
            .redaction_style()
            .unwrap()
            .is_visual_effect()
    );
    assert_ne!(secure, smooth);

    let mut black = original.clone();
    black.fill(area, [0, 0, 0, 255]);
    set_mark(&mut project, "style", Value::from("BlackOut"));
    assert_eq!(project.flatten(false).unwrap(), black);
    assert!(
        !project.schema.annotations[0]
            .redaction_style()
            .unwrap()
            .is_visual_effect()
    );
    assert_eq!(project.source.as_ref(), &original);
}

#[test]
fn edt_031_spotlight_leaves_open_hole() {
    let project = mark_project(serde_json::json!({"type":"spotlight","rect":[8,10,12,15],"tx":1}));
    assert_eq!(rendered(&project, 9, 10), [200, 200, 200, 255]);
    assert_eq!(rendered(&project, 20, 24), [200, 200, 200, 255]);
    assert_eq!(rendered(&project, 21, 24), [80, 80, 80, 255]);
    assert_eq!(rendered(&project, 8, 11), [80, 80, 80, 255]);
}

#[test]
fn edt_032_magnifier_lens_and_sample_can_move_independently() {
    let mut project = Project::new(editor_pattern(64, 48, 19));
    project.schema.annotations.push(annotation(serde_json::json!({"type":"magnifier","rect":[29,19,11,11],"points":[[8.5,6.5]],"magnification":2})));
    assert_eq!(
        rendered(&project, 34, 24),
        project.source.view().pixel(8, 6)
    );
    set_mark(&mut project, "rect", serde_json::json!([39, 19, 11, 11]));
    assert_eq!(
        rendered(&project, 44, 24),
        project.source.view().pixel(8, 6)
    );
    assert_eq!(
        rendered(&project, 34, 24),
        project.source.view().pixel(34, 24)
    );
    set_mark(&mut project, "points", serde_json::json!([[18.5, 8.5]]));
    assert_eq!(
        rendered(&round_trip(&project), 44, 24),
        project.source.view().pixel(18, 8)
    );
    // A redaction later in z-order must still keep its pixels out of the lens.
    project.schema.annotations.push(annotation(
        serde_json::json!({"type":"redact","z":5,"style":"BlackOut","rect":[17,7,3,3]}),
    ));
    assert_eq!(rendered(&project, 44, 24), [0, 0, 0, 255]);
}

#[test]
fn edt_033_crop_edges_and_aspect_request_flatten_confirmation() {
    use winshot_core::document::CropOutcome;
    let mut project = Project::new(editor_pattern(8, 6, 19));
    let original = project.source.clone();
    assert_eq!(
        project.crop(region(1, 0, 6, 6), Some(2.0), false).unwrap(),
        CropOutcome::Applied
    );
    assert_eq!(project.source.view().bounds(), region(0, 0, 6, 2));
    assert_eq!(
        project.source.view().pixel(5, 1),
        original.view().pixel(6, 3)
    );
    let mut project =
        mark_project(serde_json::json!({"type":"rectangle","rect":[10,10,30,10],"fill":"Solid"}));
    let before = project.schema.clone();
    assert_eq!(
        project.crop(region(15, 0, 25, 25), None, false).unwrap(),
        CropOutcome::RequiresFlatten
    );
    assert_eq!(project.schema, before);
    assert_eq!(
        project.crop(region(15, 0, 25, 25), None, true).unwrap(),
        CropOutcome::Applied
    );
    assert!(project.schema.annotations.is_empty());
    assert_eq!(project.source.view().pixel(0, 14), [0, 0, 255, 255]);
    assert_eq!(project.source.view().pixel(0, 0), [200, 200, 200, 255]);
}

#[test]
fn edt_034_and_035_source_and_marks_rotate_and_mirror_together() {
    use winshot_core::document::SourceTransform;
    let mut project = Project::new(editor_pattern(17, 13, 8));
    project.schema.annotations.push(annotation(
        serde_json::json!({"type":"redact","style":"BlackOut","rect":[3,4,6,5]}),
    ));
    let original = project.flatten(false).unwrap();
    project
        .transform_with_marks(SourceTransform::Clockwise)
        .unwrap();
    let expected = original.view().transform(1, false, false).unwrap();
    assert_eq!(project.flatten(false).unwrap(), expected);
    project
        .transform_with_marks(SourceTransform::FlipHorizontal)
        .unwrap();
    assert_eq!(
        round_trip(&project).flatten(false).unwrap(),
        expected.view().transform(0, true, false).unwrap()
    );
    project
        .transform_with_marks(SourceTransform::FlipVertical)
        .unwrap();
    assert_eq!(
        project.flatten(false).unwrap(),
        expected.view().transform(0, true, true).unwrap()
    );
}

#[test]
fn edt_036_resize_scales_mark_bounds_with_source() {
    let mut project =
        mark_project(serde_json::json!({"type":"redact","style":"BlackOut","rect":[10,12,20,18]}));
    project.resize_with_marks(32, None).unwrap();
    assert_eq!(project.source.view().bounds(), region(0, 0, 32, 24));
    assert_eq!(
        project.schema.annotations[0].bounds().unwrap(),
        Some([5.0, 6.0, 10.0, 9.0])
    );
    project.resize_with_marks(32, Some(48)).unwrap();
    assert_eq!(project.source.view().bounds(), region(0, 0, 32, 48));
    assert_eq!(rendered(&project, 14, 29), [0, 0, 0, 255]);
    assert_eq!(rendered(&project, 15, 29), [200, 200, 200, 255]);
}

#[test]
fn edt_037_imported_layer_retains_resolution_and_alpha() {
    let mut project = sample_project();
    let mut layer = Image::new(3, 2).unwrap();
    layer.fill(layer.view().bounds(), [255, 0, 0, 255]);
    let file = pixels::encode_png(layer.view()).unwrap();
    assert_eq!(project.insert_image(&file, [12.0, 10.0]).unwrap(), 0);
    project.move_marks(&[0], [8.0, 10.0]).unwrap();
    project
        .resize_marks(&[0], [20.0, 20.0], [23.0, 22.0], [26.0, 24.0], true)
        .unwrap();
    set_mark(&mut project, "alpha", serde_json::json!(0.5));
    let reopened = round_trip(&project);
    assert_eq!(reopened.images[0].as_ref(), &layer);
    assert_eq!(
        reopened.schema.annotations[0].bounds().unwrap(),
        Some([20.0, 20.0, 6.0, 4.0])
    );
    assert_eq!(rendered(&reopened, 20, 20), [228, 100, 100, 255]);
    assert_eq!(rendered(&reopened, 25, 23), [228, 100, 100, 255]);
    assert_eq!(rendered(&reopened, 26, 23), [200, 200, 200, 255]);
}

#[test]
fn edt_040_and_041_canvas_growth_white_margins_shrink_and_export() {
    use winshot_core::document::{Fit, History, Viewport};
    let mut project = mark_project(
        serde_json::json!({"type":"rectangle","rect":[-8,-12,12,20],"thickness":2,"fill":"Solid"}),
    );
    project.schema.annotations.push(annotation(
        serde_json::json!({"type":"image","rect":[62,44,8,12],"image":0}),
    ));
    project.add_image(Image::new(1, 1).unwrap()).unwrap();
    let mut history = History::new(project, 4);
    let area = region(-26, -30, 112, 102);
    assert_eq!(history.current().canvas_bounds().unwrap(), area);
    let flattened = history.current().flatten(true).unwrap();
    assert_eq!(
        flattened.view().bounds(),
        region(0, 0, area.width, area.height)
    );
    assert_eq!(flattened.view().pixel(0, 0), [255; 4]);
    assert_eq!(flattened.view().pixel(18, 20), [0, 0, 255, 255]);
    let png = history
        .current()
        .export(true, pixels::ImageFormat::Png, [255; 3])
        .unwrap();
    assert_eq!(pixels::decode_png(&png).unwrap(), flattened);
    for window in [[100.0, 120.0], [500.0, 210.0]] {
        let view = Viewport::fit(area, window, Fit::Page).unwrap();
        let left = view.to_screen([f64::from(area.x), f64::from(area.y)]);
        let end = view.to_screen([86.0, 72.0]);
        assert!(((end[0] - left[0]) / view.scale() - 112.0).abs() < 1e-10);
        assert!(((end[1] - left[1]) / view.scale() - 102.0).abs() < 1e-10);
    }
    history
        .apply(|p| {
            p.delete_selected(&[0, 1]);
            Ok(())
        })
        .unwrap();
    assert_eq!(
        history.current().canvas_bounds().unwrap(),
        region(0, 0, 64, 48)
    );
    assert!(history.undo());
    assert_eq!(history.current().canvas_bounds().unwrap(), area);
}

#[test]
fn edt_042_to_044_backdrop_fills_padding_frame_shadow_and_preset() {
    use winshot_core::document::{Backdrop, BackdropFill};
    let mut project = sample_project();
    let mut wallpaper = Image::new(2, 1).unwrap();
    wallpaper.set(0, 0, [100, 0, 9, 255]);
    wallpaper.set(1, 0, [241, 0, 9, 255]);
    let image = project.add_image(wallpaper).unwrap();
    let original = project.source.clone();
    let mut backdrop = Backdrop {
        fill: BackdropFill::Solid([22, 50, 100, 255]),
        padding: 5,
        inset: 3,
        frame: [10, 30, 210, 255],
        shadow_radius: 4,
    };
    let flat = project.compose_backdrop(backdrop, false).unwrap();
    assert_eq!(flat.view().bounds(), region(0, 0, 80, 64));
    assert_eq!(flat.view().pixel(0, 0), [22, 50, 100, 255]);
    assert!(flat.view().pixel(4, 20)[2] < 100);
    assert_eq!(flat.view().pixel(5, 20), [10, 30, 210, 255]);
    assert_eq!(flat.view().pixel(8, 20), [200, 200, 200, 255]);
    backdrop.fill = BackdropFill::Gradient {
        top: [1, 2, 3, 255],
        bottom: [200, 80, 50, 255],
    };
    let gradient = project.compose_backdrop(backdrop, false).unwrap();
    assert_eq!(gradient.view().pixel(0, 0), [1, 2, 3, 255]);
    assert_eq!(gradient.view().pixel(0, 63), [200, 80, 50, 255]);
    backdrop.fill = BackdropFill::Wallpaper { image };
    project.set_backdrop(backdrop).unwrap();
    let reopened = round_trip(&project);
    assert_eq!(reopened.backdrop().unwrap(), Some(backdrop));
    assert_eq!(reopened.source.as_ref(), original.as_ref());
    let composed = reopened
        .compose_backdrop(reopened.backdrop().unwrap().unwrap(), false)
        .unwrap();
    assert_eq!(composed.view().pixel(0, 0), [100, 0, 9, 255]);
    assert_eq!(composed.view().pixel(79, 0), [241, 0, 9, 255]);
}

fn layered_editor() -> Project {
    let mut project = mark_project(
        serde_json::json!({"type":"rectangle","rect":[4,6,12,12],"fill":"Solid","z":1,"color":"#123456","thickness":0}),
    );
    for (x, y, z) in [(10, 10, 2), (36, 24, 3)] {
        project.schema.annotations.push(annotation(serde_json::json!({"type":"rectangle","rect":[x,y,14,12],"fill":"Solid","z":z,"thickness":0})));
    }
    project
}

#[test]
fn edt_045_selects_top_hit_and_toggles_without_mutating_marks() {
    let project = layered_editor();
    let both = project.select(
        &[2],
        &[project.pick([12.0, 12.0], 0.0).unwrap().unwrap()],
        true,
    );
    assert_eq!(both, vec![1, 2]);
    assert_eq!(project.select(&both, &[2], true), vec![1]);
    assert_eq!(project.select(&both, &[0], false), vec![0]);
    assert_eq!(
        project.schema.annotations[0].field("color"),
        Some(&Value::from("#123456"))
    );
}

#[test]
fn edt_046_and_047_directional_marquee_and_lasso_keep_expected_hits() {
    let project = layered_editor();
    assert_eq!(project.marquee([2.0, 3.0], [19.0, 20.0]).unwrap(), vec![0]);
    assert_eq!(
        project.marquee([19.0, 20.0], [2.0, 3.0]).unwrap(),
        vec![0, 1]
    );
    let concave = [
        [2.0, 3.0],
        [18.0, 3.0],
        [18.0, 11.0],
        [13.0, 11.0],
        [13.0, 21.0],
        [2.0, 21.0],
    ];
    let hits = project.lasso(&concave).unwrap();
    assert_eq!(hits, vec![0]);
    assert_eq!(project.select(&[2], &hits, true), vec![0, 2]);
}

#[test]
fn edt_048_selection_handles_use_screen_pixels_with_overflow() {
    use winshot_core::document::{Fit, Viewport, selection_handles};
    let view = Viewport::fit(region(0, 0, 100, 100), [100.0, 100.0], Fit::Actual).unwrap();
    let handles = selection_handles(view, [20.0, 5.0, 30.0, 38.0], [100.0, 100.0]);
    assert_eq!(handles[0].center, [20.0, 5.0]);
    assert!(handles[0].hit([25.0, 10.0]));
    assert!(!handles[0].hit([25.1, 5.0]));
    assert_eq!(handles[8].center, [35.0, 67.0]);
}

#[test]
fn edt_049_and_050_move_nudge_and_crossed_resize_keep_anchors() {
    let mut project = layered_editor();
    project.move_marks(&[0, 1], [-12.0, -7.0]).unwrap();
    project.move_marks(&[0], [1.0, 0.0]).unwrap();
    assert_eq!(
        project.schema.annotations[0].bounds().unwrap(),
        Some([-7.0, -1.0, 12.0, 12.0])
    );
    assert_eq!(
        project.schema.annotations[1].bounds().unwrap(),
        Some([-2.0, 3.0, 14.0, 12.0])
    );
    project
        .resize_marks(&[0, 1], [-7.0, -1.0], [12.0, 15.0], [-45.0, 31.0], true)
        .unwrap();
    assert_eq!(
        project.schema.annotations[0].bounds().unwrap(),
        Some([-31.0, -1.0, 24.0, 24.0])
    );
    assert_eq!(
        project.schema.annotations[1].bounds().unwrap(),
        Some([-45.0, 7.0, 28.0, 24.0])
    );
    assert_eq!(
        project.schema.annotations[2].bounds().unwrap(),
        Some([36.0, 24.0, 14.0, 12.0])
    );
}

#[test]
fn edt_051_angle_snaps_rotates_group_without_drift_and_undoes() {
    use winshot_core::document::History;
    let project = layered_editor();
    let before = project.flatten(false).unwrap();
    let mut history = History::new(project, 4);
    history
        .apply(|p| p.rotate_marks(&[0, 1], [0.0, 0.0], 88.0, Some(15.0)))
        .unwrap();
    assert!(history.current().pick([-12.0, 8.0], 0.0).unwrap().is_some());
    for _ in 0..3 {
        history
            .apply(|p| p.rotate_marks(&[0, 1], [0.0, 0.0], 90.0, None))
            .unwrap();
    }
    assert_eq!(history.current().flatten(false).unwrap(), before);
    for _ in 0..4 {
        assert!(history.undo());
    }
    assert_eq!(history.current().flatten(false).unwrap(), before);
}

#[test]
fn edt_052_and_053_groups_and_locks_preserve_stacking_styles_and_pointer_eligibility() {
    let mut project = layered_editor();
    let pixels = project.flatten(false).unwrap();
    project.group(&[0, 1], true).unwrap();
    project = round_trip(&project);
    assert_eq!(project.select(&[], &[0], true), vec![0, 1]);
    project.set_locked(&[1], true);
    assert_eq!(project.pick([12.0, 12.0], 0.0).unwrap(), Some(0));
    let before = project.schema.annotations[1].clone();
    project.move_marks(&[1], [8.0, 0.0]).unwrap();
    assert_eq!(project.schema.annotations[1], before);
    project.set_locked(&[1], false);
    assert_eq!(project.pick([12.0, 12.0], 0.0).unwrap(), Some(1));
    project.group(&[0], false).unwrap();
    assert_eq!(project.select(&[], &[0], true), vec![0]);
    assert_eq!(project.flatten(false).unwrap(), pixels);
}

#[test]
fn edt_057_snapping_targets_and_guides_share_the_same_delta() {
    use winshot_core::document::snap_bounds;
    let targets = [[0.0, 0.0, 100.0, 80.0], [22.0, 13.0, 14.0, 15.0]];
    let selected = [-2.0, 34.0, 12.0, 10.0];
    let result = snap_bounds(selected, &targets, Some(2.0));
    assert_eq!(result.delta, [2.0, 1.0]);
    assert_eq!(result.guides, [Some(0.0), Some(40.0)]);
    assert_eq!(
        snap_bounds([35.0, 17.0, 12.0, 10.0], &targets, Some(1.0)).guides[0],
        Some(36.0)
    );
    let disabled = snap_bounds(selected, &targets, None);
    assert_eq!(disabled.delta, [0.0; 2]);
    assert_eq!(disabled.guides, [None; 2]);
}

#[test]
fn edt_060_and_061_anchored_zoom_pan_actual_and_fit_modes() {
    use winshot_core::document::{Fit, Viewport};
    let page = region(-5, -12, 80, 200);
    let window = [160.0, 100.0];
    let mut view = Viewport::fit(page, window, Fit::Page).unwrap();
    assert_eq!(view.scale(), 0.5);
    let cursor = [72.0, 43.0];
    let anchor = view.to_page(cursor);
    view.zoom_at(cursor, 1.75).unwrap();
    assert_eq!(view.to_screen(anchor), cursor);
    view.pan([15.0, -12.0]).unwrap();
    assert_eq!(view.to_screen(anchor), [87.0, 31.0]);
    let wide = region(0, 0, 320, 50);
    for (fit, tall, short) in [
        (Fit::Actual, 1.0, 1.0),
        (Fit::Page, 0.5, 0.5),
        (Fit::Width, 2.0, 0.5),
        (Fit::Height, 0.5, 2.0),
    ] {
        assert_eq!(Viewport::fit(page, window, fit).unwrap().scale(), tall);
        assert_eq!(Viewport::fit(wide, window, fit).unwrap().scale(), short);
    }
}

#[test]
fn vid_002_thumbnail_slots_cover_width_and_sample_known_times() {
    use winshot_core::timeline::thumbnail_strip;
    let strip = thumbnail_strip(125_600, 253, 80).unwrap();
    let geometry: Vec<_> = strip
        .iter()
        .map(|slot| (slot.x, slot.width, slot.timestamp_ms, slot.label.as_str()))
        .collect();
    assert_eq!(
        geometry,
        [
            (0, 84, 0, "0:00"),
            (84, 84, 62_800, "1:02"),
            (168, 85, 125_600, "2:05")
        ]
    );
    let narrow = thumbnail_strip(12_000, 39, 80).unwrap();
    assert_eq!(
        (
            narrow[0].x,
            narrow[0].width,
            narrow[0].timestamp_ms,
            narrow[0].label.as_str()
        ),
        (0, 39, 6000, "0:06")
    );
    let mut samples = Vec::new();
    let frames = timeline::thumbnail_frames(12_000, 253, 80, 24, |timestamp| {
        samples.push(timestamp);
        let mut image = Image::new(32, 16)?;
        image.fill(
            image.view().bounds(),
            [(timestamp / 1000) as u8, 72, 128, 255],
        );
        Ok(image)
    })
    .unwrap();
    assert_eq!(samples, [0, 6000, 12000]);
    for ((slot, frame), sample) in frames.iter().zip([0, 6, 12]) {
        assert_eq!(slot.label, format!("0:{sample:02}"));
        assert_eq!(frame.view().bounds(), region(0, 0, 48, 24));
        assert_eq!(frame.view().pixel(12, 8), [sample, 72, 128, 255]);
    }
    let narrow = timeline::thumbnail_frames(12_000, 39, 80, 24, |timestamp| {
        assert_eq!(timestamp, 6000);
        Image::new(32, 16)
    })
    .unwrap();
    assert_eq!(narrow[0].1.view().bounds(), region(0, 0, 39, 19));
    assert!(thumbnail_strip(12_000, 0, 80).unwrap().is_empty());
}

#[test]
fn edt_022_callout_keeps_leader_on_moved_and_resized_box() {
    let mut project = mark_project(
        serde_json::json!({"type":"callout","points":[[5,20],[24,20],[44,12]],"rect":[44,12,30,22],"text":"Check"}),
    );
    let mark = &mut project.schema.annotations[0];
    let layout = mark.callout().unwrap();
    assert_eq!(layout.tip, [5.0, 20.0]);
    assert_eq!(layout.knee, [24.0, 20.0]);
    assert_eq!(layout.join, [44.0, 20.0]);
    let moved = mark
        .update_callout([5.0, 20.0], [26.0, 29.0], [47.0, 27.0, 36.0, 22.0])
        .unwrap();
    assert_eq!(moved.join, [47.0, 29.0]);
    let crossing = mark
        .update_callout([5.0, 20.0], [50.0, 32.0], [47.0, 27.0, 36.0, 22.0])
        .unwrap();
    assert_eq!(crossing.join, [47.0, 27.0]);
    assert!(crossing.knee[0] < 47.0);
    assert_eq!(
        round_trip(&project).schema.annotations[0]
            .callout()
            .unwrap(),
        crossing
    );
}

#[test]
fn edt_024_numbered_badge_pointer_moves_without_the_label() {
    let mut project = mark_project(
        serde_json::json!({"type":"step","points":[[20,20]],"thickness":8,"number":7,"pointerAngle":0}),
    );
    let mark = &mut project.schema.annotations[0];
    let badge = mark.counter_badge().unwrap();
    assert_eq!(badge.center, [28.0, 28.0]);
    assert_eq!(badge.tip, [40.0, 28.0]);
    assert_eq!(badge.label, "7");
    mark.aim_counter([28.0, 53.0]).unwrap();
    let new = round_trip(&project).schema.annotations[0]
        .counter_badge()
        .unwrap();
    assert_eq!(new.center, badge.center);
    assert_eq!(new.tip, [28.0, 40.0]);
    assert_eq!(new.label, badge.label);
}
