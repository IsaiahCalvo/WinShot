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

fn check(steps: &[i32], draw: impl Fn(i32, i32) -> Image) {
    let first = draw(steps[0], H);
    let mut s = Session::begin(Vertical, first.view(), IMAGE_BUDGET).unwrap();
    for pair in steps.windows(2) {
        assert_eq!(
            s.feed(draw(pair[1], H).view()).map(|m| m.offset),
            Ok(pair[1] - pair[0]),
            "{pair:?}"
        );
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
