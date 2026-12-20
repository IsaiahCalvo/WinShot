use serde_json::json;
use winshot_core::{
    document::{Annotation, Project},
    pixels::Image,
};

fn project_with_cloud(kind: &str, points: &[[f64; 2]]) -> Project {
    let mut project = Project::new(Image::new(128, 128).unwrap());
    let mut cloud = Annotation::new(kind);
    cloud.0.extend([
        ("points".into(), json!(points)),
        ("lineStyle".into(), json!("cloud")),
        ("color".into(), json!("#FFFF0000")),
        ("fillColor".into(), json!("#FF00FF00")),
        ("thickness".into(), json!(2)),
    ]);
    project.schema.annotations.push(cloud);
    Project::load(&project.save().unwrap()).unwrap()
}

#[test]
fn flat_cloud_has_scalloped_fill_and_keeps_its_concavity() {
    let project = project_with_cloud(
        "polygon",
        &[
            [20., 20.],
            [100., 20.],
            [100., 100.],
            [60., 60.],
            [20., 100.],
        ],
    );
    let flattened = project.flatten(false).unwrap();
    let view = flattened.view();
    assert_eq!(view.pixel(60, 40), [0, 255, 0, 255]);
    assert_eq!(view.pixel(28, 17), [0, 255, 0, 255]);
    assert_eq!(view.pixel(60, 95), [0; 4]);
    assert_eq!(view.pixel(10, 10), [0; 4]);
}

#[test]
fn flat_open_cloud_has_no_fill_or_closing_chord() {
    let project = project_with_cloud("polyline", &[[15., 20.], [100., 20.], [100., 100.]]);
    let flattened = project.flatten(false).unwrap();
    let view = flattened.view();
    assert_eq!(view.pixel(55, 57), [0; 4]);
    assert_eq!(view.pixel(80, 40), [0; 4]);
    let pixels = flattened.into_bytes();
    assert!(pixels.chunks_exact(4).any(|p| p == [0, 0, 255, 255]));
    assert!(!pixels.chunks_exact(4).any(|p| p == [0, 255, 0, 255]));
}
