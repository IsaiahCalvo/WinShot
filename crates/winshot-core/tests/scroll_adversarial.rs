//! End-to-end checks against the source document, including every seam.
use winshot_core::{
    Error,
    pixels::{IMAGE_BUDGET, Image},
    scroll::{
        Axis::{self, Horizontal, Vertical},
        Session,
    },
};
#[allow(dead_code)]
mod common;
use common::{pattern, rect};

fn verify(actual: Image, expected: &Image) {
    assert_eq!(actual.view().bounds(), expected.view().bounds());
    for y in 0..expected.view().height() {
        if let Some(x) = actual
            .view()
            .row(y)
            .iter()
            .zip(expected.view().row(y))
            .position(|(a, b)| a != b)
        {
            panic!("wrong pixel at ({},{y})", x / 4);
        }
    }
}

fn run(axis: Axis, steps: &[i32], frame: impl Fn(i32, usize) -> Image) -> Image {
    let mut previous = steps[0];
    let mut session = Session::begin(axis, frame(previous, 0).view(), IMAGE_BUDGET).unwrap();
    for (i, &pos) in steps.iter().enumerate().skip(1) {
        assert_eq!(
            session.feed(frame(pos, i).view()).map(|m| m.offset),
            Ok(pos - previous),
            "frame {i}: {previous} -> {pos}"
        );
        previous = pos;
    }
    let preview = session.preview(408).unwrap();
    let output = session.finish_complete().unwrap();
    let (small, large) = (preview.view(), output.view());
    for y in 0..small.height() {
        for x in 0..small.width() {
            let sx = (2 * x + 1) * large.width() / (2 * small.width());
            let sy = (2 * y + 1) * large.height() / (2 * small.height());
            assert_eq!(small.pixel(x, y), large.pixel(sx, sy), "preview at {x},{y}");
        }
    }
    output
}

fn sweep(axis: Axis, steps: &[i32]) {
    let end = *steps.iter().max().unwrap() as u32;
    let (w, h) = if axis == Vertical {
        (253, 320 + end)
    } else {
        (320 + end, 253)
    };
    let page = pattern(w, h, 12345);
    let result = run(axis, steps, |p, _| {
        let region = if axis == Vertical {
            rect(0, p, 253, 320)
        } else {
            rect(p, 0, 320, 253)
        };
        page.view().crop(region).unwrap()
    });
    verify(result, &page);
}

#[test]
fn down_75_and_80_percent_flicks() {
    sweep(Vertical, &[0, 240, 496, 752, 992]);
}
#[test]
fn up_from_bottom_at_minimum_overlap() {
    sweep(Vertical, &[888, 592, 296, 0]);
}
#[test]
fn right_at_minimum_overlap() {
    sweep(Horizontal, &[0, 296, 592, 888]);
}
#[test]
fn left_across_many_tiles() {
    sweep(Horizontal, &[995, 900, 708, 630, 402, 300, 74, 0]);
}
#[test]
fn prepend_then_append_past_start_and_finish_in_middle() {
    sweep(Vertical, &[590, 320, 40, 360, 740, 900, 80, 0, 1120, 420]);
}
#[test]
fn exact_first_join_then_grow_both_ends() {
    sweep(Vertical, &[370, 480, 200, 0, 680, 680, 35, 851, 420]);
}
#[test]
fn left_right_repeatedly_cross_original_viewport() {
    sweep(Horizontal, &[530, 300, 600, 100, 0, 740, 120, 900, 310]);
}

#[test]
fn lose_overlap_then_relocate_anywhere_including_prepended_region() {
    let page = pattern(400, 3800, 77);
    let view = |pos| page.view().subview(rect(3, pos, 390, 320)).unwrap();
    let mut session = Session::begin(Vertical, view(650), IMAGE_BUDGET).unwrap();
    let mut last = 650;
    for p in [420, 200, 10, 825, 1080, 3000, 33, 3150, 950, 1300, 0, 1500] {
        if p >= 3000 {
            assert_eq!(session.feed(view(p)), Err(Error::Ambiguous));
            assert_eq!(session.replaced_rows(), 0);
        } else {
            assert_eq!(session.feed(view(p)).map(|m| m.offset), Ok(p - last));
            last = p;
        }
    }
    verify(
        session.finish_complete().unwrap(),
        &page.view().crop(rect(3, 0, 390, 1820)).unwrap(),
    );
}

#[test]
fn limit_on_opposite_edge_is_transactional() {
    let page = pattern(240, 690, 900);
    let view = |pos| page.view().subview(rect(0, pos, 240, 320)).unwrap();
    let mut session = Session::begin(Vertical, view(200), 240 * 520 * 4).unwrap();
    session.feed(view(0)).unwrap();
    assert_eq!(session.feed(view(260)), Err(Error::Limit));
    assert_eq!(session.replaced_rows(), 0);
    verify(
        session.finish().unwrap(),
        &page.view().crop(rect(0, 0, 240, 520)).unwrap(),
    );
}

fn bars(mut image: Image, axis: Axis, p: i32) -> Image {
    let (w, h) = (image.view().width() as i32, image.view().height() as i32);
    let (start, end) = if axis == Vertical {
        (rect(0, 0, w, 28), rect(0, h - 36, w, 36))
    } else {
        (rect(0, 0, 28, h), rect(w - 36, 0, 36, h))
    };
    image.fill(start, [26, 52, 85, 255]);
    image.fill(end, [228, 225, 220, 255]);
    // Changing edge badges identify the exact source of each end.
    image.fill(rect(3, 3, 12, 12), [p as u8, 13, 40, 255]);
    image.fill(rect(w - 16, h - 16, 12, 12), [p as u8, 91, 55, 255]);
    image
}

#[test]
fn sticky_chrome_at_minimum_body_overlap_both_edges() {
    let page = pattern(486, 1016, 951);
    let result = run(Vertical, &[232, 0, 464, 696, 310], |p, _| {
        bars(page.view().crop(rect(0, p, 486, 320)).unwrap(), Vertical, p)
    });
    let mut expected = bars(page, Vertical, 0);
    expected.fill(rect(470, 1000, 12, 12), [696i32 as u8, 91, 55, 255]);
    verify(result, &expected);
}

#[test]
fn chrome_table_with_frozen_columns_and_repeated_grid() {
    let mut page = pattern(1650, 340, 91);
    for x in (0..1650).step_by(63) {
        page.fill(rect(x, 0, 3, 340), [100; 4]);
    }
    for y in (0..340).step_by(28) {
        page.fill(rect(0, y, 1650, 3), [188; 4]);
    }
    let result = run(Horizontal, &[520, 260, 0, 670, 910, 1170, 300], |p, _| {
        bars(
            page.view().crop(rect(p, 0, 480, 340)).unwrap(),
            Horizontal,
            p,
        )
    });
    let mut expected = bars(page, Horizontal, 0);
    expected.fill(rect(1634, 324, 12, 12), [1170i32 as u8, 91, 55, 255]);
    verify(result, &expected);
}

fn chat(w: i32, h: i32) -> Image {
    let mut page = Image::new(w as u32, h as u32).unwrap();
    page.fill(page.view().bounds(), [245, 245, 244, 255]);
    for i in 0..h / 60 + 1 {
        let x = w / 4 + (i % 2) * w / 8;
        page.fill(rect(x, i * 60 + 2, w / 3, 53), [204, 219, 242, 255]);
        for j in 0..(12 + i * 17 % 10) {
            let size = 4 + ((i * 37 + j * 11 + i * j * 7) % 19);
            page.fill(
                rect(x + 6 + j * 9, i * 60 + 32 - size, 4, size),
                [38, 52, 61, 255],
            );
        }
    }
    page
}

#[test]
fn t3_split_pane_shadow_caret_avatar_clock_and_jump_pill() {
    let page = chat(800, 1760);
    let result = run(
        Vertical,
        &[470, 240, 0, 640, 840, 1060, 1280, 250],
        |p, i| {
            let mut f = bars(page.view().crop(rect(0, p, 800, 480)).unwrap(), Vertical, p);
            for y in (28..444).step_by(24) {
                f.fill(rect(0, y, 158, 18), [73, 71, 69, 255]);
            }
            f.fill(rect(650, 28, 150, 416), [37, 38, 39, 255]);
            if p > 0 {
                f.fill(rect(158, 28, 492, 4), [195, 194, 193, 255]);
            }
            if i % 2 == 0 {
                f.fill(rect(381, 222, 2, 21), [0, 0, 0, 255]);
            }
            f.fill(rect(540, 170, 34, 12), [i as u8 * 18, 112, 44, 255]);
            f.fill(rect(176, 170, 20, 20), [44, 132, i as u8 * 19, 255]);
            if (3..6).contains(&i) {
                f.fill(rect(325, 370, 135, 24), [31, 66, 188, 255]);
            }
            f
        },
    );
    assert_eq!(result.view().height(), 1760);
    assert_eq!(result.view().pixel(3, 3), [0, 13, 40, 255]);
    assert_eq!(result.view().pixel(784, 1744), [1280i32 as u8, 91, 55, 255]);
    // No toolbar, shadow or composer may be spliced into the reading column.
    for y in 28..1724 {
        for x in 203..320 {
            assert_eq!(
                result.view().pixel(x, y),
                page.view().pixel(x, y),
                "({x},{y})"
            );
        }
    }
}

#[test]
fn messages_bottom_up_with_compose_bar_and_fading_scrollbar() {
    let page = chat(800, 1920);
    let steps: Vec<_> = (0..=15).rev().map(|i| i * 96).collect();
    let result = run(Vertical, &steps, |p, i| {
        let mut f = bars(page.view().crop(rect(0, p, 800, 480)).unwrap(), Vertical, p);
        if (3..12).contains(&i) {
            f.fill(rect(785, 36 + p / 5, 9, 70), [100 + i as u8 * 10; 4]);
        }
        f
    });
    assert_eq!(result.view().height(), 1920);
    for y in 28..1884 {
        assert_eq!(
            &result.view().row(y)[..780 * 4],
            &page.view().row(y)[..780 * 4],
            "line {y}"
        );
    }
    assert_eq!(result.view().pixel(784, 1904), [1440i32 as u8, 91, 55, 255]);
}

#[test]
fn gmail_seventy_percent_margins_rounded_corners_and_twenty_bounces_at_each_end() {
    let mut page = Image::new(1000, 1620).unwrap();
    page.fill(page.view().bounds(), [240, 243, 247, 255]);
    page.blit(pattern(300, 1620, 71).view(), 350, 0);
    let mut steps = vec![540, 270, 0];
    for i in 1..=20 {
        steps.extend([i, 0]);
    }
    steps.extend([730, 990, 1200]);
    for i in 1..=20 {
        steps.extend([1200 - i, 1200]);
    }
    let corners = |f: &mut Image| {
        let h = f.view().height() as i32;
        for i in 0..14 {
            f.fill(rect(0, h - 1 - i, 14 - i, 1), [0; 4]);
            f.fill(rect(986 + i, i, 14 - i, 1), [0; 4]);
        }
    };
    let result = run(Vertical, &steps, |p, _| {
        let mut f = page.view().crop(rect(0, p, 1000, 420)).unwrap();
        corners(&mut f);
        f
    });
    corners(&mut page);
    verify(result, &page);
}

#[test]
fn fractional_rasterization_and_three_level_noise() {
    let page = chat(800, 1801);
    let result = run(
        Vertical,
        &[0, 210, 524, 770, 1060, 1320, 502, 1140],
        |p, i| {
            let mut f = page.view().crop(rect(0, p, 800, 480)).unwrap();
            for (j, pixel) in f
                .as_bytes_mut()
                .as_chunks_mut::<4>()
                .0
                .iter_mut()
                .enumerate()
            {
                let adjacent = page.view().pixel(j % 800, p as usize + j / 800 + 1);
                let jitter = ((i * 31 + j * 17 + j / 113) % 7) as i32 - 3;
                for c in 0..3 {
                    let mix = if i % 2 == 0 { 0 } else { 1 };
                    pixel[c] = ((i32::from(pixel[c]) * (8 - mix) + i32::from(adjacent[c]) * mix)
                        / 8
                        + jitter) as u8;
                }
            }
            f
        },
    );
    assert_eq!(result.view().height(), 1800);
    for y in 0..1800 {
        for (x, (&actual, &source)) in result
            .view()
            .row(y)
            .iter()
            .zip(page.view().row(y))
            .enumerate()
        {
            let next = page.view().row(y + 1)[x];
            assert!(
                actual.abs_diff(source) <= 3 + source.abs_diff(next).div_ceil(8),
                "({x},{y})"
            );
        }
    }
}

#[test]
fn repeated_terminal_rows_with_unique_line_numbers() {
    let mut page = Image::new(640, 1680).unwrap();
    page.fill(page.view().bounds(), [22, 21, 20, 255]);
    for i in 0..70 {
        for j in 0..40 {
            page.fill(
                rect(150 + 10 * j, 24 * i + 3, 5, 6 + j % 11),
                [211, 215, 212, 255],
            );
        }
        for bit in 0..7 {
            if i & (1 << bit) != 0 {
                page.fill(
                    rect(70 + bit * 9, 24 * i + 2, 6, 10 + bit),
                    [120, 160, 135, 255],
                );
            }
        }
    }
    let result = run(Vertical, &[0, 125, 390, 616, 911, 1200, 97], |p, _| {
        page.view().crop(rect(0, p, 640, 480)).unwrap()
    });
    verify(result, &page);
}

#[test]
fn perfectly_periodic_terminal_does_not_pick_nearest_alias() {
    let tile = pattern(480, 25, 12);
    let mut page = Image::new(480, 900).unwrap();
    for y in (0..900).step_by(25) {
        page.blit(tile.view(), 0, y);
    }
    let view = |y| page.view().subview(rect(0, y, 480, 400)).unwrap();
    let mut session = Session::begin(Vertical, view(0), IMAGE_BUDGET).unwrap();
    for p in [13, 50, 212, 369] {
        assert_eq!(session.feed(view(p)), Err(Error::Ambiguous));
    }
    assert_eq!(session.finish_complete().unwrap_err(), Error::Ambiguous);
}

#[test]
fn twenty_three_lines_do_not_recover_a_lost_frame() {
    let page = pattern(450, 780, 90);
    let view = |y| page.view().subview(rect(0, y, 450, 360)).unwrap();
    let mut session = Session::begin(Vertical, view(0), IMAGE_BUDGET).unwrap();
    assert_eq!(session.feed(view(337)), Err(Error::Ambiguous));
    assert_eq!(session.feed(view(336)).unwrap().offset, 336);
    verify(
        session.finish_complete().unwrap(),
        &page.view().crop(rect(0, 0, 450, 696)).unwrap(),
    );
}

#[test]
fn noisy_minimum_overlap_wide_retina_sampling() {
    let page = pattern(2000, 776, 561);
    let result = run(Vertical, &[0, 376], |p, i| {
        let mut f = page.view().crop(rect(0, p, 2000, 400)).unwrap();
        for (j, pixel) in f
            .as_bytes_mut()
            .as_chunks_mut::<4>()
            .0
            .iter_mut()
            .enumerate()
        {
            let noise = ((j ^ (i * 71)) % 7) as i16 - 3;
            for c in &mut pixel[..3] {
                *c = (i16::from(*c) + noise).clamp(0, 255) as u8;
            }
        }
        f
    });
    assert_eq!(result.view().bounds(), page.view().bounds());
    for y in 0..776 {
        assert!(
            result
                .view()
                .row(y)
                .iter()
                .zip(page.view().row(y))
                .all(|(a, b)| a.abs_diff(*b) <= 3),
            "line {y}"
        );
    }
}

#[test]
fn one_pixel_steps_under_sticky_bars_on_both_edges() {
    let page = pattern(440, 400, 552);
    let steps: Vec<_> = (0..=40).rev().chain(0..=80).chain([20]).collect();
    let result = run(Vertical, &steps, |p, _| {
        bars(page.view().crop(rect(0, p, 440, 320)).unwrap(), Vertical, p)
    });
    let mut expected = bars(page, Vertical, 0);
    expected.fill(rect(424, 384, 12, 12), [80, 91, 55, 255]);
    verify(result, &expected);
}

#[test]
fn lazy_rows_can_finish_rendering_after_the_last_scroll() {
    let page = pattern(420, 870, 537);
    let frame = |p, loading| {
        let mut image = page.view().crop(rect(0, p, 420, 420)).unwrap();
        if loading {
            image.fill(rect(0, 330, 420, 90), [221, 221, 221, 255]);
        }
        image
    };
    let mut session = Session::begin(Vertical, frame(0, true).view(), IMAGE_BUDGET).unwrap();
    for p in [90, 180, 270, 360, 450] {
        assert_eq!(session.feed(frame(p, true).view()).unwrap().offset, 90);
        assert_eq!(session.review_flags(), 1);
    }
    assert_eq!(session.feed(frame(450, false).view()).unwrap().offset, 0);
    assert_eq!(session.review_flags(), 0);
    verify(session.finish_complete().unwrap(), &page);
}

#[test]
fn reverse_through_a_mid_view_placeholder_keeps_known_pixels() {
    let page = pattern(420, 1020, 733);
    let output = run(
        Vertical,
        &[600, 520, 440, 360, 280, 200, 120, 40, 0],
        |p, i| {
            let mut image = page.view().crop(rect(0, p, 420, 420)).unwrap();
            if i >= 3 {
                image.fill(rect(0, 85, 420, 110), [200, 200, 200, 255]);
            }
            image
        },
    );
    verify(output, &page);
}

#[test]
fn sparse_caret_and_compositor_dither_do_not_advance_the_canvas() {
    let page = pattern(640, 700, 924);
    let frame = |p| page.view().crop(rect(0, p, 640, 480)).unwrap();
    let mut session = Session::begin(Vertical, frame(0).view(), IMAGE_BUDGET).unwrap();
    session.feed(frame(220).view()).unwrap();
    let mut last = frame(220);
    for p in last.as_bytes_mut().chunks_exact_mut(4) {
        p[0] = p[0].saturating_add(2);
    }
    last.fill(rect(100, 150, 2, 18), [20, 20, 20, 255]);
    assert_eq!(session.feed(last.view()).unwrap().offset, 0);
    verify(session.finish_complete().unwrap(), &page);
}

#[test]
fn fixed_lists_are_kept_once_with_their_own_background() {
    for axis in [Vertical, Horizontal] {
        let (w, h) = if axis == Vertical {
            (640, 960)
        } else {
            (960, 640)
        };
        let mut page = pattern(w, h, 418);
        let panel = |x, y, width, height| match axis {
            Vertical => rect(x, y, width, height),
            Horizontal => rect(y, x, height, width),
        };
        for x in [0, 460] {
            page.fill(panel(x, 0, 180, 960), [16, 24, 33, 255]);
            for y in (16..450).step_by(31) {
                page.fill(panel(x + 10, y, 100 + y % 45, 12), [125, 129, 131, 255]);
            }
        }
        let result = run(axis, &[240, 120, 0, 120, 240, 360, 480], |p, _| {
            let mut frame = page.view().crop(panel(0, p, 640, 480)).unwrap();
            for x in [0, 460] {
                let r = panel(x, 0, 180, 480);
                frame.blit(page.view().subview(r).unwrap(), r.x, r.y);
            }
            frame
        });
        verify(result, &page);
    }
}

#[test]
fn repeated_rows_with_unique_pixels_between_sampled_columns() {
    let mut page = Image::new(2000, 1200).unwrap();
    let tile = pattern(2000, 40, 17);
    for y in (0..1200).step_by(40) {
        page.blit(tile.view(), 0, y);
    }
    // Narrow gutter outside the sampled area. Every other pixel repeats.
    for y in 0..1200 {
        page.fill(
            rect(23, y, 2, 1),
            [(y % 256) as u8, (y / 256) as u8, 99, 255],
        );
    }
    let output = run(
        Vertical,
        &[0, 120, 240, 367, 494, 600, 473, 346, 226],
        |y, _| page.view().crop(rect(0, y, 2000, 600)).unwrap(),
    );
    verify(output, &page);
}

#[test]
fn steady_past_motion_cannot_resolve_a_later_perfect_repeat() {
    let mut page = pattern(640, 1400, 19);
    let tile = pattern(640, 40, 15);
    for y in (400..1400).step_by(40) {
        page.blit(tile.view(), 0, y);
    }
    let view = |y| page.view().subview(rect(0, y, 640, 480)).unwrap();
    let mut session = Session::begin(Vertical, view(0), IMAGE_BUDGET).unwrap();
    for y in [100, 200, 300] {
        assert_eq!(session.feed(view(y)).unwrap().offset, 100);
    }
    assert_eq!(session.feed(view(400)), Err(Error::Ambiguous));
}

#[test]
fn retina_window_corners_do_not_repeat_at_interior_seams() {
    let mut page = pattern(320, 2048, 12);
    let corners = |image: &mut Image| {
        let height = image.view().height() as i32;
        for y in 0..48 {
            let inset = 48 - ((48 * 48 - (48 - y) * (48 - y)) as f64).sqrt() as i32;
            for x in [0, 320 - inset] {
                for row in [y, height - 1 - y] {
                    image.fill(rect(x, row, inset, 1), [30, 30, 30, 255]);
                }
            }
        }
    };
    corners(&mut page);
    for steps in [[0, 256, 512, 768, 1024], [1024, 768, 512, 256, 0]] {
        let output = run(Vertical, &steps, |p, _| {
            let mut frame = page.view().crop(rect(0, p, 320, 1024)).unwrap();
            corners(&mut frame);
            frame
        });
        verify(output, &page);
    }
}

#[test]
fn split_export_preserves_one_list_and_removes_caret_and_fading_thumb() {
    let mut page = pattern(800, 1440, 28);
    let bg = [225, 235, 245, 255];
    let rail = [40, 31, 28, 255];
    page.fill(rect(768, 0, 32, 1440), bg);
    page.fill(rect(0, 0, 200, 1440), rail);
    for y in (18..450).step_by(31) {
        page.fill(rect(12, y, 110 + y % 38, 11), [133, 145, 151, 255]);
    }
    let mut expected = page.view().crop(page.view().bounds()).unwrap();
    expected.fill(rect(200, 0, 600, 42), [30, 34, 38, 255]);
    expected.fill(rect(200, 1392, 600, 48), [60, 64, 68, 255]);
    for reverse in [false, true] {
        let mut steps: Vec<_> = (0..=8).map(|i| i * 120).collect();
        if reverse {
            steps.reverse();
        }
        let result = run(Vertical, &steps, |p, i| {
            let mut frame = page.view().crop(rect(0, p, 800, 480)).unwrap();
            frame.blit(expected.view().subview(rect(0, 0, 200, 480)).unwrap(), 0, 0);
            frame.blit(
                expected.view().subview(rect(200, 0, 600, 42)).unwrap(),
                200,
                0,
            );
            frame.blit(
                expected.view().subview(rect(200, 1392, 600, 48)).unwrap(),
                200,
                432,
            );
            if i % 2 == 0 {
                frame.fill(rect(410, 448, 3, 21), [255; 4]);
            }
            if i % 4 != 1 {
                frame.fill(rect(782, 58 + p / 4, 9, 82), [80 + i as u8 * 13; 4]);
            }
            frame
        });
        verify(result, &expected);
    }
}

#[test]
fn edge_marker_that_moves_with_the_document_survives() {
    let mut page = pattern(640, 960, 247);
    page.fill(rect(608, 0, 32, 960), [255; 4]);
    page.fill(rect(620, 280, 8, 88), [72, 75, 77, 255]);
    let output = run(Vertical, &[0, 90, 180, 270, 360, 450, 480], |p, _| {
        page.view().crop(rect(0, p, 640, 480)).unwrap()
    });
    verify(output, &page);
}

#[test]
fn jump_button_beyond_the_normal_seam_guard_does_not_repeat() {
    let page = pattern(800, 1440, 92);
    for reverse in [false, true] {
        let mut steps: Vec<_> = (0..=8).map(|i| i * 120).collect();
        if reverse {
            steps.reverse();
        }
        let output = run(Vertical, &steps, |p, i| {
            let mut frame = page.view().crop(rect(0, p, 800, 480)).unwrap();
            if (1..=6).contains(&i) {
                frame.fill(
                    rect(340, if reverse { 78 } else { 368 }, 120, 34),
                    [19, 45, 188, 255],
                );
            }
            frame
        });
        verify(output, &page);
    }
}
