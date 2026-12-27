//! Bounded passive SIP/SDP dissector (`udp,tcp/5060,5061`).
//!
//! Extracts only `Server`/`User-Agent` headers and SDP media presence flags;
//! never reads `From`, `To`, `Contact`, `Call-ID`, or SIP URIs.

use crate::dpi::text_headers::{bounded_slice, header_token, split_header_block};

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SipObservation {
    pub is_response: bool,
    pub banner: Option<String>,
    pub has_audio: bool,
    pub has_video: bool,
}

pub fn parse_sip(payload: &[u8]) -> Option<SipObservation> {
    let slice = bounded_slice(payload);
    let (first_line, headers) = split_header_block(slice)?;
    let is_response = first_line.starts_with("SIP/2.0 ");
    let is_request = !is_response && first_line.ends_with(" SIP/2.0");
    if !is_request && !is_response {
        return None;
    }

    let banner = header_token(headers, "server").or_else(|| header_token(headers, "user-agent"));
    let (has_audio, has_video) = scan_sdp_media(slice);

    Some(SipObservation {
        is_response,
        banner,
        has_audio,
        has_video,
    })
}

fn scan_sdp_media(slice: &[u8]) -> (bool, bool) {
    let Ok(text) = std::str::from_utf8(slice) else {
        return (false, false);
    };
    let mut has_audio = false;
    let mut has_video = false;
    for line in text.lines().take(64) {
        let trimmed = line.trim_end_matches('\r');
        if trimmed.starts_with("m=audio ") {
            has_audio = true;
        } else if trimmed.starts_with("m=video ") {
            has_video = true;
        }
    }
    (has_audio, has_video)
}

#[cfg(test)]
mod tests {
    use super::parse_sip;

    #[test]
    fn parses_sip_banner_and_sdp_media_without_uris_or_phone_numbers() {
        let raw = b"INVITE sip:+15550100123@pbx.example.com SIP/2.0\r\n\
From: <sip:+15550100199@pbx.example.com>\r\n\
To: <sip:+15550100123@pbx.example.com>\r\n\
User-Agent: ExamplePhone T54W 96.86.0.70\r\n\
Content-Type: application/sdp\r\n\r\n\
v=0\r\n\
m=audio 4000 RTP/AVP 0 8\r\n\
m=video 4002 RTP/AVP 96\r\n";

        let obs = parse_sip(raw).expect("valid SIP invite parses");
        assert!(!obs.is_response);
        assert_eq!(obs.banner.as_deref(), Some("ExamplePhone T54W 96.86.0.70"));
        assert!(obs.has_audio);
        assert!(obs.has_video);
        assert!(!format!("{obs:?}").contains("5550100"));
        assert!(!format!("{obs:?}").contains("pbx.example.com"));

        for prefix_len in 0..raw.len() {
            let _ = parse_sip(&raw[..prefix_len]);
        }
    }

    #[test]
    fn rejects_non_sip_payload_on_port_5060() {
        assert!(parse_sip(b"HTTP/1.1 200 OK\r\nServer: nginx\r\n\r\n").is_none());
    }
}
