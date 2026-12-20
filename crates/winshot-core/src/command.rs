#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct PostCapture {
    pub copy: bool,
    pub save: bool,
    pub edit: bool,
    pub pin: bool,
    pub thumbnail: bool,
}

impl PostCapture {
    fn parse(value: &str) -> Option<Self> {
        let mut out = Self::default();
        for token in value.split(|c: char| c == ',' || c == '+' || c.is_whitespace()) {
            match token.to_ascii_lowercase().as_str() {
                "copy" => out.copy = true,
                "save" => out.save = true,
                "edit" | "annotate" => out.edit = true,
                "pin" => out.pin = true,
                "thumbnail" | "overlay" => out.thumbnail = true,
                _ => {}
            }
        }
        (out != Self::default()).then_some(out)
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct CaptureOptions {
    pub then: Option<PostCapture>,
    pub delay_seconds: Option<u8>,
}

impl CaptureOptions {
    pub fn parse(url: &str) -> Self {
        let raw = url.trim().trim_matches('"');
        let mut result = Self::default();
        if !raw
            .get(..10)
            .is_some_and(|s| s.eq_ignore_ascii_case("winshot://"))
        {
            return result;
        }
        let Some((_, query)) = raw.split('#').next().unwrap().split_once('?') else {
            return result;
        };
        for field in query.split(['&', ';']) {
            let Some((key, value)) = field.split_once('=') else {
                continue;
            };
            let Some(value) = unescape(value.trim()) else {
                continue;
            };
            if key.trim().eq_ignore_ascii_case("then") {
                result.then = PostCapture::parse(&value).or(result.then);
            } else if ["delay", "delayed"]
                .iter()
                .any(|k| key.trim().eq_ignore_ascii_case(k))
            {
                result.delay_seconds = value
                    .parse::<i32>()
                    .ok()
                    .filter(|n| *n > 0)
                    .map(|n| n.min(60) as u8);
            }
        }
        result
    }

    pub fn actions(self, defaults: PostCapture) -> PostCapture {
        self.then.unwrap_or(defaults)
    }
}

fn unescape(input: &str) -> Option<String> {
    let mut out = Vec::with_capacity(input.len());
    let mut bytes = input.bytes();
    let hex = |c: u8| char::from(c).to_digit(16).map(|v| v as u8);
    while let Some(byte) = bytes.next() {
        out.push(if byte == b'%' {
            hex(bytes.next()?)? * 16 + hex(bytes.next()?)?
        } else {
            byte
        });
    }
    String::from_utf8(out).ok()
}
