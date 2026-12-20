use flate2::{Compression, write::ZlibEncoder};
use std::io::Write;
use std::{env, fs, path::PathBuf};

fn main() {
    let output = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    for name in ["single", "sjis", "big5", "gb", "kr"] {
        let path = format!("src/qr/matrix/{name}.bin");
        println!("cargo:rerun-if-changed={path}");
        let original = fs::read(path).unwrap();
        let words = original.len() / 2;
        let mut deltas = vec![0; original.len()];
        let mut previous = 0u16;
        for (i, pair) in original.chunks_exact(2).enumerate() {
            let word = u16::from_le_bytes([pair[0], pair[1]]);
            let [low, high] = word.wrapping_sub(previous).to_le_bytes();
            deltas[i] = low;
            deltas[i + words] = high;
            previous = word;
        }
        let mut encoder = ZlibEncoder::new(Vec::new(), Compression::best());
        encoder.write_all(&deltas).unwrap();
        fs::write(output.join(format!("{name}.z")), encoder.finish().unwrap()).unwrap();
    }
}
