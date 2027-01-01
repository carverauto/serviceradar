// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Hegel property/fuzz tests for `telemetry-writer`'s gNMI wire & subject validator,
//! exercised end-to-end through real `gnmi-collector` encoders and `metrics::transform`.

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use bytes::BytesMut;
use hegel::{TestCase, generators as gs};
use prost::{
    Message,
    encoding::{WireType, encode_key, encode_varint},
};
use serviceradar_gnmi_collector::{
    batch::{BatchBuilder, BatchConfig, Route},
    config::{MetricId, RequiredAttr, ValueTypeSpec},
    projection::{MAX_POINT_ATTRS, MappedSample, SampleValue},
};
use serviceradar_metric_proto::{
    IngestIdentity, Metric, MetricBatch, MetricKind, MetricPoint, MetricResource,
    MetricTemporality, MetricValueType, StringMapEntry,
};
use serviceradar_telemetry_proto::partition::{BLOCK_COUNT, block_for_key};
use serviceradar_telemetry_writer::{
    arena::{ScratchArena, SinkFormat, TableRowSink},
    tables::TableId,
    transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs, metrics},
};
use snapshot_client::SnapshotRegistry;

fn run_writer(subject: &str, payload: &[u8]) -> (TransformOutcome, usize) {
    let snapshots = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: false,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = vec![TableRowSink::new(
        TableId::TimeseriesMetrics,
        SinkFormat::StarRocksNdJson,
        16 * 1024,
        64,
    )];
    let mut outputs = TransformOutputs::with_capacity(8);
    let msg = MessageView {
        subject,
        payload,
        nats_msg_id: None,
        stream: "METRICS",
        stream_seq: 1,
        ingest_identity: "gnmi",
        ingest_agent_id: "",
        ingest_partition: "",
        log_schema: None,
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us: 1_800_000_000_000_000,
    };
    let outcome = metrics::transform(&msg, &ctx, &mut arena, &mut sinks, &mut outputs)
        .expect("transform must not return Err for wire/subject validation");
    (outcome, sinks[0].row_count())
}

fn draw_valid_id(tc: &TestCase) -> String {
    match tc.draw(gs::integers::<u8>().max_value(3)) {
        0 => "rack.a".into(),
        1 => format!("dev/é-{}", tc.draw(gs::integers::<u16>())),
        2 => {
            let n = tc.draw(gs::integers::<usize>().min_value(1).max_value(24));
            let mut s = String::with_capacity(n);
            for _ in 0..n {
                s.push(char::from(
                    tc.draw(gs::integers::<u8>().min_value(b'!').max_value(b'~')),
                ));
            }
            s
        }
        _ => "a".repeat(128),
    }
}

fn draw_finite_double(tc: &TestCase, non_neg: bool) -> f64 {
    match tc.draw(gs::integers::<u8>().max_value(7)) {
        0 => 0.0,
        1 => -0.0, // format_f64 normalizes -0.0 to 0.0
        2 if !non_neg => -1.5e-12,
        3 if non_neg => f64::MIN_POSITIVE,
        4 if !non_neg => f64::MIN,
        5 => f64::MAX,
        6 => f64::EPSILON,
        _ => {
            let bits = tc.draw(gs::integers::<u64>());
            let v = f64::from_bits(bits);
            if !v.is_finite() {
                1.25
            } else if non_neg && v.is_sign_negative() {
                v.abs()
            } else {
                v
            }
        }
    }
}

fn draw_sample_value(tc: &TestCase, spec: ValueTypeSpec) -> SampleValue<'static> {
    match spec {
        ValueTypeSpec::Uint64 => match tc.draw(gs::integers::<u8>().max_value(3)) {
            0 => SampleValue::Uint64(0),
            1 => SampleValue::Uint64(u64::MAX),
            2 => SampleValue::Uint64((1u64 << 53) + 1),
            _ => SampleValue::Uint64(tc.draw(gs::integers::<u64>())),
        },
        ValueTypeSpec::Uint16 => SampleValue::Uint64(u64::from(tc.draw(gs::integers::<u16>()))),
        ValueTypeSpec::Double => SampleValue::Double(draw_finite_double(tc, false)),
        ValueTypeSpec::NonNegDouble => {
            let v = draw_finite_double(tc, true);
            SampleValue::Double(if v == 0.0 { 0.0 } else { v })
        }
        ValueTypeSpec::Text => match tc.draw(gs::integers::<u8>().max_value(3)) {
            0 => SampleValue::Text("QSFP28"),
            1 => SampleValue::Text("SyntheticOptics"),
            2 => SampleValue::Text("QSFP-100G-LR4"),
            _ => SampleValue::Text("SYN-GNMI-001"),
        },
    }
}

fn build_valid_batch(
    partition: &str,
    collector: &str,
    device: &str,
    id: MetricId,
    val: SampleValue<'_>,
    ts_ns: u64,
) -> (String, Vec<u8>) {
    let route = Route::new(partition, collector, device).expect("valid route");
    let mut active = [false; MetricId::COUNT];
    active[id.index()] = true;
    let mut builder = BatchBuilder::for_compiled_profile(&route, BatchConfig::default(), active);
    let mut attrs = [("", ""); MAX_POINT_ATTRS];
    let attr_len = match id.def().required_attr {
        RequiredAttr::Interface => {
            attrs[0] = ("interface", "Ethernet1/1");
            1
        }
        RequiredAttr::ComponentOrInterface => {
            attrs[0] = ("component", "Transceiver1");
            1
        }
        RequiredAttr::Optional => 0,
    };
    let sample = MappedSample {
        metric: id,
        value: val,
        timestamp_ns: ts_ns,
        attrs,
        attr_len,
    };
    builder
        .push_mapped(&sample, ts_ns.saturating_add(1))
        .expect("push mapped sample");
    let mut out = BytesMut::with_capacity(BatchConfig::default().max_bytes);
    builder
        .finish(&route, "msg-fuzz-1", ts_ns.saturating_add(2), &mut out)
        .expect("finish batch");
    (route.subject().to_owned(), out.to_vec())
}

#[hegel::test]
fn accepts_every_valid_gnmi_collector_batch_across_all_27_metric_ids(tc: TestCase) {
    let partition = draw_valid_id(&tc);
    let collector = draw_valid_id(&tc);
    let device = draw_valid_id(&tc);
    let id = MetricId::ALL[tc.draw(
        gs::integers::<usize>()
            .min_value(0)
            .max_value(MetricId::COUNT - 1),
    )];
    let val = draw_sample_value(&tc, id.def().value_spec);
    let ts_ns = tc.draw(
        gs::integers::<u64>()
            .min_value(1)
            .max_value(i64::MAX as u64),
    );

    let (subject, payload) = build_valid_batch(&partition, &collector, &device, id, val, ts_ns);
    let (outcome, row_count) = run_writer(&subject, &payload);
    assert_eq!(
        outcome,
        TransformOutcome::Stored,
        "valid batch rejected for {:?} (val={val:?}): {outcome:?}",
        id
    );
    let expected_rows = usize::from(id.def().value_spec != ValueTypeSpec::Text);
    assert_eq!(row_count, expected_rows);
}

#[hegel::test]
fn all_27_metric_ids_round_trip_in_one_batch(tc: TestCase) {
    let route = Route::new("rack.a", "collector-1", "device/7").expect("route");
    let active = [true; MetricId::COUNT];
    let mut builder = BatchBuilder::for_compiled_profile(&route, BatchConfig::default(), active);
    let ts_ns = tc.draw(
        gs::integers::<u64>()
            .min_value(1)
            .max_value(i64::MAX as u64),
    );
    for id in MetricId::ALL {
        let val = draw_sample_value(&tc, id.def().value_spec);
        let mut attrs = [("", ""); MAX_POINT_ATTRS];
        let attr_len = match id.def().required_attr {
            RequiredAttr::Interface => {
                attrs[0] = ("interface", "eth0");
                1
            }
            RequiredAttr::ComponentOrInterface => {
                attrs[0] = ("component", "xcvr0");
                1
            }
            RequiredAttr::Optional => 0,
        };
        builder
            .push_mapped(
                &MappedSample {
                    metric: id,
                    value: val,
                    timestamp_ns: ts_ns,
                    attrs,
                    attr_len,
                },
                ts_ns,
            )
            .expect("push");
    }
    let mut out = BytesMut::with_capacity(BatchConfig::default().max_bytes);
    let n = builder
        .finish(&route, "all-27", ts_ns, &mut out)
        .expect("finish");
    assert_eq!(n, MetricId::COUNT);
    let (outcome, row_count) = run_writer(route.subject(), &out);
    assert_eq!(outcome, TransformOutcome::Stored);
    let expected_numeric = MetricId::ALL
        .iter()
        .filter(|id| id.def().value_spec != ValueTypeSpec::Text)
        .count();
    assert_eq!(row_count, expected_numeric);
}

fn valid_mtu_batch() -> MetricBatch {
    MetricBatch {
        schema_version: "serviceradar.metric.v1".into(),
        resource: Some(MetricResource {
            partition: "rack.a".into(),
            device_id: "device/7".into(),
            ..Default::default()
        }),
        ingest_identity: Some(IngestIdentity {
            source: "gnmi".into(),
            payload_kind: "serviceradar.metric.v1".into(),
            producer_id: "reader+1".into(),
            producer_kind: "collector".into(),
            ..Default::default()
        }),
        metrics: vec![Metric {
            name: "gnmi.interface.mtu".into(),
            metric_type: "gnmi".into(),
            kind: MetricKind::Gauge as i32,
            temporality: MetricTemporality::Unspecified as i32,
            is_monotonic: false,
            unit: "By".into(),
            counter_width: 0,
            points: vec![MetricPoint {
                value: 1500.0,
                raw_value: "1500".into(),
                raw_value_type: MetricValueType::Uint64 as i32,
                observed_at_unix_nano: 1_800_000_000_000_000_000,
                attributes: vec![StringMapEntry {
                    key: "interface".into(),
                    value: "Ethernet1/1".into(),
                }],
                ..Default::default()
            }],
            ..Default::default()
        }],
        ..Default::default()
    }
}

fn wrap_single_metric_raw(metric_raw: &[u8]) -> Vec<u8> {
    let mut b = valid_mtu_batch();
    b.metrics.clear();
    let mut out = b.encode_to_vec();
    encode_key(20, WireType::LengthDelimited, &mut out);
    encode_varint(metric_raw.len() as u64, &mut out);
    out.extend_from_slice(metric_raw);
    out
}

#[hegel::test]
fn corrupted_gnmi_protobuf_contracts_are_strictly_rejected(tc: TestCase) {
    let subject = Route::new("rack.a", "reader+1", "device/7")
        .unwrap()
        .subject()
        .to_owned();
    let payload = match tc.draw(gs::integers::<u8>().max_value(13)) {
        0 => {
            // Wrong wire type on metric tag 1..=8 or repeated tags 20, 30..=32.
            let mut m = valid_mtu_batch().metrics.remove(0).encode_to_vec();
            let tags = [1u32, 2, 3, 4, 5, 6, 7, 8, 20, 30, 31, 32];
            let tag = tags[tc.draw(
                gs::integers::<usize>()
                    .min_value(0)
                    .max_value(tags.len() - 1),
            )];
            let wt = match tag {
                1 | 2 | 6 | 7 | 20 | 30 | 31 | 32 => WireType::Varint,
                _ => WireType::LengthDelimited,
            };
            encode_key(tag, wt, &mut m);
            match wt {
                WireType::Varint => encode_varint(1, &mut m),
                _ => {
                    encode_varint(1, &mut m);
                    m.push(b'x');
                }
            }
            wrap_single_metric_raw(&m)
        }
        1 => {
            // Wrong wire type on point tag 1..=4 or map tags 20..=21.
            let mut pt = valid_mtu_batch().metrics[0].points[0].encode_to_vec();
            let tags = [1u32, 2, 3, 4, 20, 21];
            let tag = tags[tc.draw(
                gs::integers::<usize>()
                    .min_value(0)
                    .max_value(tags.len() - 1),
            )];
            let wt = match tag {
                1 | 3 | 4 => WireType::LengthDelimited,
                _ => WireType::Varint,
            };
            encode_key(tag, wt, &mut pt);
            match wt {
                WireType::Varint => encode_varint(1, &mut pt),
                _ => {
                    encode_varint(1, &mut pt);
                    pt.push(b'x');
                }
            }
            let mut m = valid_mtu_batch().metrics.remove(0);
            m.points.clear();
            let mut mraw = m.encode_to_vec();
            encode_key(20, WireType::LengthDelimited, &mut mraw);
            encode_varint(pt.len() as u64, &mut mraw);
            mraw.extend_from_slice(&pt);
            wrap_single_metric_raw(&mraw)
        }
        11 => {
            // Wrong wire type on batch fields 4..=6 or 20.
            let mut b = valid_mtu_batch().encode_to_vec();
            let tags = [4u32, 5, 6, 20];
            let tag = tags[tc.draw(
                gs::integers::<usize>()
                    .min_value(0)
                    .max_value(tags.len() - 1),
            )];
            let wt = match tag {
                4 | 20 => WireType::Varint,
                _ => WireType::LengthDelimited,
            };
            encode_key(tag, wt, &mut b);
            match wt {
                WireType::Varint => encode_varint(1, &mut b),
                _ => {
                    encode_varint(1, &mut b);
                    b.push(b'x');
                }
            }
            b
        }
        12 => {
            // Wrong wire type on StringMapEntry key/value inside metric tags.
            let mut entry = Vec::new();
            let field = if tc.draw(gs::booleans()) { 1 } else { 2 };
            encode_key(field, WireType::Varint, &mut entry);
            encode_varint(1, &mut entry);
            let mut m = valid_mtu_batch().metrics.remove(0).encode_to_vec();
            encode_key(30, WireType::LengthDelimited, &mut m);
            encode_varint(entry.len() as u64, &mut m);
            m.extend_from_slice(&entry);
            wrap_single_metric_raw(&m)
        }
        2 => {
            // Reserved key in point attributes.
            let mut b = valid_mtu_batch();
            let reserved = [
                "source",
                "partition",
                "device_id",
                "agent_id",
                "gateway_id",
                "raw_value",
                "ingress_id",
                "series_identity_hint",
            ][tc.draw(gs::integers::<usize>().min_value(0).max_value(7))];
            b.metrics[0].points[0].attributes.push(StringMapEntry {
                key: reserved.into(),
                value: "spoof".into(),
            });
            b.encode_to_vec()
        }
        3 => {
            // Wildcard "*" attribute value.
            let mut b = valid_mtu_batch();
            b.metrics[0].points[0].attributes[0].value = "*".into();
            b.encode_to_vec()
        }
        4 => {
            // Duplicate interface attribute.
            let mut b = valid_mtu_batch();
            b.metrics[0].points[0].attributes.push(StringMapEntry {
                key: "interface".into(),
                value: "Ethernet1/2".into(),
            });
            b.encode_to_vec()
        }
        5 => {
            // Dimension key leaked into metric tags.
            let mut b = valid_mtu_batch();
            b.metrics[0].tags.push(StringMapEntry {
                key: "interface".into(),
                value: "Ethernet1/1".into(),
            });
            b.encode_to_vec()
        }
        6 => {
            // Invalid UTF-8 in raw metric name.
            let mut m = Vec::new();
            encode_key(1, WireType::LengthDelimited, &mut m);
            encode_varint(2, &mut m);
            m.extend_from_slice(&[0xff, 0xfe]);
            wrap_single_metric_raw(&m)
        }
        7 => {
            // Oversized varint (>10 bytes with continuation bit).
            let mut b = valid_mtu_batch().encode_to_vec();
            encode_key(20, WireType::Varint, &mut b);
            b.extend_from_slice(&[0x80; 11]);
            b
        }
        8 => {
            // Truncated length-delimited field.
            let mut b = valid_mtu_batch().encode_to_vec();
            let cut = tc.draw(gs::integers::<usize>().min_value(1).max_value(b.len()));
            b.truncate(b.len() - cut);
            b
        }
        9 => {
            // Out-of-range MTU or mismatched raw_value.
            let mut b = valid_mtu_batch();
            if tc.draw(gs::booleans()) {
                b.metrics[0].points[0].value = 65536.0;
                b.metrics[0].points[0].raw_value = "65536".into();
            } else {
                b.metrics[0].points[0].raw_value = "01500".into();
            }
            b.encode_to_vec()
        }
        _ => {
            // Missing required interface attribute.
            let mut b = valid_mtu_batch();
            b.metrics[0].points[0].attributes.clear();
            b.encode_to_vec()
        }
    };

    let (outcome, row_count) = run_writer(&subject, &payload);
    assert!(
        matches!(outcome, TransformOutcome::DeadLetter { .. }),
        "expected DeadLetter, got {outcome:?}"
    );
    assert_eq!(row_count, 0);
}

#[hegel::test]
fn arbitrary_mutated_protobuf_bytes_never_panic_on_gnmi_subject(tc: TestCase) {
    let subject = Route::new("rack.a", "reader+1", "device/7")
        .unwrap()
        .subject()
        .to_owned();
    let bytes = tc.draw(gs::binary().max_size(320));
    let _ = run_writer(&subject, &bytes);
}

#[hegel::test]
fn malformed_gnmi_subjects_are_strictly_rejected(tc: TestCase) {
    let valid_payload = valid_mtu_batch().encode_to_vec();
    let p_tok = URL_SAFE_NO_PAD.encode("rack.a");
    let c_tok = URL_SAFE_NO_PAD.encode("reader+1");
    let d_tok = URL_SAFE_NO_PAD.encode("device/7");
    let real_block = block_for_key("device/7");
    let bad_subject = match tc.draw(gs::integers::<u8>().max_value(7)) {
        0 => {
            // Wrong block number (< BLOCK_COUNT, != real_block).
            let wrong = (real_block
                + tc.draw(gs::integers::<u8>().min_value(1).max_value(BLOCK_COUNT - 1)))
                % BLOCK_COUNT;
            format!("metrics.v1.b{wrong:03}.gnmi.{p_tok}.{c_tok}.{d_tok}")
        }
        1 => {
            // Block >= BLOCK_COUNT.
            let over = tc.draw(
                gs::integers::<u16>()
                    .min_value(u16::from(BLOCK_COUNT))
                    .max_value(999),
            );
            format!("metrics.v1.b{over:03}.gnmi.{p_tok}.{c_tok}.{d_tok}")
        }
        2 => format!("metrics.v1.b{real_block:03}.gnmi.{p_tok}=.{c_tok}.{d_tok}"),
        3 => {
            // Non-canonical trailing bits in base64url token (len % 4 == 2 or 3).
            let bad = if tc.draw(gs::booleans()) { "AB" } else { "AAB" };
            format!("metrics.v1.b{real_block:03}.gnmi.{bad}.{c_tok}.{d_tok}")
        }
        4 => format!("metrics.v1.b{real_block:03}.gnmi.{p_tok}.{c_tok}.{d_tok}.extra"),
        5 => {
            // Invalid UTF-8 after base64url decode.
            let bad = URL_SAFE_NO_PAD.encode([0xff, 0xfe, 0xfd]);
            format!("metrics.v1.b{real_block:03}.gnmi.{bad}.{c_tok}.{d_tok}")
        }
        6 => {
            // Control char or leading/trailing space.
            let raw = if tc.draw(gs::booleans()) {
                " rack.a"
            } else {
                "rack\0a"
            };
            let bad = URL_SAFE_NO_PAD.encode(raw);
            format!("metrics.v1.b{real_block:03}.gnmi.{bad}.{c_tok}.{d_tok}")
        }
        _ => format!("metrics.gnmi.{p_tok}.{c_tok}.{d_tok}"),
    };
    let (outcome, row_count) = run_writer(&bad_subject, &valid_payload);
    assert!(
        matches!(outcome, TransformOutcome::DeadLetter { .. }),
        "expected DeadLetter for bad subject {bad_subject:?}, got {outcome:?}"
    );
    assert_eq!(row_count, 0);
}
