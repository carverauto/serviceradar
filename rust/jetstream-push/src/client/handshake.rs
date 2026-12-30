// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Connection handshake, TLS upgrade, and unified plain/TLS socket stream.

use std::{
    io::IoSlice,
    pin::Pin,
    task::{Context, Poll},
};

use bytes::BytesMut;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf},
    net::TcpStream,
};
use tokio_rustls::{TlsConnector, client::TlsStream};

use super::{PublishError, PublisherConfig};
use crate::{
    protocol::{self, ServerFrame, format_u64_hex_trimmed},
    tls::{build_client_config, resolve_server_name},
};

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

pub(super) enum Stream {
    Plain(TcpStream),
    Tls(Box<TlsStream<TcpStream>>),
}

impl AsyncRead for Stream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Stream::Plain(s) => Pin::new(s).poll_read(cx, buf),
            Stream::Tls(s) => Pin::new(s.as_mut()).poll_read(cx, buf),
        }
    }
}

impl AsyncWrite for Stream {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        match self.get_mut() {
            Stream::Plain(s) => Pin::new(s).poll_write(cx, buf),
            Stream::Tls(s) => Pin::new(s.as_mut()).poll_write(cx, buf),
        }
    }

    fn poll_write_vectored(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bufs: &[IoSlice<'_>],
    ) -> Poll<std::io::Result<usize>> {
        match self.get_mut() {
            Stream::Plain(s) => Pin::new(s).poll_write_vectored(cx, bufs),
            Stream::Tls(s) => Pin::new(s.as_mut()).poll_write_vectored(cx, bufs),
        }
    }

    fn is_write_vectored(&self) -> bool {
        match self {
            Stream::Plain(s) => s.is_write_vectored(),
            Stream::Tls(s) => s.is_write_vectored(),
        }
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Stream::Plain(s) => Pin::new(s).poll_flush(cx),
            Stream::Tls(s) => Pin::new(s.as_mut()).poll_flush(cx),
        }
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Stream::Plain(s) => Pin::new(s).poll_shutdown(cx),
            Stream::Tls(s) => Pin::new(s.as_mut()).poll_shutdown(cx),
        }
    }
}

pub(super) struct HandshakeOutput {
    pub(super) stream: Stream,
    pub(super) inbox_prefix: [u8; 160],
    pub(super) inbox_prefix_len: usize,
    pub(super) broker_max_payload: Option<usize>,
    pub(super) leftover: Vec<u8>,
}

pub(super) async fn handshake(
    config: &PublisherConfig,
    generation: u64,
) -> Result<HandshakeOutput, PublishError> {
    tokio::time::timeout(config.connect_timeout, handshake_inner(config, generation))
        .await
        .map_err(|_| PublishError::Timeout)?
}

async fn handshake_inner(
    config: &PublisherConfig,
    generation: u64,
) -> Result<HandshakeOutput, PublishError> {
    let tcp = TcpStream::connect(config.addr).await?;
    tcp.set_nodelay(true)?;
    let tls_first = config.tls.as_ref().is_some_and(|t| t.tls_first);
    let mut stream = if tls_first {
        upgrade_tls(tcp, config).await?
    } else {
        Stream::Plain(tcp)
    };

    let max_handshake_buf = config.read_buf_capacity.max(8192);
    let mut read_buf = BytesMut::with_capacity(8192);
    let info_bytes = loop {
        match protocol::parse_frame(&read_buf) {
            Ok(Some((ServerFrame::Info(bytes), consumed))) => {
                let copy = bytes.to_vec();
                let _ = read_buf.split_to(consumed);
                break copy;
            }
            Ok(Some((ServerFrame::Err(_), _))) => {
                return Err(PublishError::Protocol("server rejected connection"));
            }
            Ok(Some((_, consumed))) => {
                let _ = read_buf.split_to(consumed);
            }
            Ok(None) => read_handshake_chunk(&mut stream, &mut read_buf, max_handshake_buf).await?,
            Err(_) => return Err(PublishError::Protocol("invalid server INFO frame")),
        }
    };
    let info = protocol::parse_server_info(&info_bytes)
        .map_err(|_| PublishError::Protocol("invalid server INFO JSON"))?;
    if !info.headers {
        return Err(PublishError::Protocol("server does not support headers"));
    }
    if !tls_first && (info.tls_required || config.tls.is_some()) {
        if !read_buf.is_empty() {
            return Err(PublishError::Protocol(
                "unexpected plaintext bytes before TLS upgrade",
            ));
        }
        let Stream::Plain(tcp) = stream else {
            unreachable!()
        };
        stream = upgrade_tls(tcp, config).await?;
    }

    let (inbox_prefix, inbox_prefix_len) =
        build_inbox_prefix(config.inbox_prefix.as_deref(), generation)?;
    protocol::validate_token_bytes(&inbox_prefix[..inbox_prefix_len])
        .map_err(|_| PublishError::Protocol("invalid inbox prefix"))?;
    let mut out = BytesMut::with_capacity(1024);
    protocol::write_connect(&mut out, &config.auth, info.nonce.as_deref())
        .map_err(|_| PublishError::Protocol("failed to encode CONNECT"))?;
    out.extend_from_slice(b"SUB ");
    out.extend_from_slice(&inbox_prefix[..inbox_prefix_len]);
    out.extend_from_slice(b"* 1\r\nPING\r\n");
    stream.write_all(&out).await?;
    stream.flush().await?;

    loop {
        match protocol::parse_frame(&read_buf) {
            Ok(Some((ServerFrame::Pong, consumed))) => {
                let _ = read_buf.split_to(consumed);
                break;
            }
            Ok(Some((ServerFrame::Ping, consumed))) => {
                let _ = read_buf.split_to(consumed);
                stream.write_all(b"PONG\r\n").await?;
                stream.flush().await?;
            }
            Ok(Some((ServerFrame::Err(_), _))) => {
                return Err(PublishError::Protocol("server rejected CONNECT"));
            }
            Ok(Some((_, consumed))) => {
                let _ = read_buf.split_to(consumed);
            }
            Ok(None) => read_handshake_chunk(&mut stream, &mut read_buf, max_handshake_buf).await?,
            Err(_) => return Err(PublishError::Protocol("invalid handshake frame")),
        }
    }

    Ok(HandshakeOutput {
        stream,
        inbox_prefix,
        inbox_prefix_len,
        broker_max_payload: info.max_payload,
        leftover: read_buf.to_vec(),
    })
}

async fn read_handshake_chunk(
    stream: &mut Stream,
    read_buf: &mut BytesMut,
    max_handshake_buf: usize,
) -> Result<(), PublishError> {
    let remaining = max_handshake_buf.saturating_sub(read_buf.len());
    if remaining == 0 {
        return Err(PublishError::Protocol("handshake response too large"));
    }
    let mut chunk = [0u8; 4096];
    let limit = remaining.min(chunk.len());
    let n = stream.read(&mut chunk[..limit]).await?;
    if n == 0 {
        return Err(PublishError::Disconnected);
    }
    read_buf.extend_from_slice(&chunk[..n]);
    Ok(())
}

async fn upgrade_tls(tcp: TcpStream, config: &PublisherConfig) -> Result<Stream, PublishError> {
    let tls = config
        .tls
        .as_ref()
        .ok_or(PublishError::Protocol("server requires TLS"))?;
    let client_cfg = build_client_config(tls)?;
    let server_name = resolve_server_name(config.addr, config.server_name.as_deref())?;
    let connector = TlsConnector::from(client_cfg);
    let tls_stream = connector.connect(server_name, tcp).await?;
    Ok(Stream::Tls(Box::new(tls_stream)))
}

fn build_inbox_prefix(
    custom_prefix: Option<&str>,
    generation: u64,
) -> Result<([u8; 160], usize), PublishError> {
    let mut prefix = [0u8; 160];
    let head = match custom_prefix {
        Some(raw) => {
            let trimmed = raw.trim_end_matches('.');
            if trimmed.is_empty()
                || trimmed.starts_with('.')
                || trimmed.contains("..")
                || trimmed.contains('*')
                || trimmed.contains('>')
                || protocol::validate_token_bytes(trimmed.as_bytes()).is_err()
            {
                return Err(PublishError::InvalidInput("inbox_prefix"));
            }
            trimmed.as_bytes()
        }
        None => b"_INBOX",
    };
    let mut gen_buf = [0u8; 16];
    let gen_hex = format_u64_hex_trimmed(generation, &mut gen_buf);
    let total_len = head.len() + 1 + 16 + 1 + gen_hex.len() + 1;
    if total_len > prefix.len() {
        return Err(PublishError::InvalidInput("inbox_prefix"));
    }
    prefix[..head.len()].copy_from_slice(head);
    let mut pos = head.len();
    prefix[pos] = b'.';
    pos += 1;
    for b in rand::random::<[u8; 8]>() {
        prefix[pos] = HEX_LOWER[(b >> 4) as usize];
        prefix[pos + 1] = HEX_LOWER[(b & 0x0f) as usize];
        pos += 2;
    }
    prefix[pos] = b'.';
    pos += 1;
    prefix[pos..pos + gen_hex.len()].copy_from_slice(gen_hex);
    pos += gen_hex.len();
    prefix[pos] = b'.';
    pos += 1;
    Ok((prefix, pos))
}
