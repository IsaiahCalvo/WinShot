use crate::{Error, Result, command::PostCapture};
use serde_json::{Map, Value};
use std::{
    fs,
    io::Write,
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
};

#[derive(Clone, Debug, PartialEq)]
pub struct Settings {
    pub values: Map<String, Value>,
}

impl Default for Settings {
    fn default() -> Self {
        use serde_json::json;
        Self {
            values: Map::from_iter([
                ("SettingsSchemaVersion".into(), json!(1)),
                ("ImageFormat".into(), json!("png")),
                ("HistoryEnabled".into(), json!(true)),
                ("HistoryLimit".into(), json!(200)),
                ("HistoryRetentionDays".into(), json!(0)),
                ("OcrJoinLines".into(), json!(false)),
                ("OcrDetectLinks".into(), json!(true)),
                ("ScreenshotCopy".into(), json!(true)),
                ("ScreenshotSave".into(), json!(false)),
                ("ScreenshotOpenAnnotate".into(), json!(false)),
                ("ScreenshotPin".into(), json!(false)),
                ("ScreenshotShowOverlay".into(), json!(true)),
                ("RecordingOpenEditor".into(), json!(false)),
            ]),
        }
    }
}

impl Settings {
    pub fn from_json(bytes: &[u8]) -> Result<Self> {
        let input: Map<String, Value> =
            serde_json::from_slice(bytes).map_err(|_| Error::InvalidData)?;
        let mut values = Self::default().values;
        let mut saved = Map::new();
        for (key, value) in input {
            let canonical = values
                .keys()
                .map(String::as_str)
                .chain([
                    "PostCaptureAction",
                    "AutoCopyToClipboard",
                    "OpenVideoEditorAfterRecording",
                ])
                .find(|known| known.eq_ignore_ascii_case(&key))
                .unwrap_or(&key)
                .to_owned();
            if saved.insert(canonical, value).is_some() {
                return Err(Error::InvalidData);
            }
        }
        if saved
            .get("SettingsSchemaVersion")
            .map_or(Ok(0), |v| v.as_u64().ok_or(Error::InvalidData))?
            == 0
        {
            let legacy = saved
                .get("PostCaptureAction")
                .and_then(Value::as_str)
                .unwrap_or("overlay");
            let actions = [
                (
                    "ScreenshotCopy",
                    legacy == "copy"
                        || saved
                            .get("AutoCopyToClipboard")
                            .and_then(Value::as_bool)
                            .unwrap_or(true),
                ),
                ("ScreenshotSave", legacy == "save"),
                ("ScreenshotOpenAnnotate", legacy == "edit"),
                ("ScreenshotPin", legacy == "pin"),
                (
                    "ScreenshotShowOverlay",
                    !matches!(legacy, "copy" | "save" | "edit" | "pin"),
                ),
                (
                    "RecordingOpenEditor",
                    saved
                        .get("OpenVideoEditorAfterRecording")
                        .and_then(Value::as_bool)
                        .unwrap_or(false),
                ),
            ];
            for (key, value) in actions {
                saved.entry(key).or_insert(Value::Bool(value));
            }
            if saved.remove("OpenVideoEditorAfterRecording").is_some() {
                saved.insert("OpenVideoEditorAfterRecording".into(), Value::Bool(false));
            }
            saved.insert("SettingsSchemaVersion".into(), Value::from(1));
        }
        for (key, value) in saved {
            if let Some(default) = values.get(&key) {
                let valid = match default {
                    Value::Bool(_) => value.is_boolean(),
                    Value::Number(_) => value.is_u64(),
                    Value::String(_) => value.is_string(),
                    _ => true,
                };
                if !valid {
                    continue;
                }
            }
            values.insert(key, value);
        }
        Ok(Self { values })
    }

    pub fn open(path: &Path) -> Result<Self> {
        match fs::read(path) {
            Ok(bytes) => Self::from_json(&bytes),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Err(_) => Err(Error::InvalidData),
        }
    }

    /// Write the whole snapshot before replacing the saved file.
    pub fn save(&self, path: &Path) -> Result<()> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let bytes = serde_json::to_vec(&self.values).map_err(|_| Error::InvalidData)?;
        let (temporary, mut file) = loop {
            let nonce = NEXT.fetch_add(1, Ordering::Relaxed);
            let name = path.with_extension(format!("settings-{}-{nonce}.tmp", std::process::id()));
            match fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .open(&name)
            {
                Ok(file) => break (name, file),
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(_) => return Err(Error::InvalidData),
            }
        };
        let written = file.write_all(&bytes).and_then(|()| file.sync_all());
        drop(file);
        let result = written.and_then(|()| fs::rename(&temporary, path));
        if result.is_err() {
            let _ = fs::remove_file(&temporary);
        }
        result.map_err(|_| Error::InvalidData)
    }

    pub fn capture_defaults(&self) -> PostCapture {
        let enabled = |key| {
            self.values
                .get(key)
                .and_then(Value::as_bool)
                .unwrap_or(false)
        };
        PostCapture {
            copy: enabled("ScreenshotCopy"),
            save: enabled("ScreenshotSave"),
            edit: enabled("ScreenshotOpenAnnotate"),
            pin: enabled("ScreenshotPin"),
            thumbnail: enabled("ScreenshotShowOverlay"),
        }
    }
}
