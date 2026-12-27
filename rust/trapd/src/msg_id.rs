use snmp_trap::{LOG_SCHEMA_HEADER, OTLP_NORMALIZED_SCHEMA};
use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};

pub(crate) const NATS_MSG_ID_HEADER: &str = "Nats-Msg-Id";

static MSG_ID_SEQ: AtomicU64 = AtomicU64::new(1);
static INSTANCE_ID: OnceLock<String> = OnceLock::new();

/// Time-ordered RFC 9562 UUIDv7 128-bit identifier (32 lowercase hex chars)
/// chosen once per process without extra dependencies.
fn instance_id() -> &'static str {
    INSTANCE_ID.get_or_init(|| {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default();
        let ts_ms = now.as_millis() as u64;
        let nanos = now.as_nanos();
        let mut words = [0u64; 2];
        for (idx, word) in words.iter_mut().enumerate() {
            let mut hasher = RandomState::new().build_hasher();
            hasher.write_u128(nanos);
            hasher.write_u32(std::process::id());
            hasher.write_usize(idx);
            *word = hasher.finish();
        }
        let mut bytes = [0u8; 16];
        bytes[..6].copy_from_slice(&ts_ms.to_be_bytes()[2..8]);
        bytes[6..8].copy_from_slice(&words[0].to_be_bytes()[6..8]);
        bytes[8..16].copy_from_slice(&words[1].to_be_bytes());
        bytes[6] = (bytes[6] & 0x0f) | 0x70;
        bytes[8] = (bytes[8] & 0x3f) | 0x80;
        let mut out = String::with_capacity(32);
        for b in bytes {
            use std::fmt::Write as _;
            let _ = write!(&mut out, "{b:02x}");
        }
        out
    })
}

pub(crate) fn next_msg_id() -> String {
    let seq = MSG_ID_SEQ.fetch_add(1, Ordering::Relaxed);
    format!("trapd-{}-{}", instance_id(), seq)
}

pub(crate) fn build_trap_headers(msg_id: &str) -> async_nats::HeaderMap {
    let mut headers = async_nats::HeaderMap::new();
    headers.insert(NATS_MSG_ID_HEADER, msg_id);
    headers
}

pub(crate) fn build_otlp_trap_headers(msg_id: &str) -> async_nats::HeaderMap {
    let mut headers = async_nats::HeaderMap::new();
    headers.insert(NATS_MSG_ID_HEADER, msg_id);
    headers.insert(LOG_SCHEMA_HEADER, OTLP_NORMALIZED_SCHEMA);
    headers
}

#[cfg(test)]
mod tests {
    use super::*;

    fn split_id(id: &str) -> (&str, u64) {
        let rest = id.strip_prefix("trapd-").expect("trapd prefix");
        let (instance, seq) = rest.rsplit_once('-').expect("instance and seq");
        (instance, seq.parse().expect("numeric seq"))
    }

    #[test]
    fn next_msg_id_generates_unique_trapd_ids() {
        let first = next_msg_id();
        let second = next_msg_id();
        assert!(first.starts_with("trapd-"));
        assert_ne!(first, second);
    }

    #[test]
    fn next_msg_id_keeps_uuidv7_instance_and_increments_sequence() {
        let first = next_msg_id();
        let second = next_msg_id();
        let (instance_a, seq_a) = split_id(&first);
        let (instance_b, seq_b) = split_id(&second);
        assert_eq!(instance_a, instance_b);
        assert_eq!(instance_a.len(), 32);
        assert!(instance_a.chars().all(|c| c.is_ascii_hexdigit()));
        assert_eq!(instance_a.as_bytes()[12], b'7');
        assert!(matches!(
            instance_a.as_bytes()[16],
            b'8' | b'9' | b'a' | b'b'
        ));
        assert!(seq_b > seq_a);
    }

    #[test]
    fn build_trap_headers_sets_nats_msg_id() {
        let headers = build_trap_headers("trapd-0123456789abcdef0123456789abcdef-1");
        assert_eq!(
            headers.get(NATS_MSG_ID_HEADER).map(|v| v.as_str()),
            Some("trapd-0123456789abcdef0123456789abcdef-1")
        );
        assert!(headers.get(LOG_SCHEMA_HEADER).is_none());
    }

    #[test]
    fn build_otlp_trap_headers_sets_schema_header() {
        let headers = build_otlp_trap_headers("trapd-0123456789abcdef0123456789abcdef-2");
        assert_eq!(
            headers.get(NATS_MSG_ID_HEADER).map(|v| v.as_str()),
            Some("trapd-0123456789abcdef0123456789abcdef-2")
        );
        assert_eq!(
            headers.get(LOG_SCHEMA_HEADER).map(|v| v.as_str()),
            Some(OTLP_NORMALIZED_SCHEMA)
        );
    }
}
