use super::keys::{KeyMatcher, contains_ignore_case, normalize_key};
use super::values::{match_byte_list, match_value, quoted_end, skip_ws};
use std::borrow::Cow;

// Shortest substrings every built-in sensitive key (plus `key` for raw byte-list values) contains.
const KEY_FRAGMENTS: &[&str] = &[
    "authorization",
    "bearer",
    "cookie",
    "credential",
    "integrity",
    "jwt",
    "key",
    "passphrase",
    "passwd",
    "password",
    "pwd",
    "secret",
    "seed",
    "token",
];

#[derive(Clone, Copy)]
enum Pass {
    Assignment,
    Pair,
    RawKey,
}

/// Masks the values of sensitive `key=value`, `key: value`, `{:key, value}`
/// and raw `key: <<bytes>>` renderings in `text`.
pub(super) fn redact_text_with_replacement<'a>(
    text: &'a str,
    replacement: &str,
    matcher: KeyMatcher<'_>,
) -> Cow<'a, str> {
    if !matcher.is_active() || !may_hold_secret(text.as_bytes(), matcher) {
        return Cow::Borrowed(text);
    }
    let mut current = Cow::Borrowed(text);
    let passes: &[Pass] = if matcher.builtin {
        &[Pass::Assignment, Pass::Pair, Pass::RawKey]
    } else {
        &[Pass::Assignment, Pass::Pair]
    };
    for &pass in passes {
        if let Cow::Owned(next) = apply_pass(&current, replacement, pass, matcher) {
            current = Cow::Owned(next);
        }
    }
    current
}

fn may_hold_secret(bytes: &[u8], matcher: KeyMatcher<'_>) -> bool {
    if !bytes.iter().any(|&b| matches!(b, b'=' | b':' | b'{')) {
        return false;
    }
    let builtin_hit = matcher.builtin
        && KEY_FRAGMENTS
            .iter()
            .any(|fragment| contains_ignore_case(bytes, fragment.as_bytes()));
    builtin_hit
        || matcher.extras.iter().any(|extra| {
            extra
                .split('_')
                .filter(|segment| !segment.is_empty())
                .all(|segment| contains_ignore_case(bytes, segment.as_bytes()))
        })
}

fn apply_pass<'a>(
    text: &'a str,
    replacement: &str,
    pass: Pass,
    matcher: KeyMatcher<'_>,
) -> Cow<'a, str> {
    let bytes = text.as_bytes();
    let mut i = 0usize;
    let mut last_copied = 0usize;
    let mut out: Option<String> = None;

    while i < bytes.len() {
        let matched = match pass {
            Pass::Assignment => match_assignment(bytes, i, replacement, matcher),
            Pass::Pair => match_pair(bytes, i, replacement, matcher),
            Pass::RawKey => match_raw_key(bytes, i),
        };
        if let Some((value_start, value_end)) = matched {
            let value_slice = &text[value_start..value_end];
            let buf = out.get_or_insert_with(|| String::with_capacity(text.len()));
            buf.push_str(&text[last_copied..value_start]);
            push_masked(buf, value_slice, replacement);
            last_copied = value_end;
            i = value_end;
        } else {
            i += text[i..].chars().next().map_or(1, char::len_utf8);
        }
    }

    match out {
        None => Cow::Borrowed(text),
        Some(mut buf) => {
            buf.push_str(&text[last_copied..]);
            Cow::Owned(buf)
        }
    }
}

fn push_masked(buf: &mut String, value: &str, replacement: &str) {
    let (open, close) = if value.starts_with("<<\"") {
        ("<<\"", "\">>")
    } else if value.starts_with("\\\"") {
        ("\\\"", "\\\"")
    } else if value.starts_with('"') {
        ("\"", "\"")
    } else {
        ("", "")
    };
    buf.push_str(open);
    buf.push_str(replacement);
    buf.push_str(close);
}

fn is_token_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'-'
}

/// Skips an optional `"`, `'` or JSON-escaped `\"` around a key.
fn skip_key_quote(bytes: &[u8], pos: usize) -> usize {
    match bytes.get(pos) {
        Some(b'"' | b'\'') => pos + 1,
        Some(b'\\') if bytes.get(pos + 1) == Some(&b'"') => pos + 2,
        _ => pos,
    }
}

fn match_separator(bytes: &[u8], i: usize) -> Option<usize> {
    let i = skip_ws(bytes, i);
    if i + 1 < bytes.len() && bytes[i] == b'=' && bytes[i + 1] == b'>' {
        return Some(skip_ws(bytes, i + 2));
    }
    if i < bytes.len() && matches!(bytes[i], b':' | b'=') {
        return Some(skip_ws(bytes, i + 1));
    }
    None
}

fn is_key_byte(b: u8) -> bool {
    is_token_byte(b) || b == b'.'
}

fn match_sensitive_token(bytes: &[u8], start: usize, matcher: KeyMatcher<'_>) -> Option<(usize, bool)> {
    let inner = skip_key_quote(bytes, start);
    let (end, next) = if inner != start {
        let next = quoted_end(bytes, start)?;
        (next - (inner - start), next)
    } else {
        let mut end = start;
        while end < bytes.len() && is_key_byte(bytes[end]) {
            end += 1;
        }
        (end, end)
    };
    let key = std::str::from_utf8(&bytes[inner..end]).ok()?;
    let normalized = normalize_key(key)?;
    matcher.matches(&normalized).then_some((next, super::keys::key_matches(&normalized, "cookie")))
}

fn match_assignment(
    bytes: &[u8],
    start: usize,
    replacement: &str,
    matcher: KeyMatcher<'_>,
) -> Option<(usize, usize)> {
    if start > 0 && is_key_byte(bytes[start - 1]) {
        return None;
    }
    let (pos, cookie) = match_sensitive_token(bytes, start, matcher)?;
    let value_start = match_separator(bytes, pos)?;
    let value_end = match_value(bytes, value_start, replacement, cookie)?;
    Some((value_start, value_end))
}

fn match_pair(
    bytes: &[u8],
    start: usize,
    replacement: &str,
    matcher: KeyMatcher<'_>,
) -> Option<(usize, usize)> {
    if bytes[start] != b'{' {
        return None;
    }
    let mut pos = skip_ws(bytes, start + 1);
    if pos < bytes.len() && bytes[pos] == b':' {
        pos += 1;
    }
    let (end, cookie) = match_sensitive_token(bytes, pos, matcher)?;
    pos = skip_ws(bytes, end);
    if pos >= bytes.len() || bytes[pos] != b',' {
        return None;
    }
    let value_start = skip_ws(bytes, pos + 1);
    let value_end = match_value(bytes, value_start, replacement, cookie)?;
    Some((value_start, value_end))
}

fn match_raw_key(bytes: &[u8], start: usize) -> Option<(usize, usize)> {
    if start > 0 && is_token_byte(bytes[start - 1]) {
        return None;
    }
    let mut pos = skip_key_quote(bytes, start);
    if pos + 3 > bytes.len() || !bytes[pos..pos + 3].eq_ignore_ascii_case(b"key") {
        return None;
    }
    pos = skip_key_quote(bytes, pos + 3);
    let value_start = match_separator(bytes, pos)?;
    let value_end = match_byte_list(bytes, value_start)?;
    Some((value_start, value_end))
}
