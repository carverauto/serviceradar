//! `Nats-Msg-Id` derivation for published OTLP chunks.
//!
//! The id is derived from the chunk itself (signal, subject, sender identity
//! and encoded payload), so republishing the same logical chunk — for example
//! when an export is retried after a partial failure — carries the same id and
//! JetStream drops the duplicate within the stream's duplicate window.

use std::hash::{DefaultHasher, Hash, Hasher};

use crate::output::INGEST_IDENTITY_HEADER;

/// Canonical JetStream deduplication header name.
pub(super) const NATS_MSG_ID_HEADER: &str = "Nats-Msg-Id";

/// Reduces a signal label to a header-safe token: ASCII alphanumerics, `_`
/// and `-` are kept, everything else (including spaces) becomes `_`.
pub(super) fn signal_token(signal: &str) -> String {
    signal
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

/// Content-derived message id for one logical chunk.
pub(super) fn chunk_msg_id(
    signal: &str,
    subject: &str,
    identity: Option<&str>,
    payload: &[u8],
    index: usize,
) -> String {
    let token = signal_token(signal);
    let mut words = [0u64; 2];
    for (salt, word) in words.iter_mut().enumerate() {
        let mut hasher = DefaultHasher::new();
        salt.hash(&mut hasher);
        token.hash(&mut hasher);
        subject.hash(&mut hasher);
        identity.hash(&mut hasher);
        (index as u64).hash(&mut hasher);
        payload.hash(&mut hasher);
        *word = hasher.finish();
    }
    format!("otel-{token}-{:016x}{:016x}", words[0], words[1])
}

/// Ensures `headers` carries a `Nats-Msg-Id` without overriding one the caller
/// already supplied.
pub(super) fn ensure_msg_id_header(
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
        .map(|value| value.as_str().to_owned());
    let id = chunk_msg_id(signal, subject, identity.as_deref(), payload, index);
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
        assert_ne!(base, chunk_msg_id("logs", "otel.other", None, b"chunk-1", 0));
        assert_ne!(
            base,
            chunk_msg_id("logs", "otel.logs", Some("t"), b"chunk-1", 0)
        );
        assert_ne!(base, chunk_msg_id("traces", "otel.logs", None, b"chunk-1", 0));
    }

    #[test]
    fn signal_labels_with_spaces_become_header_safe_tokens() {
        assert_eq!(signal_token("derived metrics"), "derived_metrics");
        assert_eq!(signal_token("raw metrics"), "raw_metrics");
        assert_eq!(signal_token("rum_beacon"), "rum_beacon");
        let id = chunk_msg_id("derived metrics", "otel.metrics.derived", None, b"x", 0);
        assert!(id.starts_with("otel-derived_metrics-"));
        assert!(!id.contains(' '));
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
        ensure_msg_id_header(&mut other_sender, "rum_metrics", "metrics.rum.site", b"p", 0);

        assert!(header_id(&first).starts_with("otel-rum_metrics-"));
        assert_eq!(header_id(&first), header_id(&retry));
        assert_ne!(header_id(&first), header_id(&other_sender));
    }
}
