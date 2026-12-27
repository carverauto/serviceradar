//! HTTP/1.1 wire framing, TLS/TCP transport wrapper, and response body decoding.

use std::io;
use std::pin::Pin;
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::{Bytes, BytesMut};
use http::{HeaderMap, HeaderName, HeaderValue};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::net::TcpStream;
use tokio::time::Instant;
use tokio_rustls::client::TlsStream;

use super::{ConnError, HttpResponse};

const MAX_HEADER_BYTES: usize = 64 * 1024;
pub(super) const MAX_LINE_BYTES: usize = 8 * 1024;
pub(super) const MAX_RESPONSE_BODY_BYTES: usize = 4 * 1024 * 1024;
pub(super) const READ_CHUNK_SIZE: usize = 8 * 1024;

pub(super) enum Transport {
    Plain(TcpStream),
    Tls(Box<TlsStream<TcpStream>>),
}

impl AsyncRead for Transport {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        match &mut *self {
            Self::Plain(s) => Pin::new(s).poll_read(cx, buf),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_read(cx, buf),
        }
    }
}

impl AsyncWrite for Transport {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        match &mut *self {
            Self::Plain(s) => Pin::new(s).poll_write(cx, buf),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_write(cx, buf),
        }
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match &mut *self {
            Self::Plain(s) => Pin::new(s).poll_flush(cx),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_flush(cx),
        }
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match &mut *self {
            Self::Plain(s) => Pin::new(s).poll_shutdown(cx),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_shutdown(cx),
        }
    }
}

struct ResponseHead {
    status: u16,
    headers: HeaderMap,
    http10: bool,
}

pub(super) struct PooledConn {
    pub(super) stream: Transport,
    pub(super) read_buf: BytesMut,
}

pub(super) async fn exchange(
    mut conn: PooledConn,
    head: &[u8],
    body: Option<&Bytes>,
    expect_continue: bool,
    continue_wait: Duration,
    deadline: Instant,
) -> Result<(HttpResponse, Option<PooledConn>), ConnError> {
    write_with_deadline(&mut conn.stream, head, deadline)
        .await
        .map_err(ConnError::BeforeBodySend)?;

    let body_sent = if let Some(payload) = body {
        if expect_continue {
            let wait_until = (Instant::now() + continue_wait).min(deadline);
            match read_status_and_headers(&mut conn, wait_until).await {
                Ok(Some(head)) if (100..200).contains(&head.status) => {
                    write_with_deadline(&mut conn.stream, payload, deadline)
                        .await
                        .map_err(ConnError::AfterBodySend)?;
                    true
                }
                Ok(Some(head)) => {
                    // Early final response (e.g. 307 redirect or header-only rejection).
                    // Never send the body; do not reuse this connection.
                    let resp_body = read_body(&mut conn, head.status, &head.headers, deadline)
                        .await
                        .map(|(b, _)| b)
                        .map_err(ConnError::BeforeBodySend)?;
                    return Ok((
                        HttpResponse {
                            status: head.status,
                            headers: head.headers,
                            body: resp_body,
                        },
                        None,
                    ));
                }
                Ok(None) => {
                    // Continue wait elapsed without a response: RFC 9110 §15.2.1
                    // allows proceeding with the body.
                    write_with_deadline(&mut conn.stream, payload, deadline)
                        .await
                        .map_err(ConnError::AfterBodySend)?;
                    true
                }
                Err(e) => return Err(ConnError::BeforeBodySend(e)),
            }
        } else {
            write_with_deadline(&mut conn.stream, payload, deadline)
                .await
                .map_err(ConnError::AfterBodySend)?;
            true
        }
    } else {
        false
    };

    let map_err = |e: String| {
        if body_sent {
            ConnError::AfterBodySend(e)
        } else {
            ConnError::BeforeBodySend(e)
        }
    };

    let head = loop {
        match read_status_and_headers(&mut conn, deadline).await {
            Ok(Some(head)) if (100..200).contains(&head.status) => continue,
            Ok(Some(head)) => break head,
            Ok(None) => return Err(map_err("response timeout".to_owned())),
            Err(e) => return Err(map_err(e)),
        }
    };

    let (resp_body, framing_clean) = read_body(&mut conn, head.status, &head.headers, deadline)
        .await
        .map_err(map_err)?;

    let reusable = if framing_clean && keep_alive(&head) {
        Some(conn)
    } else {
        None
    };

    Ok((
        HttpResponse {
            status: head.status,
            headers: head.headers,
            body: resp_body,
        },
        reusable,
    ))
}

fn keep_alive(head: &ResponseHead) -> bool {
    if head.http10 {
        header_has_token(&head.headers, "connection", "keep-alive")
    } else {
        !header_has_token(&head.headers, "connection", "close")
    }
}

async fn write_with_deadline(
    stream: &mut Transport,
    bytes: &[u8],
    deadline: Instant,
) -> Result<(), String> {
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return Err("write timeout".to_owned());
    }
    tokio::time::timeout(remaining, async {
        stream.write_all(bytes).await?;
        stream.flush().await
    })
    .await
    .map_err(|_| "write timeout".to_owned())?
    .map_err(|e| format!("write error: {e}"))
}

async fn read_more(conn: &mut PooledConn, deadline: Instant) -> Result<Option<usize>, String> {
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return Ok(None);
    }
    let mut tmp = [0u8; READ_CHUNK_SIZE];
    match tokio::time::timeout(remaining, conn.stream.read(&mut tmp)).await {
        Ok(Ok(0)) => Err("unexpected EOF".to_owned()),
        Ok(Ok(n)) => {
            conn.read_buf.extend_from_slice(&tmp[..n]);
            Ok(Some(n))
        }
        Ok(Err(e)) => Err(format!("read error: {e}")),
        Err(_) => Ok(None),
    }
}

async fn read_status_and_headers(
    conn: &mut PooledConn,
    deadline: Instant,
) -> Result<Option<ResponseHead>, String> {
    loop {
        if let Some(pos) = find_header_end(&conn.read_buf) {
            let block = conn.read_buf.split_to(pos + 4);
            let parsed = parse_header_block(&block)?;
            return Ok(Some(parsed));
        }
        if conn.read_buf.len() > MAX_HEADER_BYTES {
            return Err("response headers exceeded limit".to_owned());
        }
        if read_more(conn, deadline).await?.is_none() {
            return Ok(None);
        }
    }
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

fn parse_header_block(block: &[u8]) -> Result<ResponseHead, String> {
    let text = std::str::from_utf8(block).map_err(|e| format!("invalid header UTF-8: {e}"))?;
    let mut lines = text.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| "missing status line".to_owned())?;
    let mut parts = status_line.split_whitespace();
    let version = parts
        .next()
        .ok_or_else(|| "missing HTTP version".to_owned())?;
    let http10 = match version {
        "HTTP/1.1" => false,
        "HTTP/1.0" => true,
        other => return Err(format!("unsupported HTTP version: {other}")),
    };
    let status = parts
        .next()
        .ok_or_else(|| "missing HTTP status".to_owned())?
        .parse::<u16>()
        .map_err(|_| format!("invalid HTTP status line: {status_line}"))?;

    let mut headers = HeaderMap::new();
    for line in lines {
        if line.is_empty() {
            continue;
        }
        let Some((name, value)) = line.split_once(':') else {
            return Err(format!("malformed header line: {line}"));
        };
        let header_name = HeaderName::from_bytes(name.trim().as_bytes())
            .map_err(|e| format!("invalid header name '{name}': {e}"))?;
        let header_value = HeaderValue::from_str(value.trim())
            .map_err(|e| format!("invalid header value for '{name}': {e}"))?;
        headers.append(header_name, header_value);
    }

    Ok(ResponseHead {
        status,
        headers,
        http10,
    })
}

async fn read_body(
    conn: &mut PooledConn,
    status: u16,
    headers: &HeaderMap,
    deadline: Instant,
) -> Result<(Bytes, bool), String> {
    if status == 204 || status == 304 {
        return Ok((Bytes::new(), true));
    }
    if header_has_token(headers, "transfer-encoding", "chunked") {
        let body = read_chunked(conn, deadline).await?;
        return Ok((body, true));
    }
    if let Some(cl) = headers.get("content-length") {
        let expected = cl
            .to_str()
            .map_err(|_| "invalid content-length header".to_owned())?
            .trim()
            .parse::<usize>()
            .map_err(|_| "invalid content-length integer".to_owned())?;
        if expected > MAX_RESPONSE_BODY_BYTES {
            return Err(format!(
                "response content-length {expected} exceeds limit {MAX_RESPONSE_BODY_BYTES}"
            ));
        }
        while conn.read_buf.len() < expected {
            if read_more(conn, deadline).await?.is_none() {
                return Err("response body timeout".to_owned());
            }
        }
        return Ok((conn.read_buf.split_to(expected).freeze(), true));
    }

    // No content-length and not chunked: read until EOF (connection not reusable).
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err("response body timeout".to_owned());
        }
        let mut tmp = [0u8; READ_CHUNK_SIZE];
        match tokio::time::timeout(remaining, conn.stream.read(&mut tmp)).await {
            Ok(Ok(0)) => break,
            Ok(Ok(n)) => conn.read_buf.extend_from_slice(&tmp[..n]),
            Ok(Err(e)) => return Err(format!("read error: {e}")),
            Err(_) => return Err("response body timeout".to_owned()),
        }
        if conn.read_buf.len() > MAX_RESPONSE_BODY_BYTES {
            return Err(format!(
                "response body exceeds limit {MAX_RESPONSE_BODY_BYTES}"
            ));
        }
    }
    Ok((conn.read_buf.split().freeze(), false))
}

async fn read_chunked(conn: &mut PooledConn, deadline: Instant) -> Result<Bytes, String> {
    let mut out = BytesMut::new();
    loop {
        let line = read_line_crlf(conn, deadline).await?;
        let size = parse_chunk_size(&line)?;
        if size == 0 {
            // Drain optional trailer headers until blank line.
            loop {
                let trailer = read_line_crlf(conn, deadline).await?;
                if trailer.is_empty() {
                    break;
                }
            }
            return Ok(out.freeze());
        }
        let needed = size
            .checked_add(2)
            .ok_or_else(|| format!("chunk size overflow: {size}"))?;
        if out
            .len()
            .checked_add(size)
            .is_none_or(|total| total > MAX_RESPONSE_BODY_BYTES)
        {
            return Err(format!(
                "chunked body exceeds limit {MAX_RESPONSE_BODY_BYTES}"
            ));
        }
        while conn.read_buf.len() < needed {
            if read_more(conn, deadline).await?.is_none() {
                return Err("chunked body timeout".to_owned());
            }
        }
        out.extend_from_slice(&conn.read_buf.split_to(size));
        let crlf = conn.read_buf.split_to(2);
        if &crlf[..] != b"\r\n" {
            return Err("malformed chunk terminator".to_owned());
        }
    }
}

fn parse_chunk_size(line: &str) -> Result<usize, String> {
    let size_hex = line.split(';').next().unwrap_or("").trim();
    if size_hex.is_empty() || !size_hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(format!("invalid chunk size: {size_hex}"));
    }
    usize::from_str_radix(size_hex, 16).map_err(|_| format!("chunk size overflow: {size_hex}"))
}

async fn read_line_crlf(conn: &mut PooledConn, deadline: Instant) -> Result<String, String> {
    loop {
        if let Some(pos) = conn.read_buf.windows(2).position(|w| w == b"\r\n") {
            if pos > MAX_LINE_BYTES {
                return Err(format!("chunk line exceeds limit {MAX_LINE_BYTES}"));
            }
            let line = conn.read_buf.split_to(pos);
            let _ = conn.read_buf.split_to(2);
            return std::str::from_utf8(&line)
                .map(str::to_owned)
                .map_err(|e| format!("invalid chunk UTF-8: {e}"));
        }
        if conn.read_buf.len() > MAX_LINE_BYTES {
            return Err(format!("chunk line exceeds limit {MAX_LINE_BYTES}"));
        }
        if read_more(conn, deadline).await?.is_none() {
            return Err("chunk header timeout".to_owned());
        }
    }
}

fn header_has_token(headers: &HeaderMap, name: &str, token: &str) -> bool {
    headers
        .get_all(name)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|s| s.split(','))
        .any(|part| part.trim().eq_ignore_ascii_case(token))
}
