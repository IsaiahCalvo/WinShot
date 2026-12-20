mod blur;
mod png;

pub use blur::blur;
pub use png::{read_project_png, swap_red_blue_in_place, write_png};

#[inline(never)]
pub fn run_stripes(target: &mut [u8], stripe: usize, run: &(dyn Fn(&mut [u8], usize) + Sync)) {
    if target.len() <= stripe {
        run(target, 0);
        return;
    }
    std::thread::scope(|scope| {
        let (first, rest) = target.split_at_mut(stripe);
        for (index, part) in rest.chunks_mut(stripe).enumerate() {
            scope.spawn(move || run(part, index + 1));
        }
        run(first, 0);
    });
}
