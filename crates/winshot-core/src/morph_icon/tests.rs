use super::*;
use std::f64::consts::{FRAC_1_SQRT_2, FRAC_PI_4};

fn near(a: f64, b: f64) {
    assert!((a - b).abs() < 0.00005, "{a} != {b}");
}

#[test]
fn svg_lines_relative_groups_closure_and_numeric_syntax() {
    let lines = svg::parse("M1e0,+2 3-4h5v.5l-2.5.5z m2,3H10V20 L4 14").unwrap();
    assert_eq!(lines.len(), 2);
    let expected = [
        [1.0, 2.0],
        [3.0, -4.0],
        [8.0, -4.0],
        [8.0, -3.5],
        [5.5, -3.0],
        [1.0, 2.0],
    ];
    for (point, [x, y]) in lines[0].points.iter().zip(expected) {
        assert_eq!(*point, Point::new(x, y));
    }
    assert_eq!(lines[0].points.len(), expected.len());
    assert!(lines[0].closed);
    assert!(!lines[1].closed);
    assert_eq!(
        lines[1].points,
        [
            Point::new(3.0, 5.0),
            Point::new(10.0, 5.0),
            Point::new(10.0, 20.0),
            Point::new(4.0, 14.0)
        ]
    );
    let after_close = svg::parse("M1 2L3 4Zl2 1z").unwrap();
    assert_eq!(
        after_close[1].points,
        [
            Point::new(1.0, 2.0),
            Point::new(3.0, 3.0),
            Point::new(1.0, 2.0)
        ]
    );
    assert!(after_close[1].closed);
}

#[test]
fn svg_shorthand_reflects_only_compatible_control_points() {
    let expanded =
        svg::parse("M0 0 C0 4 4 4 4 0 C4-4 8-4 8 0 Q9 4 10 0 Q11-4 12 0 L14 0 Q14 0 16 4").unwrap();
    let shorthand = svg::parse("M0 0 c0 4 4 4 4 0 s4-4 4 0 q1 4 2 0 t2 0 l2 0 T16 4").unwrap();
    assert_eq!(expanded[0].points, shorthand[0].points);
    assert!(shorthand[0].points.iter().any(|p| p.y == 3.0));
    assert!(shorthand[0].points.iter().any(|p| p.y == -3.0));
    let cubic_reset = svg::parse("M0 0 Q1 4 2 0 S8 4 8 0").unwrap();
    let explicit = svg::parse("M0 0 Q1 4 2 0 C2 0 8 4 8 0").unwrap();
    assert_eq!(cubic_reset[0].points, explicit[0].points);
}

#[test]
fn svg_arcs_handle_flags_rotation_radii_and_degeneracy() {
    let arcs = svg::parse("M0 0 a5 5 0 0110 0 A5 5 0 0 0 0 0 M1 2 A0 2 20 0 1 4 5 A2 2 0 1 1 4 5")
        .unwrap();
    let points = &arcs[0].points;
    assert_eq!(points.len(), 65);
    near(points[16].x, 5.0);
    near(points[16].y, -5.0);
    near(points[48].y, -5.0);
    assert_eq!(arcs[1].points, [Point::new(1.0, 2.0), Point::new(4.0, 5.0)]);
    let corrected = svg::parse("M0 0 A2 2 0 0 1 10 0").unwrap();
    near(corrected[0].points[16].y, -5.0);
    let small = svg::parse("M0 0 A5 3 30 0 1 3 4").unwrap();
    let large = svg::parse("M0 0 A5 3 30 1 1 3 4").unwrap();
    assert!(large[0].points.len() > small[0].points.len());
    assert_eq!(large[0].points.last(), Some(&Point::new(3.0, 4.0)));
}

#[test]
fn svg_rejects_bad_tokens_and_bounded_work() {
    for path in [
        "L0 0",
        "M,0 0",
        "M0,,0",
        "M0 0,",
        "M0 0Z3",
        "M0 0 X1 2",
        "M0 0L1e 2",
        "M0 0 A4 4 0 2 1 4 4",
        "M0 0 LNaN 1",
    ] {
        assert!(
            matches!(svg::parse(path), Err(Error::InvalidData)),
            "{path}"
        );
    }
    assert!(matches!(
        svg::parse(&" ".repeat(MAX_PATH_BYTES + 1)),
        Err(Error::Limit)
    ));
    assert!(matches!(
        svg::parse(&"M0 0L1 1".repeat(MAX_STROKES + 1)),
        Err(Error::Limit)
    ));
    assert!(matches!(
        MorphPlan::new("", "", 1),
        Err(Error::InvalidInput)
    ));
    assert!(matches!(
        MorphPlan::new("", "", u32::MAX),
        Err(Error::InvalidInput)
    ));
}

#[test]
fn uniform_arc_length_samples_open_and_closed_paths() {
    let sampled = sample_path("M0 0L0 0H3V5 M0 0H2V2H0Z M4 4L4 4", 5).unwrap();
    assert_eq!(
        *sampled[0].points,
        [[0.0, 0.0], [2.0, 0.0], [3.0, 1.0], [3.0, 3.0], [3.0, 5.0]]
    );
    assert_eq!(
        *sampled[1].points,
        [[0.0, 0.0], [2.0, 0.0], [2.0, 2.0], [0.0, 2.0], [0.0, 0.0]]
    );
    assert_eq!(*sampled[2].points, [[4.0, 4.0]; 5]);
}

#[test]
fn assignment_is_global_and_uses_length() {
    let plan = MorphPlan::new("M1 0v1 M0 0v1", "M0 0v1 M3 0v1", 2).unwrap();
    assert_eq!(plan.pairs[0].last.x, 3.0);
    assert_eq!(plan.pairs[1].last.x, 0.0);
    let plan = MorphPlan::new("M0-5v10 M0-1v2", "M1-1v2 M1-5v10", 2).unwrap();
    assert_eq!(plan.pairs[0].to.length, 10.0);
    assert_eq!(plan.pairs[1].to.length, 2.0);
}

#[test]
fn plus_to_x_recovers_rotation_and_keeps_radius() {
    let plan = MorphPlan::new("M2 12h20 M12 2v20", "M19.07106781 19.07106781L4.92893219 4.92893219 M19.07106781 4.92893219L4.92893219 19.07106781", 0).unwrap();
    assert_eq!(plan.samples_per_stroke(), 24);
    for (pair, frame) in plan.pairs.iter().zip(plan.frame(0.5).unwrap()) {
        near(pair.angle.abs(), FRAC_PI_4);
        for endpoint in [
            frame.points().next().unwrap(),
            frame.points().last().unwrap(),
        ] {
            near(
                (Point::from(endpoint) - Point::new(12.0, 12.0)).length(),
                10.0,
            );
        }
    }
    let plan = MorphPlan::new("M-1 0H1", "M8 -2V2", 2).unwrap();
    let p = plan
        .frame(0.5)
        .unwrap()
        .next()
        .unwrap()
        .points()
        .next()
        .unwrap();
    near((f64::from(p[0]) - 4.0).abs(), 1.5 * FRAC_1_SQRT_2);
    near(f64::from(p[1]).abs(), 1.5 * FRAC_1_SQRT_2);
}

#[test]
fn aligns_closed_phase_and_winding_with_no_motion_for_same_geometry() {
    let plan = MorphPlan::new("M0 0H8V2H0Z", "M8 2V0H0V2Z", 11).unwrap();
    near(plan.pairs[0].angle, 0.0);
    let frame = plan.frame(0.75).unwrap().next().unwrap();
    assert!(frame.closed);
    assert!(frame.points().eq(plan.pairs[0].from.points.iter().copied()));
}

#[test]
fn transitions_between_open_and_closed_without_a_connector_jump() {
    let plan = MorphPlan::new("M0 0H4V4", "M0 0H4V4H0Z", 5).unwrap();
    let before = plan.frame(0.999999).unwrap().next().unwrap();
    let after = plan.frame(1.0).unwrap().next().unwrap();
    assert!(!before.closed);
    assert!(after.closed);
    assert_eq!(after.points().next(), after.points().last());
    for (before, after) in before.points().zip(after.points()) {
        near((Point::from(before) - Point::from(after)).length(), 0.0);
    }
}

#[test]
fn unmatched_strokes_fade_and_collapse_in_both_directions() {
    let one = "M0 0h2";
    let three = "M0 0h2 M4 0h2 M8 0h2";
    for (from, to, from_alpha, to_alpha, hidden) in
        [(one, three, 0.0, 1.0, -0.1), (three, one, 1.0, 0.0, 1.1)]
    {
        let plan = MorphPlan::new(from, to, 3).unwrap();
        assert_eq!(plan.stroke_count(), 3);
        assert!(
            plan.frame(0.0)
                .unwrap()
                .skip(1)
                .all(|f| f.alpha == from_alpha)
        );
        assert!(plan.frame(0.5).unwrap().skip(1).all(|f| f.alpha == 0.5));
        assert!(
            plan.frame(1.0)
                .unwrap()
                .skip(1)
                .all(|f| f.alpha == to_alpha)
        );
        let second = plan.frame(hidden).unwrap().nth(1).unwrap();
        assert_eq!(second.alpha, 0.0);
        assert!(second.points().eq([[5.0, 0.0]; 3]));
    }
    let plan = MorphPlan::new("M0 0h2", "M4 0h2", 2).unwrap();
    assert_eq!(
        plan.frame(1.125).unwrap().next().unwrap().points().next(),
        Some([4.5, 0.0])
    );
}

#[test]
fn spring_converges_with_small_overshoot_at_all_display_rates() {
    for hz in [60.0, 120.0, 240.0] {
        let mut state = SpringState::default();
        let spring = Spring::default();
        let mut peak = 0.0_f32;
        let mut settled = false;
        for _ in 0..(hz as usize * 2) {
            settled = spring.step(&mut state, 1.0, 1.0 / hz).unwrap();
            peak = peak.max(state.position);
            if settled {
                break;
            }
        }
        assert!((1.03..1.05).contains(&peak), "peak={peak} at {hz} Hz");
        assert!(settled && state.is_settled(1.0));
        assert_eq!(state.position, 1.0);
        assert_eq!(state.velocity, 0.0);
    }
}

#[test]
fn spring_substeps_stay_stable_for_long_frames_and_reject_invalid_parameters() {
    let mut state = SpringState::default();
    let spring = Spring {
        stiffness: 1e6,
        damping: 0.0,
    };
    for _ in 0..10 {
        spring.step(&mut state, 1.0, 20.0).unwrap();
        assert!((state.position - 1.0).abs() <= 1.0001);
        assert!(state.velocity.abs() <= 1000.1);
    }
    let before = state;
    assert_eq!(spring.step(&mut state, 1.0, -0.5), Err(Error::InvalidInput));
    assert_eq!(state.position, before.position);
    assert_eq!(state.velocity, before.velocity);
}

#[test]
fn retarget_keeps_visible_points_opacity_and_projected_velocity() {
    let mut anim = MorphAnimation::new("M0 0H2", "M10 0H12 M8 4h2", 5, false).unwrap();
    for _ in 0..4 {
        anim.step(1.0 / 120.0).unwrap();
    }
    let snapshot = |anim: &MorphAnimation| {
        anim.plan
            .frames(anim.progress())
            .filter(|s| s.alpha > 0.0)
            .map(|s| (s.points().collect::<Vec<_>>(), s.alpha, s.closed))
            .collect::<Vec<_>>()
    };
    let before = snapshot(&anim);
    anim.retarget("M0 0H2").unwrap();
    assert_eq!(anim.progress(), 0.0);
    assert_eq!(snapshot(&anim), before);
    assert!(anim.state.velocity < 0.0);
    anim.step(1.0 / 240.0).unwrap();
    assert!(snapshot(&anim)[0].0[0][0] > before[0].0[0][0]);
    let before = snapshot(&anim);
    assert!(anim.retarget("bad").is_err());
    assert_eq!(snapshot(&anim), before);
}

#[test]
fn reduced_motion_renders_target_immediately_after_retarget() {
    let mut anim = MorphAnimation::new("M0 0h2", "M10 0h2", 3, true).unwrap();
    assert!(anim.step(0.0).unwrap());
    assert_eq!(anim.progress(), 1.0);
    anim.retarget("M12 0h2 M14 0h2").unwrap();
    assert_eq!(anim.progress(), 1.0);
    let strokes: Vec<_> = anim
        .plan
        .frames(anim.progress())
        .map(|s| (s.alpha, s.points().next().unwrap()))
        .collect();
    assert_eq!(strokes, [(1.0, [12.0, 0.0]), (1.0, [14.0, 0.0])]);
}
