//! Reversible encoding of arbitrary partition names into a single NATS subject token.
//!
//! Trap subjects have the fixed layout `traps.snmp.v1.<partition>.b<000..127>`.
//! NATS tokens cannot contain `.`, `*`, `>`, whitespace, or control bytes.
//! Characters in `[A-Za-z0-9-]` pass through unchanged so ordinary partition
//! names like `default` and `site01` remain readable; `_` and every other byte
//! encode as `_xx` using lowercase hexadecimal.

use crate::block::Block;
use std::borrow::Cow;
use std::fmt;

/// Subject prefix for normalized SNMP trap batches.
pub const SNMP_TRAPS_SUBJECT_PREFIX: &str = "traps.snmp.v1.";

/// Error returned when decoding an invalid partition token.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PartitionTokenError {
    Empty,
    InvalidByte(u8),
    TruncatedEscape,
    InvalidEscape,
    InvalidUtf8,
    InvalidBlock,
}

impl fmt::Display for PartitionTokenError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Empty => f.write_str("partition token is empty"),
            Self::InvalidByte(byte) => write!(f, "invalid byte 0x{byte:02x} in partition token"),
            Self::TruncatedEscape => f.write_str("truncated escape sequence in partition token"),
            Self::InvalidEscape => f.write_str("invalid escape sequence in partition token"),
            Self::InvalidBlock => f.write_str("invalid trap block"),
            Self::InvalidUtf8 => f.write_str("decoded partition token is not valid UTF-8"),
        }
    }
}

impl std::error::Error for PartitionTokenError {}

#[inline]
fn is_plain_token_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'-'
}

/// Encodes `partition` into a single NATS-safe subject token.
///
/// The encoding is bijective on UTF-8 strings: calling
/// [`decode_partition_token`] on the result returns the exact original string.
/// Panics only if `partition` is empty.
pub fn encode_partition_token(partition: &str) -> String {
    assert!(!partition.is_empty(), "partition name must not be empty");
    let mut out = String::with_capacity(partition.len());
    encode_partition_token_into(partition, &mut out);
    out
}

/// Appends the encoded form of `partition` to `out` without allocating when
/// `out` already has enough capacity.
pub fn encode_partition_token_into(partition: &str, out: &mut String) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    for &byte in partition.as_bytes() {
        if is_plain_token_byte(byte) {
            out.push(byte as char);
        } else {
            out.push('_');
            out.push(HEX[(byte >> 4) as usize] as char);
            out.push(HEX[(byte & 0x0f) as usize] as char);
        }
    }
}

/// Decodes a token produced by [`encode_partition_token`] back to its original
/// UTF-8 partition name.
pub fn decode_partition_token(token: &str) -> Result<String, PartitionTokenError> {
    if token.is_empty() {
        return Err(PartitionTokenError::Empty);
    }
    let bytes = token.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut idx = 0;
    while idx < bytes.len() {
        let byte = bytes[idx];
        if byte == b'_' {
            let Some(&hi) = bytes.get(idx + 1) else {
                return Err(PartitionTokenError::TruncatedEscape);
            };
            let Some(&lo) = bytes.get(idx + 2) else {
                return Err(PartitionTokenError::TruncatedEscape);
            };
            let (Some(hi_val), Some(lo_val)) = (hex_nibble(hi), hex_nibble(lo)) else {
                return Err(PartitionTokenError::InvalidEscape);
            };
            let original = (hi_val << 4) | lo_val;
            // Reject non-canonical escapes of bytes that should have been plain.
            if is_plain_token_byte(original) {
                return Err(PartitionTokenError::InvalidEscape);
            }
            decoded.push(original);
            idx += 3;
        } else if is_plain_token_byte(byte) {
            decoded.push(byte);
            idx += 1;
        } else {
            return Err(PartitionTokenError::InvalidByte(byte));
        }
    }
    String::from_utf8(decoded).map_err(|_| PartitionTokenError::InvalidUtf8)
}

#[inline]
fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        _ => None,
    }
}

/// Builds the subject `traps.snmp.v1.<encoded_partition>.b<block>`.
pub fn trap_subject(partition: &str, block: Block) -> String {
    use std::fmt::Write as _;
    let mut out = String::with_capacity(SNMP_TRAPS_SUBJECT_PREFIX.len() + partition.len() + 5);
    out.push_str(SNMP_TRAPS_SUBJECT_PREFIX);
    encode_partition_token_into(partition, &mut out);
    let _ = write!(&mut out, ".{block}");
    out
}

/// Extracts and decodes the partition token from a `traps.snmp.v1.<part>.b<NNN>` subject.
///
/// Ordinary ASCII partition names borrow directly from the subject.
pub fn parse_trap_subject_partition(subject: &str) -> Result<Cow<'_, str>, PartitionTokenError> {
    let rest = subject
        .strip_prefix(SNMP_TRAPS_SUBJECT_PREFIX)
        .ok_or(PartitionTokenError::Empty)?;
    let (token, block) = rest
        .split_once('.')
        .ok_or(PartitionTokenError::InvalidBlock)?;
    let [b'b', a @ b'0'..=b'9', b @ b'0'..=b'9', c @ b'0'..=b'9'] = *block.as_bytes() else {
        return Err(PartitionTokenError::InvalidBlock);
    };
    let index = usize::from(a - b'0') * 100 + usize::from(b - b'0') * 10 + usize::from(c - b'0');
    if index >= Block::COUNT {
        return Err(PartitionTokenError::InvalidBlock);
    }
    if !token.is_empty() && token.bytes().all(is_plain_token_byte) {
        Ok(Cow::Borrowed(token))
    } else {
        decode_partition_token(token).map(Cow::Owned)
    }
}
