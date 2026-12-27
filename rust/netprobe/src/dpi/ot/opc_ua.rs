//! Clean-room passive OPC UA Binary dissector (`tcp/4840`).
//!
//! Validates OPC UA binary chunk headers (`HEL`, `ACK`, `ERR`, `OPN`, `MSG`,
//! `CLO`, `RHE`) and decodes unencrypted `GetEndpointsResponse` (NodeId 431)
//! `ApplicationDescription` entries for product URI token, manufacturer/app
//! name, and Server/Client role.
//!
//! Full endpoint URLs are skipped before copying unless `capture_opc_ua_url`
//! is explicitly enabled (default `false`).

use crate::dpi::ot::{OtRole, read_u32_le, sanitize_ascii_field};
use crate::dpi::text_headers::bounded_slice;

const CHUNK_HEADER_LEN: usize = 8;
const MAX_MESSAGE_SIZE: u32 = 65_536;
const MAX_UA_STRING_LEN: usize = 256;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct OpcUaObservation {
    pub message_type: [u8; 3],
    pub role: OtRole,
    pub product_uri_token: Option<String>,
    pub manufacturer_hint: Option<String>,
    pub endpoint_url: Option<String>,
}

pub fn parse_opc_ua(payload: &[u8], capture_opc_ua_url: bool) -> Option<OpcUaObservation> {
    let slice = bounded_slice(payload);
    if slice.len() < CHUNK_HEADER_LEN {
        return None;
    }

    let msg_type = [slice[0], slice[1], slice[2]];
    let chunk_type = slice[3];
    if !matches!(
        &msg_type,
        b"HEL" | b"ACK" | b"ERR" | b"OPN" | b"MSG" | b"CLO" | b"RHE"
    ) || !matches!(chunk_type, b'F' | b'C' | b'A')
    {
        return None;
    }

    let message_size = read_u32_le(slice, 4)?;
    if message_size < CHUNK_HEADER_LEN as u32 || message_size > MAX_MESSAGE_SIZE {
        return None;
    }

    let mut obs = OpcUaObservation {
        message_type: msg_type,
        role: OtRole::Unknown,
        product_uri_token: None,
        manufacturer_hint: None,
        endpoint_url: None,
    };

    match &msg_type {
        b"HEL" => {
            if slice.len() < 32 || message_size as usize > slice.len() {
                return None;
            }
            let version = read_u32_le(slice, 8)?;
            if version != 0 {
                return None;
            }
            obs.role = OtRole::Client;
            if capture_opc_ua_url && let Some((url, _)) = read_ua_string(slice, 28) {
                obs.endpoint_url = url;
            }
        }
        b"ACK" => {
            if slice.len() < 28 || message_size as usize > slice.len() {
                return None;
            }
            if read_u32_le(slice, 8)? != 0 {
                return None;
            }
            obs.role = OtRole::Server;
        }
        b"ERR" => {
            if slice.len() < 16 || message_size as usize > slice.len() {
                return None;
            }
            obs.role = OtRole::Server;
        }
        b"MSG" => {
            // Security header: channel_id (4) + token_id (4) + seq_hdr (8) = 16 bytes -> body at 24
            if let Some(body) = slice.get(24..) {
                parse_get_endpoints_response(body, capture_opc_ua_url, &mut obs);
            }
        }
        _ => {}
    }

    Some(obs)
}

fn parse_get_endpoints_response(body: &[u8], capture_opc_ua_url: bool, obs: &mut OpcUaObservation) {
    // Four-byte NodeId encoding for GetEndpointsResponse (ns=0, id=431 -> 0x01AF)
    if body.len() < 4 || body[0..4] != [0x01, 0x00, 0xaf, 0x01] {
        return;
    }
    obs.role = OtRole::Server;

    // Skip ResponseHeader: timestamp (8) + requestHandle (4) + serviceResult (4)
    // + serviceDiagnostics encodingMask (1) + stringTable count (4) + additionalHeader (3) = 24
    let mut offset = 4 + 24;
    // Endpoints array length (i32 LE)
    let Some(count_raw) = read_u32_le(body, offset) else {
        return;
    };
    let count = count_raw as i32;
    if count <= 0 || count > 32 {
        return;
    }
    offset = match offset.checked_add(4) {
        Some(next) => next,
        None => return,
    };

    // EndpointDescription[0]: endpointUrl (String)
    let Some((url, next)) = read_ua_string(body, offset) else {
        return;
    };
    if capture_opc_ua_url {
        obs.endpoint_url = url;
    }
    offset = next;

    // ApplicationDescription: applicationUri, productUri, applicationName (LocalizedText), applicationType (u32)
    let Some((_, next)) = read_ua_string(body, offset) else {
        return;
    };
    offset = next;

    let Some((product_uri, next)) = read_ua_string(body, offset) else {
        return;
    };
    if let Some(uri) = product_uri {
        obs.product_uri_token = extract_product_uri_token(&uri);
    }
    offset = next;

    // LocalizedText: mask (1), optional locale (String), optional text (String)
    let Some(&mask) = body.get(offset) else {
        return;
    };
    offset = match offset.checked_add(1) {
        Some(next) => next,
        None => return,
    };
    if mask & 0x01 != 0 {
        let Some((_, next)) = read_ua_string(body, offset) else {
            return;
        };
        offset = next;
    }
    if mask & 0x02 != 0 {
        let Some((text, next)) = read_ua_string(body, offset) else {
            return;
        };
        obs.manufacturer_hint = text;
        offset = next;
    }

    if let Some(app_type) = read_u32_le(body, offset) {
        obs.role = match app_type {
            0 | 3 => OtRole::Server,
            1 => OtRole::Client,
            2 => OtRole::Server,
            _ => OtRole::Unknown,
        };
    }
}

fn read_ua_string(slice: &[u8], offset: usize) -> Option<(Option<String>, usize)> {
    let raw_len = read_u32_le(slice, offset)? as i32;
    let start = offset.checked_add(4)?;
    if raw_len <= 0 {
        if raw_len == -1 || raw_len == 0 {
            return Some((None, start));
        }
        return None;
    }
    let len = raw_len as usize;
    if len > MAX_UA_STRING_LEN {
        return None;
    }
    let end = start.checked_add(len)?;
    let bytes = slice.get(start..end)?;
    Some((sanitize_ascii_field(bytes), end))
}

/// Strip scheme/path/query from a product URI to keep only a non-identifying token.
fn extract_product_uri_token(uri: &str) -> Option<String> {
    let without_scheme = uri.split_once("://").map(|(_, rest)| rest).unwrap_or(uri);
    let host_part = without_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("")
        .trim();
    if host_part.is_empty() {
        None
    } else {
        Some(host_part.to_owned())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn push_ua_string(buf: &mut Vec<u8>, s: &str) {
        buf.extend_from_slice(&(s.len() as u32).to_le_bytes());
        buf.extend_from_slice(s.as_bytes());
    }

    #[test]
    fn parses_hello_and_withholds_endpoint_url_by_default() {
        let mut hel = vec![b'H', b'E', b'L', b'F'];
        hel.extend_from_slice(&0u32.to_le_bytes()); // placeholder size
        hel.extend_from_slice(&0u32.to_le_bytes()); // protocol version
        hel.extend_from_slice(&65535u32.to_le_bytes()); // recv buf
        hel.extend_from_slice(&65535u32.to_le_bytes()); // send buf
        hel.extend_from_slice(&0u32.to_le_bytes()); // max msg
        hel.extend_from_slice(&0u32.to_le_bytes()); // max chunk
        push_ua_string(&mut hel, "opc.tcp://plc01.example.com:4840/secret");
        let size = hel.len() as u32;
        hel[4..8].copy_from_slice(&size.to_le_bytes());

        let obs = parse_opc_ua(&hel, false).expect("HEL parses");
        assert_eq!(obs.role, OtRole::Client);
        assert_eq!(obs.endpoint_url, None);
        assert!(!format!("{obs:?}").contains("plc01.example.com"));

        let opted = parse_opc_ua(&hel, true).expect("opted-in HEL parses");
        assert!(opted.endpoint_url.is_some());

        for prefix_len in 0..hel.len() {
            let _ = parse_opc_ua(&hel[..prefix_len], false);
        }
    }

    #[test]
    fn parses_get_endpoints_application_description_without_url() {
        let mut body = vec![0x01, 0x00, 0xaf, 0x01]; // GetEndpointsResponse
        body.extend_from_slice(&[0u8; 24]); // ResponseHeader
        body.extend_from_slice(&1u32.to_le_bytes()); // 1 endpoint
        push_ua_string(&mut body, "opc.tcp://192.0.2.50:4840/private");
        push_ua_string(&mut body, "urn:example:server");
        push_ua_string(&mut body, "https://opc.example.com/product/v2");
        body.push(0x02); // LocalizedText text-only
        push_ua_string(&mut body, "ExampleControls OPC Server");
        body.extend_from_slice(&0u32.to_le_bytes()); // ApplicationType = Server

        let mut msg = vec![b'M', b'S', b'G', b'F'];
        let total = (24 + body.len()) as u32;
        msg.extend_from_slice(&total.to_le_bytes());
        msg.extend_from_slice(&[0u8; 16]); // channel/token/seq
        msg.extend_from_slice(&body);

        let obs = parse_opc_ua(&msg, false).expect("MSG parses");
        assert_eq!(obs.role, OtRole::Server);
        assert_eq!(obs.endpoint_url, None);
        assert_eq!(obs.product_uri_token.as_deref(), Some("opc.example.com"));
        assert_eq!(
            obs.manufacturer_hint.as_deref(),
            Some("ExampleControls OPC Server")
        );
        assert!(!format!("{obs:?}").contains("192.0.2.50"));
    }

    #[test]
    fn rejects_arbitrary_bytes_on_opc_ua_port() {
        assert!(parse_opc_ua(b"not opc ua binary", false).is_none());
        assert!(parse_opc_ua(b"GET / HTTP/1.1\r\n\r\n", false).is_none());
    }
}
