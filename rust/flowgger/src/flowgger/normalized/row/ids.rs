use super::*;

/// A trace or span id as OTLP bytes, from supported encodings:
/// hex, hex of hex, the raw bytes, or base64. Empty when absent, invalid or
/// all zero.
pub(super) fn otel_id(value: Option<&Value>, length: usize) -> Vec<u8> {
    let Some(Value::String(text)) = value else {
        return Vec::new();
    };
    let raw = text.as_bytes();
    let id = if raw.len() == length * 2 {
        unhex(raw)
    } else if raw.len() == length * 4 {
        unhex(raw).and_then(|inner| unhex(&inner))
    } else {
        None
    };
    let id = id.or_else(|| {
        if raw.len() == length {
            Some(raw.to_vec())
        } else {
            base64::engine::general_purpose::STANDARD
                .decode(raw)
                .ok()
                .filter(|decoded| decoded.len() == length)
        }
    });
    id.filter(|id| id.iter().any(|byte| *byte != 0))
        .unwrap_or_default()
}

fn unhex(text: &[u8]) -> Option<Vec<u8>> {
    let digit = |byte: u8| char::from(byte).to_digit(16).map(|digit| digit as u8);
    text.chunks(2)
        .map(|pair| match pair {
            [high, low] => Some((digit(*high)? << 4) | digit(*low)?),
            _ => None,
        })
        .collect()
}
