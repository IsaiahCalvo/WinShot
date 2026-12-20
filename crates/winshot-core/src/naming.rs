use std::fs::{File, OpenOptions};
use std::io;
use std::path::{Path, PathBuf};

const DEFAULT: &str = "WinShot {date} at {time}";

pub fn sanitize(name: &str) -> String {
    name.chars()
        .map(|c| {
            if c < ' ' || "<>:\"/\\|?*".contains(c) {
                '-'
            } else {
                c
            }
        })
        .collect::<String>()
        .trim()
        .trim_end_matches(['.', ' '])
        .to_owned()
}

fn replace(text: &str, token: &str, value: &str) -> String {
    let folded = text.to_ascii_lowercase();
    let mut last = 0;
    let mut output = String::new();
    for (start, _) in folded.match_indices(token) {
        output.push_str(&text[last..start]);
        output.push_str(value);
        last = start + token.len();
    }
    output.push_str(&text[last..]);
    output
}

pub fn expand(
    template: &str,
    date: &str,
    time: &str,
    app: &str,
    title: &str,
    counter: &mut i32,
) -> String {
    let clock = |name: &str| replace(&replace(name, "{date}", date), "{time}", time);
    let mut name = clock(if template.trim().is_empty() {
        DEFAULT
    } else {
        template
    });
    if name.to_ascii_lowercase().contains("{n}") {
        name = replace(&name, "{n}", &counter.to_string());
        *counter = counter.wrapping_add(1);
    }
    let token = |text: &str| {
        let mut units = 0;
        sanitize(text)
            .chars()
            .take_while(|ch| {
                units += ch.len_utf16();
                units <= 60
            })
            .collect::<String>()
            .trim_end_matches(['.', ' '])
            .to_owned()
    };
    let app = token(app);
    let app = if app.is_empty() { "Desktop" } else { &app };
    let title = token(title);
    name = sanitize(&replace(
        &replace(&name, "{app}", app),
        "{title}",
        if title.is_empty() { app } else { &title },
    ));
    if !name.chars().any(char::is_alphanumeric) {
        name = sanitize(&clock(DEFAULT));
    }
    name
}

/// Atomically claims an unused filename. The caller writes to the returned file.
pub fn reserve(
    directory: &Path,
    stem: &str,
    extension: &str,
    explicit: bool,
) -> io::Result<(PathBuf, File)> {
    select_name(stem, extension, explicit, |name| {
        let path = directory.join(name);
        match OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(file) => Ok(Some((path, file))),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => Ok(None),
            Err(error) => Err(error),
        }
    })
}

/// Select an available filename in a caller-supplied directory inventory.
pub fn unique_name(
    stem: &str,
    extension: &str,
    explicit: bool,
    mut exists: impl FnMut(&str) -> io::Result<bool>,
) -> io::Result<String> {
    select_name(stem, extension, explicit, |name| {
        Ok((!exists(name)?).then(|| name.to_owned()))
    })
}

fn select_name<T>(
    stem: &str,
    extension: &str,
    explicit: bool,
    mut claim: impl FnMut(&str) -> io::Result<Option<T>>,
) -> io::Result<T> {
    let mut stem = sanitize(stem);
    let ext = sanitize(extension.trim_start_matches('.'));
    if stem.is_empty() || ext.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "empty filename or extension",
        ));
    }
    let device = stem
        .split('.')
        .next()
        .unwrap_or_default()
        .trim_end()
        .to_ascii_uppercase();
    if matches!(device.as_str(), "CON" | "PRN" | "AUX" | "NUL")
        || ["COM", "LPT"].iter().any(|prefix| {
            device.strip_prefix(prefix).is_some_and(|n| {
                matches!(
                    n,
                    "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"
                )
            })
        })
    {
        stem.insert(0, '_');
    }
    for index in 1..10_000 {
        let name = match (index, explicit) {
            (1, _) => format!("{stem}.{ext}"),
            (_, true) => format!("{stem} ({index}).{ext}"),
            (_, false) => format!("{stem} {index}.{ext}"),
        };
        if let Some(result) = claim(&name)? {
            return Ok(result);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "filename suffixes exhausted",
    ))
}
