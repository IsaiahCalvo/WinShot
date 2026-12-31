use winshot_core::{
    Error,
    geometry::Rect,
    pixels::Image,
    scroll::{Axis, Session},
};

const WIDTH: usize = 960;
const HEIGHT: usize = 1400;
const END: usize = 5200 - HEIGHT;

// Two backing pixels per point. The outside 64% of the message is empty.
fn mail() -> Image {
    let mut image = Image::new(WIDTH as u32, (HEIGHT + END) as u32).unwrap();
    let paper = [248, 250, 252, 255];
    let ink = [53, 56, 44, 255];
    let green = [55, 78, 14, 255];
    let mut block = |x, y, width, height, color| {
        image.fill(
            Rect {
                x,
                y,
                width,
                height,
            },
            color,
        )
    };
    block(0, 0, 960, 5200, paper);
    block(300, 240, 360, 4410, [232, 242, 246, 255]);
    block(310, 240, 340, 320, green);
    block(310, 560, 340, 3600, paper);
    block(324, 1430, 312, 900, [214, 232, 238, 255]);
    block(346, 2130, 228, 86, green);
    block(310, 4110, 340, 520, green);
    block(320, 4780, 142, 74, ink);
    block(484, 4780, 158, 74, ink);
    // Irregular glyph stems and line endings, with regular paragraph gaps.
    for (start, count, light) in [
        (46, 3, false),
        (310, 2, true),
        (706, 12, false),
        (1500, 10, false),
        (2160, 1, true),
        (2500, 14, false),
        (3480, 8, false),
        (4200, 6, true),
        (4802, 1, true),
    ] {
        for line in 0..count {
            let y = start + line * 54;
            let mut x = 346;
            for i in 0..(13 + (y * 19) % 10) {
                let h = 12 + (y * 73 + i * 37) % 15;
                block(x, y + 26 - h, 4 + i % 4, h, if light { paper } else { ink });
                x += 11 + (i * y) % 4;
            }
        }
    }
    image
}

#[test]
fn retina_mail_lost_overlap_relocation_and_fifteen_bottom_bounces() {
    let page = mail();
    let frame = |offset: usize, seed: usize| {
        let mut frame = page
            .view()
            .crop(Rect {
                x: 0,
                y: offset as i32,
                width: WIDTH as i32,
                height: HEIGHT as i32,
            })
            .unwrap();
        for (i, p) in frame.as_bytes_mut().chunks_exact_mut(4).enumerate() {
            let noise = ((i ^ seed.wrapping_mul(71)) % 5) as i16 - 2;
            for c in &mut p[..3] {
                *c = (i16::from(*c) + noise) as u8;
            }
        }
        frame
    };
    let mut session = Session::begin(Axis::Vertical, frame(0, 0).view(), 32 << 20).unwrap();
    assert_eq!(session.feed(frame(510, 1).view()).unwrap().offset, 510);
    assert_eq!(session.feed(frame(END, 2).view()), Err(Error::Ambiguous));
    let mut previous = 510;
    let steps = [170, 940, 1590, 2210, 2860, 3520, END, 210, END];
    for (i, pos) in steps
        .into_iter()
        .chain((0..15).flat_map(|i| [END - 32 - i, END]))
        .enumerate()
    {
        assert_eq!(
            session.feed(frame(pos, i + 3).view()).map(|m| m.offset),
            Ok(pos as i32 - previous as i32),
            "position {pos}"
        );
        previous = pos;
    }
    let result = session.finish_complete().unwrap();
    assert_eq!(result.view().bounds(), page.view().bounds());
    // Compare every row, including the two reply buttons and trailing whitespace.
    for y in 0..(HEIGHT + END) {
        assert!(
            page.view()
                .row(y)
                .iter()
                .zip(result.view().row(y))
                .all(|(a, b)| a.abs_diff(*b) <= 2),
            "wrong row {y}"
        );
    }
}

#[test]
fn blank_margins_and_repeated_dividers_do_not_prove_motion() {
    for period in [0, 37, 125] {
        let frame = |offset| {
            let mut frame = Image::new(960, 500).unwrap();
            frame.fill(frame.view().bounds(), [244, 246, 248, 255]);
            if period > 0 {
                for y in (offset..500).step_by(period) {
                    frame.fill(
                        Rect {
                            x: 300,
                            y,
                            width: 360,
                            height: 2,
                        },
                        [118, 116, 124, 255],
                    );
                }
            }
            frame.fill(
                Rect {
                    x: 0,
                    y: offset,
                    width: 24,
                    height: 35,
                },
                [0, 0, 0, 255],
            );
            frame
        };
        let mut session = Session::begin(Axis::Vertical, frame(5).view(), 16 << 20).unwrap();
        assert_eq!(session.feed(frame(3).view()), Err(Error::Ambiguous));
        assert_eq!(session.finish().unwrap(), frame(5));
    }
}

#[test]
fn sticky_footer_appearing_mid_scroll_does_not_get_sliced_into_the_page() {
    let page = mail();
    let frame = |position: i32, footer: i32| {
        let mut view = page
            .view()
            .crop(Rect {
                x: 0,
                y: position,
                width: 960,
                height: 1400,
            })
            .unwrap();
        if footer > 0 {
            view.fill(
                Rect {
                    x: 0,
                    y: 1400 - footer,
                    width: 960,
                    height: footer,
                },
                [32, 60, 220, 255],
            );
            view.fill(
                Rect {
                    x: 20,
                    y: 1405 - footer,
                    width: 120,
                    height: 12,
                },
                [100, 220, 255, 255],
            );
        }
        view
    };
    let mut session = Session::begin(Axis::Vertical, frame(0, 0).view(), 32 << 20).unwrap();
    for (offset, footer) in [(360, 0), (630, 88), (940, 88), (1020, 88), (630, 88)] {
        session.feed(frame(offset, footer).view()).unwrap();
    }
    let actual = session.finish_complete().unwrap();
    assert_eq!(actual.view().height(), 2420);
    for row in 0..2332 {
        assert_eq!(actual.view().row(row), page.view().row(row), "row {row}");
    }
    assert_eq!(actual.view().pixel(0, 2419), [32, 60, 220, 255]);
}
