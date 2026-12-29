// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-copy gRPC response deframing over HTTP/2 without `tonic::Streaming`.

use std::fmt;

use anyhow::{Context, Result};
use bytes::{Buf, BufMut, Bytes, BytesMut};
use http::{
    HeaderMap, HeaderName, HeaderValue, StatusCode, Uri,
    header::{AUTHORIZATION, CONTENT_TYPE, TE},
    uri::PathAndQuery,
};
use http_body_util::{BodyExt, Full};
use prost::Message;
use tonic::{Code, Status, body::Body, client::GrpcService, transport::Channel};
use zeroize::{Zeroize, ZeroizeOnDrop};

use crate::gnmi;

const SUBSCRIBE_PATH: &str = "/gnmi.gNMI/Subscribe";
const GRPC_HEADER_LEN: usize = 5;

/// Optional per-RPC gNMI authentication headers kept in RAM and zeroized on drop.
#[derive(Clone, Default, Zeroize, ZeroizeOnDrop)]
pub struct GrpcAuthMetadata {
    pub username: Option<String>,
    pub password: Option<String>,
    pub bearer_token: Option<String>,
}

impl fmt::Debug for GrpcAuthMetadata {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("GrpcAuthMetadata")
            .field("has_username", &self.username.is_some())
            .field("has_password", &self.password.is_some())
            .field("has_bearer_token", &self.bearer_token.is_some())
            .finish()
    }
}

impl GrpcAuthMetadata {
    pub(crate) fn apply_to_tonic_metadata(
        &self,
        meta: &mut tonic::metadata::MetadataMap,
    ) -> Result<()> {
        if let Some(user) = &self.username {
            meta.insert(
                "username",
                user.parse::<tonic::metadata::MetadataValue<tonic::metadata::Ascii>>()
                    .context("invalid gNMI username header")?,
            );
        }
        if let Some(pass) = &self.password {
            meta.insert(
                "password",
                pass.parse::<tonic::metadata::MetadataValue<tonic::metadata::Ascii>>()
                    .context("invalid gNMI password header")?,
            );
        }
        if let Some(tok) = &self.bearer_token {
            let val = format!("Bearer {tok}");
            meta.insert(
                "authorization",
                val.parse::<tonic::metadata::MetadataValue<tonic::metadata::Ascii>>()
                    .context("invalid gNMI authorization header")?,
            );
        }
        Ok(())
    }

    fn apply_to_http_headers(&self, headers: &mut HeaderMap) -> Result<()> {
        if let Some(user) = &self.username {
            headers.insert(
                HeaderName::from_static("username"),
                HeaderValue::from_str(user).context("invalid gNMI username header")?,
            );
        }
        if let Some(pass) = &self.password {
            headers.insert(
                HeaderName::from_static("password"),
                HeaderValue::from_str(pass).context("invalid gNMI password header")?,
            );
        }
        if let Some(tok) = &self.bearer_token {
            let val = format!("Bearer {tok}");
            headers.insert(
                AUTHORIZATION,
                HeaderValue::from_str(&val).context("invalid gNMI authorization header")?,
            );
        }
        Ok(())
    }
}

/// Open `/gnmi.gNMI/Subscribe` directly over `GrpcService` with an uncompressed request body.
pub(crate) async fn open_subscribe_with_auth(
    mut channel: Channel,
    request: gnmi::SubscribeRequest,
    max_message_size: usize,
    auth: Option<&GrpcAuthMetadata>,
) -> Result<GrpcFrameReader> {
    let req_len = u32::try_from(request.encoded_len())
        .map_err(|_| Status::out_of_range("gRPC request exceeds u32 length"))?;
    let mut buf = BytesMut::with_capacity(GRPC_HEADER_LEN + req_len as usize);
    buf.put_u8(0);
    buf.put_u32(req_len);
    request
        .encode(&mut buf)
        .context("encode gNMI SubscribeRequest")?;

    let mut parts = http::uri::Parts::default();
    parts.path_and_query = Some(PathAndQuery::from_static(SUBSCRIBE_PATH));
    let mut req = http::Request::builder()
        .method(http::Method::POST)
        .version(http::Version::HTTP_2)
        .uri(Uri::from_parts(parts)?)
        .header(TE, "trailers")
        .header(CONTENT_TYPE, "application/grpc")
        .body(Body::new(Full::new(buf.freeze())))?;
    if let Some(auth) = auth {
        auth.apply_to_http_headers(req.headers_mut())?;
    }

    std::future::poll_fn(|cx| GrpcService::poll_ready(&mut channel, cx)).await?;
    let resp = GrpcService::call(&mut channel, req).await?;

    let headers = resp.headers();
    if let Some(enc) = headers.get("grpc-encoding")
        && enc.as_bytes() != b"identity"
    {
        return Err(Status::internal("compressed gRPC encoding unsupported").into());
    }
    let mut trailers_only_ok = false;
    if let Some(status) = Status::from_header_map(headers) {
        if status.code() == Code::Ok {
            trailers_only_ok = true;
        } else {
            return Err(status.into());
        }
    }
    let http_status = resp.status();
    let body = resp.into_body();
    Ok(GrpcFrameReader::new(
        body,
        max_message_size,
        http_status,
        trailers_only_ok,
    ))
}

/// Cancel-safe gRPC frame reader yielding raw protobuf message slices with zero copy
/// on single-message and coalesced DATA frames.
pub(crate) struct GrpcFrameReader {
    body: Body,
    decoder: FrameDecoder,
}

impl GrpcFrameReader {
    pub(crate) fn new(
        body: Body,
        max_message_size: usize,
        http_status: StatusCode,
        trailers_only_ok: bool,
    ) -> Self {
        Self {
            body,
            decoder: FrameDecoder::new(max_message_size, http_status, trailers_only_ok),
        }
    }

    pub(crate) async fn next_slice(&mut self) -> Result<Option<&[u8]>, Status> {
        self.decoder.clear_current();
        if self.decoder.try_next_message()? {
            return Ok(self.decoder.current_slice());
        }
        loop {
            match self.body.frame().await {
                Some(Ok(frame)) => match frame.into_data() {
                    Ok(data) => {
                        if data.is_empty() {
                            continue;
                        }
                        self.decoder.push_data(data);
                        if self.decoder.try_next_message()? {
                            return Ok(self.decoder.current_slice());
                        }
                    }
                    Err(frame) => {
                        if let Ok(trailers) = frame.into_trailers() {
                            self.decoder.push_trailers(trailers);
                        }
                    }
                },
                Some(Err(status)) => return Err(status),
                None => {
                    self.decoder.finish()?;
                    return Ok(None);
                }
            }
        }
    }

    #[inline]
    pub(crate) fn current_bytes(&mut self) -> Bytes {
        self.decoder.take_current_bytes()
    }
}

enum CurrentMessage {
    None,
    Pending(Bytes),
    Reasm(usize),
}

struct FrameDecoder {
    pending: Bytes,
    reasm: BytesMut,
    current: CurrentMessage,
    expected: Option<usize>,
    max_message_size: usize,
    trailers: Option<HeaderMap>,
    trailers_only_ok: bool,
    http_status: StatusCode,
}

impl FrameDecoder {
    fn new(max_message_size: usize, http_status: StatusCode, trailers_only_ok: bool) -> Self {
        Self {
            pending: Bytes::new(),
            reasm: BytesMut::new(),
            current: CurrentMessage::None,
            expected: None,
            max_message_size,
            trailers: None,
            trailers_only_ok,
            http_status,
        }
    }

    #[inline]
    fn clear_current(&mut self) {
        if matches!(
            std::mem::replace(&mut self.current, CurrentMessage::None),
            CurrentMessage::Reasm(_)
        ) {
            self.reasm.clear();
        }
    }

    #[inline]
    fn current_slice(&self) -> Option<&[u8]> {
        match &self.current {
            CurrentMessage::None => None,
            CurrentMessage::Pending(buf) => Some(&buf[..]),
            CurrentMessage::Reasm(len) => Some(&self.reasm[..*len]),
        }
    }

    #[inline]
    fn take_current_bytes(&mut self) -> Bytes {
        match std::mem::replace(&mut self.current, CurrentMessage::None) {
            CurrentMessage::None => Bytes::new(),
            CurrentMessage::Pending(buf) => buf,
            CurrentMessage::Reasm(len) => {
                let owned = Bytes::copy_from_slice(&self.reasm[..len]);
                self.reasm.clear();
                owned
            }
        }
    }

    #[inline]
    fn push_data(&mut self, data: Bytes) {
        debug_assert!(self.pending.is_empty());
        self.pending = data;
    }

    fn push_trailers(&mut self, trailers: HeaderMap) {
        if let Some(existing) = &mut self.trailers {
            existing.extend(trailers);
        } else {
            self.trailers = Some(trailers);
        }
    }

    fn try_next_message(&mut self) -> Result<bool, Status> {
        debug_assert!(matches!(self.current, CurrentMessage::None));
        if self.expected.is_none() && self.reasm.is_empty() {
            if self.pending.len() >= GRPC_HEADER_LEN {
                let len = parse_header(&self.pending[..GRPC_HEADER_LEN], self.max_message_size)?;
                self.pending.advance(GRPC_HEADER_LEN);
                if self.pending.len() >= len {
                    self.current = CurrentMessage::Pending(take_prefix(&mut self.pending, len));
                    return Ok(true);
                }
                self.expected = Some(len);
            } else if !self.pending.is_empty() {
                self.reasm.extend_from_slice(&self.pending);
                self.pending = Bytes::new();
                return Ok(false);
            } else {
                return Ok(false);
            }
        }

        if self.expected.is_none() && !self.reasm.is_empty() {
            if self.pending.is_empty() {
                return Ok(false);
            }
            let need = GRPC_HEADER_LEN - self.reasm.len();
            let take = self.pending.len().min(need);
            self.reasm.extend_from_slice(&self.pending[..take]);
            self.pending.advance(take);
            if self.pending.is_empty() {
                self.pending = Bytes::new();
            }
            if self.reasm.len() < GRPC_HEADER_LEN {
                return Ok(false);
            }
            let len = parse_header(&self.reasm[..GRPC_HEADER_LEN], self.max_message_size)?;
            self.reasm.clear();
            if self.pending.len() >= len {
                self.current = CurrentMessage::Pending(take_prefix(&mut self.pending, len));
                return Ok(true);
            }
            self.expected = Some(len);
        }

        if let Some(len) = self.expected {
            if self.pending.is_empty() {
                return Ok(false);
            }
            if self.reasm.is_empty() && self.reasm.capacity() < len {
                self.reasm.reserve(len);
            }
            let need = len - self.reasm.len();
            let take = self.pending.len().min(need);
            self.reasm.extend_from_slice(&self.pending[..take]);
            self.pending.advance(take);
            if self.pending.is_empty() {
                self.pending = Bytes::new();
            }
            if self.reasm.len() == len {
                self.expected = None;
                self.current = CurrentMessage::Reasm(len);
                return Ok(true);
            }
        }

        Ok(false)
    }

    #[cfg(test)]
    fn next_message(&mut self) -> Result<Option<Bytes>, Status> {
        self.clear_current();
        if self.try_next_message()? {
            Ok(Some(self.take_current_bytes()))
        } else {
            Ok(None)
        }
    }

    fn finish(&self) -> Result<(), Status> {
        if self.expected.is_some() || !self.reasm.is_empty() || !self.pending.is_empty() {
            return Err(Status::internal("unexpected EOF in gRPC frame"));
        }
        if let Some(trailers) = &self.trailers
            && let Some(status) = Status::from_header_map(trailers)
        {
            return if status.code() == Code::Ok {
                Ok(())
            } else {
                Err(status)
            };
        }
        if self.trailers_only_ok {
            return Ok(());
        }
        let code = match self.http_status {
            StatusCode::BAD_REQUEST => Code::Internal,
            StatusCode::UNAUTHORIZED => Code::Unauthenticated,
            StatusCode::FORBIDDEN => Code::PermissionDenied,
            StatusCode::NOT_FOUND => Code::Unimplemented,
            StatusCode::TOO_MANY_REQUESTS
            | StatusCode::BAD_GATEWAY
            | StatusCode::SERVICE_UNAVAILABLE
            | StatusCode::GATEWAY_TIMEOUT => Code::Unavailable,
            StatusCode::OK => {
                return Err(Status::unknown(
                    "protocol error: missing grpc-status trailer",
                ));
            }
            _ => Code::Unknown,
        };
        Err(Status::new(
            code,
            format!(
                "grpc-status header missing, mapped from HTTP status code {}",
                self.http_status.as_u16()
            ),
        ))
    }
}

#[inline]
fn take_prefix(pending: &mut Bytes, len: usize) -> Bytes {
    if pending.len() == len {
        std::mem::take(pending)
    } else {
        pending.split_to(len)
    }
}

#[inline]
fn parse_header(header: &[u8], max_message_size: usize) -> Result<usize, Status> {
    if header[0] != 0 {
        return Err(Status::internal("compressed gRPC frame unsupported"));
    }
    let len = u32::from_be_bytes([header[1], header[2], header[3], header[4]]) as usize;
    if len > max_message_size {
        return Err(Status::out_of_range(format!(
            "gRPC frame length {len} exceeds maximum {max_message_size}"
        )));
    }
    Ok(len)
}

#[cfg(test)]
mod tests {
    use super::*;
    use http::HeaderValue;

    fn frame_bytes(payload: &[u8]) -> Bytes {
        let mut out = BytesMut::with_capacity(GRPC_HEADER_LEN + payload.len());
        out.put_u8(0);
        out.put_u32(payload.len() as u32);
        out.put_slice(payload);
        out.freeze()
    }

    fn ok_trailers() -> HeaderMap {
        let mut t = HeaderMap::new();
        t.insert("grpc-status", HeaderValue::from_static("0"));
        t
    }

    #[test]
    fn single_chunk_fast_path_is_zero_copy() {
        let chunk = frame_bytes(b"hello-gnmi");
        let expected_ptr = chunk.slice(5..).as_ptr();
        let mut dec = FrameDecoder::new(64, StatusCode::OK, false);
        dec.push_data(chunk);
        let msg = dec.next_message().unwrap().unwrap();
        assert_eq!(&msg[..], b"hello-gnmi");
        assert_eq!(msg.as_ptr(), expected_ptr);
        assert!(dec.next_message().unwrap().is_none());
        dec.push_trailers(ok_trailers());
        dec.finish().unwrap();
    }

    #[test]
    fn coalesced_multi_message_chunk_is_zero_copy() {
        let mut buf = BytesMut::new();
        buf.extend_from_slice(&frame_bytes(b"one"));
        buf.extend_from_slice(&frame_bytes(b"two-2"));
        buf.extend_from_slice(&frame_bytes(b"three"));
        let chunk = buf.freeze();
        let base = chunk.as_ptr();

        let mut dec = FrameDecoder::new(64, StatusCode::OK, false);
        dec.push_data(chunk);
        let m1 = dec.next_message().unwrap().unwrap();
        let m2 = dec.next_message().unwrap().unwrap();
        let m3 = dec.next_message().unwrap().unwrap();
        assert_eq!(&m1[..], b"one");
        assert_eq!(&m2[..], b"two-2");
        assert_eq!(&m3[..], b"three");
        assert_eq!(m1.as_ptr(), ptr_at(base, 5));
        assert_eq!(m2.as_ptr(), ptr_at(base, 13));
        assert_eq!(m3.as_ptr(), ptr_at(base, 23));
        assert!(dec.next_message().unwrap().is_none());
    }

    fn ptr_at(base: *const u8, offset: usize) -> *const u8 {
        base.wrapping_add(offset)
    }

    #[test]
    fn split_header_across_chunks_keeps_body_zero_copy() {
        let full = frame_bytes(b"abcdef");
        let tail = full.slice(2..);
        let body_ptr = tail.slice(3..).as_ptr();

        let mut dec = FrameDecoder::new(64, StatusCode::OK, false);
        dec.push_data(full.slice(..2));
        assert!(dec.next_message().unwrap().is_none());
        dec.push_data(tail);
        let msg = dec.next_message().unwrap().unwrap();
        assert_eq!(&msg[..], b"abcdef");
        assert_eq!(msg.as_ptr(), body_ptr);
        assert!(dec.next_message().unwrap().is_none());
    }

    #[test]
    fn split_body_across_chunks() {
        let full = frame_bytes(b"0123456789");
        let mut dec = FrameDecoder::new(64, StatusCode::OK, false);
        dec.push_data(full.slice(..7));
        assert!(dec.next_message().unwrap().is_none());
        dec.push_data(full.slice(7..11));
        assert!(dec.next_message().unwrap().is_none());
        dec.push_data(full.slice(11..));
        let msg = dec.next_message().unwrap().unwrap();
        assert_eq!(&msg[..], b"0123456789");
        assert!(dec.next_message().unwrap().is_none());
        dec.push_trailers(ok_trailers());
        dec.finish().unwrap();
    }

    #[test]
    fn rejects_compressed_flag_and_oversized_frame() {
        let mut compressed = BytesMut::from(&[1, 0, 0, 0, 1, 0][..]);
        let mut dec = FrameDecoder::new(64, StatusCode::OK, false);
        dec.push_data(compressed.split().freeze());
        let err = dec.next_message().unwrap_err();
        assert_eq!(err.code(), Code::Internal);

        let big = frame_bytes(&[0u8; 32]);
        let mut dec = FrameDecoder::new(16, StatusCode::OK, false);
        dec.push_data(big);
        let err = dec.next_message().unwrap_err();
        assert_eq!(err.code(), Code::OutOfRange);
    }

    #[tokio::test]
    async fn reader_validates_trailers_and_eof() {
        let ok_body = Full::new(frame_bytes(b"ok"))
            .map_err(|never| match never {})
            .with_trailers(async { Some(Ok(ok_trailers())) });
        let mut reader = GrpcFrameReader::new(Body::new(ok_body), 64, StatusCode::OK, false);
        assert_eq!(reader.next_slice().await.unwrap(), Some(&b"ok"[..]));
        assert_eq!(reader.next_slice().await.unwrap(), None);

        let err_body = Full::new(frame_bytes(b"x"))
            .map_err(|never| match never {})
            .with_trailers(async {
                let mut t = HeaderMap::new();
                t.insert("grpc-status", HeaderValue::from_static("14"));
                t.insert("grpc-message", HeaderValue::from_static("down"));
                Some(Ok(t))
            });
        let mut reader = GrpcFrameReader::new(Body::new(err_body), 64, StatusCode::OK, false);
        assert_eq!(reader.next_slice().await.unwrap(), Some(&b"x"[..]));
        let err = reader.next_slice().await.unwrap_err();
        assert_eq!(err.code(), Code::Unavailable);
        assert_eq!(err.message(), "down");

        let truncated = Full::new(frame_bytes(b"abcdef").slice(..8));
        let mut reader = GrpcFrameReader::new(Body::new(truncated), 64, StatusCode::OK, false);
        let err = reader.next_slice().await.unwrap_err();
        assert_eq!(err.code(), Code::Internal);

        let missing_trailer = Full::new(frame_bytes(b"ok"));
        let mut reader =
            GrpcFrameReader::new(Body::new(missing_trailer), 64, StatusCode::OK, false);
        assert_eq!(reader.next_slice().await.unwrap(), Some(&b"ok"[..]));
        let err = reader.next_slice().await.unwrap_err();
        assert_eq!(err.code(), Code::Unknown);
    }

    #[test]
    fn split_body_over_16k_reuses_reasm_buffer_without_reallocation() {
        let payload = vec![0xab_u8; 20 * 1024];
        let full = frame_bytes(&payload);
        let mut dec = FrameDecoder::new(64 * 1024, StatusCode::OK, false);

        // First 20 KB split frame warms `reasm`.
        dec.push_data(full.slice(..16 * 1024));
        assert!(!dec.try_next_message().unwrap());
        dec.push_data(full.slice(16 * 1024..));
        assert!(dec.try_next_message().unwrap());
        assert_eq!(dec.current_slice().unwrap().len(), payload.len());
        let ptr_after_first = dec.reasm.as_ptr();
        let cap_after_first = dec.reasm.capacity();
        assert!(cap_after_first >= payload.len());

        // Second 20 KB split frame must reuse the exact same allocation.
        dec.clear_current();
        dec.push_data(full.slice(..16 * 1024));
        assert!(!dec.try_next_message().unwrap());
        dec.push_data(full.slice(16 * 1024..));
        assert!(dec.try_next_message().unwrap());
        assert_eq!(dec.current_slice().unwrap(), payload.as_slice());
        assert_eq!(dec.reasm.as_ptr(), ptr_after_first);
        assert_eq!(dec.reasm.capacity(), cap_after_first);
    }

    #[tokio::test]
    async fn zero_byte_grpc_frame_yields_empty_slice_not_eof() {
        let mut combined = BytesMut::new();
        combined.extend_from_slice(&[0, 0, 0, 0, 0]);
        combined.extend_from_slice(&frame_bytes(b"after-empty"));
        let body = Full::new(combined.freeze())
            .map_err(|never| match never {})
            .with_trailers(async { Some(Ok(ok_trailers())) });
        let mut reader = GrpcFrameReader::new(Body::new(body), 64, StatusCode::OK, false);
        assert_eq!(reader.next_slice().await.unwrap(), Some(&[][..]));
        assert_eq!(
            reader.next_slice().await.unwrap(),
            Some(&b"after-empty"[..])
        );
        assert_eq!(reader.next_slice().await.unwrap(), None);

        // Split 0-byte frame header across chunks must also yield Some(&[]).
        let mut dec = FrameDecoder::new(64, StatusCode::OK, false);
        dec.push_data(Bytes::from_static(&[0, 0]));
        assert!(!dec.try_next_message().unwrap());
        dec.push_data(Bytes::from_static(&[0, 0, 0]));
        assert!(dec.try_next_message().unwrap());
        assert_eq!(dec.current_slice(), Some(&[][..]));
    }
}

#[cfg(test)]
#[path = "grpc_frame_props.rs"]
mod props;
