//! Bounded passive RTSP (`tcp/554,8554`) and ONVIF WS-Discovery (`udp/3702`)
//! dissector.
//!
//! Uses linear prefix scanning with a strict scope allowlist (`hardware/`);
//! never builds an unbounded XML DOM and never emits credentials,
//! paths, or non-allowlisted scopes.

use crate::dpi::text_headers::{
    MAX_TOKEN_LEN, bounded_slice, header_token, sanitize_token, split_header_block,
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CameraProtocol {
    Rtsp,
    OnvifWsDiscovery,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct CameraObservation {
    pub protocol: CameraProtocol,
    pub server: Option<String>,
    pub device_types: Vec<String>,
    pub hardware: Vec<String>,
}

const RTSP_METHODS: &[&str] = &[
    "OPTIONS ",
    "DESCRIBE ",
    "SETUP ",
    "PLAY ",
    "PAUSE ",
    "TEARDOWN ",
    "ANNOUNCE ",
    "GET_PARAMETER ",
    "SET_PARAMETER ",
];

const ONVIF_TYPE_ALLOWLIST: &[&str] = &[
    "NetworkVideoTransmitter",
    "NetworkVideoDisplay",
    "NetworkVideoStorage",
    "Device",
];

pub fn parse_rtsp_or_onvif(payload: &[u8]) -> Option<CameraObservation> {
    let slice = bounded_slice(payload);
    parse_rtsp(slice).or_else(|| parse_onvif_ws_discovery(slice))
}

fn parse_rtsp(slice: &[u8]) -> Option<CameraObservation> {
    let (first_line, headers) = split_header_block(slice)?;
    let is_request = RTSP_METHODS
        .iter()
        .any(|method| first_line.starts_with(method))
        && first_line.contains(" RTSP/1.");
    let is_response = first_line.starts_with("RTSP/1.");
    if !is_request && !is_response {
        return None;
    }
    Some(CameraObservation {
        protocol: CameraProtocol::Rtsp,
        server: header_token(headers, "server"),
        device_types: Vec::new(),
        hardware: Vec::new(),
    })
}

fn parse_onvif_ws_discovery(slice: &[u8]) -> Option<CameraObservation> {
    let text = std::str::from_utf8(slice).ok()?;
    if !text.contains("ProbeMatches") && !text.contains("wsdd:Hello") && !text.contains(":Hello") {
        return None;
    }
    if open_tags(text)
        .filter(|(name, _)| *name == "ProbeMatch")
        .nth(1)
        .is_some()
    {
        return None;
    }

    let mut device_types = Vec::new();
    if let Some(types_raw) = extract_xml_element_text(text, "Types") {
        for token in types_raw.split_whitespace().take(16) {
            let local = token
                .rsplit_once(':')
                .map(|(_, name)| name)
                .unwrap_or(token);
            if ONVIF_TYPE_ALLOWLIST.contains(&local)
                && !device_types.iter().any(|existing| existing == local)
            {
                device_types.push(local.to_owned());
            }
        }
    }

    let mut hardware: Vec<String> = Vec::new();
    if let Some(scopes_raw) = extract_xml_element_text(text, "Scopes") {
        for scope in scopes_raw.split_whitespace().take(32) {
            if let Some(value) = scope.strip_prefix("onvif://www.onvif.org/hardware/") {
                if let Some(value) = sanitize_scope_value(value)
                    && !hardware.contains(&value)
                    && hardware.len() < 8
                {
                    hardware.push(value);
                }
            }
        }
    }

    if device_types.is_empty() && hardware.is_empty() {
        return None;
    }

    Some(CameraObservation {
        protocol: CameraProtocol::OnvifWsDiscovery,
        server: None,
        device_types,
        hardware,
    })
}

/// Bounded walk over opening (non self-closing) tags, yielding each tag's local
/// name and the offset just past its `>`.
fn open_tags(xml: &str) -> impl Iterator<Item = (&str, usize)> {
    let mut pos = 0usize;
    let mut steps = 0usize;
    std::iter::from_fn(move || {
        while pos < xml.len() && steps < 64 {
            steps += 1;
            let open = pos + xml[pos..].find('<')?;
            let tag_end = open + xml[open..].find('>')?;
            let tag = xml[open + 1..tag_end].trim();
            pos = tag_end + 1;
            let tag_name = tag.split_whitespace().next().unwrap_or("");
            if tag_name.starts_with('/') || tag.ends_with('/') {
                continue;
            }
            let local = tag_name
                .rsplit_once(':')
                .map(|(_, name)| name)
                .unwrap_or(tag_name);
            return Some((local, pos));
        }
        None
    })
}

fn extract_xml_element_text<'a>(xml: &'a str, local_name: &str) -> Option<&'a str> {
    let (_, content_start) = open_tags(xml).find(|(name, _)| *name == local_name)?;
    let close_rel = xml[content_start..].find('<')?;
    Some(&xml[content_start..content_start + close_rel])
}

fn sanitize_scope_value(raw: &str) -> Option<String> {
    let before_query = raw.split(['?', '#']).next().unwrap_or(raw);
    let cleaned = before_query.replace("%20", " ");
    sanitize_token(&cleaned, MAX_TOKEN_LEN)
}

#[cfg(test)]
mod tests {
    use super::{CameraProtocol, parse_rtsp_or_onvif};

    #[test]
    fn parses_rtsp_server_and_onvif_allowlisted_scopes_only() {
        let rtsp = b"RTSP/1.0 200 OK\r\nCSeq: 1\r\nServer: ExampleCam-RTSP/4.2\r\n\r\n";
        let obs = parse_rtsp_or_onvif(rtsp).expect("RTSP response parses");
        assert_eq!(obs.protocol, CameraProtocol::Rtsp);
        assert_eq!(obs.server.as_deref(), Some("ExampleCam-RTSP/4.2"));

        let onvif = br#"<s:Envelope><s:Body><d:ProbeMatches><d:ProbeMatch>
<d:Types>dn:NetworkVideoTransmitter tds:Device</d:Types>
<d:Scopes>onvif://www.onvif.org/hardware/CAM-100 onvif://www.onvif.org/name/Lobby%20Dome onvif://www.onvif.org/location/secret-site?token=abc</d:Scopes>
</d:ProbeMatch></d:ProbeMatches></s:Body></s:Envelope>"#;
        let obs = parse_rtsp_or_onvif(onvif).expect("ONVIF ProbeMatches parses");
        assert_eq!(obs.protocol, CameraProtocol::OnvifWsDiscovery);
        assert_eq!(obs.device_types, vec!["NetworkVideoTransmitter", "Device"]);
        assert_eq!(obs.hardware, vec!["CAM-100"]);
        assert!(!format!("{obs:?}").contains("Lobby"));
        assert!(!format!("{obs:?}").contains("secret-site"));
        assert!(!format!("{obs:?}").contains("token=abc"));

        for prefix_len in 0..onvif.len() {
            let _ = parse_rtsp_or_onvif(&onvif[..prefix_len]);
        }
    }

    #[test]
    fn keeps_every_distinct_hardware_scope_in_one_announcement() {
        let onvif = br#"<d:ProbeMatches><d:Types>dn:NetworkVideoTransmitter</d:Types>
<d:Scopes>onvif://www.onvif.org/hardware/CAM-A onvif://www.onvif.org/hardware/CAM-B onvif://www.onvif.org/hardware/CAM-A</d:Scopes></d:ProbeMatches>"#;
        let obs = parse_rtsp_or_onvif(onvif).expect("ONVIF ProbeMatches parses");
        assert_eq!(obs.hardware, vec!["CAM-A", "CAM-B"]);
    }

    #[test]
    fn declines_responses_with_more_than_one_probe_match() {
        let onvif = br#"<d:ProbeMatches>
<d:ProbeMatch><d:Types>dn:NetworkVideoTransmitter</d:Types></d:ProbeMatch>
<d:ProbeMatch><d:Types>dn:NetworkVideoStorage</d:Types><d:Scopes>onvif://www.onvif.org/hardware/NVR-A</d:Scopes></d:ProbeMatch>
</d:ProbeMatches>"#;
        assert!(parse_rtsp_or_onvif(onvif).is_none());
    }

    #[test]
    fn rejects_non_rtsp_and_non_onvif_payloads() {
        assert!(parse_rtsp_or_onvif(b"opaque bytes on 554").is_none());
        assert!(parse_rtsp_or_onvif(b"<soap>unrelated</soap>").is_none());
    }
}
