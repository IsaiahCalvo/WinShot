mod common;

use common::{pattern, qr_symbol, rect};
use serde_json::json;
use std::sync::Arc;
use winshot_core::{
    Error, color, document, geometry, naming,
    pixels::{self, GifEncoder, Image, View},
    qr,
    scroll::{self, Axis, Session},
    timeline::{self, GifOptions},
};

#[test]
fn recording_ratios_and_half_open_negative_bounds() {
    assert_eq!(geometry::RECORDING_RATIOS.len(), 14);
    assert_eq!(geometry::CAPTURE_RATIOS.len(), 12);
    let screen = rect(-1920, -100, 1920, 1080);
    assert!(screen.contains(-1, 979));
    assert!(!screen.contains(0, 979));
    assert!(!screen.contains(-1, 980));
    assert_eq!(
        screen.intersect(rect(-10, -200, 20, 120)),
        Some(rect(-10, -100, 10, 20))
    );
    let region = rect(-1900, -90, 300, 100);
    assert_eq!(
        geometry::fit_aspect(region, screen, 13),
        Some(rect(-1900, -100, 300, 533))
    );
    assert_eq!(geometry::fit_aspect(region, screen, 0), Some(region));
    let display = geometry::Display {
        pixels: screen,
        scale: 1.25,
    };
    assert_eq!(
        display.local_points_to_pixels(10.0, 18.0),
        Some((-1908, -78))
    );
    assert_eq!(
        region.nudge(-50, -50, screen),
        Some(rect(-1920, -100, 300, 100))
    );
    assert_eq!(
        rect(-1916, -98, 300, 100).snap(&[screen], 5, screen),
        Some(rect(-1920, -100, 300, 100))
    );
}

#[test]
fn color_round_trip_property() {
    for r in (0..=255).step_by(17) {
        for g in (0..=255).step_by(17) {
            for b in (0..=255).step_by(17) {
                let rgba = color::Rgba { r, g, b, a: 255 };
                assert_eq!(color::Rgba::parse(&rgba.hex()), Some(rgba));
                let rgb = rgba.rgb();
                for restored in [
                    color::hsl_to_rgb(color::rgb_to_hsl(rgb)),
                    color::cmyk_to_rgb(color::rgb_to_cmyk(rgb)),
                    color::p3_to_srgb(color::srgb_to_p3(rgb)),
                ] {
                    assert!(
                        rgb.into_iter()
                            .zip(restored)
                            .all(|(x, y)| (x - y).abs() < 1e-6)
                    );
                }
            }
        }
    }
    assert_eq!(color::contrast([1.0; 3], [0.0; 3]), 21.0);
    assert!(color::p3_to_srgb([1.0, 0.0, 0.0])[0] > 1.0);
    assert!(color::Rgba::parse("Ã©â€ºÂªÃ¥Â±Â±").is_none());
}

#[test]
fn filename_tokens_and_collision_reservation() {
    let mut next = 17;
    let result = naming::expand(
        "{APP} {title} {N}-{n}",
        "2026-12-19",
        "14.03.22",
        "Browser",
        "a/b. ",
        &mut next,
    );
    assert_eq!(result, "Browser a-b 17-17");
    assert_eq!(next, 18);
    assert_eq!(
        naming::expand("...", "2026-12-19", "14.03.22", "", "", &mut next),
        "WinShot 2026-12-19 at 14.03.22"
    );
    let base = std::env::var_os("CARGO_TARGET_DIR")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| {
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../winshot-ffi/target")
        });
    let dir = base.join(format!("naming-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let (first, a) = naming::reserve(&dir, "WinShot", ".png", true).unwrap();
    let (second, b) = naming::reserve(&dir, "WinShot", "png", true).unwrap();
    assert_eq!(first.file_name().unwrap(), "WinShot.png");
    assert_eq!(second.file_name().unwrap(), "WinShot (2).png");
    drop((a, b));
    std::fs::remove_file(first).unwrap();
    std::fs::remove_file(second).unwrap();
    std::fs::remove_dir(dir).unwrap();
}

#[test]
fn true_strided_view_rotation_and_half_open_crop() {
    let raw = [
        1, 2, 3, 0, 4, 5, 6, 22, 0, 0, 0, 0, 7, 8, 9, 91, 10, 11, 12, 255,
    ];
    let view = View::new(&raw, 2, 2, 12).unwrap();
    assert_eq!(
        view.crop(rect(1, 0, 1, 2)).unwrap().into_bytes(),
        [4, 5, 6, 22, 10, 11, 12, 255]
    );
    assert!(View::new(&raw[..19], 2, 2, 12).is_err());
    let image = pattern(7, 11, 42);
    let rotated = image.view().transform(1, false, false).unwrap();
    assert_eq!(rotated.view().bounds(), rect(0, 0, 11, 7));
    assert_eq!(rotated.view().transform(3, false, false).unwrap(), image);
    assert_eq!(image.view().transform(2, true, true).unwrap(), image);
}

#[test]
fn blur_matches_naive_separable_clipped_kernel() {
    let source = pattern(19, 13, 11);
    for radius in [1usize, 3, 1000] {
        let mut actual = source.clone();
        actual.box_blur(rect(1, 2, 17, 10), radius as u32).unwrap();
        let mut horizontal = source.clone();
        let mut expected = source.clone();
        for x in 1usize..18 {
            for y in 2usize..12 {
                let collect = |horizontal: bool, source: &Image| {
                    let (p, low, high) = if horizontal { (x, 1, 17) } else { (y, 2, 11) };
                    let positions = p.saturating_sub(radius).max(low)..=(p + radius).min(high);
                    [0, 1, 2, 3].map(|c| {
                        let sum: usize = positions
                            .clone()
                            .map(|q| {
                                usize::from(if horizontal {
                                    source.view().pixel(q, y)[c]
                                } else {
                                    source.view().pixel(x, q)[c]
                                })
                            })
                            .sum();
                        (sum / positions.clone().count()) as u8
                    })
                };
                horizontal.set(x, y, collect(true, &source));
            }
        }
        for x in 1usize..18 {
            for y in 2usize..12 {
                let lo = y.saturating_sub(radius).max(2);
                let hi = (y + radius).min(11);
                expected.set(
                    x,
                    y,
                    [0, 1, 2, 3].map(|c| {
                        ((lo..=hi)
                            .map(|yy| usize::from(horizontal.view().pixel(x, yy)[c]))
                            .sum::<usize>()
                            / (hi + 1 - lo)) as u8
                    }),
                );
            }
        }
        assert_eq!(actual, expected);
    }
}

#[test]
fn mosaic_seed_is_stable_and_does_not_touch_outside() {
    let base = pattern(16, 14, 4);
    let mut a = base.clone();
    let mut b = base.clone();
    let mut c = base.clone();
    let region = rect(2, 2, 10, 9);
    a.pixelate(region, 4, Some(42)).unwrap();
    b.pixelate(region, 4, Some(42)).unwrap();
    c.pixelate(region, 4, Some(11)).unwrap();
    assert_eq!(a, b);
    assert_ne!(a, c);
    assert_eq!(a.view().pixel(1, 8), base.view().pixel(1, 8));
    assert!(a.pixelate(region, 0, None).is_err());
}

#[test]
fn codecs_round_trip_and_reject_truncation() {
    for w in [1, 2, 21, 4095, 4096, 4097, 8193] {
        let mut source = Image::new(w, 3).unwrap();
        source.fill(rect(0, 1, w as i32, 1), [21, 250, 18, 254]);
        source.set((w - 1) as usize, 2, [21, 232, 34, 12]);
        let webp = pixels::encode_webp(source.view()).unwrap();
        assert_eq!(pixels::decode_webp(&webp).unwrap(), source);
        assert!(pixels::decode_webp(&webp[..webp.len() - 1]).is_err());
        let png = pixels::encode_png(source.view()).unwrap();
        assert_eq!(pixels::decode_png(&png).unwrap(), source);
    }
    let random = pattern(110, 23, 0x13562);
    assert_eq!(
        pixels::decode_webp(&pixels::encode_webp(random.view()).unwrap()).unwrap(),
        random
    );
}

#[test]
fn gif_timeline_has_ping_pong_endpoints_and_exact_average() {
    let options = GifOptions {
        fps: 30,
        ping_pong: true,
        ..GifOptions::default()
    };
    let plan = timeline::gif_plan(&[8; 5], 1, 4, options).unwrap();
    assert_eq!(
        plan.iter().map(|f| f.index).collect::<Vec<_>>(),
        [1, 2, 3, 4, 3, 2]
    );
    assert_eq!(
        plan.iter().map(|f| f.delay_cs).collect::<Vec<_>>(),
        [3, 4, 3, 3, 4, 3]
    );
    let plan = timeline::gif_plan(&[1; 800], 0, u32::MAX, options).unwrap();
    let total: u64 = plan.iter().map(|f| u64::from(f.delay_cs)).sum();
    assert_eq!(total, (plan.len() as u64 * 10 + 1) / 3);
    assert_eq!(
        timeline::active_ticks(100, 355, &[(110, 140), (200, 240), (300, 390)]),
        Ok(130)
    );
    assert_eq!(
        timeline::trim(100, 49, 80, &[0, 10, 45, 60, 75]),
        Ok((45, 80))
    );
    assert_eq!(
        timeline::gif_dimensions(400, 300, 1.0, 0.5),
        Ok((rect(50, 0, 300, 300), [150, 150]))
    );
}

#[test]
fn gif_loop_policy_and_local_palette_marker() {
    let image = pattern(40, 40, 6);
    let mut once = GifEncoder::new(40, 40, None).unwrap();
    once.frame(image.view(), 6).unwrap();
    let once = once.finish();
    assert!(!once.windows(11).any(|w| w == b"NETSCAPE2.0"));
    let mut looped = GifEncoder::new(40, 40, Some(4)).unwrap();
    looped.frame(image.view(), 6).unwrap();
    looped.frame(image.view(), 4).unwrap();
    let looped = looped.finish();
    assert!(
        looped
            .windows(15)
            .any(|w| w == b"NETSCAPE2.0\x03\x01\x04\x00")
    );
    assert_eq!(&looped[..6], b"GIF89a");
    assert_eq!(looped.last(), Some(&0x3b));
}

#[test]
fn scroll_round_trip_both_axes_and_directions() {
    let canvas = pattern(300, 280, 9);
    for (axis, r1, r2, output) in [
        (
            Axis::Vertical,
            rect(0, 0, 160, 160),
            rect(0, 85, 160, 160),
            rect(0, 0, 160, 245),
        ),
        (
            Axis::Horizontal,
            rect(0, 0, 160, 160),
            rect(85, 0, 160, 160),
            rect(0, 0, 245, 160),
        ),
    ] {
        let a = canvas.view().crop(r1).unwrap();
        let b = canvas.view().crop(r2).unwrap();
        for (first, next, shift) in [(&a, &b, 85), (&b, &a, -85)] {
            let mut stitch = Session::begin(axis, first.view(), 1 << 25).unwrap();
            assert_eq!(stitch.feed(next.view()).unwrap().offset, shift);
            assert_eq!(
                stitch.finish().unwrap(),
                canvas.view().crop(output).unwrap()
            );
        }
    }
}

#[test]
fn vertical_scroll_extends_and_reverses_after_exact_first_overlap() {
    let page = pattern(360, 320, 19);
    let frame = |y| page.view().subview(rect(7, y, 320, 150)).unwrap();
    let mut session = Session::begin(Axis::Vertical, frame(0), 320 * 320 * 4).unwrap();
    for (y, shift) in [(55, 55), (55, 0), (110, 55), (40, -70), (150, 110)] {
        assert_eq!(session.feed(frame(y)).unwrap().offset, shift);
    }
    assert_eq!(
        session.finish_complete().unwrap(),
        page.view().crop(rect(7, 0, 320, 300)).unwrap()
    );
}

#[test]
fn scroll_handles_fixed_chrome_and_animated_sidebar() {
    let content = pattern(320, 280, 17);
    let footer = pattern(320, 16, 9);
    let header = pattern(320, 12, 13);
    let mut a = content.view().crop(rect(0, 0, 320, 180)).unwrap();
    let mut b = content.view().crop(rect(0, 68, 320, 180)).unwrap();
    for frame in [&mut a, &mut b] {
        frame.blit(header.view(), 0, 0);
        frame.blit(footer.view(), 0, 164);
    }
    // Animate just one of the five independent lanes.
    b.blit(pattern(36, 152, 0x7765).view(), 0, 12);
    let seam = scroll::measure(a.view(), b.view(), Axis::Vertical, 12, 16);
    assert_eq!(seam.offset, 68);
    assert!(seam.votes >= 3);
    let mut stitch = Session::begin(Axis::Vertical, a.view(), 1024 * 1024).unwrap();
    assert_eq!(stitch.feed(b.view()).unwrap().offset, 68);
    let result = stitch.finish().unwrap();
    assert_eq!(result.view().height(), 248);
    assert_eq!(result.view().row(247), footer.view().row(15));
}

#[test]
fn scroll_refuses_repetition_and_insufficient_budget_without_mutation() {
    let tiled = |start: i32| {
        let mut image = Image::new(192, 120).unwrap();
        for y in 0..120 {
            let v = ((y + start) % 5) as u8 * 30;
            image.fill(rect(0, y, 192, 1), [v, v, v, 255]);
        }
        image
    };
    let previous = tiled(0);
    let next = tiled(18);
    let mut scroll = Session::begin(Axis::Vertical, previous.view(), 192 * 120 * 4).unwrap();
    assert_eq!(scroll.feed(next.view()), Err(Error::Ambiguous));
    assert_eq!(scroll.finish().unwrap(), previous);
    let content = pattern(192, 160, 27);
    let first = content.view().crop(rect(0, 0, 192, 120)).unwrap();
    let next = content.view().crop(rect(0, 40, 192, 120)).unwrap();
    let mut scroll = Session::begin(Axis::Vertical, first.view(), 192 * 120 * 4).unwrap();
    assert_eq!(scroll.feed(next.view()), Err(Error::Limit));
    assert_eq!(scroll.finish().unwrap(), first);
}

#[test]
fn qr_fast_matches_independent_symbols_across_40_versions_and_four_levels() {
    for version in 1..=40 {
        for level in 0..4 {
            let image = qr_symbol(version, level, 3, false);
            let hit = qr::decode_fast(image.view())
                .unwrap_or_else(|| panic!("missing version {version}, level {level}"));
            assert_eq!(hit.text, format!("W{version}L{level}"));
            let dimension = (17 + version as i32 * 4) * 3;
            assert_eq!(hit.bounds, rect(12, 12, dimension, dimension));
        }
    }
}

#[test]
fn qr_rotates_inverts_uses_local_threshold_and_refuses_noise() {
    let source = qr_symbol(4, 3, 5, true);
    for turns in 0..4 {
        let image = source.view().transform(turns, false, false).unwrap();
        assert_eq!(qr::decode_fast(image.view()).unwrap().text, "W4L3");
    }
    let mut shaded = qr_symbol(5, 1, 8, false);
    for y in 0..shaded.view().height() {
        for (x, pixel) in shaded.row_mut(y).chunks_exact_mut(4).enumerate() {
            let value = 30 + ((x * 130) / 328) as u8 + pixel[0] / 4;
            pixel[..3].fill(value);
        }
    }
    assert_eq!(qr::decode_deep(shaded.view()).unwrap().text, "W5L1");
    assert!(qr::decode_fast(pattern(220, 220, 42).view()).is_none());
}

#[test]
fn project_archive_compatibility_and_irreversible_flatten() {
    let fixture = include_bytes!("fixtures/v1-project.winshot");
    let project = document::Project::load(fixture).unwrap();
    assert_eq!(
        project.schema.annotations[0].field("lineStyle"),
        Some(&json!("dashed"))
    );
    assert_eq!(project.schema.extra["futureField"]["retained"], true);
    assert_eq!(project.images.len(), 1);
    let saved = project.save().unwrap();
    assert_eq!(project.save().unwrap(), saved);
    let restored = document::Project::load(&saved).unwrap();
    assert_eq!(restored.schema, project.schema);
    assert_eq!(restored.source, project.source);
    assert_eq!(restored.images, project.images);
    let mut edited = project.clone();
    drop(project);
    let changed = [3, 19, 50, 255];
    Arc::get_mut(&mut edited.source).unwrap().set(0, 0, changed);
    Arc::get_mut(&mut edited.images[0]).unwrap().as_bytes_mut()[..4]
        .copy_from_slice(&changed);
    let roundtrip = document::Project::load(&edited.save().unwrap()).unwrap();
    assert_eq!(roundtrip.source.view().pixel(0, 0), changed);
    assert_eq!(roundtrip.images[0].view().pixel(0, 0), changed);
    assert!(restored.canvas_bounds().unwrap().x < 0);
    let mut history = document::History::new(restored, 12);
    history
        .apply(|p| p.append_below(pattern(6, 4, 17).view()))
        .unwrap();
    assert_eq!(history.current().source.view().height(), 11);
    assert!(history.undo());
    assert_eq!(history.current().source.view().height(), 7);
    assert!(history.redo());
    assert_eq!(history.current().source.view().height(), 11);
    history.flatten_destructively(false).unwrap();
    assert!(history.current().schema.annotations.is_empty());
    assert!(history.current().images.is_empty());
    assert_eq!(history.current().source.view().pixel(2, 3), [0, 0, 0, 255]);
    assert!(!history.undo());
    assert!(!history.redo());
}

#[test]
fn project_fail_closed_and_geometry_interpolation() {
    let mut project = document::Project::new(pattern(8, 8, 9));
    project
        .schema
        .annotations
        .push(document::Annotation::new("text"));
    assert!(matches!(project.flatten(false), Err(Error::Unsupported)));
    let source = Arc::clone(&project.source);
    let flat = project
        .flatten_with(false, |image, mark, _| {
            assert_eq!(mark.field("type"), Some(&json!("text")));
            image.fill(rect(0, 0, 1, 1), [0, 0, 0, 255]);
            Ok(())
        })
        .unwrap();
    assert_eq!(flat.view().pixel(0, 0), [0, 0, 0, 255]);
    assert_eq!(project.source, source);
    let start = [0.0, 0.0];
    let mid = [5.0, 2.0];
    let end = [10.0, 0.0];
    assert_eq!(document::arrow_curve(start, mid, end).at(0.5), mid);
    let arcs = document::revision_cloud(&[start, end, [10.0, 10.0], [0.0, 10.0]], 2.0);
    assert!(!arcs.is_empty());
    assert_eq!(arcs.first().unwrap().start, arcs.last().unwrap().end);
    for pair in arcs.windows(2) {
        assert_eq!(pair[0].end, pair[1].start);
    }
}

#[test]
fn parallel_blur_matches_reference_across_worker_boundaries() {
    let mut image = Image::new(640, 512).unwrap();
    let source: Vec<_> = (0..512usize)
        .map(|y| {
            [
                y.wrapping_mul(83) as u8,
                y.wrapping_mul(17) as u8,
                y as u8,
                255,
            ]
        })
        .collect();
    for (y, &pixel) in source.iter().enumerate() {
        image.fill(rect(0, y as i32, 640, 1), pixel);
    }
    let radius = 12;
    image.box_blur(rect(0, 0, 640, 512), radius as u32).unwrap();
    for y in 0..512usize {
        let first = y.saturating_sub(radius);
        let last = (y + radius).min(511);
        let expected = [0, 1, 2, 3].map(|c| {
            (source[first..=last]
                .iter()
                .map(|p| usize::from(p[c]))
                .sum::<usize>()
                / (last + 1 - first)) as u8
        });
        assert_eq!(image.view().pixel(0, y), expected);
        assert_eq!(image.view().pixel(639, y), expected);
    }
}

#[test]
fn three_pass_blur_reuses_equal_rows_within_a_strided_crop() {
    let (width, height) = (769, 512);
    let mut image = Image::new(width, height).unwrap();
    let area = rect(7, 3, 753, 496);
    let mut expected: Vec<_> = (0..area.height)
        .map(|y| [y as u8 / 48 * 21, y as u8 / 48 * 9, 75, 212])
        .collect();
    for (y, &pixel) in expected.iter().enumerate() {
        image.fill(rect(area.x, area.y + y as i32, area.width, 1), pixel);
    }
    for _ in 0..3 {
        let mut filtered = expected.clone();
        for (y, pixel) in filtered.iter_mut().enumerate() {
            let start = y.saturating_sub(12);
            let end = (y + 13).min(expected.len());
            *pixel = [0, 1, 2, 3].map(|channel| {
                (expected[start..end]
                    .iter()
                    .map(|p| usize::from(p[channel]))
                    .sum::<usize>()
                    / (end - start)) as u8
            });
        }
        expected = filtered;
    }
    image.gaussian_blur(area, 12).unwrap();
    for (y, pixel) in expected.into_iter().enumerate() {
        let row = image.view().row(area.y as usize + y).as_chunks::<4>().0;
        let start = area.x as usize;
        let end = start + area.width as usize;
        assert!(row[start..end].iter().all(|p| *p == pixel));
        assert!(row[..start].iter().chain(&row[end..]).all(|p| *p == [0; 4]));
    }
}

#[test]
fn blur_handles_a_single_row_or_column() {
    for (width, height) in [(3, 1), (1, 3)] {
        let mut image = Image::from_bgra(
            width,
            height,
            [0, 20, 70]
                .into_iter()
                .flat_map(|v| [v, v, v, 255])
                .collect(),
        )
        .unwrap();
        let bounds = image.view().bounds();
        image.box_blur(bounds, 1).unwrap();
        let bytes = image.into_bytes();
        assert_eq!(
            bytes,
            [10, 30, 45]
                .into_iter()
                .flat_map(|v| [v, v, v, 255])
                .collect::<Vec<_>>()
        );
    }
}
