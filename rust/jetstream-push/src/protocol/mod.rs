// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Pure sans-I/O, zero-allocation NATS wire protocol encoders and parsers.

mod auth;
mod frame;
mod json;

use std::borrow::Cow;

use bytes::BytesMut;
use thiserror::Error;

use json::Scanner;

pub use auth::write_connect;
pub use frame::parse_frame;

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";
const HDR_PREFIX: &[u8] = b"NATS/1.0\r\nNats-Msg-Id: ";
const HDR_STREAM: &[u8] = b"\r\nNats-Expected-Stream: ";
const HDR_END: &[u8] = b"\r\n\r\n";

/// Errors produced by pure NATS protocol encoding or parsing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Error)]
pub enum ProtocolError {
    #[error("invalid JSON syntax")]
    InvalidJson,
    #[error("invalid UTF-8")]
    InvalidUtf8,
    #[error("invalid PubAck payload")]
    InvalidPubAck,
    #[error("malformed protocol frame")]
    MalformedFrame,
    #[error("invalid protocol token")]
    InvalidToken,
    #[error("invalid NKey seed or signature")]
    InvalidCreds,
    #[error("missing server nonce for credentials authentication")]
    MissingNonce,
    #[error("output buffer too small")]
    BufferTooSmall,
}

/// Successful JetStream `PubAck` borrowed directly from the socket buffer
/// when unescaped, or decoded when JSON escapes are present.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PubAck<'a> {
    pub stream: Cow<'a, str>,
    pub seq: u64,
    pub domain: Option<Cow<'a, str>>,
    pub duplicate: bool,
}

/// Error JetStream `PubAck` borrowed directly from the socket buffer
/// when unescaped, or decoded when JSON escapes are present.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PubAckError<'a> {
    pub code: u16,
    pub err_code: u16,
    pub description: Cow<'a, str>,
}

/// Parsed response to a JetStream `HPUB`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PubAckResponse<'a> {
    Ack(PubAck<'a>),
    Error(PubAckError<'a>),
}

/// Relevant fields from the server's `INFO` JSON payload.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ServerInfo<'a> {
    pub nonce: Option<Cow<'a, str>>,
    pub tls_required: bool,
    pub tls_available: bool,
    pub max_payload: Option<usize>,
    pub headers: bool,
    pub ldm: bool,
}

/// A parsed NATS server protocol frame borrowing from the caller's read buffer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServerFrame<'a> {
    Ping,
    Pong,
    Ok,
    Err(&'a str),
    Info(&'a [u8]),
    Msg {
        subject: &'a [u8],
        sid: &'a [u8],
        reply: Option<&'a [u8]>,
        payload: &'a [u8],
    },
    HMsg {
        subject: &'a [u8],
        sid: &'a [u8],
        reply: Option<&'a [u8]>,
        headers: &'a [u8],
        payload: &'a [u8],
        status: Option<u16>,
    },
}

/// Parses a JetStream `PubAck` JSON object without allocating.
pub fn parse_pub_ack(bytes: &[u8]) -> Result<PubAckResponse<'_>, ProtocolError> {
    let mut scan = Scanner::new(bytes);
    let mut stream = None;
    let mut seq = None;
    let mut domain = None;
    let mut duplicate = false;
    let mut error = None;

    scan.read_object(|key, s| match key {
        "stream" => {
            stream = if s.consume_null() {
                None
            } else {
                Some(s.read_string()?)
            };
            Ok(())
        }
        "seq" => {
            seq = Some(s.read_u64()?);
            Ok(())
        }
        "domain" => {
            domain = if s.consume_null() {
                None
            } else {
                Some(s.read_string()?)
            };
            Ok(())
        }
        "duplicate" => {
            duplicate = s.read_bool()?;
            Ok(())
        }
        "error" => {
            if !s.consume_null() {
                error = Some(parse_pub_ack_error(s)?);
            }
            Ok(())
        }
        _ => s.skip_value(1),
    })?;
    scan.skip_ws();
    if !scan.is_eof() {
        return Err(ProtocolError::InvalidJson);
    }

    if let Some(err) = error {
        return Ok(PubAckResponse::Error(err));
    }
    let (Some(stream), Some(seq)) = (stream, seq) else {
        return Err(ProtocolError::InvalidPubAck);
    };
    Ok(PubAckResponse::Ack(PubAck {
        stream,
        seq,
        domain,
        duplicate,
    }))
}

fn parse_pub_ack_error<'a>(scan: &mut Scanner<'a>) -> Result<PubAckError<'a>, ProtocolError> {
    let mut code = None;
    let mut err_code = 0u16;
    let mut description = Cow::Borrowed("");
    scan.read_object(|key, s| match key {
        "code" => {
            code = Some(u16::try_from(s.read_u64()?).map_err(|_| ProtocolError::InvalidPubAck)?);
            Ok(())
        }
        "err_code" => {
            err_code = u16::try_from(s.read_u64()?).map_err(|_| ProtocolError::InvalidPubAck)?;
            Ok(())
        }
        "description" => {
            description = if s.consume_null() {
                Cow::Borrowed("")
            } else {
                s.read_string()?
            };
            Ok(())
        }
        _ => s.skip_value(1),
    })?;
    let Some(code) = code else {
        return Err(ProtocolError::InvalidPubAck);
    };
    Ok(PubAckError {
        code,
        err_code,
        description,
    })
}

/// Parses the subset of NATS server `INFO` fields required for handshake.
pub fn parse_server_info(bytes: &[u8]) -> Result<ServerInfo<'_>, ProtocolError> {
    let mut scan = Scanner::new(bytes);
    let mut info = ServerInfo::default();
    scan.read_object(|key, s| match key {
        "nonce" => {
            info.nonce = if s.consume_null() {
                None
            } else {
                Some(s.read_string()?)
            };
            Ok(())
        }
        "tls_required" => {
            info.tls_required = s.read_bool()?;
            Ok(())
        }
        "tls_available" => {
            info.tls_available = s.read_bool()?;
            Ok(())
        }
        "max_payload" => {
            let v = s.read_u64()?;
            info.max_payload = Some(usize::try_from(v).map_err(|_| ProtocolError::InvalidJson)?);
            Ok(())
        }
        "headers" => {
            info.headers = s.read_bool()?;
            Ok(())
        }
        "ldm" => {
            info.ldm = s.read_bool()?;
            Ok(())
        }
        _ => s.skip_value(1),
    })?;
    scan.skip_ws();
    if !scan.is_eof() {
        return Err(ProtocolError::InvalidJson);
    }
    Ok(info)
}

/// Encodes a complete `HPUB` frame including payload and trailing `\r\n`.
pub fn write_hpub(
    buf: &mut BytesMut,
    subject: &[u8],
    reply_prefix: &[u8],
    token: u64,
    msg_id: &[u8],
    expected_stream: &[u8],
    payload: &[u8],
) -> Result<(), ProtocolError> {
    write_hpub_with_headers(
        buf,
        subject,
        reply_prefix,
        token,
        msg_id,
        expected_stream,
        &[],
        payload,
    )
}

/// Encodes a complete `HPUB` frame with additional NATS headers, payload, and
/// trailing `\r\n`.
#[allow(clippy::too_many_arguments)]
pub fn write_hpub_with_headers(
    buf: &mut BytesMut,
    subject: &[u8],
    reply_prefix: &[u8],
    token: u64,
    msg_id: &[u8],
    expected_stream: &[u8],
    extra_headers: &[(&[u8], &[u8])],
    payload: &[u8],
) -> Result<(), ProtocolError> {
    validate_token_bytes(subject)?;
    validate_token_bytes(reply_prefix)?;
    validate_token_bytes(msg_id)?;
    validate_token_bytes(expected_stream)?;
    validate_extra_headers(extra_headers)?;
    let meta = HpubHeaderMeta::with_extra_headers(
        subject.len(),
        reply_prefix.len(),
        token,
        msg_id.len(),
        expected_stream.len(),
        extra_headers,
        payload.len(),
    )?;
    let start = buf.len();
    buf.resize(start + meta.wire_header_len, 0);
    let written = write_hpub_header_with_meta(
        &mut buf[start..],
        subject,
        reply_prefix,
        msg_id,
        expected_stream,
        extra_headers,
        &meta,
    )?;
    debug_assert_eq!(written, meta.wire_header_len);
    buf.extend_from_slice(payload);
    buf.extend_from_slice(b"\r\n");
    Ok(())
}

/// Pre-formatted numeric fields and wire length for a single `HPUB` header.
pub(crate) struct HpubHeaderMeta {
    tok_buf: [u8; 16],
    tok_len: usize,
    hdr_buf: [u8; 20],
    hdr_len: usize,
    tot_buf: [u8; 20],
    tot_len: usize,
    pub(crate) wire_header_len: usize,
}

#[inline]
pub(crate) fn extra_headers_wire_len(extra_headers: &[(&[u8], &[u8])]) -> Option<usize> {
    let mut extra_len = 0usize;
    for &(key, value) in extra_headers {
        extra_len = extra_len
            .checked_add(2)?
            .checked_add(key.len())?
            .checked_add(2)?
            .checked_add(value.len())?;
    }
    Some(extra_len)
}

#[inline]
pub(crate) fn hpub_meta_len_with_headers(
    msg_id_len: usize,
    expected_stream_len: usize,
    extra_headers: &[(&[u8], &[u8])],
) -> Option<usize> {
    HDR_PREFIX
        .len()
        .checked_add(msg_id_len)?
        .checked_add(HDR_STREAM.len())?
        .checked_add(expected_stream_len)?
        .checked_add(extra_headers_wire_len(extra_headers)?)?
        .checked_add(HDR_END.len())
}

#[inline]
pub(crate) fn hpub_total_len_with_headers(
    msg_id_len: usize,
    expected_stream_len: usize,
    extra_headers: &[(&[u8], &[u8])],
    payload_len: usize,
) -> Option<usize> {
    hpub_meta_len_with_headers(msg_id_len, expected_stream_len, extra_headers)?
        .checked_add(payload_len)
}

impl HpubHeaderMeta {
    #[inline]
    pub(crate) fn with_extra_headers(
        subject_len: usize,
        reply_prefix_len: usize,
        token: u64,
        msg_id_len: usize,
        expected_stream_len: usize,
        extra_headers: &[(&[u8], &[u8])],
        payload_len: usize,
    ) -> Result<Self, ProtocolError> {
        let mut tok_buf = [0u8; 16];
        let mut hdr_buf = [0u8; 20];
        let mut tot_buf = [0u8; 20];
        let tok_len = format_u64_hex_trimmed(token, &mut tok_buf).len();
        let meta_len = hpub_meta_len_with_headers(msg_id_len, expected_stream_len, extra_headers)
            .ok_or(ProtocolError::BufferTooSmall)?;
        let total_len = meta_len
            .checked_add(payload_len)
            .ok_or(ProtocolError::BufferTooSmall)?;
        let hdr_len = format_usize_dec(meta_len, &mut hdr_buf).len();
        let tot_len = format_usize_dec(total_len, &mut tot_buf).len();
        let wire_header_len = 5usize
            .checked_add(subject_len)
            .and_then(|n| n.checked_add(1))
            .and_then(|n| n.checked_add(reply_prefix_len))
            .and_then(|n| n.checked_add(tok_len))
            .and_then(|n| n.checked_add(1))
            .and_then(|n| n.checked_add(hdr_len))
            .and_then(|n| n.checked_add(1))
            .and_then(|n| n.checked_add(tot_len))
            .and_then(|n| n.checked_add(2))
            .and_then(|n| n.checked_add(meta_len))
            .ok_or(ProtocolError::BufferTooSmall)?;
        Ok(Self {
            tok_buf,
            tok_len,
            hdr_buf,
            hdr_len,
            tot_buf,
            tot_len,
            wire_header_len,
        })
    }

    #[inline]
    fn tok(&self) -> &[u8] {
        &self.tok_buf[16 - self.tok_len..]
    }

    #[inline]
    fn hdr_num(&self) -> &[u8] {
        &self.hdr_buf[20 - self.hdr_len..]
    }

    #[inline]
    fn tot_num(&self) -> &[u8] {
        &self.tot_buf[20 - self.tot_len..]
    }
}

/// Writes a pre-validated `HPUB` control line and NATS headers directly into `out`.
pub(crate) fn write_hpub_header_with_meta(
    out: &mut [u8],
    subject: &[u8],
    reply_prefix: &[u8],
    msg_id: &[u8],
    expected_stream: &[u8],
    extra_headers: &[(&[u8], &[u8])],
    meta: &HpubHeaderMeta,
) -> Result<usize, ProtocolError> {
    if out.len() < meta.wire_header_len {
        return Err(ProtocolError::BufferTooSmall);
    }
    let mut pos: usize = 0;
    for part in [
        b"HPUB ".as_slice(),
        subject,
        b" ",
        reply_prefix,
        meta.tok(),
        b" ",
        meta.hdr_num(),
        b" ",
        meta.tot_num(),
        b"\r\n",
        HDR_PREFIX,
        msg_id,
        HDR_STREAM,
        expected_stream,
    ] {
        let end = pos + part.len();
        out[pos..end].copy_from_slice(part);
        pos = end;
    }
    for &(key, value) in extra_headers {
        for part in [b"\r\n".as_slice(), key, b": ", value] {
            let end = pos + part.len();
            out[pos..end].copy_from_slice(part);
            pos = end;
        }
    }
    let end = pos + HDR_END.len();
    out[pos..end].copy_from_slice(HDR_END);
    pos = end;
    debug_assert_eq!(pos, meta.wire_header_len);
    Ok(pos)
}

#[inline]
pub(crate) fn validate_token_bytes(bytes: &[u8]) -> Result<(), ProtocolError> {
    if bytes.is_empty() || !bytes.iter().all(|b| b.is_ascii_graphic()) {
        return Err(ProtocolError::InvalidToken);
    }
    Ok(())
}

#[inline]
pub(crate) fn validate_extra_headers(
    extra_headers: &[(&[u8], &[u8])],
) -> Result<(), ProtocolError> {
    for &(key, value) in extra_headers {
        if key.is_empty() || !key.iter().all(|&b| b.is_ascii_graphic() && b != b':') {
            return Err(ProtocolError::InvalidToken);
        }
        if key.eq_ignore_ascii_case(b"Nats-Msg-Id")
            || key.eq_ignore_ascii_case(b"Nats-Expected-Stream")
        {
            return Err(ProtocolError::InvalidToken);
        }
        if value.iter().any(|&b| matches!(b, b'\r' | b'\n' | b'\0')) {
            return Err(ProtocolError::InvalidToken);
        }
    }
    Ok(())
}

#[inline]
pub(crate) fn format_u64_hex_trimmed(mut value: u64, out: &mut [u8; 16]) -> &[u8] {
    if value == 0 {
        out[15] = b'0';
        return &out[15..];
    }
    let mut pos = 16;
    while value != 0 {
        pos -= 1;
        out[pos] = HEX_LOWER[(value & 0x0f) as usize];
        value >>= 4;
    }
    &out[pos..]
}

#[inline]
pub(crate) fn parse_u64_hex_trimmed(bytes: &[u8]) -> Option<u64> {
    if bytes.is_empty() || bytes.len() > 16 {
        return None;
    }
    let mut val = 0u64;
    for &b in bytes {
        let d = match b {
            b'0'..=b'9' => b - b'0',
            b'a'..=b'f' => b - b'a' + 10,
            _ => return None,
        };
        val = (val << 4) | u64::from(d);
    }
    Some(val)
}

#[inline]
pub(crate) fn format_usize_dec(mut value: usize, out: &mut [u8; 20]) -> &[u8] {
    if value == 0 {
        out[19] = b'0';
        return &out[19..];
    }
    let mut pos = 20;
    while value != 0 {
        pos -= 1;
        out[pos] = b'0' + (value % 10) as u8;
        value /= 10;
    }
    &out[pos..]
}
