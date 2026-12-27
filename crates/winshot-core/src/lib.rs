#![deny(unsafe_code)]

pub mod capture_history;
pub mod color;
pub mod command;
pub mod document;
pub mod geometry;
pub mod morph_icon;
pub mod naming;
pub mod ocr;
pub mod pixels;
pub mod qr;
pub mod scroll;
pub mod settings;
pub mod timeline;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Error {
    InvalidInput,
    InvalidData,
    Unsupported,
    Limit,
    Ambiguous,
    NotFound,
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for Error {}

pub type Result<T> = std::result::Result<T, Error>;
