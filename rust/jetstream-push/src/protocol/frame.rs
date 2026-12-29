// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Borrowed zero-allocation parser for NATS server wire frames.

use super::{ProtocolError, ServerFrame};

/// Parses one complete server frame from `buf`, returning `(frame, bytes_consumed)`.
pub fn parse_frame(buf: &[u8]) -> Result<Option<(ServerFrame<'_>, usize)>, ProtocolError> {
    let Some(line_end) = find_crlf(buf) else {
        return Ok(None);
    };
    let line = &buf[..line_end];
    let next = line_end + 2;

    let Some(&first) = line.first() else {
        return Err(ProtocolError::MalformedFrame);
    };
    match first {
        b'M' => {
            if let Some(rest) = line.strip_prefix(b"MSG ") {
                return parse_msg(rest, buf, next);
            }
        }
        b'H' => {
            if let Some(rest) = line.strip_prefix(b"HMSG ") {
                return parse_hmsg(rest, buf, next);
            }
        }
        b'P' => {
            if line == b"PING" {
                return Ok(Some((ServerFrame::Ping, next)));
            }
            if line == b"PONG" {
                return Ok(Some((ServerFrame::Pong, next)));
            }
        }
        b'+' => {
            if line == b"+OK" {
                return Ok(Some((ServerFrame::Ok, next)));
            }
        }
        b'-' => {
            if let Some(rest) = line.strip_prefix(b"-ERR ") {
                let trimmed = rest
                    .strip_prefix(b"'")
                    .and_then(|s| s.strip_suffix(b"'"))
                    .unwrap_or(rest);
                let msg = std::str::from_utf8(trimmed).map_err(|_| ProtocolError::InvalidUtf8)?;
                return Ok(Some((ServerFrame::Err(msg), next)));
            }
        }
        b'I' => {
            if let Some(rest) = line.strip_prefix(b"INFO ") {
                return Ok(Some((ServerFrame::Info(rest), next)));
            }
        }
        _ => {}
    }
    Err(ProtocolError::MalformedFrame)
}

fn parse_msg<'a>(
    args: &'a [u8],
    buf: &'a [u8],
    body_start: usize,
) -> Result<Option<(ServerFrame<'a>, usize)>, ProtocolError> {
    let mut parts = args.split(|&b| b == b' ').filter(|s| !s.is_empty());
    let subject = parts.next().ok_or(ProtocolError::MalformedFrame)?;
    let sid = parts.next().ok_or(ProtocolError::MalformedFrame)?;
    let third = parts.next().ok_or(ProtocolError::MalformedFrame)?;
    let (reply, len_bytes) = match parts.next() {
        Some(fourth) => (Some(third), fourth),
        None => (None, third),
    };
    if parts.next().is_some() {
        return Err(ProtocolError::MalformedFrame);
    }
    let payload_len = parse_usize_dec(len_bytes)?;
    let payload_end = body_start
        .checked_add(payload_len)
        .ok_or(ProtocolError::MalformedFrame)?;
    let frame_end = payload_end
        .checked_add(2)
        .ok_or(ProtocolError::MalformedFrame)?;
    if frame_end > buf.len() {
        return Ok(None);
    }
    if &buf[payload_end..frame_end] != b"\r\n" {
        return Err(ProtocolError::MalformedFrame);
    }
    Ok(Some((
        ServerFrame::Msg {
            subject,
            sid,
            reply,
            payload: &buf[body_start..payload_end],
        },
        frame_end,
    )))
}

fn parse_hmsg<'a>(
    args: &'a [u8],
    buf: &'a [u8],
    body_start: usize,
) -> Result<Option<(ServerFrame<'a>, usize)>, ProtocolError> {
    let mut parts = args.split(|&b| b == b' ').filter(|s| !s.is_empty());
    let subject = parts.next().ok_or(ProtocolError::MalformedFrame)?;
    let sid = parts.next().ok_or(ProtocolError::MalformedFrame)?;
    let third = parts.next().ok_or(ProtocolError::MalformedFrame)?;
    let fourth = parts.next().ok_or(ProtocolError::MalformedFrame)?;
    let (reply, hdr_bytes, tot_bytes) = match parts.next() {
        Some(fifth) => (Some(third), fourth, fifth),
        None => (None, third, fourth),
    };
    if parts.next().is_some() {
        return Err(ProtocolError::MalformedFrame);
    }
    let hdr_len = parse_usize_dec(hdr_bytes)?;
    let total_len = parse_usize_dec(tot_bytes)?;
    if total_len < hdr_len {
        return Err(ProtocolError::MalformedFrame);
    }
    let hdr_end = body_start
        .checked_add(hdr_len)
        .ok_or(ProtocolError::MalformedFrame)?;
    let body_end = body_start
        .checked_add(total_len)
        .ok_or(ProtocolError::MalformedFrame)?;
    let frame_end = body_end
        .checked_add(2)
        .ok_or(ProtocolError::MalformedFrame)?;
    if frame_end > buf.len() {
        return Ok(None);
    }
    if &buf[body_end..frame_end] != b"\r\n" {
        return Err(ProtocolError::MalformedFrame);
    }
    let headers = &buf[body_start..hdr_end];
    let payload = &buf[hdr_end..body_end];
    Ok(Some((
        ServerFrame::HMsg {
            subject,
            sid,
            reply,
            headers,
            payload,
            status: parse_header_status(headers),
        },
        frame_end,
    )))
}

fn parse_header_status(headers: &[u8]) -> Option<u16> {
    let rest = headers.strip_prefix(b"NATS/1.0 ")?;
    if rest.len() < 3 {
        return None;
    }
    let (d0, d1, d2) = (rest[0], rest[1], rest[2]);
    if !d0.is_ascii_digit() || !d1.is_ascii_digit() || !d2.is_ascii_digit() {
        return None;
    }
    if rest.len() > 3 && !matches!(rest[3], b' ' | b'\r' | b'\n') {
        return None;
    }
    Some(u16::from(d0 - b'0') * 100 + u16::from(d1 - b'0') * 10 + u16::from(d2 - b'0'))
}

#[inline]
fn find_crlf(buf: &[u8]) -> Option<usize> {
    let mut offset = 0;
    while offset + 1 < buf.len() {
        let rel = buf[offset..].iter().position(|&b| b == b'\r')?;
        let idx = offset + rel;
        if idx + 1 >= buf.len() {
            return None;
        }
        if buf[idx + 1] == b'\n' {
            return Some(idx);
        }
        offset = idx + 1;
    }
    None
}

fn parse_usize_dec(bytes: &[u8]) -> Result<usize, ProtocolError> {
    if bytes.is_empty() {
        return Err(ProtocolError::MalformedFrame);
    }
    let mut val = 0usize;
    for &b in bytes {
        if !b.is_ascii_digit() {
            return Err(ProtocolError::MalformedFrame);
        }
        val = val
            .checked_mul(10)
            .and_then(|v| v.checked_add(usize::from(b - b'0')))
            .ok_or(ProtocolError::MalformedFrame)?;
    }
    Ok(val)
}
