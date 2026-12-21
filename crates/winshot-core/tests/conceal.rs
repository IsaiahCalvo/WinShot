use serde_json::{Value, json};
use winshot_core::{
    Error,
    document::{Annotation, History, Project, RedactionEffect, Schema},
    geometry::Rect,
    pixels::Image,
};

fn rect(x: i32, y: i32, width: i32, height: i32) -> Rect {
    Rect {
        x,
        y,
        width,
        height,
    }
}

fn image(width: u32, height: u32, color: impl Fn(usize, usize) -> [u8; 4]) -> Image {
    let mut image = Image::new(width, height).unwrap();
    for y in 0..height as usize {
        for x in 0..width as usize {
            image.set(x, y, color(x, y));
        }
    }
    image
}

fn mark(value: Value) -> Annotation {
    serde_json::from_value(value).unwrap()
}

fn assert_outside_unchanged(original: &Image, changed: &Image, masks: &[Rect]) {
    for y in 0..original.view().height() {
        for x in 0..original.view().width() {
            if !masks.iter().any(|mask| mask.contains(x as i32, y as i32)) {
                assert_eq!(
                    original.view().pixel(x, y),
                    changed.view().pixel(x, y),
                    "{x},{y}"
                );
            }
        }
    }
}

#[test]
fn blur_presets_reduce_contrast_and_preserve_outside_bytes() {
    let source = image(400, 72, |x, _| {
        [if x < 200 { 35 } else { 220 }, 46, 74, 190]
    });
    let area = rect(8, 5, 370, 62);
    let mut last_edge = u8::MAX;
    for radius in [4, 12, 32, 64] {
        let mut result = source.clone();
        result.blur_regions(&[area], radius).unwrap();
        let row = result.view().row(35);
        let edge = (160..240)
            .map(|x| row[x * 4].abs_diff(row[(x - 1) * 4]))
            .max()
            .unwrap();
        assert!(edge < last_edge, "radius {radius}, largest step {edge}");
        last_edge = edge;
        assert_outside_unchanged(&source, &result, &[area]);
    }
    for (input, clamped) in [(0, 1), (u32::MAX, 64)] {
        let mut a = source.clone();
        let mut b = source.clone();
        a.blur_regions(&[area], input).unwrap();
        b.blur_regions(&[area], clamped).unwrap();
        assert_eq!(a, b);
    }
}

#[test]
fn blur_text_clips_local_boxes_and_filters_overlaps_once() {
    let source = image(55, 42, |x, y| {
        [(x * 73 + y * 37) as u8, (x * 5) as u8, (y * 6) as u8, 255]
    });
    let mut project = Project::new(source.clone());
    project.schema.annotations.push(mark(json!({
        "type":"redact", "rect":[10,11,25,20], "tx":2, "ty":-1,
        "style":"BlackOut", "effect":"Blur", "blurRadius":4, "textOnly":true,
        "textRects":[[-2,3,15,5],[7,3,25,5]]
    })));
    let actual = project.flatten(false).unwrap();
    let union = rect(12, 13, 25, 5);
    let mut expected = source.clone();
    expected.blur_regions(&[union], 4).unwrap();
    assert_eq!(actual, expected);
    assert_ne!(actual.view().pixel(22, 14), source.view().pixel(22, 14));
    assert_outside_unchanged(&source, &actual, &[union]);
}

#[test]
fn erase_reconstructs_solid_gradient_and_both_stripe_directions() {
    let area = rect(19, 19, 25, 25);
    for pattern in 0..6 {
        let clean = image(64, 64, |x, y| match pattern {
            0 => [31, 105, 165, 179],
            1 => [
                (14 + 2 * x + y) as u8,
                (180 - x + y) as u8,
                (8 + x + 2 * y) as u8,
                255,
            ],
            2 => {
                if (y / 5) % 2 == 0 {
                    [40, 55, 70, 255]
                } else {
                    [190, 207, 214, 255]
                }
            }
            3 => {
                if (x / 5) % 2 == 0 {
                    [51, 80, 117, 255]
                } else {
                    [165, 189, 233, 255]
                }
            }
            4 if y == 29 => [145, 165, 185, 255],
            5 if x == 29 => [145, 165, 185, 255],
            _ => [45, 55, 62, 255],
        });
        let mut damaged = clean.clone();
        damaged.fill(area, [220, 0, 190, 255]);
        damaged.erase_region(area).unwrap();
        let worst = damaged
            .into_bytes()
            .into_iter()
            .zip(clean.into_bytes())
            .map(|(a, b)| a.abs_diff(b))
            .max()
            .unwrap();
        assert!(worst <= 1, "pattern {pattern}, worst channel error {worst}");
    }
}

#[test]
fn erase_text_uses_all_masks_and_leaves_chrome_untouched() {
    let clean = image(45, 34, |x, y| {
        if x < 4 || y < 4 {
            [220, 200, 120, 255]
        } else {
            [172, 157, 136, 255]
        }
    });
    let rects = [rect(9, 10, 8, 3), rect(16, 10, 8, 3), rect(9, 14, 12, 4)];
    let mut input = clean.clone();
    for r in rects {
        input.fill(r, [12, 8, 5, 255]);
    }
    let mut reversed = input.clone();
    reversed
        .erase_regions(&[rects[2], rects[1], rects[0], rects[1]])
        .unwrap();
    let mut project = Project::new(input);
    project.schema.annotations.push(mark(json!({
        "type":"redact", "rect":[4,4,30,23], "style":"BlackOut", "effect":"Erase", "textOnly":true,
        "textRects":[[5,6,8,3],[12,6,8,3],[5,10,12,4]]
    })));
    assert_eq!(project.flatten(false).unwrap(), clean);
    assert_eq!(reversed, clean);
}

#[test]
fn pixelate_union_is_seeded_and_agrees_across_overlaps() {
    let source = image(27, 23, |x, y| [(x * 7) as u8, (y * 9) as u8, 114, 192]);
    let regions = [rect(4, 5, 12, 7), rect(11, 5, 10, 7)];
    let mut union = source.clone();
    union
        .pixelate_regions(&[rect(4, 5, 17, 7)], 5, Some(42))
        .unwrap();
    let mut split = source.clone();
    split.pixelate_regions(&regions, 5, Some(42)).unwrap();
    assert_eq!(union, split);
    let mut other_seed = source.clone();
    other_seed
        .pixelate_regions(&regions, 5, Some(42 + (1 << 32)))
        .unwrap();
    assert_ne!(split, other_seed);
    assert_outside_unchanged(&source, &split, &regions);
}

#[test]
fn schema_roundtrip_writes_legacy_blackout_and_keeps_new_fields() {
    let mut project = Project::new(image(40, 30, |_, _| [10, 20, 30, 255]));
    project.schema.annotations = [
        json!({"type":"redact","rect":[4,3,10,10],"Style":"Pixelate","effect":"Erase","seed":7}),
        json!({"type":"redact","rect":[4,3,10,10],"style":"Blur","strength":59,"blurRadius":25,
               "pixelateSize":8,"textOnly":true,"textRects":[[2,3,4,2]],"seed":42}),
        json!({"type":"redact","rect":[4,3,10,10],"style":"Blur","strength":55,"seed":17}),
        json!({"type":"redact","rect":[4,3,10,10],"style":"Pixelate","effect":"Pixelate","pixelateSize":12}),
    ].into_iter().map(mark).collect();
    let saved = project.save().unwrap();
    let mut zip = zip::ZipArchive::new(std::io::Cursor::new(&saved)).unwrap();
    let raw: Value = serde_json::from_reader(zip.by_name("annotations.json").unwrap()).unwrap();
    let marks = raw["annotations"].as_array().unwrap();
    assert_eq!(marks[0]["style"], "BlackOut");
    assert!(marks[0].get("Style").is_none());
    assert_eq!(marks[1]["style"], "BlackOut");
    assert_eq!(marks[1]["effect"], "Blur");
    assert_eq!(marks[1]["textOnly"], true);
    assert_eq!(marks[1]["textRects"], json!([[2, 3, 4, 2]]));
    assert_eq!(marks[1]["blurRadius"], 25);
    assert_eq!(marks[1]["pixelateSize"], 8);
    assert_eq!(marks[1]["strength"], 59);
    assert_eq!(marks[1]["seed"], 42);
    assert_eq!(marks[2]["style"], "Blur");
    assert!(marks[2].get("effect").is_none());
    assert_eq!(marks[3]["effect"], "Pixelate");
    let loaded = Project::load(&saved).unwrap();
    assert_eq!(
        loaded.schema.annotations[0].redaction_effect().unwrap(),
        Some(RedactionEffect::Erase)
    );
    assert_eq!(
        loaded.schema,
        serde_json::from_value::<Schema>(raw).unwrap()
    );
    assert_eq!(
        loaded.flatten(false).unwrap(),
        project.flatten(false).unwrap()
    );
}

#[test]
fn sanitized_flatten_covers_text_under_lenses_and_discards_project_data() {
    let background = [37, 106, 201, 255];
    let secret = rect(8, 8, 4, 4);
    let mut source = image(60, 25, |_, _| background);
    source.fill(secret, [253, 2, 194, 255]);
    let mut project = Project::new(source);
    project
        .schema
        .extra
        .insert("privateNote".into(), json!("editable metadata"));
    project.add_image(Image::new(1, 1).unwrap()).unwrap();
    project.schema.annotations = [
        json!({"type":"magnifier","rect":[23,4,12,12],"points":[[10.5,10.5]],"magnification":2,"z":0}),
        json!({"type":"redact","rect":[4,4,16,14],"style":"BlackOut","effect":"Erase","textOnly":true,
               "textRects":[[4,4,4,4]],"z":1}),
        json!({"type":"rectangle","rect":[8,8,4,4],"thickness":0,"fillColor":"#ff0000","z":2}),
        json!({"type":"magnifier","rect":[40,4,12,12],"points":[[10.5,10.5]],"magnification":2,"z":3}),
    ].into_iter().map(mark).collect();
    let normal = project.flatten(false).unwrap();
    let sanitized = project.render_sanitized(false).unwrap();
    assert_eq!(normal.view().pixel(9, 9), [0, 0, 255, 255]);
    for (x, y) in [(9, 9), (29, 10), (46, 10)] {
        assert_eq!(sanitized.view().pixel(x, y), [0, 0, 0, 255]);
    }
    assert_eq!(sanitized.view().pixel(23, 10), background);
    assert_eq!(sanitized.view().pixel(7, 9), background);

    let mut history = History::new(project, 4);
    history
        .apply(|p| {
            p.schema.extra.insert("anotherNote".into(), json!(42));
            Ok(())
        })
        .unwrap();
    history.flatten_destructively_sanitized(false).unwrap();
    assert_eq!(*history.current().source, sanitized);
    assert_eq!(history.current().schema, Schema::default());
    assert!(history.current().images.is_empty());
    assert!(!history.undo());
    assert!(!history.redo());
}

#[test]
fn invalid_text_rectangles_fail_and_empty_text_selection_is_a_noop() {
    let source = image(30, 20, |_, _| [30, 20, 10, 255]);
    let mut project = Project::new(source.clone());
    project.schema.annotations.push(mark(json!({
        "type":"redact","rect":[0,0,20,15],"effect":"BlackOut","textOnly":true
    })));
    assert_eq!(project.flatten(false).unwrap(), source);
    assert_eq!(project.render_sanitized(false).unwrap(), source);
    for invalid in [
        json!([[0.5, 2, 3, 4]]),
        json!([[0, 2, -3, 4]]),
        json!([[2147483647, 2, 3, 4]]),
    ] {
        project.schema.annotations[0]
            .0
            .insert("textRects".into(), invalid);
        assert_eq!(project.flatten(false), Err(Error::InvalidData));
        assert_eq!(project.render_sanitized(false), Err(Error::InvalidData));
    }
}
