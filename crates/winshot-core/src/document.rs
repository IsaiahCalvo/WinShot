use crate::{
    Error, Result,
    geometry::Rect,
    pixels::{self, IMAGE_BUDGET, Image, View},
};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::sync::Arc;

mod canvas;
mod cloud;
mod edit;
pub use edit::{LayerMove, RedactionEffect, RedactionStyle, SourceTransform};
mod labels;
pub use labels::{Callout, CounterBadge};
mod paths;
mod project_zip;
mod render;
mod selection;
mod text;
mod transform;
pub use canvas::{
    Backdrop, BackdropFill, Fit, Handle, Snap, Viewport, selection_handles, snap_bounds,
};
pub use cloud::{CloudVertexFit, ellipse_cloud, rectangle_cloud, vertex_cloud};
pub use paths::{cloud_arc, smooth_freehand};
pub use render::{Cubic, Point, RevisionCloudPaths, arrow_curve, bezier, revision_cloud};
pub use transform::CropOutcome;

const JSON_LIMIT: usize = 16 * 1024 * 1024;
const ENTRY_LIMIT: usize = 10_000;

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(transparent)]
pub struct Annotation(pub Map<String, Value>);

impl Serialize for Annotation {
    fn serialize<S: serde::Serializer>(
        &self,
        serializer: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;

        let fallback = self.string("type") == "redact"
            && (self.string("effect") == "Erase"
                || self.field("textOnly") == Some(&Value::Bool(true)));
        if !fallback {
            return self.0.serialize(serializer);
        }
        let mut map = serializer.serialize_map(None)?;
        for (key, value) in &self.0 {
            if !key.eq_ignore_ascii_case("style") && !key.eq_ignore_ascii_case("effect") {
                map.serialize_entry(key, value)?;
            }
        }
        map.serialize_entry("style", "BlackOut")?;
        match self.field("effect").filter(|value| !value.is_null()) {
            Some(effect) => map.serialize_entry("effect", effect)?,
            None => {
                let style = self
                    .redaction_style()
                    .map_err(|_| serde::ser::Error::custom("invalid redaction style"))?;
                map.serialize_entry("effect", &style.effect())?;
            }
        }
        map.end()
    }
}

impl Annotation {
    pub fn new(kind: &str) -> Self {
        Self(Map::from_iter([(
            "type".into(),
            Value::String(kind.into()),
        )]))
    }

    #[inline(never)]
    pub fn field(&self, key: &str) -> Option<&Value> {
        self.0.get(key).or_else(|| {
            self.0
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case(key))
                .map(|(_, v)| v)
        })
    }

    #[inline(never)]
    fn number(&self, key: &str, default: f64) -> f64 {
        self.field(key).and_then(Value::as_f64).unwrap_or(default)
    }
    #[inline(never)]
    fn string(&self, key: &str) -> &str {
        self.field(key).and_then(Value::as_str).unwrap_or_default()
    }

    fn array<const N: usize>(&self, key: &str) -> Option<[f64; N]> {
        array(self.field(key)?)
    }
}

#[inline(never)]
fn array<const N: usize>(value: &Value) -> Option<[f64; N]> {
    let values = value.as_array()?;
    let mut out = [0.0; N];
    if values.len() != N {
        return None;
    }
    for (slot, value) in out.iter_mut().zip(values) {
        *slot = value.as_f64()?;
    }
    Some(out)
}

#[derive(Clone, Debug, PartialEq)]
pub struct Schema {
    pub version: u32,
    pub annotations: Vec<Annotation>,
    pub extra: Map<String, Value>,
}
impl Serialize for Schema {
    fn serialize<S: serde::Serializer>(
        &self,
        serializer: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;
        let mut map = serializer.serialize_map(Some(2 + self.extra.len()))?;
        map.serialize_entry("version", &self.version)?;
        map.serialize_entry("annotations", &self.annotations)?;
        for (key, value) in &self.extra {
            map.serialize_entry(key, value)?;
        }
        map.end()
    }
}

impl<'de> Deserialize<'de> for Schema {
    fn deserialize<D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> std::result::Result<Self, D::Error> {
        use serde::de::{Error, MapAccess, Visitor};

        struct SchemaVisitor;

        impl<'de> Visitor<'de> for SchemaVisitor {
            type Value = Schema;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a project schema object")
            }

            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> std::result::Result<Schema, A::Error> {
                let mut version = None;
                let mut annotations = None;
                let mut extra = Map::new();
                while let Some(key) = map.next_key::<String>()? {
                    match key.as_str() {
                        "version" | "Version" => {
                            if version.is_some() {
                                return Err(A::Error::duplicate_field("version"));
                            }
                            version = Some(map.next_value()?);
                        }
                        "annotations" | "Annotations" => {
                            if annotations.is_some() {
                                return Err(A::Error::duplicate_field("annotations"));
                            }
                            annotations = Some(map.next_value()?);
                        }
                        _ => {
                            extra.insert(key, map.next_value()?);
                        }
                    }
                }
                Ok(Schema {
                    version: version.unwrap_or(1),
                    annotations: annotations.unwrap_or_default(),
                    extra,
                })
            }
        }

        deserializer.deserialize_map(SchemaVisitor)
    }
}

impl Default for Schema {
    fn default() -> Self {
        Self {
            version: 1,
            annotations: Vec::new(),
            extra: Map::new(),
        }
    }
}

#[derive(Clone)]
pub struct Project {
    pub source: Arc<Image>,
    pub schema: Schema,
    pub images: Vec<Arc<Image>>,
}

impl Project {
    pub fn new(source: Image) -> Self {
        Self {
            source: Arc::new(source),
            schema: Schema::default(),
            images: Vec::new(),
        }
    }

    pub fn load(bytes: &[u8]) -> Result<Self> {
        if bytes.len() > IMAGE_BUDGET {
            return Err(Error::Limit);
        }
        let archive = project_zip::Archive::open(bytes, ENTRY_LIMIT)?;
        let mut remaining = IMAGE_BUDGET;
        use project_zip::Asset;
        let mut entry = |asset, cap| archive.read(asset, cap, &mut remaining);
        let mut schema: Schema = serde_json::from_slice(&entry(Asset::Annotations, JSON_LIMIT)?)
            .map_err(|_| Error::InvalidData)?;
        for mark in &mut schema.annotations {
            let mut line = None;
            let mut removed_dash = false;
            mark.0.retain(|key, value| {
                if removed_dash || !key.eq_ignore_ascii_case("dash") {
                    return true;
                }
                removed_dash = true;
                line = match value.as_str() {
                    Some("Dashed") => Some("dashed"),
                    Some("Dotted") => Some("dotted"),
                    _ => None,
                };
                false
            });
            if removed_dash {
                if let Some(line) =
                    line.filter(|_| mark.field("lineStyle").is_none_or(Value::is_null))
                {
                    mark.0.insert("lineStyle".into(), Value::from(line));
                }
            }
            if mark.string("type") == "text" {
                let bold = mark.string("style") == "Bold";
                if bold {
                    mark.0.insert("bold".into(), Value::Bool(true));
                }
                if bold || mark.string("style") == "Huge" {
                    mark.0.insert("style".into(), Value::from("Plain"));
                }
            }
        }
        let count = image_count(&schema)?.max(archive.image_count());
        if count > ENTRY_LIMIT - 2 {
            return Err(Error::Limit);
        }
        let mut decoded_budget = IMAGE_BUDGET;
        let mut read_image = |asset| -> Result<Arc<Image>> {
            let bytes = entry(asset, IMAGE_BUDGET)?;
            let shape = bytes.get(16..24).ok_or(Error::InvalidData)?;
            let w = u32::from_be_bytes(shape[..4].try_into().unwrap());
            let h = u32::from_be_bytes(shape[4..].try_into().unwrap());
            let size = u64::from(w)
                .checked_mul(u64::from(h))
                .and_then(|n| n.checked_mul(4))
                .ok_or(Error::Limit)?;
            if size > decoded_budget as u64 {
                return Err(Error::Limit);
            }
            let image = pixels::decode_png(&bytes)?;
            decoded_budget -= image.view().width() * image.view().height() * 4;
            Ok(Arc::new(image))
        };
        let source = read_image(Asset::Source)?;
        let mut images = Vec::with_capacity(count);
        for index in 0..count {
            images.push(read_image(Asset::Image(index))?);
        }
        Ok(Self {
            source,
            schema,
            images,
        })
    }

    pub fn save(&self) -> Result<Vec<u8>> {
        if image_count(&self.schema)? > self.images.len() {
            return Err(Error::InvalidData);
        }
        if self.images.len() >= ENTRY_LIMIT - 2 {
            return Err(Error::Limit);
        }
        let mut size = 0usize;
        for image in std::iter::once(&self.source).chain(&self.images) {
            let view = image.view();
            size = size
                .checked_add(view.width() * view.height() * 4)
                .ok_or(Error::Limit)?;
            if size > IMAGE_BUDGET {
                return Err(Error::Limit);
            }
        }
        let json = serde_json::to_vec(&self.schema).map_err(|_| Error::InvalidData)?;
        if json.len() > JSON_LIMIT {
            return Err(Error::Limit);
        }
        let mut archive = project_zip::ProjectZip::new(self.images.len() + 2, json.len());
        archive.image("source.png", &self.source)?;
        archive.entry("annotations.json", &mut |output| {
            output.write_all(&json).map_err(|_| Error::InvalidData)
        })?;
        for (i, image) in self.images.iter().enumerate() {
            archive.image(&format!("images/{i}.png"), image)?;
        }
        archive.finish()
    }

    pub fn set_schema(&mut self, schema: Schema) -> Result<()> {
        if image_count(&schema)? > self.images.len() {
            return Err(Error::InvalidData);
        }
        self.schema = schema;
        Ok(())
    }

    pub fn add_image(&mut self, image: Image) -> Result<usize> {
        if self.images.len() >= ENTRY_LIMIT - 2 {
            return Err(Error::Limit);
        }
        let bytes = |img: &Image| img.view().width() * img.view().height() * 4;
        let mut total = bytes(&image) + bytes(&self.source);
        for existing in &self.images {
            total = total.checked_add(bytes(existing)).ok_or(Error::Limit)?;
            if total > IMAGE_BUDGET {
                return Err(Error::Limit);
            }
        }
        if total > IMAGE_BUDGET {
            return Err(Error::Limit);
        }
        let index = self.images.len();
        self.images.push(Arc::new(image));
        Ok(index)
    }

    pub fn append_below(&mut self, capture: View<'_>) -> Result<()> {
        let original = self.source.view();
        let width = original.width().max(capture.width());
        let height = original
            .height()
            .checked_add(capture.height())
            .ok_or(Error::Limit)?;
        let mut next = Image::new(
            width.try_into().map_err(|_| Error::Limit)?,
            height.try_into().map_err(|_| Error::Limit)?,
        )?;
        next.blit(original, 0, 0);
        next.blit(capture, 0, original.height() as i32);
        self.source = Arc::new(next);
        Ok(())
    }

    fn page_bounds(&self) -> Result<Option<Rect>> {
        self.schema
            .extra
            .get("pageBounds")
            .map(|value| {
                let values = value.as_array().ok_or(Error::InvalidData)?;
                let (values, []) = values.as_chunks::<4>() else {
                    return Err(Error::InvalidData);
                };
                let [values] = values else {
                    return Err(Error::InvalidData);
                };
                let [x, y, width, height] = values.each_ref().map(|v| {
                    v.as_i64()
                        .and_then(|n| i32::try_from(n).ok())
                        .ok_or(Error::InvalidData)
                });
                let (x, y, width, height) = (x?, y?, width?, height?);
                checked_page(Rect {
                    x,
                    y,
                    width,
                    height,
                })
            })
            .transpose()
    }

    pub fn canvas_bounds(&self) -> Result<Rect> {
        if let Some(bounds) = self.page_bounds()? {
            return Ok(bounds);
        }
        const MARGIN: f64 = 16.0;
        let source = self.source.view().bounds();
        let (width, height) = (f64::from(source.width), f64::from(source.height));
        let mut bounds = [0.0, 0.0, width, height];
        for mark in &self.schema.annotations {
            if !mark.is_guide()
                && let Some([x, y, w, h]) = render::bounds(mark)?
            {
                if x < 0.0 {
                    bounds[0] = bounds[0].min((x - MARGIN).floor());
                }
                if y < 0.0 {
                    bounds[1] = bounds[1].min((y - MARGIN).floor());
                }
                if x + w > width {
                    bounds[2] = bounds[2].max((x + w + MARGIN).ceil());
                }
                if y + h > height {
                    bounds[3] = bounds[3].max((y + h + MARGIN).ceil());
                }
            }
        }
        let [x, y, right, bottom] = bounds;
        if x < f64::from(i32::MIN)
            || y < f64::from(i32::MIN)
            || right > f64::from(i32::MAX)
            || bottom > f64::from(i32::MAX)
            || (right - x) * (bottom - y) * 4.0 > IMAGE_BUDGET as f64
        {
            return Err(Error::Limit);
        }
        Ok(Rect {
            x: x as i32,
            y: y as i32,
            width: (right - x) as i32,
            height: (bottom - y) as i32,
        })
    }

    /// Rasterize onto an independent image. Unsupported marks fail the entire export.
    pub fn flatten(&self, expand: bool) -> Result<Image> {
        self.flatten_with(expand, text::draw)
    }

    pub fn export(
        &self,
        expand: bool,
        format: pixels::ImageFormat,
        background: [u8; 3],
    ) -> Result<Vec<u8>> {
        format.encode(self.flatten(expand)?.view(), background)
    }

    /// A platform renderer may supply shaped text and native visual effects. Redactions
    /// are always handled by the core, and the callback receives only the rendered image.
    pub fn flatten_with(
        &self,
        expand: bool,
        mut native: impl FnMut(&mut Image, &Annotation, Rect) -> Result<()>,
    ) -> Result<Image> {
        self.flatten_using(expand, false, &mut native)
    }

    /// Render an independent raster with every resolved redaction mask stamped
    /// opaque black. The editable source and annotation metadata stay in the project.
    pub fn render_sanitized(&self, expand: bool) -> Result<Image> {
        self.flatten_using(expand, true, &mut text::draw)
    }

    #[inline(never)]
    fn flatten_using(
        &self,
        expand: bool,
        sanitized: bool,
        native: &mut dyn FnMut(&mut Image, &Annotation, Rect) -> Result<()>,
    ) -> Result<Image> {
        let page = self.page_bounds()?;
        let area = if let Some(bounds) = page {
            bounds
        } else if expand {
            self.canvas_bounds()?
        } else {
            self.source.view().bounds()
        };
        let mut output = Image::new(area.width as u32, area.height as u32)?;
        let source = self.source.view();
        if expand && page.is_none() && area != source.bounds() {
            output.fill(output.view().bounds(), [255; 4]);
        }
        if let Some(overlap) = source.bounds().intersect(area) {
            output.blit(
                source.subview(overlap)?,
                overlap.x - area.x,
                overlap.y - area.y,
            );
        }
        let mut protected = Vec::new();
        if sanitized
            || self
                .schema
                .annotations
                .iter()
                .any(|mark| mark.string("type") == "magnifier")
        {
            for mark in &self.schema.annotations {
                if mark.string("type") == "redact" {
                    protected.extend(render::redaction_masks(&output, mark, area, !sanitized)?);
                }
            }
        }
        let stamp = |image: &mut Image| {
            for mask in &protected {
                mask.blackout(image);
            }
        };
        if sanitized {
            stamp(&mut output);
        }
        let mut marks: Vec<_> = self
            .schema
            .annotations
            .iter()
            .enumerate()
            .filter(|(_, mark)| !mark.is_guide())
            .map(|(index, mark)| (mark.number("z", 0.0), index))
            .collect();
        marks.sort_unstable_by(|a, b| a.0.total_cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
        for (_, index) in marks {
            let mark = &self.schema.annotations[index];
            let kind = mark.string("type");
            if sanitized && kind == "redact" {
                continue;
            }
            match render::draw(&mut output, mark, area, self, &protected) {
                Err(Error::Unsupported) if kind != "redact" => {
                    if sanitized {
                        stamp(&mut output);
                    }
                    native(&mut output, mark, area)?;
                }
                result => result?,
            }
        }
        if sanitized {
            stamp(&mut output);
        }
        Ok(output)
    }
}

fn checked_page(area: Rect) -> Result<Rect> {
    area.edges().ok_or(Error::InvalidInput)?;
    if area.x == i32::MIN
        || area.y == i32::MIN
        || i64::from(area.width) * i64::from(area.height) > (IMAGE_BUDGET / 4) as i64
    {
        return Err(Error::Limit);
    }
    Ok(area)
}

fn image_count(schema: &Schema) -> Result<usize> {
    if schema.version != 1 {
        return Err(Error::Unsupported);
    }
    let mut count = 0;
    for mark in &schema.annotations {
        if let Some(index) = mark.field("image").filter(|v| !v.is_null()) {
            let index = index.as_u64().ok_or(Error::InvalidData)?;
            if index >= (ENTRY_LIMIT - 2) as u64 {
                return Err(Error::Limit);
            }
            count = count.max(index as usize + 1);
        }
    }
    Ok(count)
}

/// Snapshots share unchanged source and embedded images, including across undo/redo.
pub struct History {
    current: Project,
    undo: Vec<Project>,
    redo: Vec<Project>,
    capacity: usize,
}

impl History {
    pub fn new(project: Project, capacity: usize) -> Self {
        Self {
            current: project,
            undo: Vec::new(),
            redo: Vec::new(),
            capacity,
        }
    }
    pub fn current(&self) -> &Project {
        &self.current
    }
    pub fn apply(&mut self, edit: impl FnOnce(&mut Project) -> Result<()>) -> Result<()> {
        let mut next = self.current.clone();
        edit(&mut next)?;
        if image_count(&next.schema)? > next.images.len() {
            return Err(Error::InvalidData);
        }
        self.undo.push(std::mem::replace(&mut self.current, next));
        if self.undo.len() > self.capacity {
            self.undo.remove(0);
        }
        self.redo.clear();
        Ok(())
    }
    pub fn undo(&mut self) -> bool {
        let Some(project) = self.undo.pop() else {
            return false;
        };
        self.redo
            .push(std::mem::replace(&mut self.current, project));
        true
    }
    pub fn redo(&mut self) -> bool {
        let Some(project) = self.redo.pop() else {
            return false;
        };
        self.undo
            .push(std::mem::replace(&mut self.current, project));
        true
    }

    /// Permanently replaces the editable project and drops its undo history.
    pub fn flatten_destructively(&mut self, expand: bool) -> Result<()> {
        let flattened = self.current.flatten(expand)?;
        self.replace_with_flattened(flattened);
        Ok(())
    }

    /// Replace the project with the sanitized pixels and discard its history.
    pub fn flatten_destructively_sanitized(&mut self, expand: bool) -> Result<()> {
        let flattened = self.current.render_sanitized(expand)?;
        self.replace_with_flattened(flattened);
        Ok(())
    }

    fn replace_with_flattened(&mut self, flattened: Image) {
        self.current = Project::new(flattened);
        self.undo.clear();
        self.redo.clear();
    }
}
