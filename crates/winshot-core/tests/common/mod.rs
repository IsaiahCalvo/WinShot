use winshot_core::{geometry::Rect, pixels::Image};

pub fn pattern(w: u32, h: u32, seed: u32) -> Image {
    let mut state = seed;
    let pixels = (0..w * h)
        .flat_map(|_| {
            state ^= state << 13;
            state ^= state >> 17;
            state ^= state << 5;
            let [r, g, b, _] = state.to_le_bytes();
            [r, g, b, 255]
        })
        .collect();
    Image::from_bgra(w, h, pixels).unwrap()
}

pub fn qr_symbol(version: usize, level: usize, scale: usize, inverted: bool) -> Image {
    let n = version * 4 + 17;
    let preceding: usize = (1..version)
        .map(|v: usize| (v * 4 + 17).pow(2).div_ceil(8) * 4)
        .sum();
    let offset = preceding + level * (n * n).div_ceil(8);
    let fixture = include_bytes!("../fixtures/qr-symbols.bin");
    let side = (n + 8) * scale;
    let mut image = Image::new(side as u32, side as u32).unwrap();
    for y in 0..side {
        for x in 0..side {
            let ix = x / scale;
            let iy = y / scale;
            let dark = if (4..n + 4).contains(&ix) && (4..n + 4).contains(&iy) {
                let i = (iy - 4) * n + ix - 4;
                (fixture[offset + i / 8] >> (i % 8)) & 1 == 1
            } else {
                false
            };
            let c = if dark ^ inverted { 0 } else { 255 };
            image.set(x, y, [c, c, c, 255]);
        }
    }
    image
}

pub fn rect(x: i32, y: i32, width: i32, height: i32) -> Rect {
    Rect {
        x,
        y,
        width,
        height,
    }
}
