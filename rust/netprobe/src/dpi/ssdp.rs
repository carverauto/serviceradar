//! Bounded passive SSDP/UPnP dissector (`udp/1900`).
//!
//! Strips arbitrary UUID prefixes from `USN`, keeping only the UPnP device or
//! service type token alongside `SERVER` and `ST`/`NT`.

use crate::dpi::text_headers::{header_token, sanitize_token, split_header_block};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SsdpKind {
    MSearch,
    Notify,
    Response,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SsdpObservation {
    pub kind: SsdpKind,
    pub server: Option<String>,
    pub target_type: Option<String>,
}

pub fn parse_ssdp(payload: &[u8]) -> Option<SsdpObservation> {
    let (first_line, headers) = split_header_block(payload)?;
    let kind = match first_line {
        line if line.starts_with("M-SEARCH * HTTP/1.") => SsdpKind::MSearch,
        line if line.starts_with("NOTIFY * HTTP/1.") => SsdpKind::Notify,
        line if line.starts_with("HTTP/1.")
            && (line.contains(" 200 OK") || line.ends_with(" 200")) =>
        {
            SsdpKind::Response
        }
        _ => return None,
    };

    let server = header_token(headers, "server");
    let st_or_nt = header_token(headers, "st").or_else(|| header_token(headers, "nt"));
    let usn_type = header_token(headers, "usn").and_then(|usn| extract_usn_type(&usn));
    let target_type = st_or_nt
        .filter(|value| is_safe_target_token(value))
        .or(usn_type);

    if server.is_none() && target_type.is_none() {
        return None;
    }

    Some(SsdpObservation {
        kind,
        server,
        target_type,
    })
}

fn extract_usn_type(usn: &str) -> Option<String> {
    let (_, suffix) = usn.split_once("::")?;
    let token = suffix.trim();
    is_safe_target_token(token)
        .then(|| sanitize_token(token, 128))
        .flatten()
}

fn is_safe_target_token(value: &str) -> bool {
    value.starts_with("urn:") || value == "upnp:rootdevice"
}

#[cfg(test)]
mod tests {
    use super::{SsdpKind, parse_ssdp};

    #[test]
    fn parses_ssdp_notify_and_strips_uuid_from_usn() {
        let raw = b"NOTIFY * HTTP/1.1\r\n\
HOST: 239.255.255.250:1900\r\n\
SERVER: Linux/5.15 UPnP/1.1 ExampleCam/2.0\r\n\
NT: urn:schemas-upnp-org:device:Basic:1\r\n\
USN: uuid:11111111-2222-3333-4444-555555555555::urn:schemas-upnp-org:device:Basic:1\r\n\r\n";

        let obs = parse_ssdp(raw).expect("valid SSDP notify parses");
        assert_eq!(obs.kind, SsdpKind::Notify);
        assert_eq!(
            obs.server.as_deref(),
            Some("Linux/5.15 UPnP/1.1 ExampleCam/2.0")
        );
        assert_eq!(
            obs.target_type.as_deref(),
            Some("urn:schemas-upnp-org:device:Basic:1")
        );
        assert!(!format!("{obs:?}").contains("11111111-2222"));

        for prefix_len in 0..raw.len() {
            let _ = parse_ssdp(&raw[..prefix_len]);
        }
    }

    #[test]
    fn rejects_non_ssdp_payload_on_udp_1900() {
        assert!(parse_ssdp(b"GET / HTTP/1.1\r\nHost: example.com\r\n\r\n").is_none());
        assert!(parse_ssdp(b"\x01\x02\x03\x04random").is_none());
    }
}
