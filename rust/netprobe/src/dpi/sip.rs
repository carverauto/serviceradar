//! Bounded passive SIP/SDP dissector (`udp,tcp/5060,5061`).
//!
//! Extracts only `Server`/`User-Agent` product tokens and SDP media presence
//! flags; never reads `From`, `To`, `Contact`, `Call-ID`, and drops SIP/tel
//! URIs and phone numbers from retained banners.

use std::fmt;

use crate::dpi::text_headers::{bounded_slice, header_token, split_header_block};

const MIN_PHONE_DIGITS: usize = 7;

#[derive(Clone, Eq, PartialEq)]
pub struct SipObservation {
    pub is_response: bool,
    pub banner: Option<String>,
    pub has_audio: bool,
    pub has_video: bool,
}

impl fmt::Debug for SipObservation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SipObservation")
            .field("is_response", &self.is_response)
            .field("banner", &self.banner.as_ref().map(|_| "<redacted>"))
            .field("has_audio", &self.has_audio)
            .field("has_video", &self.has_video)
            .finish()
    }
}

pub fn parse_sip(payload: &[u8]) -> Option<SipObservation> {
    let slice = bounded_slice(payload);
    let (first_line, headers) = split_header_block(slice)?;
    let is_response = first_line.starts_with("SIP/2.0 ");
    let is_request = !is_response && first_line.ends_with(" SIP/2.0");
    if !is_request && !is_response {
        return None;
    }

    let banner = header_token(headers, "server")
        .and_then(|value| product_tokens(&value))
        .or_else(|| header_token(headers, "user-agent").and_then(|value| product_tokens(&value)));
    let (has_audio, has_video) = scan_sdp_media(slice);

    Some(SipObservation {
        is_response,
        banner,
        has_audio,
        has_video,
    })
}

/// Keep only product/version tokens: drop any token carrying a URI scheme
/// (`:`), `@`, or seven or more digits, and any run of letterless numeric
/// tokens that together hold seven or more digits (a split phone number).
fn product_tokens(banner: &str) -> Option<String> {
    let mut kept: Vec<&str> = Vec::new();
    let mut numeric_run: Vec<&str> = Vec::new();
    let mut run_digits = 0usize;
    for token in banner.split_whitespace() {
        let digits = digit_count(token);
        if digits > 0 && !token.chars().any(|c| c.is_alphabetic()) {
            run_digits += digits;
            numeric_run.push(token);
            continue;
        }
        flush_numeric_run(&mut kept, &mut numeric_run, &mut run_digits);
        if !is_identifying(token) {
            kept.push(token);
        }
    }
    flush_numeric_run(&mut kept, &mut numeric_run, &mut run_digits);
    (!kept.is_empty()).then(|| kept.join(" "))
}

fn flush_numeric_run<'a>(kept: &mut Vec<&'a str>, run: &mut Vec<&'a str>, run_digits: &mut usize) {
    if *run_digits < MIN_PHONE_DIGITS {
        kept.extend(run.iter().copied().filter(|token| !is_identifying(token)));
    }
    run.clear();
    *run_digits = 0;
}

fn digit_count(token: &str) -> usize {
    token.chars().filter(char::is_ascii_digit).count()
}

fn is_identifying(token: &str) -> bool {
    token.contains(':') || token.contains('@') || digit_count(token) >= MIN_PHONE_DIGITS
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
        assert_eq!(obs.banner.as_deref(), Some("ExamplePhone T54W"));
        assert!(obs.has_audio);
        assert!(obs.has_video);
        assert!(!format!("{obs:?}").contains("5550100"));
        assert!(!format!("{obs:?}").contains("pbx.example.com"));
        assert!(!format!("{obs:?}").contains("ExamplePhone"));

        for prefix_len in 0..raw.len() {
            let _ = parse_sip(&raw[..prefix_len]);
        }
    }

    #[test]
    fn strips_sip_uris_and_phone_numbers_from_server_and_user_agent() {
        let server = b"SIP/2.0 200 OK\r\n\
Server: ExamplePBX 20.1 <sip:100@pbx.example.com> tel:+15550100123\r\n\r\n";
        let obs = parse_sip(server).expect("SIP response parses");
        assert_eq!(obs.banner.as_deref(), Some("ExamplePBX 20.1"));

        let agent = b"REGISTER sip:pbx.example.com SIP/2.0\r\n\
User-Agent: ExamplePhone +1 555 0100 123 user@pbx.example.com T54W 96.86.0.70\r\n\r\n";
        let obs = parse_sip(agent).expect("SIP request parses");
        assert_eq!(obs.banner.as_deref(), Some("ExamplePhone T54W"));

        let only_identity = b"SIP/2.0 200 OK\r\n\
Server: sip:200@pbx.example.com 555-0142\r\n\
User-Agent: ExamplePhone\r\n\r\n";
        let obs = parse_sip(only_identity).expect("SIP response parses");
        assert_eq!(obs.banner.as_deref(), Some("ExamplePhone"));

        let separated = b"SIP/2.0 200 OK\r\n\
Server: ExamplePBX https://example.com/contact 555.010.1234 ext=5550101234 2.4.1\r\n\r\n";
        let obs = parse_sip(separated).expect("SIP response parses");
        assert_eq!(obs.banner.as_deref(), Some("ExamplePBX 2.4.1"));

        let urn_and_split_number = b"REGISTER sip:pbx.example.com SIP/2.0\r\n\
User-Agent: ExamplePhone urn:example:alice 555.010 1234 T54W 2.4\r\n\r\n";
        let obs = parse_sip(urn_and_split_number).expect("SIP request parses");
        assert_eq!(obs.banner.as_deref(), Some("ExamplePhone T54W 2.4"));
    }

    #[test]
    fn rejects_non_sip_payload_on_port_5060() {
        assert!(parse_sip(b"HTTP/1.1 200 OK\r\nServer: nginx\r\n\r\n").is_none());
    }
}
