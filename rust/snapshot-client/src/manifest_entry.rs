//! Validation of manifest KV entries and bounded payload reads.

use crate::manifest::{SnapshotError, SnapshotManifest, SnapshotName};
use tokio::io::{AsyncRead, AsyncReadExt};

/// Default upper bound on a single snapshot payload read from Object Store.
pub const DEFAULT_MAX_PAYLOAD_BYTES: u64 = 256 * 1024 * 1024;

/// Decodes the manifest stored under `key`, requiring that the manifest names
/// the key it was stored under.
pub(crate) fn decode_manifest(key: &str, raw: &[u8]) -> Result<SnapshotManifest, SnapshotError> {
    let manifest: SnapshotManifest = serde_json::from_slice(raw)
        .map_err(|err| SnapshotError::InvalidManifest(format!("manifest '{key}': {err}")))?;
    if manifest.name != key {
        return Err(SnapshotError::InvalidManifest(format!(
            "manifest under key '{key}' names snapshot '{}'",
            manifest.name
        )));
    }
    Ok(manifest)
}

/// The snapshot a manifest-bucket key belongs to, or `None` for keys that are
/// not manifests (for example `<name>.v<version>.payload` KV payloads that
/// share the bucket).
pub(crate) fn manifest_key_snapshot(key: &str) -> Option<SnapshotName> {
    SnapshotName::parse(key)
}

/// Reads at most `max_bytes` from `reader`, failing instead of buffering a
/// larger payload.
pub(crate) async fn read_bounded<R>(
    reader: R,
    max_bytes: u64,
    location: &str,
) -> Result<Vec<u8>, SnapshotError>
where
    R: AsyncRead + Unpin,
{
    let mut buf = Vec::new();
    reader
        .take(max_bytes.saturating_add(1))
        .read_to_end(&mut buf)
        .await
        .map_err(|err| SnapshotError::Store(format!("object read '{location}': {err}")))?;
    if buf.len() as u64 > max_bytes {
        return Err(SnapshotError::Store(format!(
            "object '{location}' exceeds the {max_bytes}-byte snapshot payload limit"
        )));
    }
    Ok(buf)
}

/// Rejects a KV payload larger than `max_bytes`.
pub(crate) fn check_payload_len(
    len: usize,
    max_bytes: u64,
    location: &str,
) -> Result<(), SnapshotError> {
    if len as u64 > max_bytes {
        return Err(SnapshotError::Store(format!(
            "kv value '{location}' exceeds the {max_bytes}-byte snapshot payload limit"
        )));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn manifest_json(name: &str) -> Vec<u8> {
        serde_json::json!({
            "name": name,
            "version": 3,
            "sha256": "00".repeat(32),
            "published_at_ns": 1,
            "storage": {"kind": "kv", "bucket": "SNAPSHOTS", "key": format!("{name}.v3.payload")}
        })
        .to_string()
        .into_bytes()
    }

    #[test]
    fn payload_keys_are_not_manifest_keys() {
        assert_eq!(
            manifest_key_snapshot("settings"),
            Some(SnapshotName::Settings)
        );
        assert_eq!(
            manifest_key_snapshot("rule_set"),
            Some(SnapshotName::RuleSet)
        );
        assert_eq!(manifest_key_snapshot("settings.v3.payload"), None);
        assert_eq!(manifest_key_snapshot("zen_bundle.v12.payload"), None);
    }

    #[test]
    fn a_manifest_must_name_the_key_it_is_stored_under() {
        let manifest = decode_manifest("settings", &manifest_json("settings")).unwrap();
        assert_eq!(manifest.version, 3);

        let err = decode_manifest("settings", &manifest_json("rule_set")).unwrap_err();
        assert!(matches!(err, SnapshotError::InvalidManifest(ref m) if m.contains("rule_set")));

        assert!(matches!(
            decode_manifest("settings", b"not json"),
            Err(SnapshotError::InvalidManifest(_))
        ));
    }

    #[tokio::test]
    async fn bounded_reads_accept_payloads_up_to_the_limit() {
        let payload = vec![7u8; 16];
        let read = read_bounded(payload.as_slice(), 16, "b/o").await.unwrap();
        assert_eq!(read, payload);
        let read = read_bounded(&b""[..], 0, "b/o").await.unwrap();
        assert!(read.is_empty());
    }

    #[tokio::test]
    async fn bounded_reads_reject_payloads_over_the_limit() {
        let payload = vec![7u8; 17];
        let err = read_bounded(payload.as_slice(), 16, "b/o")
            .await
            .unwrap_err();
        assert!(matches!(err, SnapshotError::Store(ref m) if m.contains("16-byte")));
    }

    #[test]
    fn kv_payload_length_is_bounded() {
        assert!(check_payload_len(16, 16, "b/k").is_ok());
        assert!(check_payload_len(17, 16, "b/k").is_err());
    }
}
