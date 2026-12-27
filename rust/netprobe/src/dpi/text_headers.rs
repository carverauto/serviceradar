//! Bounded, zero-panic header helpers shared by text-framed Phase 1 dissectors.

pub const MAX_SNAP_BYTES: usize = 2048;
pub const MAX_HEADER_LINES: usize = 32;
pub const MAX_TOKEN_LEN: usize = 128;

/// Slice a packet payload to the hard inspection ceiling.
#[inline]
pub fn bounded_slice(payload: &[u8]) -> &[u8] {
    &payload[..payload.len().min(MAX_SNAP_BYTES)]
}

/// Split a bounded ASCII/UTF-8 header section into its start line and remaining
/// header lines (capped at `MAX_HEADER_LINES`).
pub fn split_header_block(payload: &[u8]) -> Option<(&str, &str)> {
    let slice = bounded_slice(payload);
    let end = find_header_end(slice).unwrap_or(slice.len());
    let text = std::str::from_utf8(&slice[..end]).ok()?;
    let (first_line, rest) = match text.split_once('\n') {
        Some((first, rest)) => (first, rest),
        None => (text, ""),
    };
    let first_line = first_line.trim_end_matches('\r');
    if first_line.is_empty() {
        return None;
    }
    Some((first_line, rest))
}

/// Iterate up to `MAX_HEADER_LINES` `(name, value)` pairs without allocating.
pub fn iter_headers(headers: &str) -> impl Iterator<Item = (&str, &str)> {
    headers
        .lines()
        .take(MAX_HEADER_LINES)
        .filter_map(|line| line.trim_end_matches('\r').split_once(':'))
        .map(|(name, value)| (name.trim(), value.trim()))
        .filter(|(name, value)| !name.is_empty() && !value.is_empty())
}

/// Look up the first header matching `target` (ASCII case-insensitive), returning
/// a printable, length-capped token.
pub fn header_token(headers: &str, target: &str) -> Option<String> {
    iter_headers(headers)
        .find(|(name, _)| name.eq_ignore_ascii_case(target))
        .and_then(|(_, value)| sanitize_token(value, MAX_TOKEN_LEN))
}

/// Strip ASCII control characters, trim whitespace, and cap length on a UTF-8
/// boundary so untrusted wire text cannot inject log/control sequences or grow
/// unboundedly.
pub fn sanitize_token(raw: &str, max_len: usize) -> Option<String> {
    let mut out = String::new();
    for ch in raw.trim().chars() {
        if ch.is_control() {
            continue;
        }
        if out.len() + ch.len_utf8() > max_len {
            break;
        }
        out.push(ch);
    }
    let trimmed = out.trim();
    if trimmed.is_empty() {
        None
    } else if trimmed.len() == out.len() {
        Some(out)
    } else {
        Some(trimmed.to_owned())
    }
}

/// Sanitize raw bytes as printable UTF-8 (lossy) capped at `max_len`.
pub fn sanitize_bytes(raw: &[u8], max_len: usize) -> Option<String> {
    let capped = &raw[..raw.len().min(max_len)];
    let text = String::from_utf8_lossy(capped);
    sanitize_token(&text, max_len)
}

pub fn find_header_end(slice: &[u8]) -> Option<usize> {
    let mut idx = 0usize;
    while idx + 1 < slice.len() {
        if idx + 3 < slice.len() && &slice[idx..idx + 4] == b"\r\n\r\n" {
            return Some(idx);
        }
        if &slice[idx..idx + 2] == b"\n\n" {
            return Some(idx);
        }
        idx += 1;
    }
    None
}
