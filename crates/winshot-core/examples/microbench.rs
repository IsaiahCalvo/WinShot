use std::{hint::black_box, path::PathBuf, time::Instant};
use winshot_core::{
    document::Project,
    geometry::Rect,
    pixels::{self, GifEncoder, Image},
    qr,
    scroll::{Axis, Session},
};

#[path = "../tests/common/mod.rs"]
mod common;
use common::{pattern, qr_symbol, rect};

fn measure(name: &str, iterations: usize, mut run: impl FnMut()) {
    run();
    let mut samples = Vec::with_capacity(iterations);
    for _ in 0..iterations {
        let start = Instant::now();
        run();
        samples.push(start.elapsed().as_secs_f64() * 1000.0);
    }
    samples.sort_by(f64::total_cmp);
    println!(
        "{name}: n={iterations} median={:.3} ms min={:.3} ms max={:.3} ms",
        samples[iterations / 2],
        samples[0],
        samples[iterations - 1]
    );
}

// Each sample starts with the same source. Time only the call and keep the
// copy alive until after the clock stops.
fn measure_kernel(name: &str, iterations: usize, input: &Image, mut run: impl FnMut(&mut Image)) {
    let mut copy = input.clone();
    run(&mut copy);
    let mut samples = Vec::with_capacity(iterations);
    for _ in 0..iterations {
        let mut copy = input.clone();
        let start = Instant::now();
        run(&mut copy);
        samples.push(start.elapsed().as_secs_f64() * 1000.0);
        black_box(copy);
    }
    samples.sort_by(f64::total_cmp);
    println!(
        "{name}: n={iterations} median={:.3} ms min={:.3} ms max={:.3} ms",
        samples[iterations / 2],
        samples[0],
        samples[iterations - 1]
    );
}

fn main() {
    let mut ui = Image::new(3840, 2160).unwrap();
    for k in 0..48 {
        let k = u32::try_from(k).unwrap();
        let r = rect(
            ((k * 1249) % 3700) as i32,
            ((k * 977) % 2100) as i32,
            180 + (k % 130) as i32,
            42 + (k % 180) as i32,
        );
        ui.fill(
            r,
            [
                ((k * 19) % 256) as u8,
                ((k * 17) % 256) as u8,
                ((k * 71) % 256) as u8,
                255,
            ],
        );
    }
    let all: Rect = ui.view().bounds();
    measure("4K source clone (allocation and drop included)", 11, || {
        black_box(ui.clone());
    });
    measure_kernel("4K radius-12 three-pass blur (in place)", 9, &ui, |image| {
        image.gaussian_blur(all, 12).unwrap();
    });
    measure_kernel("4K seeded mosaic (in place)", 11, &ui, |image| {
        image.pixelate(all, 14, Some(42)).unwrap();
    });
    measure("4K radius-12 three-pass blur (clone included)", 9, || {
        let mut copy = ui.clone();
        copy.gaussian_blur(all, 12).unwrap();
        black_box(copy);
    });
    measure("4K seeded mosaic (clone included)", 11, || {
        let mut copy = ui.clone();
        copy.pixelate(all, 14, Some(42)).unwrap();
        black_box(copy);
    });
    let page = pattern(960, 1120, 91);
    let first = page.view().crop(rect(0, 0, 960, 720)).unwrap();
    let next = page.view().crop(rect(0, 360, 960, 720)).unwrap();
    measure(
        "960x720 scroll (360 px shift, begin/feed/finish)",
        13,
        || {
            let mut session =
                Session::begin(Axis::Vertical, first.view(), 64 * 1024 * 1024).unwrap();
            session.feed(next.view()).unwrap();
            black_box(session.finish().unwrap());
        },
    );
    let symbol = qr_symbol(7, 3, 8, false);
    measure("424x424 QR version 7, fast", 31, || {
        black_box(qr::decode_fast(symbol.view()).unwrap());
    });
    let project = Project::load(include_bytes!("../tests/fixtures/v1-project.winshot")).unwrap();
    measure(
        "project load/save (8x7 source, three marks, one image)",
        31,
        || {
            black_box(Project::load(&project.save().unwrap()).unwrap());
        },
    );
    let mut realistic_project = project.clone();
    realistic_project.source = std::sync::Arc::new(ui.view().crop(rect(0, 0, 1920, 1080)).unwrap());
    measure(
        "project load/save (1920x1080 source, three marks, one image)",
        11,
        || {
            black_box(Project::load(&realistic_project.save().unwrap()).unwrap());
        },
    );
    let saved = realistic_project.save().unwrap();
    measure("1080p project save", 11, || {
        black_box(realistic_project.save().unwrap());
    });
    measure("1080p project reload", 11, || {
        black_box(Project::load(&saved).unwrap());
    });
    measure("4K screenshot-like lossless WebP encode", 11, || {
        black_box(pixels::encode_webp(ui.view()).unwrap());
    });

    if let Some(path) = std::env::args_os().nth(1) {
        let path = PathBuf::from(path);
        std::fs::create_dir_all(&path).unwrap();
        let raw = pattern(130, 134, 100);
        std::fs::write(path.join("webp.bgra"), raw.clone().into_bytes()).unwrap();
        std::fs::write(
            path.join("test.webp"),
            pixels::encode_webp(raw.view()).unwrap(),
        )
        .unwrap();
        let mut encoder = GifEncoder::new(130, 134, Some(3)).unwrap();
        encoder.frame(raw.view(), 7).unwrap();
        encoder.frame(pattern(130, 134, 61).view(), 11).unwrap();
        std::fs::write(path.join("test.gif"), encoder.finish()).unwrap();
        std::fs::write(path.join("test.winshot"), project.save().unwrap()).unwrap();
    }
}
