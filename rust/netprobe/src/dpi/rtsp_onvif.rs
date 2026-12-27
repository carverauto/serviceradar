//! Bounded passive RTSP (`tcp/554,8554`) and ONVIF WS-Discovery (`udp/3702`)
//! dissector.
//!
//! Uses linear prefix scanning with a strict scope allowlist (`hardware/`);
//! never builds an unbounded XML DOM and never emits credentials,
//! paths, or non-allowlisted scopes.

use crate::classifier::ModelState;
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
    pub hardware: ModelState,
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
        hardware: ModelState::default(),
    })
}

fn parse_onvif_ws_discovery(slice: &[u8]) -> Option<CameraObservation> {
    let text = std::str::from_utf8(slice).ok()?;
    let entry = match element_body(text, "ProbeMatches") {
        Some(matches) => {
            if open_tags(matches)
                .filter(|(name, _)| local_name(name) == "ProbeMatch")
                .nth(1)
                .is_some()
            {
                return None;
            }
            element_body(matches, "ProbeMatch")?
        }
        None => element_body(text, "Hello")?,
    };

    let mut device_types = Vec::new();
    if let Some(types_raw) = element_body(entry, "Types") {
        for token in types_raw.split_whitespace().take(16) {
            let local = local_name(token);
            if ONVIF_TYPE_ALLOWLIST.contains(&local)
                && !device_types.iter().any(|existing| existing == local)
            {
                device_types.push(local.to_owned());
            }
        }
    }

    let mut hardware = ModelState::default();
    if let Some(scopes_raw) = element_body(entry, "Scopes") {
        for scope in scopes_raw.split_whitespace() {
            if let Some(value) = scope.strip_prefix("onvif://www.onvif.org/hardware/")
                && let Some(value) = sanitize_scope_value(value)
            {
                if value.len() > MAX_TOKEN_LEN {
                    hardware = ModelState::Conflict;
                } else {
                    hardware.add(&value);
                }
            }
        }
    }

    if device_types.is_empty() && hardware == ModelState::Unseen {
        return None;
    }

    Some(CameraObservation {
        protocol: CameraProtocol::OnvifWsDiscovery,
        server: None,
        device_types,
        hardware,
    })
}

fn local_name(qualified: &str) -> &str {
    qualified
        .rsplit_once(':')
        .map(|(_, name)| name)
        .unwrap_or(qualified)
}

/// Linear walk over opening (non self-closing) tags of an already bounded
/// slice, yielding each tag's qualified name and the offset just past its `>`.
fn open_tags(xml: &str) -> impl Iterator<Item = (&str, usize)> {
    let mut pos = 0usize;
    std::iter::from_fn(move || {
        while pos < xml.len() {
            let open = pos + xml[pos..].find('<')?;
            let tag_end = open + xml[open..].find('>')?;
            let tag = xml[open + 1..tag_end].trim();
            pos = tag_end + 1;
            let tag_name = tag.split_whitespace().next().unwrap_or("");
            if tag_name.starts_with('/') || tag.ends_with('/') {
                continue;
            }
            return Some((tag_name, pos));
        }
        None
    })
}

/// Body of the first element with `local` name, only when its matching close
/// tag is present, so truncated elements and sibling content are never read.
fn element_body<'a>(xml: &'a str, local: &str) -> Option<&'a str> {
    let (qualified, start) = open_tags(xml).find(|(name, _)| local_name(name) == local)?;
    let close = format!("</{qualified}>");
    let len = xml[start..].find(&close)?;
    Some(&xml[start..start + len])
}

fn sanitize_scope_value(raw: &str) -> Option<String> {
    let before_query = raw.split(['?', '#']).next().unwrap_or(raw);
    let cleaned = before_query.replace("%20", " ");
    sanitize_token(&cleaned, usize::MAX)
}

#[cfg(test)]
mod tests {
    use super::{CameraProtocol, ModelState, parse_rtsp_or_onvif};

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
        assert_eq!(obs.device_types, vec!["NetworkVideoTransmitter"]);
        assert_eq!(obs.hardware, ModelState::Unique("CAM-100".to_owned()));
        assert!(!format!("{obs:?}").contains("Lobby"));
        assert!(!format!("{obs:?}").contains("secret-site"));
        assert!(!format!("{obs:?}").contains("token=abc"));

        let matches_closed = onvif
            .windows(b"</d:ProbeMatches>".len())
            .position(|window| window == b"</d:ProbeMatches>")
            .unwrap()
            + b"</d:ProbeMatches>".len();
        for prefix_len in 0..matches_closed {
            assert!(parse_rtsp_or_onvif(&onvif[..prefix_len]).is_none());
        }
    }

    #[test]
    fn repeated_hardware_scopes_differing_only_in_case_stay_unique() {
        let onvif = br#"<d:ProbeMatches><d:ProbeMatch><d:Types>dn:NetworkVideoTransmitter</d:Types>
<d:Scopes>onvif://www.onvif.org/hardware/CAM-A onvif://www.onvif.org/hardware/cam-a</d:Scopes></d:ProbeMatch></d:ProbeMatches>"#;
        let obs = parse_rtsp_or_onvif(onvif).expect("ONVIF ProbeMatches parses");
        assert_eq!(obs.hardware, ModelState::Unique("CAM-A".to_owned()));
    }

    #[test]
    fn distinct_hardware_scopes_in_one_announcement_conflict() {
        let onvif = br#"<d:ProbeMatches><d:ProbeMatch><d:Types>dn:NetworkVideoTransmitter</d:Types>
<d:Scopes>onvif://www.onvif.org/hardware/CAM-A onvif://www.onvif.org/hardware/CAM-B onvif://www.onvif.org/hardware/CAM-A</d:Scopes></d:ProbeMatch></d:ProbeMatches>"#;
        let obs = parse_rtsp_or_onvif(onvif).expect("ONVIF ProbeMatches parses");
        assert_eq!(obs.hardware, ModelState::Conflict);
    }

    #[test]
    fn keeps_conflicting_hardware_scopes_beyond_many_other_scopes() {
        let others: String = (0..31)
            .map(|idx| format!("onvif://www.onvif.org/location/area{idx} "))
            .collect();
        let onvif = format!(
            "<d:ProbeMatches><d:ProbeMatch><d:Types>dn:NetworkVideoTransmitter</d:Types>\
<d:Scopes>onvif://www.onvif.org/hardware/CAM-A {others}onvif://www.onvif.org/hardware/cam-a \
onvif://www.onvif.org/hardware/CAM-B</d:Scopes></d:ProbeMatch></d:ProbeMatches>"
        );
        assert!(onvif.len() < crate::dpi::text_headers::MAX_SNAP_BYTES);
        let obs = parse_rtsp_or_onvif(onvif.as_bytes()).expect("ONVIF ProbeMatches parses");
        assert_eq!(obs.hardware, ModelState::Conflict);
    }

    #[test]
    fn overlength_hardware_scopes_sharing_a_prefix_are_ambiguous() {
        let shared = "CAM".repeat(43);
        let onvif = format!(
            "<d:ProbeMatches><d:ProbeMatch><d:Types>dn:NetworkVideoTransmitter</d:Types>\
<d:Scopes>onvif://www.onvif.org/hardware/{shared}-A onvif://www.onvif.org/hardware/{shared}-B</d:Scopes></d:ProbeMatch></d:ProbeMatches>"
        );
        assert_eq!(shared.len() + 2, 131);
        let obs = parse_rtsp_or_onvif(onvif.as_bytes()).expect("ONVIF ProbeMatches parses");
        assert_eq!(obs.hardware, ModelState::Conflict);

        let single = format!(
            "<d:ProbeMatches><d:ProbeMatch><d:Types>dn:NetworkVideoTransmitter</d:Types>\
<d:Scopes>onvif://www.onvif.org/hardware/{shared}-A</d:Scopes></d:ProbeMatch></d:ProbeMatches>"
        );
        let obs = parse_rtsp_or_onvif(single.as_bytes()).expect("ONVIF ProbeMatches parses");
        assert_eq!(obs.hardware, ModelState::Conflict);

        let at_limit = "M".repeat(128);
        let fits = format!(
            "<d:ProbeMatches><d:ProbeMatch><d:Types>dn:NetworkVideoTransmitter</d:Types>\
<d:Scopes>onvif://www.onvif.org/hardware/{at_limit}</d:Scopes></d:ProbeMatch></d:ProbeMatches>"
        );
        let obs = parse_rtsp_or_onvif(fits.as_bytes()).expect("ONVIF ProbeMatches parses");
        assert_eq!(obs.hardware, ModelState::Unique(at_limit));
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
    fn declines_a_second_probe_match_beyond_many_tags() {
        let filler = "<d:X>x</d:X>".repeat(80);
        let onvif = format!(
            "<d:ProbeMatches><d:ProbeMatch>{filler}<d:Types>dn:NetworkVideoTransmitter</d:Types></d:ProbeMatch>\
<d:ProbeMatch><d:Types>dn:NetworkVideoStorage</d:Types></d:ProbeMatch></d:ProbeMatches>"
        );
        assert!(onvif.len() < crate::dpi::text_headers::MAX_SNAP_BYTES);
        assert!(parse_rtsp_or_onvif(onvif.as_bytes()).is_none());
    }

    #[test]
    fn declines_probe_matches_closed_beyond_the_inspection_window() {
        let filler = "<d:X>x</d:X>".repeat(200);
        let onvif = format!(
            "<d:ProbeMatches><d:ProbeMatch><d:Types>dn:NetworkVideoTransmitter</d:Types></d:ProbeMatch>{filler}\
<d:ProbeMatch><d:Types>dn:NetworkVideoStorage</d:Types></d:ProbeMatch></d:ProbeMatches>"
        );
        assert!(onvif.len() > crate::dpi::text_headers::MAX_SNAP_BYTES);
        assert!(parse_rtsp_or_onvif(onvif.as_bytes()).is_none());
    }

    #[test]
    fn ignores_types_and_scopes_outside_the_probe_match() {
        let onvif = br#"<s:Envelope><s:Header><d:Types>dn:NetworkVideoStorage</d:Types></s:Header>
<s:Body><d:ProbeMatches><d:ProbeMatch><a:EndpointReference><a:Address>urn:uuid:00000000-0000-0000-0000-000000000001</a:Address></a:EndpointReference></d:ProbeMatch>
<d:Scopes>onvif://www.onvif.org/hardware/NVR-A</d:Scopes></d:ProbeMatches></s:Body></s:Envelope>"#;
        assert!(parse_rtsp_or_onvif(onvif).is_none());
    }

    #[test]
    fn parses_a_complete_hello_announcement() {
        let hello = br#"<s:Envelope><s:Body><d:Hello><d:Types>dn:NetworkVideoTransmitter</d:Types>
<d:Scopes>onvif://www.onvif.org/hardware/CAM-200</d:Scopes></d:Hello></s:Body></s:Envelope>"#;
        let obs = parse_rtsp_or_onvif(hello).expect("ONVIF Hello parses");
        assert_eq!(obs.device_types, vec!["NetworkVideoTransmitter"]);
        assert_eq!(obs.hardware, ModelState::Unique("CAM-200".to_owned()));
        assert!(parse_rtsp_or_onvif(&hello[..hello.len() - 30]).is_none());
    }

    #[test]
    fn generic_ws_discovery_device_is_not_onvif() {
        let printer = br#"<s:Envelope><s:Body><d:ProbeMatches><d:ProbeMatch>
<d:Types>wsdp:Device wprt:PrintDeviceType</d:Types>
<d:Scopes>http://printer01.example.com/scope</d:Scopes>
</d:ProbeMatch></d:ProbeMatches></s:Body></s:Envelope>"#;
        assert!(parse_rtsp_or_onvif(printer).is_none());
    }

    #[test]
    fn rejects_non_rtsp_and_non_onvif_payloads() {
        assert!(parse_rtsp_or_onvif(b"opaque bytes on 554").is_none());
        assert!(parse_rtsp_or_onvif(b"<soap>unrelated</soap>").is_none());
    }
}
