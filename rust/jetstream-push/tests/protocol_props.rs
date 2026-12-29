// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Hegel property tests for zero-allocation NATS wire encoders and parsers.

use bytes::BytesMut;
use hegel::{TestCase, generators as gs};
use jetstream_push::{
    IngressIdGenerator,
    protocol::{
        ProtocolError, PubAckResponse, ServerFrame, parse_frame, parse_pub_ack, parse_server_info,
        write_hpub, write_hpub_with_headers,
    },
};
use serde_json::Value;

fn draw_ws(tc: &TestCase) -> &'static str {
    let options = ["", " ", "  ", "\t", "\r\n", " \n\t "];
    options[tc.draw(
        gs::integers::<usize>()
            .min_value(0)
            .max_value(options.len() - 1),
    )]
}

fn draw_ident(tc: &TestCase) -> String {
    tc.draw(
        gs::text()
            .alphabet("abcdefghijklmnopqrstuvwxyz0123456789-_.")
            .min_size(1)
            .max_size(24),
    )
}

fn draw_json_value_str(tc: &TestCase) -> String {
    let base = draw_ident(tc);
    match tc.draw(gs::integers::<u8>().min_value(0).max_value(4)) {
        0 => base,
        1 => format!(r"{base}\u0026x"),
        2 => format!(r#"{base}\"\\\/\n\t"#),
        3 => format!(r"{base}\u00e9"),
        _ => format!(r"{base}\uD83D\uDE00"),
    }
}

fn maybe_escape_key(tc: &TestCase, key: &str) -> String {
    if tc.draw(gs::booleans())
        && let Some((&first, rest)) = key.as_bytes().split_first()
    {
        let rest = std::str::from_utf8(rest).unwrap();
        return format!(r"\u00{first:02x}{rest}");
    }
    key.to_owned()
}

fn draw_unknown_pair(tc: &TestCase) -> String {
    let key = format!("ext_{}", draw_ident(tc));
    let val = match tc.draw(gs::integers::<u8>().min_value(0).max_value(5)) {
        0 => "null".to_owned(),
        1 => "true".to_owned(),
        2 => "-42.5e+2".to_owned(),
        3 => r#""escaped\"\\\/\n\t\u00e9""#.to_owned(),
        4 => r#"{"nested":[1,false,null,{"k":"v"}]}"#.to_owned(),
        _ => r#"[0,1,"two",{"three":3}]"#.to_owned(),
    };
    format!(r#""{key}":{val}"#)
}

#[hegel::test]
fn parse_pub_ack_matches_serde_json_oracle(tc: TestCase) {
    let is_error = tc.draw(gs::booleans());
    let mut fields: Vec<String> = Vec::new();
    if is_error {
        let code = tc.draw(gs::integers::<u16>().min_value(100).max_value(599));
        let err_code = tc.draw(gs::integers::<u16>());
        let desc = draw_json_value_str(&tc);
        let include_err_code = tc.draw(gs::booleans());
        let code_key = maybe_escape_key(&tc, "code");
        let desc_key = maybe_escape_key(&tc, "description");
        let mut err_fields = vec![
            format!(r#""{code_key}":{code}"#),
            format!(r#""{desc_key}":"{desc}""#),
        ];
        if include_err_code {
            let ec_key = maybe_escape_key(&tc, "err_code");
            err_fields.push(format!(r#""{ec_key}":{err_code}"#));
        }
        if tc.draw(gs::booleans()) {
            err_fields.push(draw_unknown_pair(&tc));
        }
        let err_key = maybe_escape_key(&tc, "error");
        fields.push(format!(r#""{err_key}":{{{}}}"#, err_fields.join(",")));
    } else {
        let stream = draw_json_value_str(&tc);
        let seq = tc.draw(gs::integers::<u64>().min_value(1));
        let stream_key = maybe_escape_key(&tc, "stream");
        let seq_key = maybe_escape_key(&tc, "seq");
        fields.push(format!(r#""{stream_key}":"{stream}""#));
        fields.push(format!(r#""{seq_key}":{seq}"#));
        if tc.draw(gs::booleans()) {
            let domain = draw_json_value_str(&tc);
            let dom_key = maybe_escape_key(&tc, "domain");
            fields.push(format!(r#""{dom_key}":"{domain}""#));
        }
        if tc.draw(gs::booleans()) {
            let dup = tc.draw(gs::booleans());
            let dup_key = maybe_escape_key(&tc, "duplicate");
            fields.push(format!(r#""{dup_key}":{dup}"#));
        }
    }
    let extra_count = tc.draw(gs::integers::<usize>().min_value(0).max_value(3));
    for _ in 0..extra_count {
        fields.push(draw_unknown_pair(&tc));
    }
    // Rotate field order deterministically to cover arbitrary key ordering.
    let rot = tc.draw(
        gs::integers::<usize>()
            .min_value(0)
            .max_value(fields.len() - 1),
    );
    fields.rotate_left(rot);
    let ws = draw_ws(&tc);
    let json = format!("{ws}{{{ws}{}{ws}}}{ws}", fields.join(&format!(",{ws}")));

    let oracle: Value = serde_json::from_str(&json).expect("generated JSON must be valid");
    let parsed = parse_pub_ack(json.as_bytes()).expect("parser must accept valid PubAck JSON");

    if let Some(err) = oracle.get("error").and_then(Value::as_object) {
        let PubAckResponse::Error(actual) = parsed else {
            panic!("expected error PubAck for {json}");
        };
        assert_eq!(u64::from(actual.code), err["code"].as_u64().unwrap());
        assert_eq!(
            u64::from(actual.err_code),
            err.get("err_code").and_then(Value::as_u64).unwrap_or(0)
        );
        assert_eq!(
            actual.description.as_ref(),
            err.get("description").and_then(Value::as_str).unwrap_or("")
        );
    } else {
        let PubAckResponse::Ack(actual) = parsed else {
            panic!("expected ok PubAck for {json}");
        };
        assert_eq!(actual.stream.as_ref(), oracle["stream"].as_str().unwrap());
        assert_eq!(actual.seq, oracle["seq"].as_u64().unwrap());
        assert_eq!(
            actual.domain.as_deref(),
            oracle.get("domain").and_then(Value::as_str)
        );
        assert_eq!(
            actual.duplicate,
            oracle
                .get("duplicate")
                .and_then(Value::as_bool)
                .unwrap_or(false)
        );
    }
}

#[hegel::test]
fn parse_server_info_matches_serde_json_oracle_with_escapes(tc: TestCase) {
    let nonce = draw_json_value_str(&tc);
    let headers = tc.draw(gs::booleans());
    let max_payload = tc.draw(gs::integers::<usize>().min_value(64).max_value(10_000_000));
    let nonce_key = maybe_escape_key(&tc, "nonce");
    let headers_key = maybe_escape_key(&tc, "headers");
    let max_key = maybe_escape_key(&tc, "max_payload");
    let json = format!(
        r#"{{"{nonce_key}":"{nonce}","{headers_key}":{headers},"{max_key}":{max_payload},{}}}"#,
        draw_unknown_pair(&tc)
    );
    let oracle: Value = serde_json::from_str(&json).expect("generated INFO JSON must be valid");
    let parsed = parse_server_info(json.as_bytes()).expect("parser must accept valid INFO JSON");
    assert_eq!(
        parsed.nonce.as_deref(),
        oracle.get("nonce").and_then(Value::as_str)
    );
    assert_eq!(parsed.headers, oracle["headers"].as_bool().unwrap());
    assert_eq!(
        parsed.max_payload,
        oracle["max_payload"].as_u64().map(|v| v as usize)
    );
}

#[hegel::test]
fn parse_pub_ack_rejects_malformed_or_incomplete_json(tc: TestCase) {
    let raw = tc.draw(gs::binary().max_size(64));
    let oracle_ok = serde_json::from_slice::<Value>(&raw).ok();
    let parsed = parse_pub_ack(&raw);
    if oracle_ok.is_none() {
        assert!(parsed.is_err(), "accepted invalid JSON: {raw:?}");
    }
    if let Ok(PubAckResponse::Ack(ack)) = parsed {
        let v = oracle_ok.expect("accepted Ack must be valid JSON");
        assert!(!ack.stream.is_empty());
        assert!(ack.seq >= 1);
        assert_eq!(
            v.get("stream").and_then(Value::as_str),
            Some(ack.stream.as_ref())
        );
        assert_eq!(v.get("seq").and_then(Value::as_u64), Some(ack.seq));
    }
}

#[test]
fn parse_pub_ack_rejects_zero_sequence_and_empty_stream() {
    assert_eq!(
        parse_pub_ack(br#"{"stream":"metrics","seq":0}"#),
        Err(jetstream_push::protocol::ProtocolError::InvalidPubAck)
    );
    assert_eq!(
        parse_pub_ack(br#"{"stream":"","seq":1}"#),
        Err(jetstream_push::protocol::ProtocolError::InvalidPubAck)
    );
}

#[hegel::test]
fn parse_frame_handles_truncation_and_hmsg_status(tc: TestCase) {
    let payload = tc.draw(gs::binary().max_size(64));
    let status = match tc.draw(gs::integers::<u8>().min_value(0).max_value(2)) {
        0 => None,
        1 => Some(503u16),
        _ => Some(408u16),
    };
    let header = match status {
        Some(code) => format!("NATS/1.0 {code}\r\n\r\n"),
        None => "NATS/1.0\r\nX-Test: 1\r\n\r\n".to_owned(),
    };
    let total = header.len() + payload.len();
    let mut wire = format!(
        "HMSG _INBOX.abc.1.f 1 {} {}\r\n{header}",
        header.len(),
        total
    )
    .into_bytes();
    wire.extend_from_slice(&payload);
    wire.extend_from_slice(b"\r\n");

    for cut in 0..wire.len() {
        assert_eq!(
            parse_frame(&wire[..cut]).unwrap(),
            None,
            "truncated frame at {cut}/{} must return None",
            wire.len()
        );
    }
    let (frame, consumed) = parse_frame(&wire).unwrap().expect("complete frame");
    assert_eq!(consumed, wire.len());
    assert_eq!(
        frame,
        ServerFrame::HMsg {
            subject: b"_INBOX.abc.1.f",
            sid: b"1",
            reply: None,
            headers: header.as_bytes(),
            payload: &payload,
            status,
        }
    );
}

#[hegel::test]
fn write_hpub_encodes_exact_lengths_and_hex_token(tc: TestCase) {
    let subject = draw_ident(&tc);
    let stream = draw_ident(&tc);
    let msg_id = draw_ident(&tc);
    let token = tc.draw(gs::integers::<u64>());
    let payload = tc.draw(gs::binary().max_size(128));
    let mut buf = BytesMut::new();
    write_hpub(
        &mut buf,
        subject.as_bytes(),
        b"_INBOX.seed.1.",
        token,
        msg_id.as_bytes(),
        stream.as_bytes(),
        &payload,
    )
    .expect("valid HPUB inputs must encode");

    let head_end = buf.windows(2).position(|w| w == b"\r\n").unwrap();
    let head = std::str::from_utf8(&buf[..head_end]).unwrap();
    let parts: Vec<&str> = head.split(' ').collect();
    assert_eq!(parts.len(), 5);
    assert_eq!(parts[0], "HPUB");
    assert_eq!(parts[1], subject);
    assert_eq!(parts[2], format!("_INBOX.seed.1.{token:x}"));
    let hdr_len: usize = parts[3].parse().unwrap();
    let total_len: usize = parts[4].parse().unwrap();
    let body = &buf[head_end + 2..];
    assert_eq!(body.len(), total_len + 2);
    assert_eq!(&body[total_len..], b"\r\n");
    let hdr = std::str::from_utf8(&body[..hdr_len]).unwrap();
    assert!(hdr.contains(&format!("Nats-Msg-Id: {msg_id}\r\n")));
    assert!(hdr.contains(&format!("Nats-Expected-Stream: {stream}\r\n")));
    assert_eq!(&body[hdr_len..total_len], &payload[..]);
}

#[hegel::test]
fn write_hpub_with_headers_encodes_extra_headers_and_rejects_injection(tc: TestCase) {
    let subject = draw_ident(&tc);
    let stream = draw_ident(&tc);
    let msg_id = draw_ident(&tc);
    let token = tc.draw(gs::integers::<u64>());
    let payload = tc.draw(gs::binary().max_size(128));
    let k1 = draw_ident(&tc);
    let v1 = draw_ident(&tc);
    let k2 = draw_ident(&tc);
    let v2 = draw_ident(&tc);
    let extra: [(&[u8], &[u8]); 2] = [
        (k1.as_bytes(), v1.as_bytes()),
        (k2.as_bytes(), v2.as_bytes()),
    ];
    let mut buf = BytesMut::new();
    write_hpub_with_headers(
        &mut buf,
        subject.as_bytes(),
        b"_INBOX.seed.1.",
        token,
        msg_id.as_bytes(),
        stream.as_bytes(),
        &extra,
        &payload,
    )
    .expect("valid extra headers must encode");

    let head_end = buf.windows(2).position(|w| w == b"\r\n").unwrap();
    let head = std::str::from_utf8(&buf[..head_end]).unwrap();
    let parts: Vec<&str> = head.split(' ').collect();
    let hdr_len: usize = parts[3].parse().unwrap();
    let total_len: usize = parts[4].parse().unwrap();
    let body = &buf[head_end + 2..];
    assert_eq!(body.len(), total_len + 2);
    let hdr = std::str::from_utf8(&body[..hdr_len]).unwrap();
    assert!(hdr.ends_with("\r\n\r\n"));
    assert!(hdr.contains(&format!("\r\n{k1}: {v1}\r\n")));
    assert!(hdr.contains(&format!("\r\n{k2}: {v2}\r\n")));
    assert_eq!(&body[hdr_len..total_len], &payload[..]);

    for (bad_k, bad_v) in [
        (b"".as_slice(), b"ok".as_slice()),
        (b"Bad:Key".as_slice(), b"ok".as_slice()),
        (b"Nats-Msg-Id".as_slice(), b"override".as_slice()),
        (b"nats-expected-stream".as_slice(), b"override".as_slice()),
        (b"X-Test".as_slice(), b"a\r\nInjected: 1".as_slice()),
        (b"X-Test".as_slice(), b"nul\0byte".as_slice()),
        (b"X-Test".as_slice(), b"esc\x1bseq".as_slice()),
        (b"X-Test".as_slice(), b"del\x7fbyte".as_slice()),
        (b"X-Test".as_slice(), b"vt\x0bbyte".as_slice()),
    ] {
        let mut bad_buf = BytesMut::new();
        assert_eq!(
            write_hpub_with_headers(
                &mut bad_buf,
                subject.as_bytes(),
                b"_INBOX.seed.1.",
                token,
                msg_id.as_bytes(),
                stream.as_bytes(),
                &[(bad_k, bad_v)],
                &payload,
            ),
            Err(ProtocolError::InvalidToken)
        );
    }
}

#[hegel::test]
fn ingress_id_generator_produces_unique_ascii_hex_ids(tc: TestCase) {
    let seed: [u8; 8] = tc
        .draw(gs::binary().min_size(8).max_size(8))
        .try_into()
        .unwrap();
    let mut id_gen = IngressIdGenerator::from_seed(seed);
    let mut buf = [0u8; 32];
    let mut prev = String::new();
    for _ in 0..8 {
        let id = id_gen.next_into(&mut buf);
        assert_eq!(id.len(), 32);
        assert!(
            id.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        );
        if !prev.is_empty() {
            assert!(id > prev.as_str());
        }
        prev.clear();
        prev.push_str(id);
    }
}
