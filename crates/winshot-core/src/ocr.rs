use crate::{Error, Result, geometry::Rect};
use std::ops::Range;

#[derive(Clone, Copy, Debug)]
pub enum Orientation {
    Upright,
    Clockwise,
    UpsideDown,
    CounterClockwise,
}

#[derive(Clone, Debug)]
pub struct Word {
    pub bounds: Rect,
    pub text: String,
}

pub struct Line {
    pub bounds: Rect,
    pub words: Vec<Word>,
}

fn upright(rect: Rect, page: Rect, orientation: Orientation) -> Result<(i32, i32)> {
    if rect.intersect(page) != Some(rect) {
        return Err(Error::InvalidInput);
    }
    let (right, bottom) = rect.edges().ok_or(Error::InvalidInput)?;
    let (pr, pb) = page.edges().ok_or(Error::InvalidInput)?;
    let (x, y) = (rect.x - page.x, rect.y - page.y);
    Ok(match orientation {
        Orientation::Upright => (y, x),
        Orientation::Clockwise => (pr - right, y),
        Orientation::UpsideDown => (pb - bottom, pr - right),
        Orientation::CounterClockwise => (x, pb - bottom),
    })
}

/// Order recognized lines and their words by the reading coordinates of the page.
pub fn reading_order(lines: &[Line], page: Rect, orientation: Orientation) -> Result<Vec<String>> {
    let mut ordered = lines
        .iter()
        .map(|line| Ok((upright(line.bounds, page, orientation)?, line)))
        .collect::<Result<Vec<_>>>()?;
    ordered.sort_by_key(|&(position, _)| position);
    ordered
        .into_iter()
        .map(|(_, line)| {
            let mut words = line
                .words
                .iter()
                .map(|word| {
                    let (_, left) = upright(word.bounds, page, orientation)?;
                    Ok((left, word.text.as_str()))
                })
                .collect::<Result<Vec<_>>>()?;
            words.sort_by_key(|&(left, _)| left);
            Ok(words
                .into_iter()
                .map(|(_, text)| text)
                .collect::<Vec<_>>()
                .join(" "))
        })
        .collect()
}

pub fn clipboard_text(lines: &[&str], codes: &[&str], join_lines: bool) -> String {
    let text = lines.join(if join_lines { " " } else { "\n" });
    let text = text.trim();
    if codes.is_empty() {
        return text.to_owned();
    }
    let codes = codes.join("\n");
    if text.is_empty() {
        codes
    } else {
        format!("{text}\n\n{codes}")
    }
}

/// Find HTTP(S) spans for linking. Byte ranges refer to the original OCR text.
pub fn links(text: &str, enabled: bool) -> Vec<Range<usize>> {
    if !enabled {
        return Vec::new();
    }
    let mut matches = Vec::new();
    for (start, c) in text.char_indices() {
        if !matches!(c, 'h' | 'H')
            || text[..start]
                .chars()
                .next_back()
                .is_some_and(|c| c.is_alphanumeric() || matches!(c, '_' | '/' | '@'))
        {
            continue;
        }
        let rest = &text[start..];
        let prefix = ["https://", "http://"].into_iter().find(|p| {
            rest.get(..p.len())
                .is_some_and(|s| s.eq_ignore_ascii_case(p))
        });
        let Some(prefix) = prefix else { continue };
        let raw = rest
            .split(|c: char| c.is_whitespace() || matches!(c, '<' | '>' | '"' | '“' | '”'))
            .next()
            .unwrap();
        let mut candidate = raw;
        loop {
            let last = candidate.chars().next_back().unwrap();
            let opening = match last {
                ')' => '(',
                ']' => '[',
                '}' => '{',
                _ => '\0',
            };
            if matches!(last, '.' | ',' | ';' | ':' | '!' | '?' | '\'' | '’')
                || (opening != '\0'
                    && candidate.matches(last).count() > candidate.matches(opening).count())
            {
                candidate = &candidate[..candidate.len() - last.len_utf8()];
            } else {
                break;
            }
        }
        let authority = candidate
            .get(prefix.len()..)
            .unwrap_or_default()
            .split(['/', '?', '#'])
            .next()
            .unwrap_or_default();
        if authority.chars().any(char::is_alphanumeric)
            && !authority.contains(['@', '\\', '%', '(', ')'])
        {
            matches.push(start..start + candidate.len());
        }
    }
    matches
}
