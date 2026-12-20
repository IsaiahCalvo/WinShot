/// Resample straight-alpha BGRA pixels using premultiplied bilinear weights.
pub fn resize_bilinear(
    source: &[u8],
    [width, height, stride]: [usize; 3],
    target: &mut [u8],
    [out_width, out_height]: [usize; 2],
) {
    let coord = |i: usize, length: usize, dest: usize| {
        let x = ((i as f64 + 0.5) * length as f64 / dest as f64 - 0.5)
            .clamp(0.0, (length - 1) as f64);
        (x as usize, (x as usize + 1).min(length - 1), x.fract())
    };
    // Keep coefficient storage bounded for extremely wide, short images.
    let columns: Vec<_> = (0..out_width.min(65_536))
        .map(|x| coord(x, width, out_width))
        .collect();
    let row = |y| source[y * stride..][..width * 4].as_chunks::<4>().0;
    for (y, output) in target.chunks_exact_mut(out_width * 4).enumerate() {
        let (y0, y1, fy) = coord(y, height, out_height);
        let (row0, row1) = (row(y0), row(y1));
        let coordinates = columns
            .iter()
            .copied()
            .chain((columns.len()..out_width).map(|x| coord(x, width, out_width)));
        for (out, (x0, x1, fx)) in output.as_chunks_mut::<4>().0.iter_mut().zip(coordinates) {
            let [a, b, c, d] = [row0[x0], row0[x1], row1[x0], row1[x1]];
            if a == b && a == c && a == d {
                *out = if a[3] == 0 { [0; 4] } else { a };
                continue;
            }
            let [wa, wb, wc, wd] = [
                (1.0 - fx) * (1.0 - fy),
                fx * (1.0 - fy),
                (1.0 - fx) * fy,
                fx * fy,
            ];
            let [aa, ab, ac, ad] = [a[3], b[3], c[3], d[3]].map(f64::from);
            let alpha = aa * wa + ab * wb + ac * wc + ad * wd;
            let channel = |i: usize| {
                ((f64::from(a[i]) * aa * wa
                    + f64::from(b[i]) * ab * wb
                    + f64::from(c[i]) * ac * wc
                    + f64::from(d[i]) * ad * wd)
                    / alpha)
                    .round() as u8
            };
            *out = if alpha > 0.0 {
                [channel(0), channel(1), channel(2), alpha.round() as u8]
            } else {
                [0; 4]
            };
        }
    }
}
