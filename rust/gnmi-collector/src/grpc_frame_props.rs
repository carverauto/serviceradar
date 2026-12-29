// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Hegel property/fuzz tests for gRPC length-prefixed framing in `FrameDecoder`
//! and `GrpcFrameReader`.

use bytes::{BufMut, Bytes, BytesMut};
use hegel::{TestCase, generators as gs};
use http::{HeaderMap, HeaderValue, StatusCode};
use http_body_util::{BodyExt, Full, StreamBody};
use tonic::{Code, body::Body};

use super::{FrameDecoder, GRPC_HEADER_LEN, GrpcFrameReader};

#[derive(Debug, PartialEq, Eq)]
enum RefError {
    CompressedOrInvalidFlag,
    Oversized,
    Truncated,
}

/// Independent reference gRPC-over-HTTP2 length-prefixed decoder (1B flag + 4B BE len + body).
fn reference_decode_all(stream: &[u8], max_message_size: usize) -> Result<Vec<Vec<u8>>, RefError> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos < stream.len() {
        if stream.len() - pos < GRPC_HEADER_LEN {
            return Err(RefError::Truncated);
        }
        let flag = stream[pos];
        let len = u32::from_be_bytes([
            stream[pos + 1],
            stream[pos + 2],
            stream[pos + 3],
            stream[pos + 4],
        ]) as usize;
        pos += GRPC_HEADER_LEN;
        if flag != 0 {
            return Err(RefError::CompressedOrInvalidFlag);
        }
        if len > max_message_size {
            return Err(RefError::Oversized);
        }
        if stream.len() - pos < len {
            return Err(RefError::Truncated);
        }
        out.push(stream[pos..pos + len].to_vec());
        pos += len;
    }
    Ok(out)
}

fn encode_frame(flag: u8, declared_len: u32, payload: &[u8], out: &mut Vec<u8>) {
    out.push(flag);
    out.extend_from_slice(&declared_len.to_be_bytes());
    out.extend_from_slice(payload);
}

fn ok_trailers() -> HeaderMap {
    let mut t = HeaderMap::new();
    t.insert("grpc-status", HeaderValue::from_static("0"));
    t
}

/// Split `wire` into arbitrary chunk boundaries drawn from Hegel (including 1-byte chunks).
fn draw_chunks(tc: &TestCase, wire: &[u8]) -> Vec<Bytes> {
    let mut chunks = Vec::new();
    let mut pos = 0usize;
    let mode = tc.draw(gs::integers::<u8>().max_value(3));
    while pos < wire.len() {
        let remaining = wire.len() - pos;
        let max_step = match mode {
            0 => 1,                     // strict 1-byte stress (always splits 5B headers)
            1 => remaining.min(7),      // frequent header/small-body splits
            2 => remaining.min(16_384), // HTTP/2 frame-sized splits
            _ => remaining.min(remaining),
        };
        let step = if mode == 0 {
            1
        } else {
            let draw_empty = tc.draw(gs::integers::<u8>().max_value(15)) == 0;
            if draw_empty {
                chunks.push(Bytes::new());
                continue;
            }
            tc.draw(gs::integers::<usize>().min_value(1).max_value(max_step))
        };
        chunks.push(Bytes::copy_from_slice(&wire[pos..pos + step]));
        pos += step;
    }
    chunks
}

fn draw_valid_payload(tc: &TestCase) -> Vec<u8> {
    match tc.draw(gs::integers::<u8>().max_value(4)) {
        0 => Vec::new(), // 0-byte frame [0, 0, 0, 0, 0]
        1 => tc.draw(gs::binary().min_size(1).max_size(16)),
        2 => tc.draw(gs::binary().min_size(17).max_size(256)),
        3 => {
            let len = tc.draw(
                gs::integers::<usize>()
                    .min_value(16_385)
                    .max_value(24 * 1024),
            );
            let fill = tc.draw(gs::integers::<u8>());
            let mut v = vec![fill; len];
            let tail = tc.draw(gs::integers::<u8>());
            v[0] = fill ^ 0x55;
            v[len - 1] = tail;
            v
        }
        _ => {
            let len = tc.draw(
                gs::integers::<usize>()
                    .min_value(32 * 1024)
                    .max_value(48 * 1024),
            );
            let mut v = vec![0u8; len];
            let seed = tc.draw(gs::integers::<u8>());
            for (i, b) in v.iter_mut().enumerate() {
                *b = seed.wrapping_add((i as u8).wrapping_mul(31));
            }
            v
        }
    }
}

fn decode_with_frame_decoder(
    chunks: &[Bytes],
    max_message_size: usize,
) -> Result<Vec<Vec<u8>>, tonic::Status> {
    let mut dec = FrameDecoder::new(max_message_size, StatusCode::OK, false);
    let mut out = Vec::new();
    for chunk in chunks {
        if chunk.is_empty() {
            continue;
        }
        dec.push_data(chunk.clone());
        while let Some(msg) = dec.next_message()? {
            out.push(msg.to_vec());
        }
    }
    dec.push_trailers(ok_trailers());
    dec.finish()?;
    Ok(out)
}

#[hegel::test]
fn arbitrary_frames_and_chunk_boundaries_match_reference_decoder(tc: TestCase) {
    let max_message_size = 64 * 1024;
    let count = tc.draw(gs::integers::<usize>().min_value(0).max_value(8));
    let mut wire = Vec::new();
    for _ in 0..count {
        let payload = draw_valid_payload(&tc);
        encode_frame(0, payload.len() as u32, &payload, &mut wire);
    }
    let expected = reference_decode_all(&wire, max_message_size).expect("valid stream");
    let chunks = draw_chunks(&tc, &wire);

    let got_sync = decode_with_frame_decoder(&chunks, max_message_size)
        .expect("FrameDecoder must decode valid stream identically");
    assert_eq!(got_sync, expected);

    // Also drive the real async GrpcFrameReader across the exact same HTTP/2 DATA chunks.
    let rt = tokio::runtime::Builder::new_current_thread()
        .build()
        .expect("rt");
    let got_async = rt.block_on(async {
        let mut frames = Vec::with_capacity(chunks.len());
        for chunk in chunks {
            if let Some(Ok(frame)) = Full::new(chunk).frame().await {
                frames.push(Ok::<_, tonic::Status>(frame));
            }
        }
        let body = StreamBody::new(futures::stream::iter(frames))
            .with_trailers(async { Some(Ok(ok_trailers())) });
        let mut reader =
            GrpcFrameReader::new(Body::new(body), max_message_size, StatusCode::OK, false);
        let mut msgs = Vec::new();
        while let Some(slice) = reader.next_slice().await? {
            msgs.push(slice.to_vec());
        }
        Ok::<_, tonic::Status>(msgs)
    });
    assert_eq!(got_async.expect("GrpcFrameReader ok"), expected);
}

#[hegel::test]
fn split_large_frames_reuse_reasm_without_reallocation(tc: TestCase) {
    let max_message_size = 64 * 1024;
    let first_len = tc.draw(
        gs::integers::<usize>()
            .min_value(16 * 1024 + 1)
            .max_value(48 * 1024),
    );
    let second_len = tc.draw(
        gs::integers::<usize>()
            .min_value(16 * 1024 + 1)
            .max_value(first_len),
    );
    let first_split = tc.draw(
        gs::integers::<usize>()
            .min_value(GRPC_HEADER_LEN + 1)
            .max_value(GRPC_HEADER_LEN + first_len - 1),
    );
    let second_split = tc.draw(
        gs::integers::<usize>()
            .min_value(GRPC_HEADER_LEN + 1)
            .max_value(GRPC_HEADER_LEN + second_len - 1),
    );
    let third_split = tc.draw(
        gs::integers::<usize>()
            .min_value(1)
            .max_value(second_len - 1),
    );

    let mut frame1 = BytesMut::with_capacity(GRPC_HEADER_LEN + first_len);
    frame1.put_u8(0);
    frame1.put_u32(first_len as u32);
    frame1.resize(GRPC_HEADER_LEN + first_len, 0xaa);
    let frame1 = frame1.freeze();

    let mut frame2 = BytesMut::with_capacity(GRPC_HEADER_LEN + second_len);
    frame2.put_u8(0);
    frame2.put_u32(second_len as u32);
    frame2.resize(GRPC_HEADER_LEN + second_len, 0x55);
    let frame2 = frame2.freeze();

    let mut dec = FrameDecoder::new(max_message_size, StatusCode::OK, false);

    // Frame 1 warms `reasm`.
    dec.push_data(frame1.slice(..first_split));
    assert!(!dec.try_next_message().unwrap());
    dec.push_data(frame1.slice(first_split..));
    assert!(dec.try_next_message().unwrap());
    assert_eq!(dec.current_slice().unwrap(), &frame1[GRPC_HEADER_LEN..]);
    let ptr_after_first = dec.reasm.as_ptr();
    let cap_after_first = dec.reasm.capacity();
    assert!(cap_after_first >= first_len);

    // Frame 2 (split across header+body and body) must reuse the exact same allocation.
    dec.clear_current();
    let s1 = second_split.min(GRPC_HEADER_LEN + third_split);
    dec.push_data(frame2.slice(..s1));
    assert!(!dec.try_next_message().unwrap());
    let s2 = (GRPC_HEADER_LEN + third_split).max(s1);
    if s2 > s1 && s2 < frame2.len() {
        dec.push_data(frame2.slice(s1..s2));
        assert!(!dec.try_next_message().unwrap());
        dec.push_data(frame2.slice(s2..));
    } else {
        dec.push_data(frame2.slice(s1..));
    }
    assert!(dec.try_next_message().unwrap());
    assert_eq!(dec.current_slice().unwrap(), &frame2[GRPC_HEADER_LEN..]);
    assert_eq!(dec.reasm.as_ptr(), ptr_after_first);
    assert_eq!(dec.reasm.capacity(), cap_after_first);
}

#[hegel::test]
fn rejects_compressed_invalid_flag_and_oversized_frames_at_any_split(tc: TestCase) {
    let max_message_size = tc.draw(gs::integers::<usize>().min_value(0).max_value(1024));
    let mut wire = Vec::new();
    let prefix_count = tc.draw(gs::integers::<usize>().min_value(0).max_value(3));
    for _ in 0..prefix_count {
        let len = tc.draw(
            gs::integers::<usize>()
                .min_value(0)
                .max_value(max_message_size.min(32)),
        );
        let payload = vec![0x42u8; len];
        encode_frame(0, len as u32, &payload, &mut wire);
    }

    let expected_code = match tc.draw(gs::integers::<u8>().max_value(2)) {
        0 => {
            // Compressed flag == 1
            let payload = tc.draw(gs::binary().max_size(16));
            encode_frame(1, payload.len() as u32, &payload, &mut wire);
            Code::Internal
        }
        1 => {
            // Invalid flag in 2..=255
            let flag = tc.draw(gs::integers::<u8>().min_value(2).max_value(u8::MAX));
            let payload = tc.draw(gs::binary().max_size(16));
            encode_frame(flag, payload.len() as u32, &payload, &mut wire);
            Code::Internal
        }
        _ => {
            // Oversized length (do not allocate huge body; header triggers immediately).
            let bad_len = tc.draw(
                gs::integers::<u32>()
                    .min_value((max_message_size as u32).saturating_add(1))
                    .max_value(u32::MAX),
            );
            let tail = tc.draw(gs::binary().max_size(16));
            encode_frame(0, bad_len, &tail, &mut wire);
            Code::OutOfRange
        }
    };

    let chunks = draw_chunks(&tc, &wire);
    let err = decode_with_frame_decoder(&chunks, max_message_size)
        .expect_err("invalid flag or oversized frame must be rejected");
    assert_eq!(err.code(), expected_code);
}

#[hegel::test]
fn truncated_stream_and_arbitrary_bytes_never_panic(tc: TestCase) {
    let max_message_size = 512;
    let use_structured_trunc = tc.draw(gs::booleans());
    let wire = if use_structured_trunc {
        let mut buf = Vec::new();
        let valid_count = tc.draw(gs::integers::<usize>().min_value(0).max_value(3));
        for _ in 0..valid_count {
            let p = tc.draw(gs::binary().max_size(32));
            encode_frame(0, p.len() as u32, &p, &mut buf);
        }
        let tail_len = tc.draw(gs::integers::<usize>().min_value(1).max_value(64));
        let tail = vec![0x7au8; tail_len];
        encode_frame(0, tail_len as u32, &tail, &mut buf);
        let cut = tc.draw(
            gs::integers::<usize>()
                .min_value(1)
                .max_value(GRPC_HEADER_LEN + tail_len),
        );
        buf.truncate(buf.len() - cut);
        buf
    } else {
        tc.draw(gs::binary().max_size(256))
    };

    let ref_res = reference_decode_all(&wire, max_message_size);
    let chunks = draw_chunks(&tc, &wire);
    let dec_res = decode_with_frame_decoder(&chunks, max_message_size);
    match ref_res {
        Ok(expected) => {
            assert_eq!(dec_res.expect("must agree with ok oracle"), expected);
        }
        Err(RefError::CompressedOrInvalidFlag) => {
            assert_eq!(dec_res.expect_err("bad flag").code(), Code::Internal);
        }
        Err(RefError::Oversized) => {
            assert_eq!(dec_res.expect_err("oversized").code(), Code::OutOfRange);
        }
        Err(RefError::Truncated) => {
            assert_eq!(dec_res.expect_err("truncated").code(), Code::Internal);
        }
    }
}
