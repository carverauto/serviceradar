use super::BUILTIN_SENSITIVE_KEYS;

/// Which key names a redaction pass treats as sensitive.
#[derive(Clone, Copy)]
pub(super) struct KeyMatcher<'a> {
    pub builtin: bool,
    pub extras: &'a [String],
}

impl KeyMatcher<'_> {
    pub fn is_active(&self) -> bool {
        self.builtin || !self.extras.is_empty()
    }

    /// `normalized` is lowercase with `_` as the only separator.
    pub fn matches(&self, normalized: &str) -> bool {
        (self.builtin
            && BUILTIN_SENSITIVE_KEYS
                .iter()
                .any(|key| key_matches(normalized, key)))
            || self.extras.iter().any(|key| key_matches(normalized, key))
    }
}

/// `normalized` names `key` exactly or ends with `_<key>`.
pub(super) fn key_matches(normalized: &str, key: &str) -> bool {
    normalized == key
        || normalized
            .strip_suffix(key)
            .is_some_and(|prefix| prefix.ends_with('_'))
}

/// Lowercases `key` and folds every run of non-alphanumeric, non-`_` characters
/// into one `_`. A key with no alphanumeric character has no normal form.
pub(super) fn normalize_key(key: &str) -> Option<String> {
    let trimmed = key.trim();
    let mut out = String::with_capacity(trimmed.len());
    let mut prev_underscore = false;
    let mut has_alphanumeric = false;
    for ch in trimmed.chars() {
        let lower = ch.to_ascii_lowercase();
        if lower.is_ascii_alphanumeric() || lower == '_' {
            has_alphanumeric |= lower.is_ascii_alphanumeric();
            out.push(lower);
            prev_underscore = lower == '_';
        } else if !prev_underscore {
            out.push('_');
            prev_underscore = true;
        }
    }
    has_alphanumeric.then_some(out)
}

/// Normalizes a key token scanned from text (`[A-Za-z0-9_-]+`).
pub(super) fn normalize_token(token: &[u8]) -> Option<String> {
    if !token.iter().any(u8::is_ascii_alphanumeric) {
        return None;
    }
    Some(
        token
            .iter()
            .map(|&b| {
                if b == b'-' {
                    '_'
                } else {
                    b.to_ascii_lowercase() as char
                }
            })
            .collect(),
    )
}

/// Case-insensitive substring test without allocating.
pub(super) fn contains_ignore_case(haystack: &[u8], needle: &[u8]) -> bool {
    !needle.is_empty()
        && haystack.len() >= needle.len()
        && haystack
            .windows(needle.len())
            .any(|window| window.eq_ignore_ascii_case(needle))
}
