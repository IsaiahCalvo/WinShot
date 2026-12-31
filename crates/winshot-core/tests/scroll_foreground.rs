//! Independent full-document oracles for viewport-relative foregrounds.
#[allow(dead_code)]
mod common;
use common::{pattern, rect};
use winshot_core::{
    Error,
    pixels::{IMAGE_BUDGET, Image},
    scroll::{Axis::Vertical, Session},
};

const W: i32 = 800;
const H: i32 = 480;
const END: i32 = 960;
const DARK: [u8; 4] = [16, 14, 14, 255];
const INK: [u8; 4] = [213, 213, 214, 255];

fn check_preview(session: &Session, expected: Image) {
    let preview = session.preview(408).unwrap();
    let got = preview.view();
    let want = expected.view();
    assert_eq!(got.width(), 408);
    assert_eq!(got.height(), want.height() * 408 / want.width());
    for y in 0..got.height() {
        let sy = (2 * y + 1) * want.height() / (2 * got.height());
        for x in 0..got.width() {
            let sx = (2 * x + 1) * want.width() / (2 * got.width());
            assert_eq!(got.pixel(x, y), want.pixel(sx, sy), "preview at {x},{y}");
        }
    }
}

fn check(steps: &[i32], draw: impl Fn(i32, i32) -> Image) {
    let first = draw(steps[0], H);
    let mut s = Session::begin(Vertical, first.view(), IMAGE_BUDGET).unwrap();
    for (i, pair) in steps.windows(2).enumerate() {
        assert_eq!(
            s.feed(draw(pair[1], H).view()).map(|m| m.offset),
            Ok(pair[1] - pair[0]),
            "{pair:?}"
        );
        if matches!(i + 2, 2 | 4 | 8) && steps[0] == 0 {
            check_preview(&s, draw(0, H + pair[1]));
        }
    }
    assert_eq!(s.review_flags() & 2, 0);
    let actual = s.finish_complete().unwrap();
    let want = draw(0, H + END);
    assert_eq!(actual.view().bounds(), want.view().bounds());
    for y in 0..want.view().height() {
        if let Some(x) = want
            .view()
            .row(y)
            .iter()
            .zip(actual.view().row(y))
            .position(|(a, b)| a != b)
        {
            panic!(
                "first mismatch at ({}, {y}), want {:?} got {:?}",
                x / 4,
                want.view().pixel(x / 4, y),
                actual.view().pixel(x / 4, y)
            );
        }
    }
}

fn label(img: &mut Image, x: i32, y: i32, text: &str) {
    for (i, b) in text.bytes().enumerate() {
        for bit in 0..7 {
            if b & (1 << bit) != 0 {
                img.fill(rect(x + i as i32 * 7, y + bit * 2, 5, 2), INK);
            }
        }
    }
}

#[test]
fn t3_dividerless_inspector_and_tall_prompt() {
    let mut page = pattern(W as u32, (END + H) as u32, 511);
    page.fill(page.view().bounds(), DARK);
    for i in 0..48 {
        label(
            &mut page,
            20 + i % 3 * 30,
            30 * i,
            &format!("agent {i} - reading files in project {}", i * 337),
        );
        page.fill(rect(310, 30 * i, 80 + i * 3, 20), [i as u8, 46, 58, 255]);
    }
    check(&[0, 120, 240, 360, 480, 600, 720, 840, 960], |p, h| {
        let mut f = page.view().crop(rect(0, p, W, h)).unwrap();
        for (i, line) in [
            "ICalvo72026",
            "Open in VS Code",
            "Lineage",
            "Previous agents 2 failed 84 >",
        ]
        .iter()
        .enumerate()
        {
            label(&mut f, 580, 14 + i as i32 * 39, line);
        }
        f.fill(rect(0, h - 155, 550, 155), [40, 41, 42, 255]);
        label(&mut f, 20, h - 120, "Ask anything...");
        f
    });
}

#[test]
fn finder_sidebar_toolbar_and_status() {
    let page = pattern(W as u32, (END + H) as u32, 905);
    check(&[320, 160, 0, 160, 320, 480, 640, 800, 960], |p, h| {
        let mut f = page.view().crop(rect(0, p, W, h)).unwrap();
        f.fill(rect(0, 0, 190, h), DARK);
        for i in 0..8 {
            label(&mut f, 16, 65 + 30 * i, "Documents");
        }
        label(&mut f, 16, h - 79, "Network");
        f.fill(rect(0, 0, W, 42), [51; 4]);
        f.fill(rect(0, h - 32, W, 32), [46; 4]);
        label(&mut f, 20, h - 24, "175 items");
        f
    });
}

#[test]
fn docs_both_rails_and_late_wide_code() {
    let mut page = pattern(W as u32, (END + H) as u32, 705);
    for x in [0, 550] {
        page.fill(rect(x, 0, 250, H + END), DARK);
    }
    page.blit(pattern(508, 160, 87).view(), 146, 650);
    check(&[0, 90, 180, 300, 420, 540, 660, 780, 900, 960], |p, h| {
        let mut f = page.view().crop(rect(0, p, W, h)).unwrap();
        f.fill(rect(0, 0, W, 42), [51; 4]);
        for i in 0..4 {
            label(&mut f, 12, 64 + 26 * i, "Contents");
            label(&mut f, 675, 64 + 26 * i, "On this page");
        }
        f
    });
}

#[test]
fn floating_toggle_and_jump_pill_restore_obscured_text_both_directions() {
    let page = pattern(W as u32, (END + H) as u32, 73);
    let mut steps: Vec<_> = (0..=8).map(|i| i * 120).collect();
    for _ in 0..2 {
        check(&steps, |p, h| {
            let mut f = page.view().crop(rect(0, p, W, h)).unwrap();
            for (x, y, w, name) in [
                (663, 137, 97, "Details"),
                (590, h - 167, 138, "Scroll down"),
            ] {
                f.fill(rect(x, y, w, 39), DARK);
                label(&mut f, x + 8, y + 12, name);
            }
            f
        });
        steps.reverse();
    }
}

fn idle(x: i32, y: i32, w: i32, h: i32) {
    let page = pattern(W as u32, (END + H) as u32, 117);
    let mut s = Session::begin(
        Vertical,
        page.view().subview(rect(0, 0, W, H)).unwrap(),
        IMAGE_BUDGET,
    )
    .unwrap();
    for pos in [0, 96] {
        let mut frame = page.view().crop(rect(0, pos, W, H)).unwrap();
        if pos != 0 {
            assert_eq!(s.feed(frame.view()).unwrap().offset, 96);
        }
        for color in [INK, DARK, INK] {
            frame.fill(rect(x, y, w, h), color);
            assert_eq!(s.feed(frame.view()).map(|m| m.offset), Ok(0));
        }
    }
    assert_eq!(
        s.finish_complete().unwrap(),
        page.view().crop(rect(0, 0, W, H + 96)).unwrap()
    );
}
#[test]
fn caret_before_first_move() {
    idle(741, 428, 2, 21);
}
#[test]
fn spinner_hover_and_scrollbar_before_first_move() {
    idle(21, 12, 16, 16);
    idle(310, 110, 180, 36);
    idle(792, 50, 6, 320);
}
#[test]
fn stationary_video_before_first_move() {
    idle(0, 128, 800, 168);
    idle(260, 0, 280, 480);
}

#[test]
fn embedded_video_keeps_exact_displacements_and_text() {
    let page = pattern(W as u32, (END + H) as u32, 29);
    let mut s = Session::begin(
        Vertical,
        page.view().subview(rect(0, 0, W, H)).unwrap(),
        IMAGE_BUDGET,
    )
    .unwrap();
    for i in 1..=10 {
        let p = i * 96;
        for t in 0..2 {
            let mut f = page.view().crop(rect(0, p, W, H)).unwrap();
            f.blit(pattern(760, 176, (i * 17 + t) as u32).view(), 20, 540 - p);
            assert_eq!(
                s.feed(f.view()).map(|m| m.offset),
                Ok(if t == 0 { 96 } else { 0 }),
                "p={p}, t={t}"
            );
        }
    }
    let mut out = s.finish_complete().unwrap();
    out.blit(
        page.view().subview(rect(20, 540, 760, 176)).unwrap(),
        20,
        540,
    );
    assert_eq!(out, page);
}

#[test]
fn tui_cursor_prompt_and_status_footer() {
    let page = pattern(W as u32, (END + H) as u32, 1337);
    check(&[0, 120, 240, 360, 480, 600, 720, 840, 960], |p, h| {
        let mut f = page.view().crop(rect(0, p, W, h)).unwrap();
        f.fill(rect(0, h - 107, W, 107), DARK);
        label(&mut f, 30, h - 86, "> Explain this project");
        label(&mut f, 30, h - 23, "context remaining");
        if p / 120 % 2 == 1 {
            f.fill(rect(210, h - 90, 2, 20), INK);
        }
        f
    });
}

#[test]
fn switched_document_and_periodic_page_are_not_pauses() {
    let first = pattern(800, 480, 35);
    let mut next = pattern(800, 480, 107);
    next.blit(first.view().subview(rect(0, 0, 210, 480)).unwrap(), 0, 0);
    let mut s = Session::begin(Vertical, first.view(), IMAGE_BUDGET).unwrap();
    assert_eq!(s.feed(next.view()), Err(Error::Ambiguous));
    let mut periodic = pattern(800, 480, 51);
    let tile = pattern(800, 24, 34);
    for y in (0..480).step_by(24) {
        periodic.blit(tile.view(), 0, y);
    }
    let mut s = Session::begin(Vertical, periodic.view(), IMAGE_BUDGET).unwrap();
    periodic.fill(rect(7, 11, 1, 13), INK);
    assert_eq!(s.feed(periodic.view()), Err(Error::Ambiguous));
}

#[test]
fn playing_video_covers_most_of_a_fast_steps_overlap() {
    let page = pattern(800, 680, 917);
    let frame = |p, seed| {
        let mut f = page.view().crop(rect(0, p, W, H)).unwrap();
        f.blit(pattern(800, 168, seed).view(), 0, 250 - p);
        f
    };
    let mut session = Session::begin(Vertical, frame(0, 681).view(), IMAGE_BUDGET).unwrap();
    assert_eq!(
        session.feed(frame(200, 682).view()).map(|m| m.offset),
        Ok(200)
    );
    let mut out = session.finish_complete().unwrap();
    out.blit(page.view().subview(rect(0, 250, W, 168)).unwrap(), 0, 250);
    assert_eq!(out, page);
}

#[test]
fn collapsed_rail_on_a_revisit_requires_review() {
    let page = pattern(800, 960, 110);
    let draw = |p, rail| {
        let mut f = page.view().crop(rect(0, p, W, H)).unwrap();
        if rail {
            f.fill(rect(600, 0, 200, H), DARK);
            for i in 0..4 {
                label(&mut f, 620, 20 + 30 * i, "Inspector");
            }
        }
        f
    };
    let mut s = Session::begin(Vertical, draw(0, true).view(), IMAGE_BUDGET).unwrap();
    assert_eq!(s.feed(draw(160, true).view()).unwrap().offset, 160);
    assert_eq!(s.review_flags() & 2, 0);
    assert_eq!(s.feed(draw(80, false).view()).unwrap().offset, -80);
    assert_eq!(s.review_flags() & 2, 2);
}

#[test]
fn jittered_document_keeps_static_sidebar_once_even_after_relock() {
    // Match the WPF captures. The blank margin beside the sidebar has only
    // antialiasing noise, so it also passes the translucent rail tolerance.
    let page = pattern(640, 900, 123);
    let marker = [105, 214, 32, 255];
    let arrow = [76, 76, 242, 255];
    let draw = |top, seed| {
        let mut f = page.view().crop(rect(0, top, 640, 360)).unwrap();
        f.fill(rect(336, 0, 160, 360), [243, 240, 238, 255]);
        let noise = pattern(496, 360, seed);
        for y in 0..360 {
            for (pixel, sample) in f
                .row_mut(y)
                .chunks_exact_mut(4)
                .zip(noise.view().row(y).chunks_exact(4))
            {
                let jitter = (sample[0] & 3) as i8 - 1;
                for channel in &mut pixel[..3] {
                    *channel = channel.saturating_add_signed(jitter);
                }
            }
        }
        f.fill(rect(496, 0, 144, 360), DARK);
        for y in [
            0, 24, 57, 81, 97, 120, 150, 174, 194, 220, 243, 267, 291, 320, 350,
        ] {
            f.fill(rect(496, y, 132, 5), marker);
        }
        for i in 0..18 {
            f.fill(rect(246 - i / 2, 328 + i, 5 + 2 * (i / 2), 1), arrow);
        }
        f
    };
    for steps in [[0, 31, 166, 301, 436], [0, 135, 270, 405, 540]] {
        let first = draw(0, 1);
        let mut s = Session::begin(Vertical, first.view(), IMAGE_BUDGET).unwrap();
        for (i, pair) in steps.windows(2).enumerate() {
            let frame = draw(pair[1], i as u32 + 2);
            assert_eq!(s.feed(frame.view()).unwrap().offset, pair[1] - pair[0]);
        }
        let out = s.finish_complete().unwrap();
        let end = steps[4] as usize;
        assert_eq!(out.view().bounds(), rect(0, 0, 640, 360 + steps[4]));
        for y in 0..end + 360 {
            assert_eq!(
                &out.view().row(y)[496 * 4..],
                &first.view().row(y.min(359))[496 * 4..],
                "sidebar row {y}"
            );
            assert_eq!(
                out.view().pixel(248, y) == arrow,
                (end + 328..end + 346).contains(&y),
                "arrow row {y}"
            );
        }
    }
}

#[test]
fn finder_dithered_sidebar_preserves_labels_once() {
    let page = pattern(800, 1440, 48);
    let draw = |p| {
        let mut f = page.view().crop(rect(0, p, W, H)).unwrap();
        f.fill(rect(0, 0, 180, H), [40 + (p / 120 % 3) as u8, 42, 44, 255]);
        for x in [4, 10, 168] {
            f.fill(rect(x, 0, 2, H), [68, 68, 68, 255]);
        }
        for y in [40, 110, 255] {
            label(&mut f, 20, y, "Project files");
        }
        f
    };
    let first = draw(0);
    let mut s = Session::begin(Vertical, first.view(), IMAGE_BUDGET).unwrap();
    for p in (120..=960).step_by(120) {
        assert_eq!(s.feed(draw(p).view()).unwrap().offset, 120);
    }
    let out = s.finish_complete().unwrap();
    assert_eq!(out.view().height(), 1440);
    for y in 0..1440 {
        assert_eq!(
            &out.view().row(y)[..720],
            &first.view().row(y.min(400))[..720],
            "sidebar at {y}"
        );
        assert_eq!(&out.view().row(y)[720..], &page.view().row(y)[720..]);
    }
}

#[test]
fn repeated_list_uses_unique_name_column_with_a_moving_scrollbar() {
    let mut page = pattern(800, 1440, 71);
    let row = pattern(800, 40, 42);
    for y in (0..1440).step_by(40) {
        page.blit(row.view(), 0, y);
    }
    page.blit(pattern(36, 1440, 82).view(), 257, 0);
    let draw = |p| {
        let mut f = page.view().crop(rect(0, p, W, H)).unwrap();
        f.fill(rect(0, 0, 190, H), DARK);
        f.fill(rect(0, 0, W, 50), DARK);
        f.fill(rect(0, H - 42, W, 42), INK);
        f.fill(rect(790, 60 + p / 4, 6, 100), INK);
        f
    };
    let mut s = Session::begin(Vertical, draw(0).view(), IMAGE_BUDGET).unwrap();
    let mut last = 0;
    for p in [150, 299, 449, 599, 748, 898, 960] {
        assert_eq!(
            s.feed(draw(p).view()).map(|m| m.offset),
            Ok(p - last),
            "{p}"
        );
        last = p;
    }
    let out = s.finish_complete().unwrap();
    assert_eq!(out.view().height(), 1440);
    for y in 50..1398 {
        assert_eq!(
            &out.view().row(y)[1028..1172],
            &page.view().row(y)[1028..1172]
        );
    }
}

#[test]
fn mail_translated_layer_covering_header_cannot_extend_the_page() {
    let page = pattern(800, 1440, 101);
    let draw = |p, bounce| {
        let mut f = Image::new(800, 480).unwrap();
        f.fill(f.view().bounds(), DARK);
        f.blit(
            page.view().subview(rect(0, p, W, 340)).unwrap(),
            0,
            80 - bounce,
        );
        f.fill(rect(0, H - 60, W, 60), INK);
        f
    };
    let mut s = Session::begin(Vertical, draw(0, 0).view(), IMAGE_BUDGET).unwrap();
    for p in (120..=960).step_by(120) {
        assert_eq!(s.feed(draw(p, 0).view()).unwrap().offset, 120);
    }
    for shift in [2, 5, 7, 12, 6, 2, 0, 3, 9, 1, 0] {
        assert_eq!(
            s.feed(draw(960, shift).view()).map(|m| m.offset),
            Ok(0),
            "bounce {shift}"
        );
    }
    let out = s.finish_complete().unwrap();
    assert_eq!(out.view().height(), 1440);
    for y in 0..1300 {
        assert_eq!(out.view().row(y + 80), page.view().row(y));
    }
}

#[test]
fn tall_chrome_and_prompt_do_not_outvote_chat_rows() {
    let page = pattern(800, 1440, 610);
    check(&[0, 120, 240, 360, 480, 600, 720, 840, 960], |p, h| {
        let mut f = page.view().crop(rect(0, p, W, h)).unwrap();
        f.fill(rect(0, 0, W, 145), DARK);
        f.fill(rect(0, h - 105, W, 105), INK);
        f.fill(rect(0, 145, 185, h - 250), DARK);
        f.fill(rect(620, 145, 180, h - 250), INK);
        label(&mut f, 24, 180, "Contents");
        f
    });
}

#[test]
fn stationary_video_and_title_repaint_do_not_hide_first_scroll() {
    let page = pattern(800, 900, 991);
    let draw = |p, seed| {
        let mut f = page.view().crop(rect(0, p, W, H)).unwrap();
        f.fill(rect(0, 0, W, 54), DARK);
        f.fill(rect(12, 10, 64, 19), [seed as u8, 140, 21, 255]);
        f.blit(pattern(270, 130, seed).view(), 494, 70);
        f
    };
    let mut s = Session::begin(Vertical, draw(0, 1).view(), IMAGE_BUDGET).unwrap();
    for i in 2..9 {
        assert_eq!(s.feed(draw(0, i).view()).map(|m| m.offset), Ok(0));
    }
    for p in [105, 210, 315, 420] {
        assert_eq!(s.feed(draw(p, p as u32).view()).map(|m| m.offset), Ok(105));
    }
    assert_eq!(s.finish_complete().unwrap().view().height(), 900);
}

#[test]
fn dithered_terminal_row_prefix_is_not_a_sidebar() {
    let mut page = pattern(800, 1440, 52);
    for y in 0..1440 {
        page.fill(rect(0, y, 80, 1), [30 + (y % 3) as u8, 30, 30, 255]);
    }
    for y in (0..1440).step_by(20) {
        label(&mut page, 8, y + 2, "Item");
    }
    check(&[0, 160, 320, 480, 640, 800, 960], |p, h| {
        let mut f = page.view().crop(rect(0, p, W, h)).unwrap();
        f.fill(rect(0, 0, W, 20), DARK);
        f.fill(rect(0, h - 40, W, 40), DARK);
        label(&mut f, 10, h - 22, "Ask anything");
        f
    });
}

#[test]
fn periodic_fixed_stripes_need_review_instead_of_an_invented_gap() {
    let page = pattern(320, 400, 910);
    let draw = |offset| {
        let mut f = page.view().crop(rect(0, offset, 320, 320)).unwrap();
        for i in 0..20 {
            f.fill(rect(0, 16 * i, 98, 6), DARK);
            f.fill(rect(0, 16 * i + 6, 98, 10), INK);
        }
        f
    };
    let mut s = Session::begin(Vertical, draw(0).view(), IMAGE_BUDGET).unwrap();
    assert_eq!(s.feed(draw(60).view()).unwrap().offset, 60);
    assert_eq!(s.review_flags() & 2, 2);
}

#[test]
fn coalesced_first_wheels_require_a_verified_edge_and_scrollbar() {
    let draw = |p: i32, thumb: i32| {
        let mut f = Image::new(800, 600).unwrap();
        f.fill(rect(0, 0, 800, 600), DARK);
        f.blit(pattern(100, 382, 111).view(), 0, 128);
        f.blit(pattern(104, 382, 117).view(), 696, 128);
        for y in 0..382 {
            let row = (p + y) / 76;
            let color = if row % 2 == 0 {
                INK
            } else {
                [244, 246, 250, 255]
            };
            f.fill(rect(100, 128 + y, 580, 1), color);
        }
        for i in 0..13 {
            let y = 128 + 76 * i + 22 - p;
            if y >= 128 && y + 18 < 510 {
                label(&mut f, 120, y, &format!("Note {i} name {}", i * 3453));
            }
        }
        f.fill(rect(680, 128, 16, 382), [255; 4]);
        f.fill(rect(684, 131 + thumb, 8, 50), [155, 155, 155, 255]);
        label(&mut f, 140, 60, "Page header");
        label(&mut f, 140, 540, "Prompt");
        f
    };
    let seed = draw(0, 0);
    let step = draw(360, 53);
    let mut s = Session::begin(Vertical, seed.view(), IMAGE_BUDGET).unwrap();
    assert_eq!(s.feed(step.view()).map(|m| m.offset), Ok(360));
    let mut s = Session::begin(Vertical, seed.view(), IMAGE_BUDGET).unwrap();
    assert_ne!(s.feed(draw(360, 0).view()).map(|m| m.offset), Ok(360));
    let mut s = Session::begin(Vertical, seed.view(), IMAGE_BUDGET).unwrap();
    let mut altered = draw(360, 53);
    altered.fill(rect(618, 144, 1, 1), DARK);
    assert_ne!(s.feed(altered.view()).map(|m| m.offset), Ok(360));
}

#[test]
fn coalesced_video_step_matches_short_columns_outside_playback() {
    let page = pattern(800, 1200, 779);
    let draw = |p| {
        let mut f = page.view().crop(rect(0, p, W, H)).unwrap();
        f.fill(rect(0, 0, W, 130), DARK);
        label(&mut f, 48, 60, "Video feed");
        f.blit(pattern(530, 170, 120 + p as u32).view(), 270, 130);
        f
    };
    let mut s = Session::begin(Vertical, draw(0).view(), IMAGE_BUDGET).unwrap();
    assert_eq!(s.feed(draw(276).view()).map(|m| m.offset), Ok(276));
    assert_eq!(s.feed(draw(414).view()).map(|m| m.offset), Ok(138));
    let result = s.finish_complete().unwrap();
    assert_eq!(result.view().height(), 894);
    for y in 130..894 {
        assert_eq!(
            &result.view().row(y)[..256 * 4],
            &page.view().row(y)[..256 * 4]
        );
    }
}

fn dense_t3(left: i32, margin: i32) {
    let page = pattern(W as u32, (H + END) as u32, 611);
    let divider = [54, 54, 54, 255];
    let draw = |p, height| {
        let mut f = page.view().crop(rect(0, p, W, height)).unwrap();
        f.fill(rect(0, 0, left, height), DARK);
        if left > 0 {
            for i in 0..12 {
                label(&mut f, 10, 16 + 38 * i, &format!("Thread {i}"));
            }
            f.fill(rect(5, 5, 7, 7), [p as u8, 96, 114, 255]);
        }
        f.fill(rect(left, height - 90, 580 - left, 90), DARK);
        label(&mut f, left + 30, height - 50, "Ask anything...");
        f.fill(rect(580, 0, 220, height), DARK);
        f.fill(rect(580, 0, 1, height), divider);
        for (i, text) in [
            "Local checkout",
            "Open in Finder",
            "+ Add project script",
            "CB-Operations +348 -261",
            "Automations",
            "Business Regi...",
            "Lineage",
            "Previous agents 50 >",
        ]
        .iter()
        .enumerate()
        {
            let y = i as i32 * (H - margin) / 8;
            let bottom = (i as i32 + 1) * (H - margin) / 8;
            for row in y..bottom {
                let inset = (5 - (row - y).min(bottom - row - 1)).max(0);
                for x in [591 + inset, 789 - inset] {
                    f.fill(rect(x, row, 1, 1), divider);
                }
            }
            label(&mut f, 604, y + 20, text);
        }
        f.fill(
            rect(748, 5 * (H - margin) / 8 + 18, 32, 16),
            [244, 123, 38, 255],
        );
        f.fill(rect(764, 5 * (H - margin) / 8 + 20, 12, 12), INK);
        f.fill(rect(778, 35, 1, 1), [p as u8, 76, 155, 255]);
        // A narrow thumb appears after the first successful join.
        if p >= 160 {
            f.fill(rect(794, 150 + p / 5, 6, 22), INK);
        }
        f
    };
    let first = draw(0, H);
    let mut s = Session::begin(Vertical, first.view(), IMAGE_BUDGET).unwrap();
    for p in (80..=END).step_by(80) {
        assert_eq!(s.feed(draw(p, H).view()).unwrap().offset, 80);
        assert_eq!(s.review_flags(), 0, "at {p}");
        // Independently render one copy of each rail and one bottom prompt.
        if matches!(p / 80 + 1, 2 | 4 | 8) {
            check_preview(&s, draw(0, H + p));
        }
    }
    let out = s.finish_complete().unwrap();
    let expected = draw(0, H + END);
    assert_eq!(out.view().bounds(), expected.view().bounds());
    for y in 0..(H + END) as usize {
        if let Some(x) = out
            .view()
            .row(y)
            .iter()
            .zip(expected.view().row(y))
            .position(|(a, b)| a != b)
        {
            panic!("unexpected pixel at ({}, {y})", x / 4);
        }
    }
}

#[test]
fn t3_dense_inspector_with_live_counter_and_late_thumb() {
    dense_t3(0, 0);
}

#[test]
fn t3_three_panes_with_spinner_and_only_bottom_margin() {
    dense_t3(156, 32);
}

#[test]
fn sparse_document_line_moving_through_a_wide_margin_is_preserved() {
    let mut page = pattern(W as u32, (H + END) as u32, 403);
    page.fill(rect(540, 0, 260, H + END), DARK);
    for y in [245, 860] {
        page.fill(rect(540, y, 55, 3), INK);
    }
    check(&[0, 120, 240, 360, 480, 600, 720, 840, 960], |p, h| {
        let mut f = page.view().crop(rect(0, p, W, h)).unwrap();
        label(&mut f, 650, 35, "Inspector");
        f
    });
}

#[test]
fn rounded_prompt_edge_in_a_blank_chat_margin_is_not_a_rail() {
    let mut page = pattern(W as u32, (H + END) as u32, 115);
    page.fill(rect(590, 0, 210, H + END), DARK);
    page.fill(rect(590, 580, 5, 110), INK);
    check(
        &[0, 80, 160, 240, 320, 400, 480, 560, 640, 720, 800, 880, 960],
        |p, h| {
            let mut f = page.view().crop(rect(0, p, W, h)).unwrap();
            f.fill(rect(0, h - 80, 590, 80), [35; 4]);
            for i in 0..5 {
                f.fill(rect(590 + i, h - 80 + i, 1, 80 - 2 * i), [35; 4]);
            }
            label(&mut f, 30, h - 52, "Ask anything...");
            f
        },
    );
}

#[test]
fn moving_browser_scrollbar_is_not_a_fixed_column() {
    let page = pattern(W as u32, (H + END) as u32, 612);
    let draw = |p| {
        let mut f = page.view().crop(rect(0, p, W, H)).unwrap();
        f.fill(rect(0, 0, W, 120), DARK);
        label(&mut f, W - 38, 10, "Tools");
        f.fill(rect(0, 60, W, 1), INK);
        f.fill(rect(W - 15, 120, 15, H - 120), [250; 4]);
        f.fill(rect(W - 15, 120, 1, H - 120), [232; 4]);
        f.fill(rect(W - 11, 124 + p / 6, 8, 70), [193; 4]);
        f
    };
    let mut s = Session::begin(Vertical, draw(0).view(), IMAGE_BUDGET).unwrap();
    for p in [60, 150, 270, 390] {
        s.feed(draw(p).view()).unwrap();
        assert_eq!(s.review_flags(), 0, "at {p}");
    }
}

#[test]
fn live_preview_bounds_and_latency() {
    use std::time::Instant;
    let page = pattern(1920, 5400, 147);
    let frame = |p| page.view().subview(rect(0, p, 1920, 1080)).unwrap();
    let mut session = Session::begin(Vertical, frame(0), IMAGE_BUDGET).unwrap();
    for i in 1..=8 {
        assert_eq!(session.feed(frame(i * 540)).unwrap().offset, 540);
    }
    for limit in [1, 0, 408, u32::MAX] {
        let image = session.preview(limit).unwrap();
        let v = image.view();
        assert!(v.width() <= if limit == 0 { 408 } else { limit as usize });
        assert!(v.width() * v.height() * 4 <= 1536 * 1024);
    }
    let mut times = [0; 31];
    for time in &mut times {
        let start = Instant::now();
        std::hint::black_box(session.preview(408).unwrap());
        *time = start.elapsed().as_micros();
    }
    times.sort_unstable();
    eprintln!(
        "1920x5400 preview: median {} us, p95 {} us, {} bytes",
        times[15],
        times[29],
        session.preview(408).unwrap().into_bytes().len()
    );
    if !cfg!(debug_assertions) {
        assert!(times[15] < 2000, "median {} us", times[15]);
    }
}

#[test]
fn upward_chat_repaint_and_narrow_moving_thumb_beside_inspector() {
    let page = pattern(W as u32, (H + END) as u32, 634);
    let draw = |pos, height, thumb| {
        let mut frame = page.view().crop(rect(0, pos, W, height)).unwrap();
        frame.fill(rect(0, 0, 160, height), DARK);
        frame.fill(rect(160, height - 80, 400, 80), DARK);
        label(&mut frame, 190, height - 48, "Ask anything...");
        frame.fill(rect(560, 0, 240, height), DARK);
        frame.fill(rect(578, 8, 204, 270), [21, 21, 21, 255]);
        for (i, text) in ["Automations", "Lineage", "Previous agents"]
            .iter()
            .enumerate()
        {
            label(&mut frame, 594, 35 + i as i32 * 72, text);
            label(&mut frame, 12, 50 + i as i32 * 50, "Earlier thread");
        }
        if thumb {
            frame.fill(
                rect(787, 120 + pos / 4, 6, 68 + pos / 120 % 2),
                [92, 92, 92, 255],
            );
        }
        frame
    };
    let mut s = Session::begin(Vertical, draw(END, H, true).view(), IMAGE_BUDGET).unwrap();
    for step in 1..=8 {
        let p = END - step * 120;
        let mut frame = draw(p, H, true);
        assert_eq!(s.feed(frame.view()).unwrap().offset, -120);
        // The jump control arrives after the compositor presents the scroll.
        frame.fill(rect(244, 332, 122, 24), DARK);
        label(&mut frame, 258, 337, "Scroll down");
        assert_eq!(s.feed(frame.view()).unwrap().offset, 0);
        if matches!(step + 1, 2 | 4 | 8) {
            check_preview(&s, draw(p, H + step * 120, false));
        }
    }
    assert_eq!(s.review_flags(), 0);
    assert_eq!(s.finish_complete().unwrap(), draw(0, H + END, false));
}

#[test]
fn video_pan_at_the_growing_edge_is_not_a_document_step() {
    let page = pattern(800, 900, 42);
    let movie = pattern(220, 200, 96);
    let draw = |pos, pan| {
        let mut f = page.view().crop(rect(0, pos, W, H)).unwrap();
        f.fill(rect(570, 0, 230, H), DARK);
        f.blit(
            movie.view().subview(rect(0, pan, 220, 155)).unwrap(),
            580,
            325,
        );
        f
    };
    let mut s = Session::begin(Vertical, draw(0, 0).view(), IMAGE_BUDGET).unwrap();
    for (pos, pan, delta) in [(90, 0, 90), (225, 0, 135), (225, 4, 0), (229, 4, 4)] {
        assert_eq!(s.feed(draw(pos, pan).view()).map(|m| m.offset), Ok(delta));
    }
    assert_eq!(s.finish_complete().unwrap().view().height(), 709);
}
