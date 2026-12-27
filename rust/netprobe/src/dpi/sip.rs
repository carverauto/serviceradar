//! Bounded passive SIP/SDP dissector (`udp,tcp/5060,5061`).
//!
//! Extracts only `Server`/`User-Agent` product tokens and SDP media presence
//! flags; never reads `From`, `To`, `Contact`, `Call-ID`, and drops SIP/tel
//! URIs and phone numbers from retained banners.

use std::fmt;

use crate::dpi::text_headers::{
    MAX_TOKEN_LEN, bounded_slice, find_header_end, sanitize_token, split_header_block,
};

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

    let relayed_or_unverifiable =
        is_request && (find_header_end(slice).is_none() || via_entries(headers) > 1);
    let banner = if relayed_or_unverifiable {
        None
    } else {
        banner_from(headers, "server").or_else(|| banner_from(headers, "user-agent"))
    };
    let (has_audio, has_video) = scan_sdp_media(slice);

    Some(SipObservation {
        is_response,
        banner,
        has_audio,
        has_video,
    })
}

/// Product tokens from the first logical `name` header, with RFC 3261
/// comments removed so words inside `(...)` never become product names.
fn banner_from(headers: &str, name: &str) -> Option<String> {
    let value = unfolded_values(headers, |header| header.eq_ignore_ascii_case(name))
        .into_iter()
        .next()?;
    let value = sanitize_token(&strip_comments(&value), MAX_TOKEN_LEN)?;
    product_tokens(&value)
}

/// Count `Via` hops across repeated `Via`/`v` header lines, RFC 3261 folded
/// continuation lines, and comma-separated values; a request carrying more
/// than one was relayed by an intermediary.
fn via_entries(headers: &str) -> usize {
    unfolded_values(headers, |header| {
        header.eq_ignore_ascii_case("via") || header.eq_ignore_ascii_case("v")
    })
    .iter()
    .map(|value| count_hops(value))
    .sum()
}

/// Logical values of every header whose name satisfies `wanted`, joining
/// RFC 3261 continuation lines (leading space or tab) onto their header.
fn unfolded_values(headers: &str, wanted: impl Fn(&str) -> bool) -> Vec<String> {
    let mut values = Vec::new();
    let mut current: Option<String> = None;
    for line in headers.lines() {
        let line = line.trim_end_matches('\r');
        if line.starts_with([' ', '\t']) {
            if let Some(value) = current.as_mut() {
                value.push(' ');
                value.push_str(line.trim());
            }
            continue;
        }
        values.extend(current.take());
        current = line
            .split_once(':')
            .filter(|(name, _)| wanted(name.trim()))
            .map(|(_, rest)| rest.trim().to_owned());
    }
    values.extend(current);
    values
}

/// Drop RFC 3261 comment spans, honouring nesting and quoted-pair escapes;
/// an unclosed trailing comment is discarded.
fn strip_comments(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    let mut depth = 0usize;
    let mut escaped = false;
    for ch in value.chars() {
        if depth == 0 {
            if ch == '(' {
                depth = 1;
            } else {
                out.push(ch);
            }
            continue;
        }
        if escaped {
            escaped = false;
        } else if ch == '\\' {
            escaped = true;
        } else if ch == '(' {
            depth += 1;
        } else if ch == ')' {
            depth -= 1;
            if depth == 0 {
                out.push(' ');
            }
        }
    }
    out
}

fn count_hops(value: &str) -> usize {
    value
        .split(',')
        .filter(|hop| !hop.trim().is_empty())
        .count()
}

/// Keep only RFC 3261 product tokens (`name` or `name/version`, each part
/// limited to ASCII letters, digits, `.`, `_` and `-`, starting with a letter)
/// carrying fewer than seven digits, so URIs, `key=value` extensions such as
/// `ext=1234`, comments, and phone numbers are dropped.
fn product_tokens(banner: &str) -> Option<String> {
    let kept: Vec<&str> = banner
        .split_whitespace()
        .filter(|token| is_product_token(token))
        .collect();
    (!kept.is_empty()).then(|| kept.join(" "))
}

fn is_product_token(token: &str) -> bool {
    let is_part = |part: &str| {
        !part.is_empty()
            && part
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    };
    let (name, version) = match token.split_once('/') {
        Some((name, version)) => (name, Some(version)),
        None => (token, None),
    };
    name.starts_with(|c: char| c.is_ascii_alphabetic())
        && is_part(name)
        && version.is_none_or(is_part)
        && token.bytes().filter(u8::is_ascii_digit).count() < MIN_PHONE_DIGITS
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
        assert_eq!(obs.banner.as_deref(), Some("ExamplePBX"));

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
        assert_eq!(obs.banner.as_deref(), Some("ExamplePBX"));

        let urn_and_split_number = b"REGISTER sip:pbx.example.com SIP/2.0\r\n\
User-Agent: ExamplePhone urn:example:alice 555.010 1234 T54W 2.4\r\n\r\n";
        let obs = parse_sip(urn_and_split_number).expect("SIP request parses");
        assert_eq!(obs.banner.as_deref(), Some("ExamplePhone T54W"));

        let extension = b"REGISTER sip:pbx.example.com SIP/2.0\r\n\
User-Agent: ExamplePhone ext=1234 x;tel=0142 (desk) [lab] T54W/2.4\r\n\r\n";
        let obs = parse_sip(extension).expect("SIP request parses");
        assert_eq!(obs.banner.as_deref(), Some("ExamplePhone T54W/2.4"));

        let punctuated = b"SIP/2.0 200 OK\r\nServer: ExamplePhone 555 - 0100\r\n\r\n";
        let obs = parse_sip(punctuated).expect("SIP response parses");
        assert_eq!(obs.banner.as_deref(), Some("ExamplePhone"));
    }

    #[test]
    fn forwarded_requests_do_not_carry_the_originating_handset_banner() {
        let separate_lines = b"INVITE sip:200@pbx.example.com SIP/2.0\r\n\
Via: SIP/2.0/UDP 192.0.2.5:5060;branch=z9hG4bK-proxy\r\n\
Via: SIP/2.0/UDP 192.0.2.40:5060;branch=z9hG4bK-phone\r\n\
User-Agent: Yealink SIP-T54W\r\n\r\n";
        assert_eq!(parse_sip(separate_lines).unwrap().banner, None);

        let compact_and_comma = b"INVITE sip:200@pbx.example.com SIP/2.0\r\n\
v: SIP/2.0/UDP 192.0.2.5:5060;branch=z9hG4bK-proxy, SIP/2.0/UDP 192.0.2.40:5060;branch=z9hG4bK-phone\r\n\
User-Agent: Yealink SIP-T54W\r\n\r\n";
        assert_eq!(parse_sip(compact_and_comma).unwrap().banner, None);

        let folded = b"INVITE sip:200@pbx.example.com SIP/2.0\r\n\
Via: SIP/2.0/UDP 192.0.2.5:5060;branch=z9hG4bK-proxy,\r\n\
\x20SIP/2.0/UDP 192.0.2.40:5060;branch=z9hG4bK-phone\r\n\
User-Agent: Yealink SIP-T54W\r\n\r\n";
        assert_eq!(parse_sip(folded).unwrap().banner, None);

        let unterminated = b"INVITE sip:200@pbx.example.com SIP/2.0\r\n\
Via: SIP/2.0/UDP 192.0.2.40:5060;branch=z9hG4bK-phone\r\n\
User-Agent: Yealink SIP-T54W\r\n";
        assert_eq!(parse_sip(unterminated).unwrap().banner, None);

        let direct = b"INVITE sip:200@pbx.example.com SIP/2.0\r\n\
Via: SIP/2.0/UDP 192.0.2.40:5060;branch=z9hG4bK-phone\r\n\
User-Agent: Yealink SIP-T54W\r\n\r\n";
        assert_eq!(
            parse_sip(direct).unwrap().banner.as_deref(),
            Some("Yealink SIP-T54W")
        );

        let response = b"SIP/2.0 200 OK\r\n\
Via: SIP/2.0/UDP 192.0.2.5:5060;branch=z9hG4bK-proxy\r\n\
Via: SIP/2.0/UDP 192.0.2.40:5060;branch=z9hG4bK-phone\r\n\
Server: ExamplePBX\r\n\r\n";
        assert_eq!(
            parse_sip(response).unwrap().banner.as_deref(),
            Some("ExamplePBX")
        );
    }

    #[test]
    fn words_inside_comments_never_become_product_tokens() {
        let compatible = b"SIP/2.0 200 OK\r\n\
User-Agent: ExampleSoftphone (compatible with Yealink devices)\r\n\r\n";
        assert_eq!(
            parse_sip(compatible).unwrap().banner.as_deref(),
            Some("ExampleSoftphone")
        );

        let nested_and_folded = b"SIP/2.0 200 OK\r\n\
Server: ExamplePBX/2.4 (build (Yealink\r\n\
\x20bridge) Polycom) ExampleEdge\r\n\r\n";
        assert_eq!(
            parse_sip(nested_and_folded).unwrap().banner.as_deref(),
            Some("ExamplePBX/2.4 ExampleEdge")
        );

        let unclosed = b"SIP/2.0 200 OK\r\nServer: ExamplePBX (Yealink Polycom\r\n\r\n";
        assert_eq!(
            parse_sip(unclosed).unwrap().banner.as_deref(),
            Some("ExamplePBX")
        );
    }

    #[test]
    fn rejects_non_sip_payload_on_port_5060() {
        assert!(parse_sip(b"HTTP/1.1 200 OK\r\nServer: nginx\r\n\r\n").is_none());
    }
}
