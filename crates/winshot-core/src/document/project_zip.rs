use std::{
    io::{self, Write},
    ops::Range,
};

use crate::{
    Error, Result,
    pixels::{self, IMAGE_BUDGET, Image},
};

/// The v1 writer emits stored ZIP entries. The reader still accepts compressed
/// legacy entries. PNG entries already carry compression.
pub(super) struct ProjectZip {
    bytes: Vec<u8>,
    directory: Vec<u8>,
    count: u16,
}

struct Entry<'a> {
    bytes: &'a mut Vec<u8>,
    crc: crc32fast::Hasher,
}

impl Write for Entry<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if bytes.len() > IMAGE_BUDGET.saturating_sub(self.bytes.len()) {
            return Err(io::ErrorKind::FileTooLarge.into());
        }
        self.crc.update(bytes);
        self.bytes.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl ProjectZip {
    pub(super) fn new(entries: usize, json_bytes: usize) -> Self {
        Self {
            bytes: Vec::with_capacity(json_bytes + 512),
            directory: Vec::with_capacity(entries * 64),
            count: 0,
        }
    }

    pub(super) fn image(&mut self, name: &str, image: &Image) -> Result<()> {
        if let Some(png) = image.cached_project_png() {
            self.entry(name, &mut |output| {
                output.write_all(png).map_err(|_| Error::InvalidData)
            })?;
        } else {
            let data = self.entry(name, &mut |output| pixels::write_png(image.view(), output))?;
            image.cache_project_png(&self.bytes[data]);
        }
        Ok(())
    }

    pub(super) fn entry(
        &mut self,
        name: &str,
        write: &mut dyn FnMut(&mut dyn Write) -> Result<()>,
    ) -> Result<Range<usize>> {
        let name = name.as_bytes();
        let name_len = u16::try_from(name.len()).map_err(|_| Error::Limit)?;
        let local_start = self.bytes.len();
        self.bytes.extend_from_slice(b"PK\x03\x04");
        // ZIP 2.0, stored, no flags, no extras, DOS date 1980-01-01.
        self.bytes
            .extend_from_slice(&[20, 0, 0, 0, 0, 0, 0, 0, 33, 0]);
        self.bytes.extend_from_slice(&[0; 12]); // Patched below with CRC and sizes.
        self.bytes.extend_from_slice(&name_len.to_le_bytes());
        self.bytes.extend_from_slice(&[0; 2]);
        self.bytes.extend_from_slice(name);
        let data_start = self.bytes.len();
        let mut entry = Entry {
            bytes: &mut self.bytes,
            crc: crc32fast::Hasher::new(),
        };
        write(&mut entry)?;
        let crc = entry.crc.finalize();
        let size = (self.bytes.len() - data_start) as u32;
        let header = &mut self.bytes[local_start + 14..local_start + 26];
        header[0..4].copy_from_slice(&crc.to_le_bytes());
        header[4..8].copy_from_slice(&size.to_le_bytes());
        header[8..12].copy_from_slice(&size.to_le_bytes());

        self.directory.extend_from_slice(b"PK\x01\x02");
        self.directory.extend_from_slice(&[20, 0]); // Version made by.
        self.directory
            .extend_from_slice(&self.bytes[local_start + 4..local_start + 30]);
        self.directory.extend_from_slice(&[0; 10]); // Comment, disk and attributes.
        self.directory
            .extend_from_slice(&(local_start as u32).to_le_bytes());
        self.directory.extend_from_slice(name);
        self.count = self.count.checked_add(1).ok_or(Error::Limit)?;
        Ok(data_start..self.bytes.len())
    }

    pub(super) fn finish(mut self) -> Result<Vec<u8>> {
        if self.bytes.len() + self.directory.len() + 22 > IMAGE_BUDGET {
            return Err(Error::Limit);
        }
        let offset = self.bytes.len() as u32;
        let length = self.directory.len() as u32;
        self.bytes.append(&mut self.directory);
        self.bytes.extend_from_slice(b"PK\x05\x06");
        self.bytes.extend_from_slice(&[0; 4]); // Single disk.
        self.bytes.extend_from_slice(&self.count.to_le_bytes());
        self.bytes.extend_from_slice(&self.count.to_le_bytes());
        self.bytes.extend_from_slice(&length.to_le_bytes());
        self.bytes.extend_from_slice(&offset.to_le_bytes());
        self.bytes.extend_from_slice(&[0; 2]);
        Ok(self.bytes)
    }
}

use std::borrow::Cow;

pub(super) struct Archive<'a> {
    bytes: &'a [u8],
    source: Option<File<'a>>,
    annotations: Option<File<'a>>,
    images: Vec<Option<File<'a>>>,
    directory_start: usize,
}

#[derive(Clone, Copy)]
struct File<'a> {
    name: &'a [u8],
    offset: usize,
    compressed: usize,
    size: usize,
    crc: u32,
    flags: u16,
    method: u16,
}

pub(super) enum Asset {
    Source,
    Annotations,
    Image(usize),
}

fn slice(bytes: &[u8], start: usize, len: usize) -> Result<&[u8]> {
    bytes
        .get(start..start.checked_add(len).ok_or(Error::InvalidData)?)
        .ok_or(Error::InvalidData)
}
fn short(bytes: &[u8], at: usize) -> Result<u16> {
    Ok(u16::from_le_bytes(slice(bytes, at, 2)?.try_into().unwrap()))
}
fn word(bytes: &[u8], at: usize) -> Result<u32> {
    Ok(u32::from_le_bytes(slice(bytes, at, 4)?.try_into().unwrap()))
}
fn wide(bytes: &[u8], at: usize) -> Result<usize> {
    usize::try_from(u64::from_le_bytes(slice(bytes, at, 8)?.try_into().unwrap()))
        .map_err(|_| Error::Limit)
}

impl<'a> Archive<'a> {
    pub(super) fn open(bytes: &'a [u8], entry_limit: usize) -> Result<Self> {
        let end = bytes.len().checked_sub(22).ok_or(Error::InvalidData)?;
        let start = end.saturating_sub(u16::MAX as usize);
        let eocd = (start..=end)
            .rev()
            .find(|&p| {
                bytes[p..p + 4] == *b"PK\x05\x06"
                    && short(bytes, p + 20).ok().map(usize::from) == Some(end - p)
            })
            .ok_or(Error::InvalidData)?;
        let footer = &bytes[eocd..];
        if short(footer, 4)? != 0 || short(footer, 6)? != 0 {
            return Err(Error::Unsupported);
        }
        let mut count = usize::from(short(footer, 10)?);
        let mut dir_len = word(footer, 12)? as usize;
        let mut dir_offset = word(footer, 16)? as usize;
        let mut dir_end = eocd;
        if let Some(locator) = eocd
            .checked_sub(20)
            .map(|p| &bytes[p..eocd])
            .filter(|locator| locator[..4] == *b"PK\x06\x07")
        {
            if word(locator, 4)? != 0 || word(locator, 16)? != 1 {
                return Err(Error::Unsupported);
            }
            dir_end = wide(locator, 8)?;
            let record = slice(bytes, dir_end, 56)?;
            if record[..4] != *b"PK\x06\x06"
                || word(record, 16)? != 0
                || word(record, 20)? != 0
                || wide(record, 24)? != wide(record, 32)?
            {
                return Err(Error::InvalidData);
            }
            count = wide(record, 32)?;
            dir_len = wide(record, 40)?;
            dir_offset = wide(record, 48)?;
        } else if usize::from(short(footer, 8)?) != count {
            return Err(Error::InvalidData);
        }
        if count > entry_limit {
            return Err(Error::Limit);
        }
        let directory_start = dir_end.checked_sub(dir_len).ok_or(Error::InvalidData)?;
        let base = directory_start
            .checked_sub(dir_offset)
            .ok_or(Error::InvalidData)?;
        let directory = &bytes[directory_start..dir_end];
        let mut source = None;
        let mut annotations = None;
        let mut images = Vec::new();
        let mut at = 0;
        for _ in 0..count {
            let header = slice(directory, at, 46)?;
            if header[..4] != *b"PK\x01\x02" || short(header, 34)? != 0 {
                return Err(Error::InvalidData);
            }
            let name_len = usize::from(short(header, 28)?);
            let extra_len = usize::from(short(header, 30)?);
            let comment_len = usize::from(short(header, 32)?);
            let name = slice(directory, at + 46, name_len)?;
            let extra = slice(directory, at + 46 + name_len, extra_len)?;
            at += 46 + name_len + extra_len + comment_len;
            if at > directory.len() {
                return Err(Error::InvalidData);
            }
            let mut size = word(header, 24)? as usize;
            let mut compressed = word(header, 20)? as usize;
            let mut offset = word(header, 42)? as usize;
            if [size, compressed, offset].contains(&(u32::MAX as usize)) {
                let mut remaining = extra;
                let zip64 = loop {
                    let tag = short(remaining, 0)?;
                    let length = usize::from(short(remaining, 2)?);
                    let field = slice(remaining, 4, length)?;
                    if tag == 1 {
                        break field;
                    }
                    remaining = &remaining[4 + length..];
                };
                let mut next = 0;
                for value in [&mut size, &mut compressed, &mut offset] {
                    if *value == u32::MAX as usize {
                        *value = wide(zip64, next)?;
                        next += 8;
                    }
                }
            }
            let file = File {
                name,
                size,
                compressed,
                offset: base.checked_add(offset).ok_or(Error::InvalidData)?,
                crc: word(header, 16)?,
                flags: short(header, 8)?,
                method: short(header, 10)?,
            };
            match name {
                b"source.png" => source = Some(file),
                b"annotations.json" => annotations = Some(file),
                _ => {
                    let Some(digits) = name
                        .strip_prefix(b"images/")
                        .and_then(|n| n.strip_suffix(b".png"))
                    else {
                        continue;
                    };
                    let Some(index) = std::str::from_utf8(digits)
                        .ok()
                        .and_then(|n| n.parse::<usize>().ok())
                    else {
                        continue;
                    };
                    if index >= entry_limit - 2 {
                        return Err(Error::Limit);
                    }
                    if index >= images.len() {
                        images.resize(index + 1, None);
                    }
                    // Count noncanonical names toward the archive length, but
                    // only an exact decimal filename identifies an asset.
                    if digits == b"0" || matches!(digits.first(), Some(b'1'..=b'9')) {
                        images[index] = Some(file);
                    }
                }
            }
        }
        Ok(Self {
            bytes,
            source,
            annotations,
            images,
            directory_start,
        })
    }

    pub(super) fn image_count(&self) -> usize {
        self.images.len()
    }

    pub(super) fn read(
        &self,
        asset: Asset,
        cap: usize,
        remaining: &mut usize,
    ) -> Result<Cow<'a, [u8]>> {
        let file = match asset {
            Asset::Source => self.source,
            Asset::Annotations => self.annotations,
            Asset::Image(index) => self.images.get(index).copied().flatten(),
        }
        .ok_or(Error::InvalidData)?;
        if file.size > cap.min(*remaining) {
            return Err(Error::Limit);
        }
        if file.flags & 0x2041 != 0 {
            return Err(Error::Unsupported);
        }
        let local = slice(&self.bytes[..self.directory_start], file.offset, 30)?;
        let name_len = usize::from(short(local, 26)?);
        let extra_len = usize::from(short(local, 28)?);
        let start = file.offset + 30 + name_len + extra_len;
        if local[..4] != *b"PK\x03\x04"
            || short(local, 8)? != file.method
            || slice(self.bytes, file.offset + 30, name_len)? != file.name
        {
            return Err(Error::InvalidData);
        }
        let entry = slice(&self.bytes[..self.directory_start], start, file.compressed)?;
        let data = match file.method {
            0 if entry.len() == file.size => Cow::Borrowed(entry),
            8 => Cow::Owned(inflate_entry(entry, file.size)?),
            _ => return Err(Error::InvalidData),
        };
        if data.len() != file.size || crc32fast::hash(&data) != file.crc {
            return Err(Error::InvalidData);
        }
        *remaining -= file.size;
        Ok(data)
    }
}

#[cold]
fn inflate_entry(entry: &[u8], size: usize) -> Result<Vec<u8>> {
    // ZIP stores raw DEFLATE. Supply the zlib framing expected by the same
    // decoder used for PNG. The caller checks the ZIP CRC on the output.
    let mut decoder = fdeflate::Decompressor::new();
    decoder.ignore_adler32();
    let mut bytes = vec![0; size];
    let mut read = |input, at| {
        decoder
            .read(input, &mut bytes, at, false)
            .map_err(|_| Error::InvalidData)
    };
    if read(&[0x78, 0x01], 0)? != (2, 0) || read(entry, 0)? != (entry.len(), size) {
        return Err(Error::InvalidData);
    }
    // Requiring the decoder to consume all four trailer bytes individually
    // catches any extra bytes after the DEFLATE stream despite read-ahead.
    for _ in 0..4 {
        if read(&[0], size)? != (1, 0) {
            return Err(Error::InvalidData);
        }
    }
    if !decoder.is_done() {
        return Err(Error::InvalidData);
    }
    Ok(bytes)
}
