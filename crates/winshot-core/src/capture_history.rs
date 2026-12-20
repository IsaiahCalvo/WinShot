use std::{
    cmp::Ordering,
    fs,
    io::{self, Write},
    path::{Component, Path, PathBuf},
};

#[derive(Clone, Copy, Debug)]
pub struct Retention {
    pub enabled: bool,
    pub max_count: usize,
    /// Zero keeps items of any age. Timestamps are seconds.
    pub max_age_seconds: u64,
}

#[derive(Clone, Debug)]
pub struct Entry {
    pub name: String,
    pub app: String,
    pub text: String,
    pub captured: u64,
    pub bytes: u64,
}

#[derive(Clone, Copy, Debug)]
pub enum SortBy {
    Date,
    Name,
    FileType,
    Size,
}

pub struct History {
    folder: PathBuf,
    entries: Vec<Entry>,
}

impl History {
    pub fn new(folder: PathBuf) -> Self {
        Self {
            folder,
            entries: Vec::new(),
        }
    }

    pub fn record(&mut self, policy: Retention, mut entry: Entry, data: &[u8]) -> io::Result<bool> {
        if !policy.enabled {
            return Ok(false);
        }
        let mut parts = Path::new(&entry.name).components();
        if !matches!(parts.next(), Some(Component::Normal(name)) if name == entry.name.as_str())
            || parts.next().is_some()
            || entry.name.contains([':', '/', '\\'])
        {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        fs::create_dir_all(&self.folder)?;
        let path = self.folder.join(&entry.name);
        let mut file = fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&path)?;
        if let Err(error) = file.write_all(data) {
            drop(file);
            let _ = fs::remove_file(path);
            return Err(error);
        }
        entry.bytes = data.len() as u64;
        self.entries.push(entry);
        Ok(true)
    }

    /// Only remove files recorded by this index. Entries remain if removal fails.
    pub fn prune(&mut self, policy: Retention, now: u64) -> io::Result<()> {
        if !policy.enabled {
            return Ok(());
        }
        let mut newest: Vec<_> = (0..self.entries.len()).rev().collect();
        newest.sort_by_key(|&i| std::cmp::Reverse(self.entries[i].captured));
        let mut remove = vec![false; self.entries.len()];
        for (rank, i) in newest.into_iter().enumerate() {
            let age = now.saturating_sub(self.entries[i].captured);
            remove[i] = rank >= policy.max_count
                || (policy.max_age_seconds != 0 && age > policy.max_age_seconds);
        }
        let mut error = None;
        let mut flags = remove.into_iter();
        self.entries.retain(|entry| {
            if !flags.next().unwrap() {
                return true;
            }
            match fs::remove_file(self.folder.join(&entry.name)) {
                Ok(()) => false,
                Err(e) if e.kind() == io::ErrorKind::NotFound => false,
                Err(e) => {
                    error = Some(e);
                    true
                }
            }
        });
        error.map_or(Ok(()), Err)
    }

    pub fn find(&self, query: &str, sort: SortBy, descending: bool) -> Vec<&Entry> {
        let query = query.to_lowercase();
        let terms: Vec<_> = query.split_whitespace().collect();
        let mut entries: Vec<_> = self
            .entries
            .iter()
            .filter(|entry| {
                if terms.is_empty() {
                    return true;
                }
                let fields = [&entry.name, &entry.app, &entry.text].map(|v| v.to_lowercase());
                terms
                    .iter()
                    .all(|term| fields.iter().any(|field| field.contains(term)))
            })
            .collect();
        let key = |entry: &Entry| -> PathBuf { PathBuf::from(entry.name.to_lowercase()) };
        let compare = |a: &Entry, b: &Entry| -> Ordering {
            match sort {
                SortBy::Date => a.captured.cmp(&b.captured),
                SortBy::Name => key(a).cmp(&key(b)),
                SortBy::FileType => key(a).extension().cmp(&key(b).extension()),
                SortBy::Size => a.bytes.cmp(&b.bytes),
            }
        };
        entries.sort_by(|a, b| {
            if descending {
                compare(b, a)
            } else {
                compare(a, b)
            }
        });
        entries
    }
}
