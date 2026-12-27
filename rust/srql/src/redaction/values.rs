use super::DEFAULT_REDACTION_REPLACEMENT;

const AUTH_SCHEMES: &[&str] = &["Bearer", "Basic", "Digest", "Token"];

pub(super) fn skip_ws(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    i
}

/// Returns the end of the value rendering that starts at `start`.
pub(super) fn match_value(
    bytes: &[u8], start: usize, replacement: &str, cookie: bool,
) -> Option<usize> {
    match_already_redacted(bytes, start, replacement)
        .or_else(|| match_escaped_quoted(bytes, start))
        .or_else(|| match_binary_string(bytes, start))
        .or_else(|| match_byte_list(bytes, start))
        .or_else(|| match_braced(bytes, start))
        .or_else(|| match_charlist_sigil(bytes, start))
        .or_else(|| match_quoted(bytes, start, b'"', true))
        .or_else(|| match_quoted(bytes, start, b'\'', false))
        .or_else(|| match_bare(bytes, start, cookie))
}

fn match_already_redacted(bytes: &[u8], start: usize, replacement: &str) -> Option<usize> {
    for marker in [DEFAULT_REDACTION_REPLACEMENT, replacement] {
        let mb = marker.as_bytes();
        if mb.is_empty() || !bytes[start..].starts_with(mb) {
            continue;
        }
        let mut pos = start + mb.len();
        while pos < bytes.len() && bytes[pos] == b']' {
            pos += 1;
        }
        let after_ws = skip_ws(bytes, pos);
        if after_ws > pos {
            if let Some(end) = match_binary_string(bytes, after_ws) {
                return Some(end);
            }
            if let Some(end) = match_byte_list(bytes, after_ws) {
                return Some(end);
            }
        }
        return Some(pos);
    }
    None
}

/// A JSON-escaped string value, `\"...\"`, inside an already-encoded document.
fn match_escaped_quoted(bytes: &[u8], start: usize) -> Option<usize> {
    if !bytes[start..].starts_with(b"\\\"") {
        return None;
    }
    let mut pos = start + 2;
    while pos + 1 < bytes.len() {
        if bytes[pos] == b'\\' {
            let begin = pos;
            while bytes.get(pos) == Some(&b'\\') {
                pos += 1;
            }
            if bytes.get(pos) == Some(&b'"') && (pos - begin) % 4 == 1 {
                return Some(pos + 1);
            }
        }
        pos += 1;
    }
    None
}

fn match_binary_string(bytes: &[u8], start: usize) -> Option<usize> {
    if !bytes[start..].starts_with(b"<<\"") {
        return None;
    }
    let after_quote = match_quoted(bytes, start + 2, b'"', true)?;
    bytes[after_quote..]
        .starts_with(b">>")
        .then_some(after_quote + 2)
}

pub(super) fn match_byte_list(bytes: &[u8], start: usize) -> Option<usize> {
    if !bytes[start..].starts_with(b"<<") {
        return None;
    }
    let mut pos = start + 2;
    while pos < bytes.len() {
        if bytes[pos..].starts_with(b">>") {
            return Some(pos + 2);
        }
        let b = bytes[pos];
        if b.is_ascii_digit() || b.is_ascii_whitespace() || b == b',' || b == b'.' {
            pos += 1;
        } else {
            return None;
        }
    }
    None
}

fn match_braced(bytes: &[u8], start: usize) -> Option<usize> {
    if start >= bytes.len() {
        return None;
    }
    if bytes[start] == b'[' {
        return match_until_close(bytes, start);
    }

    let mut pos = start;
    if bytes[pos] == b'%' {
        pos = skip_struct_name(bytes, pos + 1);
    } else if bytes[pos] == b'#' {
        pos += 1;
    }
    if pos >= bytes.len() || bytes[pos] != b'{' {
        return None;
    }
    match_until_close(bytes, pos)
}

pub(super) fn quoted_end(bytes: &[u8], pos: usize) -> Option<usize> {
    match *bytes.get(pos)? {
        quote @ (b'"' | b'\'') => match_quoted(bytes, pos, quote, false),
        b'\\' => match_escaped_quoted(bytes, pos),
        _ => None,
    }
}

fn match_until_close(bytes: &[u8], mut pos: usize) -> Option<usize> {
    let mut closes = Vec::new();
    while pos < bytes.len() {
        match bytes[pos] {
            b'{' => closes.push(b'}'),
            b'[' => closes.push(b']'),
            b'}' | b']' => {
                if closes.pop()? != bytes[pos] {
                    return None;
                }
                if closes.is_empty() {
                    return Some(pos + 1);
                }
            }
            b'"' | b'\'' | b'\\' => {
                pos = quoted_end(bytes, pos)?;
                continue;
            }
            _ => {}
        }
        pos += 1;
    }
    None
}

fn skip_struct_name(bytes: &[u8], mut pos: usize) -> usize {
    while pos < bytes.len()
        && (bytes[pos].is_ascii_alphanumeric() || matches!(bytes[pos], b'_' | b'.'))
    {
        pos += 1;
    }
    pos
}

fn match_charlist_sigil(bytes: &[u8], start: usize) -> Option<usize> {
    if !bytes[start..].starts_with(b"~c\"") {
        return None;
    }
    match_quoted(bytes, start + 2, b'"', false)
}

fn match_quoted(bytes: &[u8], start: usize, quote: u8, allow_ellipsis: bool) -> Option<usize> {
    if start >= bytes.len() || bytes[start] != quote {
        return None;
    }
    let mut pos = start + 1;
    while pos < bytes.len() {
        if bytes[pos] == b'\\' {
            pos += 2;
            continue;
        }
        if bytes[pos] == quote {
            let mut end = pos + 1;
            if allow_ellipsis && bytes[end..].starts_with(b"...") {
                end += 3;
            }
            return Some(end);
        }
        pos += 1;
    }
    None
}

fn is_bare_stop(b: u8) -> bool {
    b.is_ascii_whitespace()
        || matches!(
            b,
            b',' | b';' | b'&' | b'"' | b'\'' | b'}' | b']' | b')' | b'>'
        )
}

fn starts_with_elixir_struct(bytes: &[u8], start: usize) -> bool {
    if start >= bytes.len() || bytes[start] != b'%' {
        return false;
    }
    let pos = skip_struct_name(bytes, start + 1);
    pos < bytes.len() && bytes[pos] == b'{'
}

fn header_end(bytes: &[u8], start: usize) -> Option<usize> {
    let braced = bytes[..start].iter().rev().find(|&&b| matches!(b, b'{' | b'}' | b'\n')) == Some(&b'{');
    let mut pos = start;
    while let Some(&b) = bytes.get(pos) {
        match b {
            b'\r' | b'\n' => break,
            b'}' if braced => break,
            b'\\' if matches!(bytes.get(pos + 1), Some(b'r' | b'n')) => break,
            b'"' | b'\\' if pos > start && bytes[start..pos].iter().rev()
                .find(|c| !c.is_ascii_whitespace()) == Some(&b'=') =>
            {
                if let Some(end) = quoted_end(bytes, pos)
                    && !bytes[pos..end].contains(&b'\n')
                    && !matches!(bytes.get(end), Some(c) if c.is_ascii_alphanumeric())
                {
                    pos = end;
                    continue;
                }
                break;
            }
            b'"' | b'\\' => break,
            _ => {}
        }
        pos += 1;
    }
    (pos > start).then_some(pos)
}

fn match_bare(bytes: &[u8], start: usize, cookie: bool) -> Option<usize> {
    if cookie {
        return header_end(bytes, start);
    }
    let mut pos = start;
    let mut after_scheme = false;
    for scheme in AUTH_SCHEMES {
        let sb = scheme.as_bytes();
        if bytes.len() > pos + sb.len() && bytes[pos..pos + sb.len()].eq_ignore_ascii_case(sb) {
            let after_ws = skip_ws(bytes, pos + sb.len());
            if after_ws > pos + sb.len() {
                if *scheme == "Digest" {
                    return header_end(bytes, start);
                }
                pos = after_ws;
                after_scheme = true;
                break;
            }
        }
    }
    if after_scheme {
        let quoted = match_escaped_quoted(bytes, pos)
            .or_else(|| match_quoted(bytes, pos, b'"', false))
            .or_else(|| match_quoted(bytes, pos, b'\'', false));
        if quoted.is_some() {
            return quoted;
        }
    }
    if pos >= bytes.len() || starts_with_elixir_struct(bytes, pos) {
        return None;
    }
    let first = bytes[pos];
    if is_bare_stop(first) || matches!(first, b'#' | b'{' | b'[') {
        return None;
    }
    pos += 1;
    while pos < bytes.len() && !is_bare_stop(bytes[pos]) {
        pos += 1;
    }
    Some(pos)
}
