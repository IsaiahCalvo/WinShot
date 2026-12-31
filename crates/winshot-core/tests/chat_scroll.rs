//! Compare every BGRA byte with a document rendered independently at full height.
#[allow(dead_code)]
mod common;
use common::{pattern, rect};
use winshot_core::{
    pixels::{IMAGE_BUDGET, Image},
    scroll::{Axis, Session},
};

const W: i32 = 800;
const H: i32 = 500;
const END: i32 = 900;
const INK: [u8; 4] = [25, 36, 52, 255];

#[derive(Default)]
struct Chat {
    left: i32,
    right: i32,
    composer: i32,
    floating: bool,
    blink: bool,
    flat: bool,
    blank_end: bool,
}

impl Chat {
    fn draw(&self, page: &Image, pos: i32, height: i32, blink: bool) -> Image {
        let mut f = page.view().crop(rect(0, pos, W, height)).unwrap();
        let width = W - self.left - self.right;
        f.fill(rect(self.left, 0, width, 48), INK);
        f.fill(rect(self.left + 24, 15, 135, 16), [224, 225, 230, 255]);
        for (x, w) in [(0, self.left), (W - self.right, self.right)] {
            if w == 0 {
                continue;
            }
            f.fill(rect(x, 0, w, height), [43, 47, 57, 255]);
            for y in (24..H - 24).step_by(32) {
                f.fill(rect(x + 12, y, w - 24 - y % 32, 13), [123, 135, 145, 255]);
            }
        }
        let margin = if self.floating { width / 5 } else { 0 };
        let x = self.left + margin;
        let y = height - self.composer;
        let w = width - 2 * margin;
        if self.floating {
            // Translucent fade. Unlike the card, every pixel underneath still moves.
            for i in 0..40 {
                for col in x..x + w {
                    let mut p = f.view().pixel(col as usize, (y - 40 + i) as usize);
                    for c in &mut p[..3] {
                        *c = (*c as i32 * (240 - i) / 240) as u8;
                    }
                    f.set(col as usize, (y - 40 + i) as usize, p);
                }
            }
        }
        let h = self.composer - if self.floating { 16 } else { 0 };
        for i in 0..h {
            let d = (18 - i.min(h - 1 - i)).max(0);
            let inset = if self.floating {
                18 - ((324 - d * d) as f64).sqrt() as i32
            } else {
                0
            };
            f.fill(
                rect(x + inset, y + i, w - 2 * inset, 1),
                [220, 230, 240, 255],
            );
        }
        f.fill(rect(x + 24, y + 22, 118, 16), INK);
        f.fill(rect(x + w - 58, y + h - 41, 36, 22), [77, 112, 210, 255]);
        if blink {
            f.fill(rect(x + 150, y + 19, 2, 22), INK);
            f.fill(rect(x + w - 83, y + h - 36, 9, 9), [101, 176, 42, 255]);
        }
        f
    }

    fn check(&self, steps: &[i32]) {
        let mut page = pattern(W as u32, (H + END) as u32, 913);
        if self.flat {
            page.fill(page.view().bounds(), [255; 4]);
        }
        // Alternating bubbles, variable text lengths and open gutters.
        for i in 0..26 {
            let x = self.left + 18 + i % 2 * 80;
            page.fill(
                rect(x, i * 53, W - self.left - self.right - 120, 41),
                [233, 239, 246, 255],
            );
            for j in 0..24 {
                let h = 5 + (i * 13 + j * 9 + i * j) % 19;
                page.fill(rect(x + 10 + j * 11, i * 53 + 30 - h, 6, h), INK);
            }
        }
        if self.blank_end {
            page.fill(rect(0, H + END - 190, W, 190), [255; 4]);
        }
        let first = self.draw(&page, steps[0], H, false);
        let mut session = Session::begin(Axis::Vertical, first.view(), IMAGE_BUDGET).unwrap();
        for (i, p) in steps.windows(2).enumerate() {
            let frame = self.draw(&page, p[1], H, self.blink && i % 2 == 0 && p[1] != END);
            assert_eq!(
                session.feed(frame.view()).map(|m| m.offset),
                Ok(p[1] - p[0]),
                "{p:?}"
            );
        }
        assert_eq!(session.review_flags(), 0);
        verify(
            session.finish_complete().unwrap(),
            self.draw(&page, 0, H + END, false),
        );
    }
}

fn verify(got: Image, want: Image) {
    assert_eq!(got.view().bounds(), want.view().bounds());
    for y in 0..want.view().height() {
        if let Some(i) = got
            .view()
            .row(y)
            .iter()
            .zip(want.view().row(y))
            .position(|(a, b)| a != b)
        {
            panic!("first wrong pixel at {},{y}", i / 4);
        }
    }
}

const DOWN: &[i32] = &[0, 109, 228, 330, 431, 541, 660, 779, END];

#[test]
fn tall_chat_with_blink_and_badge() {
    Chat {
        composer: 190,
        blink: true,
        ..Chat::default()
    }
    .check(DOWN);
}
#[test]
fn floating_card_with_moving_gutters_and_fade() {
    Chat {
        composer: 194,
        floating: true,
        blink: true,
        ..Chat::default()
    }
    .check(DOWN);
}
#[test]
fn ide_with_threads_and_inspector() {
    Chat {
        left: 224,
        right: 112,
        composer: 220,
        blink: true,
        ..Chat::default()
    }
    .check(DOWN);
}
#[test]
fn messages_bottom_up() {
    Chat {
        left: 224,
        composer: 96,
        ..Chat::default()
    }
    .check(&[900, 760, 600, 470, 320, 160, 0]);
}
#[test]
fn mail_reply_bar_and_bounce() {
    Chat {
        composer: 78,
        ..Chat::default()
    }
    .check(&[0, 256, 510, 775, 900, 883, 893, 900]);
}
#[test]
fn fast_reversal_and_relocation() {
    Chat {
        composer: 190,
        blink: true,
        ..Chat::default()
    }
    .check(&[0, 213, 415, 328, 80, 440, 630, 801, 740, 900]);
}
#[test]
fn floating_card_reverse_and_resume() {
    Chat {
        composer: 210,
        floating: true,
        ..Chat::default()
    }
    .check(&[450, 300, 180, 60, 0, 365, 510, 650, 780, 900]);
}
#[test]
fn diff_viewer_gutter_and_file_header_both_axes() {
    for axis in [Axis::Vertical, Axis::Horizontal] {
        let r = |x, y, w, h| {
            if axis == Axis::Vertical {
                rect(x, y, w, h)
            } else {
                rect(y, x, h, w)
            }
        };
        let mut page = pattern(1000, 1000, 776);
        for i in 0..48 {
            page.fill(r(4, i * 20, 20 + i % 19, 12), INK);
        }
        let mut want = page.view().crop(r(0, 0, 500, 1000)).unwrap();
        want.fill(r(0, 0, 500, 54), INK);
        let frame = |p| {
            let mut f = page.view().crop(r(0, p, 500, 500)).unwrap();
            f.fill(r(0, 0, 500, 54), INK);
            f
        };
        let mut session = Session::begin(axis, frame(0).view(), IMAGE_BUDGET).unwrap();
        for i in 1..=5 {
            assert_eq!(session.feed(frame(i * 100).view()).unwrap().offset, 100);
        }
        verify(session.finish_complete().unwrap(), want);
    }
}

#[test]
fn floating_with_thread_list_and_white_gutters() {
    Chat {
        left: 224,
        composer: 196,
        floating: true,
        blink: true,
        flat: true,
        ..Chat::default()
    }
    .check(DOWN);
}

#[test]
fn forty_five_percent_composer_and_sparse_background() {
    Chat {
        composer: 225,
        blink: true,
        flat: true,
        ..Chat::default()
    }
    .check(DOWN);
}

#[test]
fn floating_with_white_gutters() {
    Chat {
        composer: 191,
        floating: true,
        blink: true,
        flat: true,
        ..Chat::default()
    }
    .check(DOWN);
}

#[test]
fn caret_and_badge_at_rest_before_and_after_motion() {
    let chat = Chat {
        composer: 190,
        floating: true,
        ..Chat::default()
    };
    let page = pattern(W as u32, (H + END) as u32, 733);
    let first = chat.draw(&page, 0, H, false);
    let mut session = Session::begin(Axis::Vertical, first.view(), IMAGE_BUDGET).unwrap();
    let mut previous = 0;
    for pos in [0, 90, 210, 340, 470, 610, 735, 825, 900] {
        for blink in [false, true, false] {
            let frame = chat.draw(&page, pos, H, blink);
            assert_eq!(
                session.feed(frame.view()).map(|m| m.offset),
                Ok(pos - previous),
                "{pos}, blink={blink}"
            );
            previous = pos;
        }
    }
    verify(
        session.finish_complete().unwrap(),
        chat.draw(&page, 0, H + END, false),
    );
}

#[test]
fn blank_lines_between_paragraphs_move_with_the_document() {
    let mut page = pattern(640, 1200, 135);
    for y in [64, 380, 825] {
        page.fill(rect(0, y, 640, 160), [255; 4]);
    }
    let frame = |p| page.view().crop(rect(0, p, 640, 500)).unwrap();
    let mut session = Session::begin(Axis::Vertical, frame(0).view(), IMAGE_BUDGET).unwrap();
    for p in (70..=700).step_by(70) {
        assert_eq!(session.feed(frame(p).view()).unwrap().offset, 70);
    }
    verify(session.finish_complete().unwrap(), page);
}

#[test]
fn disappearing_gutters_on_short_final_step_keep_the_outgoing_card_out_of_the_seam() {
    Chat {
        composer: 160,
        floating: true,
        flat: true,
        blank_end: true,
        ..Chat::default()
    }
    .check(&[0, 62, 155, 275, 395, 515, 635, 755, 815, 900]);
}
