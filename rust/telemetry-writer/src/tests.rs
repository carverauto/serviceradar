// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Unit tests for `arena`, `transforms::ids`, `coalescer`, and `tables`.

use std::time::{Duration, Instant};

use async_nats::Subject;
use async_nats::jetstream::consumer::AckPolicy;
use bytes::{Bytes, BytesMut};
use jetstream_pull::AckHandle;
use serviceradar_telemetry_proto::DatasetFlushSettings;
use sha2::{Digest, Sha256};

use crate::arena::{
    CSV_NULL_LITERAL, SinkFormat, TableRowSink, write_bool, write_csv_field, write_datetime_micros,
    write_f64, write_i64, write_json_escaped_str, write_u64, write_uuid_lower,
};
use crate::coalescer::{BisectionPlan, MessageBatchTracker, SeenSet, TableCoalescer};
use crate::tables::TableId;
use crate::transforms::ids::{
    deterministic_uuid_v7, deterministic_uuid_v7_bytes, encode_hex_lower,
    extract_leaf_source_header, length_prefixed_key_id, md5_digest, otel_span_id_hex,
    otel_trace_id_hex, otlp_attributes_hash_v2, timestamp_ms_from_micros,
};

fn test_handle(seq: u64) -> AckHandle {
    AckHandle::from_parts(
        Subject::from(format!("$JS.ACK.LOGS.c.{seq}")),
        "LOGS",
        "serviceradar-event-writer-logs",
        seq,
        seq,
        1,
        128,
        AckPolicy::Explicit,
    )
}

// ---------------------------------------------------------------------------
// Arena & stack formatter tests
// ---------------------------------------------------------------------------

#[test]
fn datetime_micros_formats_utc_epoch_and_leap_dates() {
    let mut buf = BytesMut::with_capacity(64);
    write_datetime_micros(&mut buf, 0);
    assert_eq!(&buf[..], b"1970-01-01 00:00:00.000000");

    buf.clear();
    // 2024-02-29 23:59:59.123456 UTC = 1709251199.123456s
    write_datetime_micros(&mut buf, 1_709_251_199_123_456);
    assert_eq!(&buf[..], b"2024-02-29 23:59:59.123456");

    buf.clear();
    // Pre-epoch: 1969-12-31 23:59:59.500000 UTC = -500_000 us
    write_datetime_micros(&mut buf, -500_000);
    assert_eq!(&buf[..], b"1969-12-31 23:59:59.500000");
}

#[test]
fn scalar_and_uuid_stack_formatters() {
    let mut buf = BytesMut::with_capacity(128);
    write_i64(&mut buf, i64::MIN);
    assert_eq!(&buf[..], b"-9223372036854775808");

    buf.clear();
    write_u64(&mut buf, u64::MAX);
    assert_eq!(&buf[..], b"18446744073709551615");

    buf.clear();
    write_f64(&mut buf, 3.25, CSV_NULL_LITERAL);
    assert_eq!(&buf[..], b"3.25");

    buf.clear();
    write_f64(&mut buf, f64::NAN, CSV_NULL_LITERAL);
    assert_eq!(&buf[..], b"\\N");

    buf.clear();
    write_bool(&mut buf, true);
    buf.extend_from_slice(b",");
    write_bool(&mut buf, false);
    assert_eq!(&buf[..], b"true,false");

    buf.clear();
    let raw_uuid: [u8; 16] = [
        0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32,
        0x10,
    ];
    write_uuid_lower(&mut buf, &raw_uuid);
    assert_eq!(&buf[..], b"01234567-89ab-cdef-fedc-ba9876543210");
}

#[test]
fn csv_and_json_escaping_fast_and_slow_paths() {
    let mut buf = BytesMut::with_capacity(128);
    write_csv_field(&mut buf, None).unwrap();
    assert_eq!(&buf[..], b"\\N");

    buf.clear();
    write_csv_field(&mut buf, Some("clean-value")).unwrap();
    assert_eq!(&buf[..], b"clean-value");

    buf.clear();
    write_csv_field(&mut buf, Some("c\\d")).unwrap();
    assert_eq!(&buf[..], b"c\\d");

    buf.clear();
    write_json_escaped_str(&mut buf, "hello world");
    assert_eq!(&buf[..], b"\"hello world\"");

    buf.clear();
    write_json_escaped_str(&mut buf, "a\"b\\c\n\t\x01");
    assert_eq!(&buf[..], b"\"a\\\"b\\\\c\\n\\t\\u0001\"");

    // >= 32-byte inputs execute the 16-byte NEON/SSE2 SIMD escape loops across blocks.
    let long_csv_clean = "a".repeat(48);
    buf.clear();
    write_csv_field(&mut buf, Some(&long_csv_clean)).unwrap();
    assert_eq!(&buf[..], long_csv_clean.as_bytes());

    let long_csv_sep = format!("{}x{}y", "b".repeat(20), "\x1f");
    buf.clear();
    assert_eq!(
        write_csv_field(&mut buf, Some(&long_csv_sep)),
        Err(crate::arena::FieldFault::CsvSeparator)
    );
    assert!(buf.is_empty());

    let long_json_clean = "c".repeat(48);
    buf.clear();
    write_json_escaped_str(&mut buf, &long_json_clean);
    assert_eq!(&buf[..], format!("\"{long_json_clean}\"").as_bytes());

    let long_json_esc = format!("{}\"\\{}", "d".repeat(35), "e".repeat(18));
    buf.clear();
    write_json_escaped_str(&mut buf, &long_json_esc);
    assert_eq!(
        &buf[..],
        format!("\"{}\\\"\\\\{}\"", "d".repeat(35), "e".repeat(18)).as_bytes()
    );
}

fn push_dat_row(sink: &mut TableRowSink, msg_idx: u32, device: &str, at: i64, state: &str) {
    sink.begin_row(msg_idx);
    sink.push_str(device);
    sink.push_timestamp_micros(at);
    sink.push_str(state);
    for _ in 3..11 {
        sink.push_null();
    }
    sink.end_row().unwrap();
}

#[test]
fn table_row_sink_tracks_slices_across_formats() {
    let mut csv = TableRowSink::new(
        TableId::DeviceAvailabilityTransitions,
        SinkFormat::StarRocksCsv,
        512,
        8,
    );
    push_dat_row(&mut csv, 1, "dev-1", 0, "available");
    push_dat_row(&mut csv, 2, "dev-2", 1_000_000, "unavailable");

    assert_eq!(csv.row_count(), 2);
    assert_eq!(csv.slices().len(), 2);
    assert_eq!(csv.slices()[0].msg_idx, 1);
    assert_eq!(csv.slices()[1].msg_idx, 2);

    let mut digest_hex = [0u8; 64];
    csv.digest_hex(&mut digest_hex);
    let expected_hash = Sha256::digest(csv.bytes());
    let mut expected_hex = [0u8; 64];
    encode_hex_lower(&expected_hash, &mut expected_hex);
    assert_eq!(digest_hex, expected_hex);

    csv.clear_reuse();
    assert!(csv.is_empty());
    assert!(csv.slices().is_empty());

    let mut pg = TableRowSink::new(
        TableId::DeviceAvailabilityTransitions,
        SinkFormat::CnpgBinaryCopy,
        512,
        4,
    );
    push_dat_row(&mut pg, 7, "dev-pg", 0, "up");
    let bytes = pg.bytes();
    assert_eq!(
        &bytes[..2],
        &11i16.to_be_bytes(),
        "tuple starts with the CNPG field count"
    );
    assert_eq!(&bytes[2..6], &6i32.to_be_bytes());
    assert_eq!(&bytes[6..12], b"dev-pg");
    assert_eq!(
        pg.slices()[0].start,
        0,
        "the sink emits tuples only, no PGCOPY header"
    );
    assert_eq!(pg.slices()[0].end, bytes.len());
}

// ---------------------------------------------------------------------------
// Deterministic ID & RFC 1321 MD5 tests
// ---------------------------------------------------------------------------

#[test]
fn deterministic_uuid_v7_layout_and_ordering() {
    assert_eq!(timestamp_ms_from_micros(-500), 0);
    assert_eq!(timestamp_ms_from_micros(0), 0);
    assert_eq!(timestamp_ms_from_micros(1_765_500_000_999), 1_765_500_000);

    let ts_early = 1_765_500_000_100u64;
    let ts_late = 1_765_500_000_200u64;
    let mut v7 = [0u8; 36];
    deterministic_uuid_v7(ts_early, b"log:msg:abc:0", &mut v7);
    assert_eq!(v7[14], b'7');
    assert!(matches!(v7[19], b'8' | b'9' | b'a' | b'b'));

    let mut v7_again = [0u8; 36];
    deterministic_uuid_v7(ts_early, b"log:msg:abc:0", &mut v7_again);
    assert_eq!(v7, v7_again);

    let mut v7_late = [0u8; 36];
    deterministic_uuid_v7(ts_late, b"log:msg:abc:0", &mut v7_late);
    assert_eq!(v7_late[14], b'7');
    assert!(v7 < v7_late);

    let raw_early = deterministic_uuid_v7_bytes(ts_early, b"evt-1:log");
    let raw_late = deterministic_uuid_v7_bytes(ts_late, b"evt-1:log");
    assert_eq!(raw_early[6] >> 4, 7);
    assert_eq!(raw_early[8] >> 6, 0b10);
    assert!(raw_early < raw_late);
}

#[test]
fn length_prefixed_key_id_matches_elixir_contract() {
    let mut out = [0u8; 64];
    length_prefixed_key_id(&[Some(b"GET /"), Some(b"api"), None], &mut out);

    let expected_digest = Sha256::digest(b"+5:GET /+3:api-");
    let mut expected_hex = [0u8; 64];
    encode_hex_lower(&expected_digest, &mut expected_hex);
    assert_eq!(out, expected_hex);
}

#[test]
fn otel_id_validation_rejects_zero_and_bad_lengths() {
    let mut trace_out = [0u8; 32];
    assert!(!otel_trace_id_hex(&[0u8; 16], &mut trace_out));
    assert!(!otel_trace_id_hex(&[1u8; 15], &mut trace_out));
    assert!(otel_trace_id_hex(&[0xab; 16], &mut trace_out));
    assert_eq!(&trace_out[..], b"abababababababababababababababab");

    let mut span_out = [0u8; 16];
    assert!(!otel_span_id_hex(&[0u8; 8], &mut span_out));
    assert!(!otel_span_id_hex(&[1u8; 7], &mut span_out));
    assert!(otel_span_id_hex(&[0x0f; 8], &mut span_out));
    assert_eq!(&span_out[..], b"0f0f0f0f0f0f0f0f");
}

#[test]
fn md5_matches_rfc_1321_vectors() {
    let cases = [
        (&b""[..], "d41d8cd98f00b204e9800998ecf8427e"),
        (&b"a"[..], "0cc175b9c0f1b6a831c399e269772661"),
        (&b"abc"[..], "900150983cd24fb0d6963f7d28e17f72"),
        (&b"message digest"[..], "f96b697d7cb7938d525a2f31aaf161d0"),
        (
            &b"abcdefghijklmnopqrstuvwxyz"[..],
            "c3fcd3d76192e4007dfb496cca67e13b",
        ),
        (
            &b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"[..],
            "d174ab98d277d9f5a5611c2c9f419d9f",
        ),
    ];
    for (input, expected) in cases {
        let digest = md5_digest(input);
        let mut hex = [0u8; 32];
        encode_hex_lower(&digest, &mut hex);
        assert_eq!(std::str::from_utf8(&hex).unwrap(), expected);
    }

    let mut attrs_hash = [0u8; 32];
    otlp_attributes_hash_v2(b"{}", "inst-1", "scope-a", &mut attrs_hash);
    let expected = md5_digest(b"{}\ninst-1\nscope-a");
    let mut expected_hex = [0u8; 32];
    encode_hex_lower(&expected, &mut expected_hex);
    assert_eq!(attrs_hash, expected_hex);
}

#[test]
fn extract_leaf_source_header_parses_stream_and_sequence() {
    let headers = [
        ("Nats-Msg-Id", "m1"),
        ("Nats-Stream-Source", "EDGE_LOGS 42"),
    ];
    let info = extract_leaf_source_header(headers).expect("header should parse");
    assert_eq!(info.stream, "EDGE_LOGS");
    assert_eq!(info.sequence, Some(42));

    let empty = [("Nats-Stream-Source", "   ")];
    assert!(extract_leaf_source_header(empty).is_none());
}

// ---------------------------------------------------------------------------
// Coalescer, ack tracker, bisection, and SeenSet tests
// ---------------------------------------------------------------------------

#[test]
fn message_batch_tracker_gates_ack_on_all_three_counters() {
    let mut tracker = MessageBatchTracker::new();
    let id = tracker.register(test_handle(10));
    tracker.add_table_loads(id, 2);
    tracker.add_candidate_acks(id, 1);
    tracker.add_state_acks(id, 1);
    tracker.seal(id);

    tracker.complete_table_load(id);
    assert!(tracker.pop_ack_ready().is_none());
    tracker.complete_table_load(id);
    assert!(tracker.pop_ack_ready().is_none());
    tracker.complete_candidate_ack(id);
    assert!(tracker.pop_ack_ready().is_none());

    // Only once the final state-input PubAck finishes may the source be acked.
    tracker.complete_state_ack(id);
    let handle = tracker
        .pop_ack_ready()
        .expect("message should now be ack-ready");
    assert_eq!(handle.stream_sequence, 10);
    assert_eq!(tracker.pending_count(), 0);
}

#[test]
fn table_coalescer_triggers_on_rows_bytes_and_age() {
    let mut c = TableCoalescer::new(TableId::Logs);
    let t0 = Instant::now();
    let settings = DatasetFlushSettings {
        dataset: "logs".to_owned(),
        max_rows: 3,
        max_bytes: 10,
        max_age_ms: 100,
    };

    assert!(!c.should_flush(t0, &settings));
    c.push(1, 1, Bytes::from_static(b"ab"), t0);
    assert!(!c.should_flush(t0, &settings));
    assert!(c.should_flush(t0 + Duration::from_millis(100), &settings));

    c.push(2, 2, Bytes::from_static(b"cd"), t0);
    assert!(c.should_flush(t0, &settings));

    let batch = c.take_batch().expect("batch should be returned");
    assert_eq!(batch.row_count, 3);
    assert_eq!(batch.byte_len, 4);
    assert_eq!(batch.materialize(), b"abcd");
    assert!(c.is_empty());
}

#[test]
fn bisection_plan_isolates_single_poison_message_out_of_100() {
    let poison_idx = 73usize;
    let mut plan = BisectionPlan::new(100);

    while let Some(range) = plan.next_range() {
        let contains_poison = range.start <= poison_idx && poison_idx < range.end;
        if contains_poison {
            plan.record_data_rejected(range);
        } else {
            plan.record_ok(range);
        }
    }

    assert!(plan.is_complete());
    assert_eq!(plan.poison_indices, vec![poison_idx]);
    assert_eq!(plan.healthy_indices.len(), 99);
    assert!(!plan.healthy_indices.contains(&poison_idx));
}

#[test]
fn seen_set_deduplicates_and_evicts_in_bounded_memory() {
    let mut seen = SeenSet::new(16);
    assert!(seen.insert_if_new(b"svc:alpha"));
    assert!(!seen.insert_if_new(b"svc:alpha"));

    for i in 0..16u32 {
        let key = format!("svc:k{i}");
        assert!(seen.insert_if_new(key.as_bytes()));
    }
    assert_eq!(seen.len(), 16);
    // Original entry was evicted after 16 newer distinct insertions.
    assert!(seen.insert_if_new(b"svc:alpha"));
}
