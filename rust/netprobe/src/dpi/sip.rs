//! Bounded passive SIP/SDP dissector (`udp,tcp/5060,5061`).
//!
//! Extracts only `User-Agent` product tokens from directly sent requests and
//! SDP media presence flags; never reads `From`, `To`, `Contact`, `Call-ID`,
//! and drops SIP/tel URIs, extensions, and phone numbers from retained banners.
//! Response `Server` banners are not attributed: a proxy relaying a response
//! keeps the originating endpoint's `Server` header.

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

    let direct_request =
        is_request && find_header_end(slice).is_some() && via_entries(headers) == 1;
    let banner = if direct_request {
        banner_from(headers, "user-agent")
    } else {
        None
    };
    let (has_audio, has_video) = sdp_body(slice, headers).map_or((false, false), scan_sdp_media);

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
    let value = sanitize_token(&strip_comments(&value).replace('\t', " "), usize::MAX)?;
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
/// `ext=1234`, comments, and phone numbers are dropped. Whole tokens are
/// filtered before the `MAX_TOKEN_LEN` cap, and a retained token that would
/// not fit intact is dropped rather than truncated.
fn product_tokens(banner: &str) -> Option<String> {
    let mut kept = String::new();
    for token in banner.split_whitespace().filter_map(product_token) {
        let separator = usize::from(!kept.is_empty());
        if kept.len() + separator + token.len() > MAX_TOKEN_LEN {
            continue;
        }
        if separator == 1 {
            kept.push(' ');
        }
        kept.push_str(token);
    }
    (!kept.is_empty()).then_some(kept)
}

/// The retained part of one `name[/version]` token: the whole token when both
/// parts are safe, only the name when the version alone is unsafe, and nothing
/// when the name is unsafe or the token is an extension in either part.
fn product_token(token: &str) -> Option<&str> {
    let (name, version) = match token.split_once('/') {
        Some((name, version)) => (name, Some(version)),
        None => (token, None),
    };
    if !name.starts_with(|c: char| c.is_ascii_alphabetic())
        || !is_safe_part(name)
        || has_extension_segment(name)
        || version
            .is_some_and(|version| ends_with_extension_prefix(name) && leads_with_digit(version))
    {
        return None;
    }
    match version {
        Some(version)
            if is_safe_part(version)
                && !has_extension_segment(version)
                && digit_count(token) < MIN_PHONE_DIGITS =>
        {
            Some(token)
        }
        _ => Some(name),
    }
}

fn is_safe_part(part: &str) -> bool {
    !part.is_empty()
        && part
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
        && digit_count(part) < MIN_PHONE_DIGITS
}

fn digit_count(text: &str) -> usize {
    text.bytes().filter(u8::is_ascii_digit).count()
}

fn starts_with_digit(text: &str) -> bool {
    text.starts_with(|c: char| c.is_ascii_digit())
}

const EXTENSION_PREFIXES: [&str; 5] = ["extension", "ext", "tel", "dn", "x"];

const SEGMENT_SEPARATORS: [char; 3] = ['-', '_', '.'];

fn segments(part: &str) -> impl DoubleEndedIterator<Item = &str> {
    part.split(SEGMENT_SEPARATORS)
        .filter(|segment| !segment.is_empty())
}

fn ends_with_extension_prefix(name: &str) -> bool {
    segments(name).next_back().is_some_and(|last| {
        EXTENSION_PREFIXES
            .iter()
            .any(|prefix| last.eq_ignore_ascii_case(prefix))
    })
}

fn leads_with_digit(part: &str) -> bool {
    segments(part).next().is_some_and(starts_with_digit)
}

/// True when a non-empty `-`, `_` or `.` separated segment is an extension
/// marker followed by digits, either in the same segment (`x12`) or the next
/// (`ext.12`, `Ext.-12`).
fn has_extension_segment(part: &str) -> bool {
    let segments: Vec<&str> = segments(part).collect();
    segments.iter().enumerate().any(|(idx, segment)| {
        EXTENSION_PREFIXES.iter().any(|prefix| {
            let Some(rest) = segment
                .get(..prefix.len())
                .filter(|head| head.eq_ignore_ascii_case(prefix))
                .and_then(|_| segment.get(prefix.len()..))
            else {
                return false;
            };
            if rest.is_empty() {
                segments
                    .get(idx + 1)
                    .is_some_and(|next| starts_with_digit(next))
            } else {
                starts_with_digit(rest)
            }
        })
    })
}

/// The first message's body when it is declared `application/sdp`, bounded by
/// its `Content-Length` (or compact `l`) when present.
fn sdp_body<'a>(slice: &'a [u8], headers: &str) -> Option<&'a str> {
    let content_type = unfolded_values(headers, |header| {
        header.eq_ignore_ascii_case("content-type") || header.eq_ignore_ascii_case("c")
    })
    .into_iter()
    .next()?;
    let media_type = content_type.split(';').next().unwrap_or("").trim();
    if !media_type.eq_ignore_ascii_case("application/sdp") {
        return None;
    }
    let header_end = find_header_end(slice)?;
    let terminator = if slice[header_end..].starts_with(b"\r\n\r\n") {
        4
    } else {
        2
    };
    let body = &slice[header_end + terminator..];
    let declared = unfolded_values(headers, |header| {
        header.eq_ignore_ascii_case("content-length") || header.eq_ignore_ascii_case("l")
    })
    .into_iter()
    .next();
    let body = match declared {
        Some(value) => {
            let length: usize = value.trim().parse().ok()?;
            &body[..length.min(body.len())]
        }
        None => body,
    };
    if body.is_empty() {
        return None;
    }
    std::str::from_utf8(body).ok()
}

fn scan_sdp_media(text: &str) -> (bool, bool) {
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
Via: SIP/2.0/UDP 192.0.2.40:5060;branch=z9hG4bK-phone\r\n\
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

    fn agent_banner(user_agent: &str) -> Option<String> {
        let raw = format!(
            "REGISTER sip:pbx.example.com SIP/2.0\r\nVia: SIP/2.0/UDP 192.0.2.40:5060\r\nUser-Agent: {user_agent}\r\n\r\n"
        );
        parse_sip(raw.as_bytes())
            .expect("SIP request parses")
            .banner
    }

    #[test]
    fn strips_sip_uris_extensions_and_phone_numbers_from_user_agent() {
        let cases = [
            (
                "ExamplePBX 20.1 <sip:100@pbx.example.com> tel:+15550100123",
                Some("ExamplePBX"),
            ),
            (
                "ExamplePhone +1 555 0100 123 user@pbx.example.com T54W 96.86.0.70",
                Some("ExamplePhone T54W"),
            ),
            ("sip:200@pbx.example.com 555-0142", None),
            (
                "ExamplePBX https://example.com/contact 555.010.1234 ext=5550101234 2.4.1",
                Some("ExamplePBX"),
            ),
            (
                "ExamplePhone urn:example:alice 555.010 1234 T54W 2.4",
                Some("ExamplePhone T54W"),
            ),
            (
                "ExamplePhone ext=1234 x;tel=0142 (desk) [lab] T54W/2.4",
                Some("ExamplePhone T54W/2.4"),
            ),
            ("ExamplePhone 555 - 0100", Some("ExamplePhone")),
            ("ExamplePhone x1234 T54W", Some("ExamplePhone T54W")),
            ("ExamplePhone\tx1234\tT54W", Some("ExamplePhone T54W")),
            (
                "ExamplePhone ext/1234 X/0142 tel/555.0100 T54W",
                Some("ExamplePhone T54W"),
            ),
            ("Yealink/96.86.0.70 SIP-T54W", Some("Yealink SIP-T54W")),
            (
                "ExamplePhone ext.12-34 ext/12-34 x12.34 T54W",
                Some("ExamplePhone T54W"),
            ),
            ("ExamplePhone/ext_12-34", Some("ExamplePhone")),
            ("ExamplePhone-ext.12-34 T54W", Some("T54W")),
            ("ExamplePhone_x12 Desk.dn-34", None),
            ("ExamplePhone-ext/12-34 T54W", Some("T54W")),
            ("ExamplePhone/2.4-ext.12 T54W", Some("ExamplePhone T54W")),
            ("ExamplePhone-T54W/2.4", Some("ExamplePhone-T54W/2.4")),
            ("ExamplePhone Ext.-1234 T54W", Some("ExamplePhone T54W")),
            ("ExamplePhone-ext./1234 T54W", Some("T54W")),
            ("ExamplePhone ext/-1234 T54W", Some("ExamplePhone T54W")),
            ("ExamplePhone/2.0-x_-12 T54W", Some("ExamplePhone T54W")),
            ("ExamplePhone-ext.12-34-Pro T54W", Some("T54W")),
            (
                "ExamplePhone/2-ext.12-34-Pro T54W",
                Some("ExamplePhone T54W"),
            ),
            ("ExamplePhone-ext/1234-Pro T54W", Some("T54W")),
            ("ExamplePhone-x12-Pro/2.4 T54W", Some("T54W")),
            ("ExamplePhone/x1234", Some("ExamplePhone")),
            (
                "Yealink/2.4.1 ExamplePhone/555-0100-1234",
                Some("Yealink/2.4.1 ExamplePhone"),
            ),
            (
                "ExamplePBX ext.1234 EXT-0142 Extension_77 tel5 DN.4",
                Some("ExamplePBX"),
            ),
        ];
        let letters = "a".repeat(111);
        let wide = "b".repeat(120);
        let cases: Vec<(String, Option<String>)> = cases
            .into_iter()
            .map(|(agent, expected)| (agent.to_owned(), expected.map(str::to_owned)))
            .chain([
                (
                    format!("{letters} ExamplePhone/5550100"),
                    Some(format!("{letters} ExamplePhone")),
                ),
                (format!("{wide} ExamplePhone-T54W"), Some(wide.clone())),
                (format!("{} T54W", "c".repeat(129)), Some("T54W".to_owned())),
            ])
            .collect();
        for (user_agent, expected) in cases {
            assert_eq!(agent_banner(&user_agent), expected, "{user_agent}");
        }
    }

    #[test]
    fn response_server_banners_are_never_attributed() {
        let relayed = b"SIP/2.0 200 OK\r\n\
Via: SIP/2.0/UDP 192.0.2.40:5060;branch=z9hG4bK-phone\r\n\
Server: Yealink SIP-T54W\r\n\
User-Agent: Yealink SIP-T54W\r\n\r\n";
        let obs = parse_sip(relayed).expect("SIP response parses");
        assert!(obs.is_response);
        assert_eq!(obs.banner, None);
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

        let no_via = b"REGISTER sip:pbx.example.com SIP/2.0\r\n\
User-Agent: Yealink SIP-T54W\r\n\r\n";
        assert_eq!(parse_sip(no_via).unwrap().banner, None);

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
    }

    #[test]
    fn words_inside_comments_never_become_product_tokens() {
        assert_eq!(
            agent_banner("ExampleSoftphone (compatible with Yealink devices)").as_deref(),
            Some("ExampleSoftphone")
        );

        let nested_and_folded = b"REGISTER sip:pbx.example.com SIP/2.0\r\n\
Via: SIP/2.0/UDP 192.0.2.40:5060\r\n\
User-Agent: ExamplePBX/2.4 (build (Yealink\r\n\
\x20bridge) Polycom) ExampleEdge\r\n\r\n";
        assert_eq!(
            parse_sip(nested_and_folded).unwrap().banner.as_deref(),
            Some("ExamplePBX/2.4 ExampleEdge")
        );

        assert_eq!(
            agent_banner("ExamplePBX (Yealink Polycom").as_deref(),
            Some("ExamplePBX")
        );
    }

    #[test]
    fn sdp_media_comes_only_from_the_first_message_sdp_body() {
        let pipelined = b"OPTIONS sip:pbx.example.com SIP/2.0\r\n\
Via: SIP/2.0/TCP 192.0.2.40:5060;branch=z9hG4bK-a\r\n\
Content-Length: 0\r\n\r\n\
INVITE sip:pbx.example.com SIP/2.0\r\n\
Via: SIP/2.0/TCP 192.0.2.40:5060;branch=z9hG4bK-b\r\n\
Content-Type: application/sdp\r\n\
Content-Length: 26\r\n\r\n\
m=audio 4000 RTP/AVP 0\r\n";
        let obs = parse_sip(pipelined).expect("first message parses");
        assert!(!obs.has_audio && !obs.has_video);

        let not_sdp = b"MESSAGE sip:pbx.example.com SIP/2.0\r\n\
Via: SIP/2.0/UDP 192.0.2.40:5060;branch=z9hG4bK-c\r\n\
Content-Type: text/plain\r\n\r\n\
m=audio 4000 RTP/AVP 0\r\n";
        let obs = parse_sip(not_sdp).expect("MESSAGE parses");
        assert!(!obs.has_audio);

        let compact = b"INVITE sip:pbx.example.com SIP/2.0\r\n\
v: SIP/2.0/TCP 192.0.2.40:5060;branch=z9hG4bK-d\r\n\
c: application/sdp\r\n\
l: 24\r\n\r\n\
m=audio 4000 RTP/AVP 0\r\n\
OPTIONS sip:pbx.example.com SIP/2.0\r\n\
c: application/sdp\r\n\r\n\
m=video 4002 RTP/AVP 96\r\n";
        let obs = parse_sip(compact).expect("compact INVITE parses");
        assert!(obs.has_audio);
        assert!(!obs.has_video);
    }

    #[test]
    fn rejects_non_sip_payload_on_port_5060() {
        assert!(parse_sip(b"HTTP/1.1 200 OK\r\nServer: nginx\r\n\r\n").is_none());
    }
}
