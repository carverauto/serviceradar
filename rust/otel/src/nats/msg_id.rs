//! `Nats-Msg-Id` derivation for published OTLP chunks.
//!
//! The id is derived from the chunk itself (signal, subject, sender identity
//! and encoded payload), so republishing the same logical chunk — for example
//! when an export is retried after a partial failure — carries the same id and
//! JetStream drops the duplicate within the stream's duplicate window.

use std::hash::{DefaultHasher, Hash, Hasher};

#[cfg(test)]
use crate::output::INGEST_IDENTITY_HEADER;

/// Canonical JetStream deduplication header name.
#[cfg(test)]
pub(super) const NATS_MSG_ID_HEADER: &str = "Nats-Msg-Id";

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Zero-allocation content-derived message id writer for one logical chunk.
/// Writes `"otel-{signal}-{32 hex chars}"` into `out` when it fits, returning
/// the written byte length; callers only fall back to heap formatting if
/// `signal.len()` exceeds `out.len() - 38`.
pub(super) fn chunk_msg_id_into(
    signal: &str,
    subject: &str,
    identity: Option<&str>,
    payload: &[u8],
    index: usize,
    out: &mut [u8],
) -> Option<usize> {
    let needed = 5 + signal.len() + 1 + 32;
    if out.len() < needed {
        return None;
    }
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
    Some(pos)
}

/// Content-derived message id for one logical chunk.
pub(super) fn chunk_msg_id(
    signal: &str,
    subject: &str,
    identity: Option<&str>,
    payload: &[u8],
    index: usize,
) -> String {
    let mut buf = [0u8; 96];
    if let Some(len) = chunk_msg_id_into(signal, subject, identity, payload, index, &mut buf) {
        return std::str::from_utf8(&buf[..len])
            .expect("ascii hex msg id")
            .to_owned();
    }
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
    format!("otel-{signal}-{:016x}{:016x}", words[0], words[1])
}

/// Ensures `headers` carries a `Nats-Msg-Id` without overriding one the caller
/// already supplied.
#[cfg(test)]
pub(crate) fn ensure_msg_id_header(
    headers: &mut async_nats::HeaderMap,
    signal: &str,
    subject: &str,
    payload: &[u8],
    index: usize,
) {
    if headers.get(NATS_MSG_ID_HEADER).is_some() {
        return;
    }
    let identity = headers
        .get(INGEST_IDENTITY_HEADER)
        .map(|value| value.as_str());
    let id = chunk_msg_id(signal, subject, identity, payload, index);
    headers.insert(NATS_MSG_ID_HEADER, id.as_str());
}

#[cfg(test)]
mod tests {
    use super::*;

    fn header_id(headers: &async_nats::HeaderMap) -> String {
        headers
            .get(NATS_MSG_ID_HEADER)
            .map(|v| v.as_str().to_owned())
            .expect("msg id header")
    }

    #[test]
    fn same_chunk_gets_the_same_id_on_every_attempt() {
        let first = chunk_msg_id("logs", "otel.logs", Some("tenant-a"), b"chunk-1", 0);
        let retry = chunk_msg_id("logs", "otel.logs", Some("tenant-a"), b"chunk-1", 0);
        assert_eq!(first, retry);
        assert!(first.starts_with("otel-logs-"));
        assert_eq!(first.len(), "otel-logs-".len() + 32);
    }

    #[test]
    fn distinct_chunks_get_distinct_ids() {
        let base = chunk_msg_id("logs", "otel.logs", None, b"chunk-1", 0);
        assert_ne!(base, chunk_msg_id("logs", "otel.logs", None, b"chunk-2", 0));
        assert_ne!(
            base,
            chunk_msg_id("logs", "otel.other", None, b"chunk-1", 0)
        );
        assert_ne!(
            base,
            chunk_msg_id("logs", "otel.logs", Some("t"), b"chunk-1", 0)
        );
        assert_ne!(
            base,
            chunk_msg_id("traces", "otel.logs", None, b"chunk-1", 0)
        );
    }

    #[test]
    fn derived_and_raw_metrics_use_distinct_tokens() {
        let derived = chunk_msg_id("derived_metrics", "otel.metrics", None, b"x", 0);
        let raw = chunk_msg_id("raw_metrics", "otel.metrics", None, b"x", 0);
        assert_ne!(derived, raw);
    }

    #[test]
    fn ensure_msg_id_header_preserves_existing_id() {
        let mut preset = async_nats::HeaderMap::new();
        preset.insert(NATS_MSG_ID_HEADER, "caller-supplied-id");
        ensure_msg_id_header(&mut preset, "rum_beacon", "rum.beacons.site", b"p", 0);
        assert_eq!(header_id(&preset), "caller-supplied-id");
    }

    #[test]
    fn ensure_msg_id_header_is_stable_across_retries_and_uses_identity() {
        let mut first = async_nats::HeaderMap::new();
        first.insert(INGEST_IDENTITY_HEADER, "tenant-a");
        ensure_msg_id_header(&mut first, "rum_metrics", "metrics.rum.site", b"p", 0);

        let mut retry = async_nats::HeaderMap::new();
        retry.insert(INGEST_IDENTITY_HEADER, "tenant-a");
        ensure_msg_id_header(&mut retry, "rum_metrics", "metrics.rum.site", b"p", 0);

        let mut other_sender = async_nats::HeaderMap::new();
        other_sender.insert(INGEST_IDENTITY_HEADER, "tenant-b");
        ensure_msg_id_header(
            &mut other_sender,
            "rum_metrics",
            "metrics.rum.site",
            b"p",
            0,
        );

        assert!(header_id(&first).starts_with("otel-rum_metrics-"));
        assert_eq!(header_id(&first), header_id(&retry));
        assert_ne!(header_id(&first), header_id(&other_sender));
    }
}
