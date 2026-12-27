use super::*;

#[test]
fn abi_round_trip_outputs_points_topology_opacity_and_counts() {
    unsafe {
        let plan = winshot_morph_plan_create(c"M0 0H2".as_ptr(), c"M2 0H4 M5 5h2v2z".as_ptr(), 3);
        assert!(!plan.is_null());
        assert_eq!(winshot_morph_plan_stroke_count(plan), 2);
        let (mut xy, mut counts, mut closed, mut alpha) = ([99.0; 14], [99; 3], [99; 3], [99.0; 3]);
        assert_eq!(
            winshot_morph_plan_eval(
                plan,
                0.5,
                xy.as_mut_ptr(),
                xy.len(),
                counts.as_mut_ptr(),
                closed.as_mut_ptr(),
                alpha.as_mut_ptr(),
                counts.len()
            ),
            0
        );
        assert_eq!(&xy[..6], &[1.0, 0.0, 2.0, 0.0, 3.0, 0.0]);
        assert_eq!(&xy[6..8], &xy[10..12]);
        assert_eq!(&xy[12..], &[99.0, 99.0]);
        assert_eq!(counts, [3, 3, 99]);
        assert_eq!(closed, [0, 1, 99]);
        assert_eq!(alpha, [1.0, 0.5, 99.0]);
        winshot_morph_plan_destroy(plan);
    }
}

#[test]
fn abi_rejects_null_short_unaligned_overflow_and_non_finite_inputs() {
    unsafe {
        let empty = c"".as_ptr();
        let path = c"M0 0H2".as_ptr();
        assert!(winshot_morph_plan_create(ptr::null(), path, 0).is_null());
        assert!(winshot_morph_plan_create(path, c"\xff".as_ptr(), 0).is_null());
        assert!(winshot_morph_plan_create(path, empty, u32::MAX).is_null());
        assert_eq!(winshot_morph_plan_stroke_count(ptr::null()), 0);
        winshot_morph_plan_destroy(ptr::null_mut());
        let plan = winshot_morph_plan_create(empty, path, 0);
        let (mut xy, mut counts, mut closed, mut alpha) = ([99.0_f32; 48], [99], [99], [99.0]);
        let points = xy.as_mut_ptr();
        let count_ptr = counts.as_mut_ptr();
        let closed_ptr = closed.as_mut_ptr();
        let alpha_ptr = alpha.as_mut_ptr();
        let unaligned = points.cast::<u8>().add(1).cast();
        for (plan, progress, points, cap, stroke_cap, counts) in [
            (ptr::null(), 0.5, points, 48, 1, count_ptr),
            (plan.cast_const(), f32::NAN, points, 48, 1, count_ptr),
            (plan.cast_const(), 0.5, ptr::null_mut(), 48, 1, count_ptr),
            (plan.cast_const(), 0.5, unaligned, 48, 1, count_ptr),
            (plan.cast_const(), 0.5, points, 47, 1, count_ptr),
            (plan.cast_const(), 0.5, points, usize::MAX, 1, count_ptr),
            (plan.cast_const(), 0.5, points, 48, 0, count_ptr),
            (plan.cast_const(), 0.5, points, 48, usize::MAX, count_ptr),
            (plan.cast_const(), 0.5, points, 48, 1, ptr::null_mut()),
        ] {
            assert_eq!(
                winshot_morph_plan_eval(
                    plan, progress, points, cap, counts, closed_ptr, alpha_ptr, stroke_cap,
                ),
                1
            );
        }
        assert_eq!(xy, [99.0; 48]);
        assert_eq!(counts, [99]);
        assert_eq!(closed, [99]);
        assert_eq!(alpha, [99.0]);
        winshot_morph_plan_destroy(plan);
        let blank = winshot_morph_plan_create(empty, empty, 0);
        assert!(!blank.is_null());
        assert_eq!(
            winshot_morph_plan_eval(
                blank,
                1.0,
                ptr::null_mut(),
                0,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
                0
            ),
            0
        );
        winshot_morph_plan_destroy(blank);
    }
}

#[test]
fn abi_spring_settles_and_preserves_state_on_error() {
    unsafe {
        let (mut pos, mut vel) = (0.0_f32, 0.0_f32);
        assert_eq!(
            winshot_morph_spring_step(ptr::null_mut(), &mut vel, 1.0, 0.01, 380.0, 28.0),
            -1
        );
        let same = &raw mut pos;
        assert_eq!(
            winshot_morph_spring_step(same, same, 1.0, 0.01, 380.0, 28.0),
            -1
        );
        assert_eq!(
            winshot_morph_spring_step(&mut pos, &mut vel, f32::INFINITY, 0.01, 380.0, 28.0),
            -1
        );
        assert_eq!((pos, vel), (0.0, 0.0));
        assert_eq!(
            winshot_morph_spring_step(&mut pos, &mut vel, 1.0, 1.0 / 60.0, 380.0, 28.0),
            0
        );
        let mut settled = 0;
        for _ in 0..120 {
            settled = winshot_morph_spring_step(&mut pos, &mut vel, 1.0, 1.0 / 60.0, 380.0, 28.0);
            if settled == 1 {
                break;
            }
        }
        assert_eq!((pos, vel, settled), (1.0, 0.0, 1));
    }
}

#[test]
fn abi_stateful_retarget_and_reduced_motion() {
    unsafe {
        let from = c"M0 0H2".as_ptr();
        let to = c"M4 0H6".as_ptr();
        let anim = winshot_morph_animation_create(from, to, 2, 0);
        assert!(!anim.is_null());
        assert_eq!(winshot_morph_animation_stroke_count(anim), 1);
        assert_eq!(winshot_morph_animation_step(anim, 0.04), 0);
        let frame = |anim| {
            let (mut xy, mut n, mut closed, mut alpha) = ([0.0; 8], [0; 2], [0; 2], [0.0; 2]);
            assert_eq!(
                winshot_morph_animation_eval(
                    anim,
                    xy.as_mut_ptr(),
                    xy.len(),
                    n.as_mut_ptr(),
                    closed.as_mut_ptr(),
                    alpha.as_mut_ptr(),
                    n.len()
                ),
                0
            );
            (xy, alpha)
        };
        let (before, _) = frame(anim);
        assert_eq!(winshot_morph_animation_retarget(anim, ptr::null()), 1);
        assert_eq!(
            winshot_morph_animation_retarget(anim, c"M0 0H2 M8 0H10".as_ptr()),
            0
        );
        assert_eq!(winshot_morph_animation_stroke_count(anim), 2);
        let (after, alpha) = frame(anim);
        assert_eq!(before[..4], after[..4]);
        assert_eq!(alpha, [1.0, 0.0]);
        winshot_morph_animation_destroy(anim);
        winshot_morph_animation_destroy(ptr::null_mut());

        let anim = winshot_morph_animation_create(from, to, 2, 1);
        assert_eq!(winshot_morph_animation_step(anim, 0.0), 1);
        assert_eq!(frame(anim).0[..4], [4.0, 0.0, 6.0, 0.0]);
        assert_eq!(winshot_morph_animation_retarget(anim, from), 0);
        assert_eq!(frame(anim).0[..4], [0.0, 0.0, 2.0, 0.0]);
        winshot_morph_animation_destroy(anim);
    }
}

#[cfg(not(debug_assertions))]
#[test]
fn abi_release_frame_eval_under_25_microseconds() {
    use std::{hint::black_box, time::Instant};
    const STROKES: usize = 8;
    const SAMPLES: usize = 24;
    const FRAMES: usize = 20_000;
    let from = c"M0 0H6V2Z M2 2Q4 0 6 4 M6 1H12 M12 2V8 M4 2l2 2 M11 1v2 M8 9h3 M1 1v1";
    let to =
        c"M0 0a4 4 0 0 1 4 4z M1 3C3 1 6 1 7 4 M6 1L12 3 M12 2L9 8 M4 2l1 3 M12 1v3 M8 9h4 M2 1v1";
    unsafe {
        let plan = winshot_morph_plan_create(from.as_ptr(), to.as_ptr(), 0);
        assert_eq!(winshot_morph_plan_stroke_count(plan), STROKES as u32);
        let (mut xy, mut n, mut closed, mut alpha) = (
            [0.0; 2 * STROKES * SAMPLES],
            [0; STROKES],
            [0; STROKES],
            [0.0; STROKES],
        );
        let mut batches = [0.0; 7];
        for batch in &mut batches {
            let start = Instant::now();
            for frame in 0..FRAMES {
                let t = black_box(0.01 + 1.04 * (frame % 1_000) as f32 / 1_000.0);
                assert_eq!(
                    winshot_morph_plan_eval(
                        black_box(plan),
                        t,
                        xy.as_mut_ptr(),
                        xy.len(),
                        n.as_mut_ptr(),
                        closed.as_mut_ptr(),
                        alpha.as_mut_ptr(),
                        n.len()
                    ),
                    0
                );
                black_box((&xy, &n, &closed, &alpha));
            }
            *batch = start.elapsed().as_secs_f64() * 1e6 / FRAMES as f64;
        }
        winshot_morph_plan_destroy(plan);
        batches.sort_by(f64::total_cmp);
        let median = batches[batches.len() / 2];
        println!(
            "Morph eval: median {median:.3} µs/frame (8 strokes × 24 points, 7 batches × 20,000 frames)"
        );
        assert!(median < 25.0, "median eval took {median:.3} µs");
    }
}
