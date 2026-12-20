use miniz_oxide::inflate::{
    TINFLStatus,
    core::{
        DecompressorOxide, decompress, inflate_flags::TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF,
    },
};
use std::io::{self, Write};

use crate::{Error, Result, pixels::IMAGE_BUDGET};

/// The v1 writer emits stored ZIP entries. The reader still accepts compressed
/// legacy entries through the ZIP library. PNG entries already carry compression.
#[derive(Default)]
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
            return Err(io::Error::other("project byte budget exceeded"));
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
    pub(super) fn entry(
        &mut self,
        name: &str,
        write: &mut dyn FnMut(&mut dyn Write) -> Result<()>,
    ) -> Result<()> {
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
        Ok(())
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

use std::{borrow::Cow, collections::HashMap};

pub(super) struct Archive<'a> {
    bytes: &'a [u8],
    files: HashMap<&'a [u8], File>,
    directory_start: usize,
}

struct File {
    offset: usize,
    compressed: usize,
    size: usize,
    crc: u32,
    flags: u16,
    method: u16,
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
        let mut files = HashMap::with_capacity(count);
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
            files.insert(
                name,
                File {
                    size,
                    compressed,
                    offset: base.checked_add(offset).ok_or(Error::InvalidData)?,
                    crc: word(header, 16)?,
                    flags: short(header, 8)?,
                    method: short(header, 10)?,
                },
            );
        }
        Ok(Self {
            bytes,
            files,
            directory_start,
        })
    }

    pub(super) fn image_count(&self) -> usize {
        self.files
            .keys()
            .filter_map(|name| {
                let index = name.strip_prefix(b"images/")?.strip_suffix(b".png")?;
                let index = std::str::from_utf8(index).ok()?.parse::<usize>().ok()?;
                Some(index.saturating_add(1))
            })
            .max()
            .unwrap_or(0)
    }

    pub(super) fn read(
        &self,
        name: &[u8],
        cap: usize,
        remaining: &mut usize,
    ) -> Result<Cow<'a, [u8]>> {
        let file = self.files.get(name).ok_or(Error::InvalidData)?;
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
            || slice(self.bytes, file.offset + 30, name_len)? != name
        {
            return Err(Error::InvalidData);
        }
        let entry = slice(&self.bytes[..self.directory_start], start, file.compressed)?;
        let data = match file.method {
            0 if entry.len() == file.size => Cow::Borrowed(entry),
            8 => {
                let mut bytes = vec![0; file.size];
                let (status, consumed, written) = decompress(
                    &mut DecompressorOxide::new(),
                    entry,
                    &mut bytes,
                    0,
                    TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF,
                );
                if status != TINFLStatus::Done || consumed != entry.len() || written != file.size {
                    return Err(Error::InvalidData);
                }
                Cow::Owned(bytes)
            }
            _ => return Err(Error::InvalidData),
        };
        if data.len() != file.size || crc32fast::hash(&data) != file.crc {
            return Err(Error::InvalidData);
        }
        *remaining -= file.size;
        Ok(data)
    }
}
