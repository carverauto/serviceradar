//! `Nats-Msg-Id` derivation for published OTLP chunks.
//!
//! The id is derived from the chunk itself (signal, subject, sender identity
//! and encoded payload), so republishing the same logical chunk — for example
//! when an export is retried after a partial failure — carries the same id and
//! JetStream drops the duplicate within the stream's duplicate window.

use std::hash::{DefaultHasher, Hash, Hasher};

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Fixed stack buffer size for `"otel-{signal}-{32 hex chars}"` message IDs.
pub(crate) const MSG_ID_BUF_LEN: usize = 96;

/// Zero-allocation content-derived message id formatter for supported short
/// OTLP/RUM signals. Writes `"otel-{signal}-{32 hex chars}"` into `out`.
pub(crate) fn format_chunk_msg_id<'a>(
    signal: &str,
    subject: &str,
    identity: Option<&str>,
    payload: &[u8],
    index: usize,
    out: &'a mut [u8; MSG_ID_BUF_LEN],
) -> &'a [u8] {
    let needed = 5 + signal.len() + 1 + 32;
    assert!(
        needed <= out.len(),
        "OTEL signal literal '{signal}' exceeds bounded msg-id buffer ({needed} > {})",
        out.len()
    );
    let mut words = [0u64; 2];
    for (salt, word) in words.iter_mut().enumerate() {
        let mut hasher = DefaultHasher::new();
        salt.hash(&mut hasher);
        signal.hash(&mut hasher);
        subject.hash(&mut hasher);
        identity.hash(&mut hasher);
        (index as u64).hash(&mut hasher);
        payload.hash(&mut hasher);
        *word = hasher.finish();
    }
    out[..5].copy_from_slice(b"otel-");
    let sig_end = 5 + signal.len();
    out[5..sig_end].copy_from_slice(signal.as_bytes());
    out[sig_end] = b'-';
    let mut pos = sig_end + 1;
    for word in words {
        for b in word.to_be_bytes() {
            out[pos] = HEX_LOWER[(b >> 4) as usize];
            out[pos + 1] = HEX_LOWER[(b & 0x0f) as usize];
            pos += 2;
        }
    }
    &out[..pos]
}
