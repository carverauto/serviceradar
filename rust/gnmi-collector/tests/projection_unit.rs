// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use std::time::Duration;

use bytes::BytesMut;
use prost::Message;
use serviceradar_gnmi_collector::{
    batch::{BatchBuilder, BatchConfig, BatchPushError, HEADER_OVERHEAD, Route},
    gnmi::{
        Notification, Path as GnmiPath, PathElem, SubscribeResponse, TypedValue, Update,
        subscribe_response::Response as Body, typed_value::Value,
    },
    projection::{
        Leaf, MAX_FRAME_BYTES, MAX_INTERFACE_BYTES, Response, Sample, VisitOutcome, parse,
        valid_interface, visit,
    },
};
use serviceradar_metric_proto::{MetricBatch, MetricKind, MetricTemporality, MetricValueType};

fn frame(body: Body) -> Vec<u8> {
    SubscribeResponse {
        response: Some(body),
        ..Default::default()
    }
    .encode_to_vec()
}

fn make_update(interface: &str, leaf: &str, split: usize, value: Value) -> (GnmiPath, Update) {
    let mut elements = vec!["interfaces", "interface", "state"];
    if leaf != "mtu" {
        elements.push("counters");
    }
    elements.push(leaf);
    let mut elem: Vec<_> = elements
        .into_iter()
        .map(|name| PathElem {
            name: name.into(),
            ..Default::default()
        })
        .collect();
    elem[1].key.insert("name".into(), interface.into());
    let relative = elem.split_off(split);
    (
        GnmiPath {
            origin: "openconfig".into(),
            elem,
            ..Default::default()
        },
        Update {
            path: Some(GnmiPath {
                elem: relative,
                ..Default::default()
            }),
            val: Some(TypedValue { value: Some(value) }),
            ..Default::default()
        },
    )
}

fn observation(interface: &str, leaf: &str, split: usize, value: Value) -> Notification {
    let (prefix, update) = make_update(interface, leaf, split, value);
    Notification {
        timestamp: 1_800_000_000_000_000_123,
        prefix: Some(prefix),
        update: vec![update],
        ..Default::default()
    }
}

#[test]
fn projects_generated_frames_at_each_prefix_boundary() {
    for (leaf, name, value, depth) in [
        (Leaf::InOctets, "in-octets", 9_007_199_254_740_993, 5),
        (Leaf::OutOctets, "out-octets", u64::MAX, 5),
        (Leaf::Mtu, "mtu", 1500, 4),
    ] {
        for split in 0..=depth {
            let input = frame(Body::Update(observation(
                "test/1",
                name,
                split,
                Value::UintVal(value),
            )));
            assert_eq!(
                parse(&input),
                Ok(Response::Sample(Sample {
                    interface: "test/1",
                    leaf,
                    value,
                    timestamp_ns: 1_800_000_000_000_000_123,
                }))
            );
        }
    }
}

#[test]
fn rejects_ambiguous_identity_invalid_types_and_multi_update_in_single_parse() {
    let valid = observation("test/2", "mtu", 2, Value::UintVal(1500));
    let mut cases = vec![
        observation("test/2", "mtu", 2, Value::UintVal(65_536)),
        observation("test/2", "mtu", 2, Value::JsonVal(b"1500".to_vec())),
        Notification {
            timestamp: -1,
            ..valid.clone()
        },
        Notification {
            atomic: true,
            update: vec![valid.update[0].clone(), valid.update[0].clone()],
            ..valid.clone()
        },
    ];
    for key in [
        "",
        " test/2",
        "test/2\u{2003}",
        "*",
        "test\0",
        &"x".repeat(MAX_INTERFACE_BYTES + 1),
    ] {
        cases.push(observation(key, "mtu", 2, Value::UintVal(1500)));
    }
    let mut extra_key = valid.clone();
    extra_key.prefix.as_mut().unwrap().elem[1]
        .key
        .insert("other".into(), "x".into());
    cases.push(extra_key);
    let mut wrong_origin = valid.clone();
    wrong_origin.update[0].path.as_mut().unwrap().origin = "other".into();
    cases.push(wrong_origin);
    let mut wrong_target = valid;
    wrong_target.prefix.as_mut().unwrap().target = "other".into();
    cases.push(wrong_target);
    for case in cases {
        assert!(parse(&frame(Body::Update(case))).is_err());
    }
}

#[test]
fn control_frames_cannot_be_mistaken_for_samples() {
    let sync = frame(Body::SyncResponse(true));
    assert_eq!(parse(&sync), Ok(Response::Sync));
    assert!(parse(&frame(Body::SyncResponse(false))).is_err());
    let input = observation("test/3", "in-octets", 2, Value::UintVal(0));
    let mut ambiguous = frame(Body::Update(input.clone()));
    ambiguous.extend_from_slice(&sync);
    assert!(parse(&ambiguous).is_err());

    let mut delete_only = input.clone();
    delete_only.update.clear();
    delete_only.delete.push(GnmiPath::default());
    assert_eq!(
        parse(&frame(Body::Update(delete_only))),
        Err("unsupported delete notification")
    );

    let mut mixed = input;
    mixed.delete.push(GnmiPath::default());
    assert_eq!(
        parse(&frame(Body::Update(mixed))),
        Err("unsupported delete notification")
    );

    assert_eq!(
        parse(&[0x18, 0x01, 0x2a, 0x01, 0xff]),
        Err("unsupported gNMI extension")
    );

    // Reject protobuf StartGroup (wire type 3) and EndGroup (wire type 4).
    assert_eq!(parse(&[0x0b, 0x0c]), Err("unsupported protobuf group"));
    // Reject truncated/overflow varint.
    assert!(
        parse(&[
            0x18, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02
        ])
        .is_err()
    );
}

#[test]
fn rejects_truncation_and_skips_unknown_fields() {
    let mut input = frame(Body::Update(observation(
        "test/4",
        "out-octets",
        3,
        Value::UintVal(12),
    )));
    for end in 0..input.len() {
        assert!(parse(&input[..end]).is_err());
    }
    input.extend_from_slice(&[0xa2, 0x06, 2, 0xff, 0xff]); // unknown field 100
    assert!(matches!(
        parse(&input),
        Ok(Response::Sample(Sample { value: 12, .. }))
    ));
    input.resize(MAX_FRAME_BYTES + 1, 0);
    assert_eq!(parse(&input), Err("oversized gNMI frame"));
}

#[test]
fn valid_interface_enforces_wire_contract_examples() {
    let max_ascii = "a".repeat(128);
    let over_ascii = "a".repeat(129);
    let max_utf8 = "é".repeat(64);
    assert_eq!(max_utf8.len(), 128);
    let over_utf8 = format!("a{}", "é".repeat(64));
    assert_eq!(over_utf8.len(), 129);

    for accepted in [
        "eth0",
        "Ethernet1/1",
        "port/1/0.100",
        "port 1/0",
        "port\u{00a0}1",
        "uplink/é-界/1",
        "a*b",
        max_ascii.as_str(),
        max_utf8.as_str(),
    ] {
        assert!(valid_interface(accepted), "expected accepted: {accepted:?}");
    }

    for rejected in [
        "",
        "*",
        " ",
        " eth0",
        "eth0 ",
        "\teth0",
        "eth0\n",
        "\u{2003}port",
        "port\u{2003}",
        "port\u{00a0}",
        "\u{0085}port",
        "port\u{0085}1",
        "eth\0",
        "eth\x1f0",
        "eth\x7f0",
        "port\u{0080}1",
        "port\u{009f}1",
        over_ascii.as_str(),
        over_utf8.as_str(),
    ] {
        assert!(
            !valid_interface(rejected),
            "expected rejected: {rejected:?}"
        );
    }
}

#[test]
fn visit_validates_multi_update_and_large_notifications_atomically() {
    // 3-update mixed-leaf notification with prefix on wire after updates.
    let (prefix, u0) = make_update("port/1", "in-octets", 3, Value::UintVal(101));
    let (_, u1) = make_update("port/1", "out-octets", 3, Value::UintVal(202));
    let (_, u2) = make_update("port/1", "mtu", 3, Value::UintVal(9000));
    let mut raw = Notification {
        timestamp: 1_800_000_000_000_000_500,
        update: vec![u0.clone(), u1.clone(), u2.clone()],
        atomic: true,
        ..Default::default()
    }
    .encode_to_vec();
    Notification {
        prefix: Some(prefix.clone()),
        ..Default::default()
    }
    .encode(&mut raw)
    .unwrap();
    let mut wrapped = vec![0x0a];
    prost::encoding::encode_varint(raw.len() as u64, &mut wrapped);
    wrapped.extend_from_slice(&raw);

    let mut seen = Vec::new();
    let outcome = visit(&wrapped, &mut |s| {
        seen.push((s.interface.to_owned(), s.leaf, s.value));
        Ok(())
    })
    .unwrap();
    assert_eq!(
        outcome,
        VisitOutcome::Samples {
            count: 3,
            atomic: true
        }
    );
    assert_eq!(
        seen,
        vec![
            ("port/1".into(), Leaf::InOctets, 101),
            ("port/1".into(), Leaf::OutOctets, 202),
            ("port/1".into(), Leaf::Mtu, 9000),
        ]
    );

    // Invalid last update must prevent ANY callback invocation (both <=64 and >64 paths).
    let (_, bad_mtu) = make_update("port/1", "mtu", 3, Value::UintVal(70_000));
    let bad_frame = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_500,
        prefix: Some(prefix.clone()),
        update: vec![u0.clone(), u1.clone(), bad_mtu.clone()],
        atomic: true,
        ..Default::default()
    }));
    let mut called = 0usize;
    assert!(
        visit(&bad_frame, &mut |_| {
            called += 1;
            Ok(())
        })
        .is_err()
    );
    assert_eq!(called, 0);

    // >64 updates (70 valid) exercises the two-pass zero-alloc path.
    let mut many = Vec::with_capacity(70);
    for i in 0..70u64 {
        let (_, u) = make_update("port/1", "in-octets", 3, Value::UintVal(i));
        many.push(u);
    }
    let big_frame = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_500,
        prefix: Some(prefix.clone()),
        update: many.clone(),
        atomic: false,
        ..Default::default()
    }));
    let mut values = Vec::new();
    let outcome = visit(&big_frame, &mut |s| {
        values.push(s.value);
        Ok(())
    })
    .unwrap();
    assert_eq!(
        outcome,
        VisitOutcome::Samples {
            count: 70,
            atomic: false
        }
    );
    assert_eq!(values, (0..70u64).collect::<Vec<_>>());

    // >64 updates with invalid tail must still invoke 0 callbacks.
    many.push(bad_mtu);
    let big_bad = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_500,
        prefix: Some(prefix),
        update: many,
        atomic: false,
        ..Default::default()
    }));
    called = 0;
    assert!(
        visit(&big_bad, &mut |_| {
            called += 1;
            Ok(())
        })
        .is_err()
    );
    assert_eq!(called, 0);
}

#[test]
fn canonical_route_and_batch_builder_preserve_counter_precision_and_rollback() {
    let route = Route::new("rack.a", "reader+1", "device/7").unwrap();
    assert_eq!(
        route.subject(),
        "metrics.v1.b022.gnmi.cmFjay5h.cmVhZGVyKzE.ZGV2aWNlLzc"
    );
    let mut out = BytesMut::with_capacity(Route::MAX_BATCH_BYTES);
    for (leaf, name, value, kind) in [
        (
            Leaf::InOctets,
            "gnmi.interface.in_octets",
            9_007_199_254_740_993,
            MetricKind::Sum,
        ),
        (
            Leaf::OutOctets,
            "gnmi.interface.out_octets",
            u64::MAX,
            MetricKind::Sum,
        ),
        (Leaf::Mtu, "gnmi.interface.mtu", 1500, MetricKind::Gauge),
        (
            Leaf::InOctets,
            "gnmi.interface.in_octets",
            0,
            MetricKind::Sum,
        ),
    ] {
        let sample = Sample {
            leaf,
            interface: "port/1",
            value,
            timestamp_ns: 123_456_789,
        };
        route
            .encode(sample, "event-1", 123_456_790, 123_456_791, &mut out)
            .unwrap();
        let batch = MetricBatch::decode(&out[..]).unwrap();
        let [metric] = &batch.metrics[..] else {
            panic!("expected one metric")
        };
        assert_eq!(metric.name, name);
        assert_eq!(metric.kind(), kind);
        if kind == MetricKind::Sum {
            assert_eq!(metric.temporality(), MetricTemporality::Cumulative);
            assert!(metric.is_monotonic);
            assert_eq!(metric.counter_width, 64);
        } else {
            assert!(!metric.is_monotonic);
            assert_eq!(metric.counter_width, 0);
        }
        let [point] = &metric.points[..] else {
            panic!("expected one point")
        };
        assert_eq!(point.value, value as f64);
        assert_eq!(point.raw_value, value.to_string());
        assert_eq!(point.raw_value_type(), MetricValueType::Uint64);
        assert_eq!(point.attributes[0].key, "interface");
        assert_eq!(point.attributes[0].value, "port/1");
    }

    // BatchBuilder multi-leaf assembly + atomic rollback + clamped_to_payload.
    let cfg = BatchConfig {
        max_points: 3,
        max_bytes: 8 * 1024,
        max_age: Duration::from_millis(50),
    }
    .clamped_to_payload(4096);
    assert_eq!(cfg.max_bytes, 4096 - HEADER_OVERHEAD);

    let mut builder = BatchBuilder::new(&route, cfg);
    let s1 = Sample {
        leaf: Leaf::InOctets,
        interface: "port/1",
        value: 10,
        timestamp_ns: 100,
    };
    let s2 = Sample {
        leaf: Leaf::Mtu,
        interface: "port/1",
        value: 1500,
        timestamp_ns: 100,
    };
    builder.push(s1, 110).unwrap();
    let cp = builder.begin_group();
    builder.push(s2, 111).unwrap();
    builder.push(s1, 111).unwrap();
    assert_eq!(builder.push(s2, 111), Err(BatchPushError::Full));
    builder.rollback_group(cp);
    assert_eq!(builder.len(), 1);
    assert_eq!(builder.first_received_ns(), Some(110));

    let mut multi_out = BytesMut::with_capacity(cfg.max_bytes);
    builder.push(s2, 112).unwrap();
    let count = builder
        .finish(&route, "batch-ml", 120, &mut multi_out)
        .unwrap();
    assert_eq!(count, 2);
    assert!(builder.is_empty());
    let decoded = MetricBatch::decode(&multi_out[..]).unwrap();
    assert_eq!(decoded.metrics.len(), 2);
    assert_eq!(decoded.metrics[0].name, "gnmi.interface.in_octets");
    assert_eq!(decoded.metrics[1].name, "gnmi.interface.mtu");
    assert_eq!(decoded.ingress_timestamp_unix_nano, 110);
    assert_eq!(decoded.emitted_at_unix_nano, 120);

    // Oversized check on empty batch.
    let tiny = BatchConfig {
        max_points: 4,
        max_bytes: 10,
        max_age: Duration::from_millis(50),
    };
    let mut tiny_builder = BatchBuilder::new(&route, tiny);
    assert_eq!(tiny_builder.push(s1, 1), Err(BatchPushError::Oversized));

    // Max envelope & short buffer safety.
    let id = "x".repeat(128);
    let interface = "a".repeat(MAX_INTERFACE_BYTES);
    let max_route = Route::new(&id, &id, &id).unwrap();
    let max_sample = Sample {
        leaf: Leaf::OutOctets,
        interface: &interface,
        value: u64::MAX,
        timestamp_ns: i64::MAX as u64,
    };
    max_route
        .encode(max_sample, &id, u64::MAX, u64::MAX, &mut out)
        .unwrap();
    let mut short = BytesMut::with_capacity(out.len() - 1);
    short.extend_from_slice(b"stale");
    assert!(
        max_route
            .encode(max_sample, &id, u64::MAX, u64::MAX, &mut short)
            .is_err()
    );
    assert!(short.is_empty());
}

fn make_path(origin: &str, elems: &[(&str, &[(&str, &str)])]) -> GnmiPath {
    GnmiPath {
        origin: origin.into(),
        elem: elems
            .iter()
            .map(|(n, ks)| PathElem {
                name: (*n).into(),
                key: ks.iter().map(|(k, v)| ((*k).into(), (*v).into())).collect(),
            })
            .collect(),
        ..Default::default()
    }
}

#[test]
fn compiled_profile_projects_ai_fabric_optics_dom_on_change_and_custom_mappings() {
    use serviceradar_gnmi_collector::{
        CompiledProfile, MetricId, MetricMappingSpec, OnChangeEventKind, ProfilePreset,
        SubscriptionModeSpec, SubscriptionSpec,
        gnmi::{Decimal64, SubscriptionMode, subscription_list},
        projection::{CompiledVisitOutcome, EventValue, MappedSample, SampleValue, visit_compiled},
    };

    let custom_mapping = MetricMappingSpec {
        gnmi_path_pattern: "nvidia:/vendor/roce/interface[name=*]/ecn-marked".into(),
        metric_name: Some("gnmi.qos.ecn_marked".into()),
        origin: Some("nvidia".into()),
        ..Default::default()
    };
    let custom_sub = SubscriptionSpec {
        path: "nvidia:/vendor/roce/interface[name=*]/ecn-marked".into(),
        origin: Some("nvidia".into()),
        mode: SubscriptionModeSpec::Sample,
        sample_interval_ns: Some(1_000_000_000),
        ..Default::default()
    };
    let compiled = CompiledProfile::compile(
        Some(ProfilePreset::AiFabricFull),
        &[custom_sub],
        &[custom_mapping],
        &[],
        Duration::from_secs(5),
        BatchConfig::default(),
        2,
        256 * 1024,
        1024 * 1024,
    )
    .unwrap();

    let sub_req = compiled.build_subscribe_request();
    let Some(serviceradar_gnmi_collector::gnmi::subscribe_request::Request::Subscribe(list)) =
        sub_req.request
    else {
        panic!("expected subscribe list")
    };
    assert_eq!(list.mode, subscription_list::Mode::Stream as i32);
    assert!(
        list.subscription
            .iter()
            .any(|s| s.mode == SubscriptionMode::Sample as i32 && s.sample_interval > 0)
    );
    assert!(
        list.subscription
            .iter()
            .any(|s| s.mode == SubscriptionMode::OnChange as i32 && s.sample_interval == 0)
    );

    #[allow(deprecated)]
    let notif_frame = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_999,
        atomic: true,
        update: vec![
            Update {
                path: Some(make_path(
                    "nvidia",
                    &[
                        ("vendor", &[]),
                        ("roce", &[]),
                        ("interface", &[("name", "swp1")]),
                        ("ecn-marked", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::UintVal(1234)),
                }),
                ..Default::default()
            },
            Update {
                path: Some(make_path(
                    "openconfig",
                    &[
                        ("components", &[]),
                        ("component", &[("name", "Ethernet1/1")]),
                        ("transceiver", &[]),
                        ("physical-channels", &[]),
                        ("channel", &[("index", "1")]),
                        ("state", &[]),
                        ("output-power", &[]),
                        ("instant", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::DecimalVal(Decimal64 {
                        digits: -225,
                        precision: 2,
                    })),
                }),
                ..Default::default()
            },
            Update {
                path: Some(make_path(
                    "openconfig",
                    &[
                        ("components", &[]),
                        ("component", &[("name", "Ethernet1/1")]),
                        ("state", &[]),
                        ("temperature", &[]),
                        ("instant", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::FloatVal(42.5)),
                }),
                ..Default::default()
            },
            Update {
                path: Some(make_path(
                    "openconfig",
                    &[
                        ("network-instances", &[]),
                        ("network-instance", &[("name", "default")]),
                        ("protocols", &[]),
                        ("protocol", &[("identifier", "BGP"), ("name", "fabric")]),
                        ("bgp", &[]),
                        ("neighbors", &[]),
                        ("neighbor", &[("neighbor-address", "192.0.2.1")]),
                        ("state", &[]),
                        ("session-state", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::StringVal("IDLE".into())),
                }),
                ..Default::default()
            },
        ],
        delete: vec![make_path(
            "openconfig",
            &[
                ("interfaces", &[]),
                ("interface", &[("name", "Ethernet1/9")]),
            ],
        )],
        ..Default::default()
    }));

    let route = Route::new("rack.a", "collector-1", "device/7").unwrap();
    let mut builder =
        BatchBuilder::for_compiled_profile(&route, compiled.batch, compiled.active_mask);
    let mut events = Vec::new();
    let outcome = visit_compiled(
        &notif_frame,
        &compiled,
        &mut |sample| {
            builder
                .push_mapped(&sample, sample.timestamp_ns + 10)
                .map_err(|_| "push failed")
        },
        &mut |ev| {
            events.push((
                ev.kind,
                format!("{:?}", ev.value),
                ev.attrs()
                    .iter()
                    .map(|&(k, v)| (k.to_owned(), v.to_owned()))
                    .collect::<Vec<_>>(),
            ));
            Ok(())
        },
    )
    .unwrap();
    assert_eq!(
        outcome,
        CompiledVisitOutcome::Notification {
            samples: 3,
            events: 1,
            deletes: 1,
            unmapped: 0,
            atomic: true,
        }
    );
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].0, OnChangeEventKind::BgpSessionState);
    assert_eq!(events[0].1, format!("{:?}", EventValue::Text("IDLE")));
    assert_eq!(
        events[0].2,
        vec![
            ("network_instance".to_owned(), "default".to_owned()),
            ("protocol_identifier".to_owned(), "BGP".to_owned()),
            ("protocol_name".to_owned(), "fabric".to_owned()),
            ("neighbor".to_owned(), "192.0.2.1".to_owned()),
        ]
    );

    let mut out = BytesMut::with_capacity(compiled.batch.max_bytes);
    let pts = builder
        .finish(&route, "compiled-1", 1_800_000_000_000_001_000, &mut out)
        .unwrap();
    assert_eq!(pts, 3);
    let decoded = MetricBatch::decode(&out[..]).unwrap();
    assert_eq!(decoded.metrics.len(), 3);
    let ecn = decoded
        .metrics
        .iter()
        .find(|m| m.name == "gnmi.qos.ecn_marked")
        .unwrap();
    assert_eq!(ecn.unit, "1");
    assert_eq!(ecn.points[0].raw_value, "1234");
    let txp = decoded
        .metrics
        .iter()
        .find(|m| m.name == "gnmi.transceiver.tx_power")
        .unwrap();
    assert_eq!(txp.unit, "dBm");
    assert_eq!(txp.points[0].value, -2.25);
    assert_eq!(txp.points[0].raw_value, "-2.25");
    assert_eq!(txp.points[0].raw_value_type(), MetricValueType::Double);
    let temp = decoded
        .metrics
        .iter()
        .find(|m| m.name == "gnmi.transceiver.temperature")
        .unwrap();
    assert_eq!(temp.unit, "Cel");
    assert_eq!(temp.points[0].value, 42.5);

    // Verify self-telemetry encoding
    let single_attr = |pair| {
        let mut attrs = [("", ""); serviceradar_gnmi_collector::projection::MAX_POINT_ATTRS];
        attrs[0] = pair;
        attrs
    };
    let mut self_mask = [false; MetricId::COUNT];
    self_mask[MetricId::CollectorActiveSessions.index()] = true;
    self_mask[MetricId::CollectorPubackLatencyNs.index()] = true;
    let mut self_builder =
        BatchBuilder::for_compiled_profile(&route, BatchConfig::default(), self_mask);
    self_builder
        .push_mapped(
            &MappedSample {
                metric: MetricId::CollectorActiveSessions,
                value: SampleValue::Uint64(5),
                timestamp_ns: 1_800_000_000_000_000_000,
                attrs: single_attr(("worker", "core-0")),
                attr_len: 1,
            },
            1_800_000_000_000_000_001,
        )
        .unwrap();
    self_builder
        .push_mapped(
            &MappedSample {
                metric: MetricId::CollectorPubackLatencyNs,
                value: SampleValue::Uint64(150_000),
                timestamp_ns: 1_800_000_000_000_000_000,
                attrs: single_attr(("worker", "core-0")),
                attr_len: 1,
            },
            1_800_000_000_000_000_001,
        )
        .unwrap();
    let mut self_out = BytesMut::with_capacity(4096);
    assert_eq!(
        self_builder
            .finish(&route, "self-1", 1_800_000_000_000_000_002, &mut self_out)
            .unwrap(),
        2
    );
    let self_decoded = MetricBatch::decode(&self_out[..]).unwrap();
    assert_eq!(self_decoded.metrics.len(), 2);

    // Extreme subnormal/tiny float (e.g. pre_fec_ber = 1e-70) encodes via scientific notation without truncation.
    let mut ber_mask = [false; MetricId::COUNT];
    ber_mask[MetricId::TransceiverPreFecBer.index()] = true;
    let mut ber_builder =
        BatchBuilder::for_compiled_profile(&route, BatchConfig::default(), ber_mask);
    ber_builder
        .push_mapped(
            &MappedSample {
                metric: MetricId::TransceiverPreFecBer,
                value: SampleValue::Double(1e-70),
                timestamp_ns: 1_800_000_000_000_000_000,
                attrs: single_attr(("component", "Ethernet1/1")),
                attr_len: 1,
            },
            1_800_000_000_000_000_001,
        )
        .unwrap();
    let mut ber_out = BytesMut::with_capacity(4096);
    assert_eq!(
        ber_builder
            .finish(&route, "ber-1", 1_800_000_000_000_000_002, &mut ber_out)
            .unwrap(),
        1
    );
    let ber_decoded = MetricBatch::decode(&ber_out[..]).unwrap();
    assert_eq!(ber_decoded.metrics[0].points[0].raw_value, "1e-70");
    assert_eq!(ber_decoded.metrics[0].points[0].value, 1e-70);

    // Core C1 unkeyed gnmi_path_pattern + ocsf_event in metric_mappings + spectrum_x_roce alias.
    let c1_profile_json = serde_json::json!({
        "preset": "spectrum_x_roce",
        "subscriptions": [{
            "path": "/interfaces/interface[name=*]/state/counters/in-octets",
            "mode": "SAMPLE",
            "sample_interval_ns": 10_000_000_000u64,
            "heartbeat_interval_ns": 60_000_000_000u64
        }],
        "metric_mappings": [
            {
                "gnmi_path_pattern": "/interfaces/interface/state/counters/in-octets",
                "metric_name": "gnmi.interface.in_octets",
                "kind": "sum_cumulative",
                "unit": "By",
                "signal": "metric"
            },
            {
                "gnmi_path_pattern": "/interfaces/interface/state/oper-status",
                "event_kind": "interface_oper_status",
                "signal": "ocsf_event"
            },
            {
                "gnmi_path_pattern": "/system/wjh/events/event/state/drop-reason",
                "event_kind": "wjh_hardware_drop",
                "signal": "ocsf_event"
            }
        ],
        "max_in_flight": 4
    });
    let dp: serviceradar_gnmi_collector::desired::DesiredProfile =
        serde_json::from_value(c1_profile_json).unwrap();
    assert_eq!(dp.preset, Some(ProfilePreset::AiFabricRocev2));
    assert_eq!(
        dp.metric_mappings[2].event_kind,
        Some(OnChangeEventKind::HardwareDropWjh)
    );
    let c1_compiled = CompiledProfile::compile(
        dp.preset,
        &dp.subscriptions,
        &dp.metric_mappings,
        &dp.event_mappings,
        Duration::from_secs(10),
        BatchConfig::default(),
        dp.max_in_flight.unwrap_or(4),
        256 * 1024,
        1024 * 1024,
    )
    .unwrap();
    assert!(c1_compiled.active_mask[MetricId::InterfaceInOctets.index()]);
    #[allow(deprecated)]
    let c1_wire = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_000,
        update: vec![
            Update {
                path: Some(make_path(
                    "",
                    &[
                        ("interfaces", &[]),
                        ("interface", &[("name", "Ethernet1/1")]),
                        ("state", &[]),
                        ("counters", &[]),
                        ("in-octets", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::UintVal(999)),
                }),
                ..Default::default()
            },
            Update {
                path: Some(make_path(
                    "",
                    &[
                        ("interfaces", &[]),
                        ("interface", &[("name", "Ethernet1/1")]),
                        ("state", &[]),
                        ("oper-status", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::StringVal("DOWN".into())),
                }),
                ..Default::default()
            },
        ],
        ..Default::default()
    }));
    let mut c1_samples = Vec::new();
    let mut c1_events = Vec::new();
    let _ = visit_compiled(
        &c1_wire,
        &c1_compiled,
        &mut |s| {
            c1_samples.push((
                s.metric,
                s.attrs[..s.attr_len]
                    .iter()
                    .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
                    .collect::<Vec<_>>(),
            ));
            Ok(())
        },
        &mut |ev| {
            c1_events.push((ev.kind, ev.value));
            Ok(())
        },
    )
    .unwrap();
    assert!(
        c1_samples
            .iter()
            .any(|(m, a)| *m == MetricId::InterfaceInOctets
                && a == &[("interface".to_owned(), "Ethernet1/1".to_owned())])
    );
    assert_eq!(c1_events.len(), 1);
    assert_eq!(c1_events[0].0, OnChangeEventKind::InterfaceOperStatus);

    // Unsigned interface metrics must reject signed int_val in compiled profiles.
    let signed_in_octets = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_000,
        update: vec![Update {
            path: Some(make_path(
                "openconfig",
                &[
                    ("interfaces", &[]),
                    ("interface", &[("name", "Ethernet1/1")]),
                    ("state", &[]),
                    ("counters", &[]),
                    ("in-octets", &[]),
                ],
            )),
            val: Some(TypedValue {
                value: Some(Value::IntVal(42)),
            }),
            ..Default::default()
        }],
        ..Default::default()
    }));
    assert!(
        visit_compiled(&signed_in_octets, &compiled, &mut |_| Ok(()), &mut |_| {
            Ok(())
        })
        .is_err()
    );
}

#[test]
fn capabilities_validation_derives_required_models_from_compiled_subscriptions() {
    use serviceradar_gnmi_collector::{
        CompiledProfile, ProfilePreset,
        gnmi::{CapabilityResponse, Encoding, ModelData},
    };

    let optics =
        CompiledProfile::from_preset(ProfilePreset::OpticsDom, Duration::from_secs(5)).unwrap();
    let optics_only_caps = CapabilityResponse {
        supported_encodings: vec![Encoding::Proto as i32],
        supported_models: vec![ModelData {
            name: "openconfig-platform-transceiver".into(),
            ..Default::default()
        }],
        ..Default::default()
    };
    assert!(optics.validate_capabilities(&optics_only_caps).is_ok());

    let interfaces_only_caps = CapabilityResponse {
        supported_encodings: vec![Encoding::Proto as i32],
        supported_models: vec![ModelData {
            name: "openconfig-interfaces".into(),
            ..Default::default()
        }],
        ..Default::default()
    };
    assert!(optics.validate_capabilities(&interfaces_only_caps).is_err());

    let qos = CompiledProfile::from_preset(ProfilePreset::AiFabricRocev2, Duration::from_secs(5))
        .unwrap();
    assert!(qos.validate_capabilities(&interfaces_only_caps).is_err());

    let target = serviceradar_gnmi_collector::desired::DesiredTarget {
        schema: serviceradar_gnmi_collector::desired::DESIRED_SCHEMA_V1.into(),
        revision: 1,
        pool_id: "pool-a".into(),
        partition_id: "default".into(),
        device_uid: "device/1".into(),
        connection_mode: serviceradar_gnmi_collector::desired::TargetConnectMode::DialIn,
        endpoint: "127.0.0.1:6030".into(),
        server_name: None,
        tunnel_target_id: None,
        tls: None,
        ca_pem: None,
        profile: serviceradar_gnmi_collector::desired::DesiredProfile {
            preset: Some(ProfilePreset::StandardInterface),
            max_bytes: Some(1_048_576),
            ..Default::default()
        },
        block_id: None,
        enabled: true,
        credential_grant: None,
    };
    let clamped = target
        .compile_profile(BatchConfig {
            max_points: 16,
            max_bytes: 4096,
            max_age: Duration::from_millis(100),
        })
        .unwrap();
    assert_eq!(clamped.batch.max_bytes, 4096);
    assert!(
        target
            .compile_profile(BatchConfig {
                max_points: 16,
                max_bytes: 0,
                max_age: Duration::from_millis(100),
            })
            .is_err()
    );
}

#[test]
fn visit_compiled_validates_delete_paths_when_tag_5_precedes_prefix_tag_2() {
    use serviceradar_gnmi_collector::{
        CompiledProfile, ProfilePreset,
        projection::{CompiledVisitOutcome, MAX_PATH_ELEMS, visit_compiled},
    };

    let compiled =
        CompiledProfile::from_preset(ProfilePreset::AiFabricFull, Duration::from_secs(10)).unwrap();

    // Build a Notification where field 5 (delete) is encoded BEFORE field 2 (prefix).
    let encode_del_before_prefix = |prefix: GnmiPath, delete: GnmiPath| {
        let mut raw = Notification {
            timestamp: 1_800_000_000_000_000_000,
            delete: vec![delete],
            ..Default::default()
        }
        .encode_to_vec();
        Notification {
            prefix: Some(prefix),
            ..Default::default()
        }
        .encode(&mut raw)
        .unwrap();
        let mut wrapped = vec![0x0a];
        prost::encoding::encode_varint(raw.len() as u64, &mut wrapped);
        wrapped.extend_from_slice(&raw);
        wrapped
    };

    // Valid relative delete combined with prefix succeeds.
    let valid = encode_del_before_prefix(
        GnmiPath {
            origin: "openconfig".into(),
            elem: vec![PathElem {
                name: "interfaces".into(),
                ..Default::default()
            }],
            ..Default::default()
        },
        GnmiPath {
            elem: vec![PathElem {
                name: "interface".into(),
                key: [("name".into(), "eth0".into())].into_iter().collect(),
            }],
            ..Default::default()
        },
    );
    let outcome = visit_compiled(&valid, &compiled, &mut |_| Ok(()), &mut |_| Ok(())).unwrap();
    assert!(matches!(
        outcome,
        CompiledVisitOutcome::Notification { deletes: 1, .. }
    ));

    // Conflicting origin between prefix (tag 2) and preceding delete (tag 5) MUST be rejected.
    let bad_origin = encode_del_before_prefix(
        GnmiPath {
            origin: "openconfig".into(),
            elem: vec![PathElem {
                name: "interfaces".into(),
                ..Default::default()
            }],
            ..Default::default()
        },
        GnmiPath {
            origin: "vendor".into(),
            elem: vec![PathElem {
                name: "interface".into(),
                ..Default::default()
            }],
            ..Default::default()
        },
    );
    assert_eq!(
        visit_compiled(&bad_origin, &compiled, &mut |_| Ok(()), &mut |_| Ok(())),
        Err("conflicting gNMI origin")
    );

    // Combined prefix + delete depth > MAX_PATH_ELEMS MUST be rejected.
    let half = MAX_PATH_ELEMS / 2 + 1;
    let elems = |n| {
        (0..n)
            .map(|i| PathElem {
                name: format!("e{i}"),
                ..Default::default()
            })
            .collect()
    };
    let too_deep = encode_del_before_prefix(
        GnmiPath {
            origin: "openconfig".into(),
            elem: elems(half),
            ..Default::default()
        },
        GnmiPath {
            elem: elems(half),
            ..Default::default()
        },
    );
    assert_eq!(
        visit_compiled(&too_deep, &compiled, &mut |_| Ok(()), &mut |_| Ok(())),
        Err("gNMI path exceeds max depth")
    );
}

#[test]
fn negotiates_json_ietf_encoding_and_namespace_prefixed_interfaces_model() {
    use serviceradar_gnmi_collector::{
        CompiledProfile, ProfilePreset,
        client::build_capabilities_report,
        gnmi::{CapabilityResponse, Encoding, ModelData, subscribe_request::Request},
    };

    let standard =
        CompiledProfile::from_preset(ProfilePreset::StandardInterface, Duration::from_secs(5))
            .unwrap();

    let json_ietf_caps = CapabilityResponse {
        supported_encodings: vec![Encoding::JsonIetf as i32],
        supported_models: vec![ModelData {
            name: "http://openconfig.net/yang/interfaces:openconfig-interfaces".into(),
            ..Default::default()
        }],
        ..Default::default()
    };

    assert_eq!(
        standard.negotiate_capabilities(&json_ietf_caps).unwrap(),
        Encoding::JsonIetf
    );
    assert!(standard.validate_capabilities(&json_ietf_caps).is_ok());

    let report = build_capabilities_report("192.0.2.10:6030".into(), json_ietf_caps, 12);
    assert!(report.supported);
    assert!(!report.has_proto);
    assert!(report.openconfig_interfaces_supported);
    assert!(report.error_code.is_none());

    let sub_req = standard.build_subscribe_request_with_encoding(Encoding::JsonIetf);
    match sub_req.request {
        Some(Request::Subscribe(list)) => assert_eq!(list.encoding, Encoding::JsonIetf as i32),
        other => panic!("expected Subscribe request, got {other:?}"),
    }

    let proto_preferred_caps = CapabilityResponse {
        supported_encodings: vec![
            Encoding::Json as i32,
            Encoding::JsonIetf as i32,
            Encoding::Proto as i32,
        ],
        supported_models: vec![ModelData {
            name: "openconfig-interfaces".into(),
            ..Default::default()
        }],
        ..Default::default()
    };
    assert_eq!(
        standard
            .negotiate_capabilities(&proto_preferred_caps)
            .unwrap(),
        Encoding::Proto
    );

    let json_fallback_caps = CapabilityResponse {
        supported_encodings: vec![Encoding::Json as i32],
        supported_models: vec![ModelData {
            name: "openconfig-interfaces".into(),
            ..Default::default()
        }],
        ..Default::default()
    };
    assert_eq!(
        standard
            .negotiate_capabilities(&json_fallback_caps)
            .unwrap(),
        Encoding::Json
    );

    let ascii_only_caps = CapabilityResponse {
        supported_encodings: vec![Encoding::Ascii as i32],
        supported_models: vec![ModelData {
            name: "openconfig-interfaces".into(),
            ..Default::default()
        }],
        ..Default::default()
    };
    assert!(standard.negotiate_capabilities(&ascii_only_caps).is_err());
    let ascii_report = build_capabilities_report("192.0.2.10:6030".into(), ascii_only_caps, 8);
    assert!(!ascii_report.supported);
    assert!(ascii_report.error_code.is_some());
}

#[test]
fn decodes_json_ietf_and_json_scalar_metrics_and_events_zero_alloc() {
    use serviceradar_gnmi_collector::{
        CompiledProfile, EventMappingSpec, MetricId, MetricMappingSpec, OnChangeEventKind,
        ProfilePreset, SubscriptionSpec,
        projection::{EventValue, SampleValue, visit_compiled},
    };

    let compiled = CompiledProfile::compile(
        Some(ProfilePreset::StandardInterface),
        &[SubscriptionSpec {
            path: "/interfaces/interface[name=*]/state/oper-status".into(),
            ..Default::default()
        }],
        &[MetricMappingSpec {
            gnmi_path_pattern:
                "/components/component[name=*]/transceiver/state/output-power/instant".into(),
            metric_name: Some("gnmi.transceiver.tx_power".into()),
            ..Default::default()
        }],
        &[
            EventMappingSpec {
                path: "/interfaces/interface[name=*]/state/oper-status".into(),
                kind: OnChangeEventKind::InterfaceOperStatus,
                origin: None,
            },
            EventMappingSpec {
                path: "/interfaces/interface[name=*]/state/enabled".into(),
                kind: OnChangeEventKind::InterfaceOperStatus,
                origin: None,
            },
        ],
        Duration::from_secs(5),
        BatchConfig::default(),
        1,
        64 * 1024,
        128 * 1024,
    )
    .unwrap();

    let make_path = |origin: &str, elems: &[(&str, &[(&str, &str)])]| GnmiPath {
        origin: origin.into(),
        elem: elems
            .iter()
            .map(|(n, ks)| PathElem {
                name: (*n).into(),
                key: ks.iter().map(|(k, v)| ((*k).into(), (*v).into())).collect(),
            })
            .collect(),
        ..Default::default()
    };

    let notif = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_000,
        update: vec![
            Update {
                path: Some(make_path(
                    "openconfig",
                    &[
                        ("interfaces", &[]),
                        ("interface", &[("name", "Ethernet1/1")]),
                        ("state", &[]),
                        ("counters", &[]),
                        ("in-octets", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::JsonIetfVal(br#" "9876543210123" "#.to_vec())),
                }),
                ..Default::default()
            },
            Update {
                path: Some(make_path(
                    "openconfig",
                    &[
                        ("components", &[]),
                        ("component", &[("name", "Ethernet1/1")]),
                        ("transceiver", &[]),
                        ("state", &[]),
                        ("output-power", &[]),
                        ("instant", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::JsonVal(br#" "-2.75" "#.to_vec())),
                }),
                ..Default::default()
            },
            Update {
                path: Some(make_path(
                    "openconfig",
                    &[
                        ("interfaces", &[]),
                        ("interface", &[("name", "Ethernet1/1")]),
                        ("state", &[]),
                        ("oper-status", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::JsonIetfVal(br#""UP""#.to_vec())),
                }),
                ..Default::default()
            },
            Update {
                path: Some(make_path(
                    "openconfig",
                    &[
                        ("interfaces", &[]),
                        ("interface", &[("name", "Ethernet1/1")]),
                        ("state", &[]),
                        ("enabled", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::JsonVal(br#" true "#.to_vec())),
                }),
                ..Default::default()
            },
        ],
        ..Default::default()
    }));

    let mut samples = Vec::new();
    let mut events = Vec::new();
    visit_compiled(
        &notif,
        &compiled,
        &mut |s| {
            samples.push((s.metric, s.value));
            Ok(())
        },
        &mut |ev| {
            events.push((ev.kind, ev.value));
            Ok(())
        },
    )
    .unwrap();

    assert_eq!(
        samples,
        vec![
            (
                MetricId::InterfaceInOctets,
                SampleValue::Uint64(9_876_543_210_123),
            ),
            (MetricId::TransceiverTxPower, SampleValue::Double(-2.75)),
        ]
    );
    assert_eq!(
        events,
        vec![
            (
                OnChangeEventKind::InterfaceOperStatus,
                EventValue::Text("UP")
            ),
            (
                OnChangeEventKind::InterfaceOperStatus,
                EventValue::Bool(true)
            ),
        ]
    );

    let bad_mtu = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_000,
        update: vec![Update {
            path: Some(make_path(
                "openconfig",
                &[
                    ("interfaces", &[]),
                    ("interface", &[("name", "Ethernet1/1")]),
                    ("state", &[]),
                    ("mtu", &[]),
                ],
            )),
            val: Some(TypedValue {
                value: Some(Value::JsonIetfVal(br#"70000"#.to_vec())),
            }),
            ..Default::default()
        }],
        ..Default::default()
    }));
    assert!(visit_compiled(&bad_mtu, &compiled, &mut |_| Ok(()), &mut |_| Ok(())).is_err());

    for invalid_event in [
        br#""\u0055P""#.as_slice(),
        br#""UP\nDOWN""#.as_slice(),
        br#""UP" "DOWN""#.as_slice(),
        br#""UP"#.as_slice(),
        b"\"UP\nDOWN\"".as_slice(),
        br#"+42"#.as_slice(),
    ] {
        let bad_ev = frame(Body::Update(Notification {
            timestamp: 1_800_000_000_000_000_000,
            update: vec![Update {
                path: Some(make_path(
                    "openconfig",
                    &[
                        ("interfaces", &[]),
                        ("interface", &[("name", "Ethernet1/1")]),
                        ("state", &[]),
                        ("oper-status", &[]),
                    ],
                )),
                val: Some(TypedValue {
                    value: Some(Value::JsonIetfVal(invalid_event.to_vec())),
                }),
                ..Default::default()
            }],
            ..Default::default()
        }));
        assert!(
            visit_compiled(&bad_ev, &compiled, &mut |_| Ok(()), &mut |_| Ok(())).is_err(),
            "expected rejected JSON event: {:?}",
            String::from_utf8_lossy(invalid_event)
        );
    }
}

#[test]
fn desired_target_accepts_standalone_override_and_keyed_slash_interfaces() {
    use serviceradar_gnmi_collector::desired::DesiredTarget;

    let payload = serde_json::json!({
        "schema": "serviceradar.gnmi.desired_target.v1",
        "revision": 5,
        "pool_id": "pool-core-01",
        "partition_id": "default",
        "device_uid": "sr:switch-core-01",
        "connection_mode": "dial_in",
        "endpoint": "192.0.2.10:6030",
        "server_name": "switch-core-01.example.com",
        "tunnel_target_id": null,
        "tls": {
            "mode": "verified_tls",
            "ca_pem_ref": "platform-trust-roots",
            "require_alpn_h2": true
        },
        "profile": {
            "profile_id": "override:01900000-0000-7000-8000-000000000201",
            "name": "device-override:sr:switch-core-01",
            "preset": "spectrum_x_roce",
            "max_in_flight": 4,
            "subscriptions": [
                {
                    "path": "/qos/interfaces/interface[interface-id=*]/state",
                    "mode": "SAMPLE",
                    "sample_interval_ns": 5_000_000_000u64,
                    "heartbeat_interval_ns": 30_000_000_000u64
                },
                {
                    "path": "/interfaces/interface[name=Ethernet1/1]/state/counters",
                    "mode": "SAMPLE",
                    "sample_interval_ns": 5_000_000_000u64,
                    "heartbeat_interval_ns": 30_000_000_000u64
                },
                {
                    "path": "/interfaces/interface[name=Ethernet1/1]/state/oper-status",
                    "mode": "ON_CHANGE",
                    "sample_interval_ns": 0,
                    "heartbeat_interval_ns": 30_000_000_000u64
                },
                {
                    "path": "/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/session-state",
                    "mode": "ON_CHANGE",
                    "sample_interval_ns": 0,
                    "heartbeat_interval_ns": 60_000_000_000u64
                }
            ],
            "metric_mappings": [
                {
                    "gnmi_path_pattern": "/interfaces/interface/state/counters/in-octets",
                    "metric_name": "gnmi.interface.in_octets",
                    "kind": "sum_cumulative",
                    "unit": "By",
                    "signal": "metric"
                },
                {
                    "gnmi_path_pattern": "/interfaces/interface/state/counters/in-fcs-errors",
                    "metric_name": "gnmi.interface.fcs_errors",
                    "kind": "sum_cumulative",
                    "unit": "1",
                    "signal": "metric"
                },
                {
                    "gnmi_path_pattern": "/interfaces/interface/state/oper-status",
                    "event_kind": "interface_oper_status",
                    "signal": "ocsf_event"
                },
                {
                    "gnmi_path_pattern": "/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/session-state",
                    "event_kind": "bgp_session_state",
                    "signal": "ocsf_event"
                }
            ]
        },
        "block_id": serviceradar_gnmi_collector::leases::block_for_device("sr:switch-core-01"),
        "enabled": true,
        "credential_grant": {
            "grant_id": "01900000-0000-7000-8000-000000000501",
            "secret_ref": "cred:01900000-0000-7000-8000-000000000301",
            "purpose": "gnmi_subscribe",
            "expires_at": "2026-12-30T10:00:00Z",
            "redeem_subject": "serviceradar.control.gnmi.credentials.redeem"
        }
    });

    let target: DesiredTarget = serde_json::from_value(payload).expect("deserialize DesiredTarget");
    target
        .validate("pool-core-01")
        .expect("validate DesiredTarget");

    let compiled = target
        .compile_profile(BatchConfig::default())
        .expect("compile profile");

    let keyed_iface = compiled
        .subscriptions
        .iter()
        .find(|sub| {
            sub.segments.iter().any(|seg| {
                seg.name == "interface"
                    && seg
                        .keys
                        .iter()
                        .any(|k| k.literal_value.as_deref() == Some("Ethernet1/1"))
            })
        })
        .expect("expected keyed Ethernet1/1 subscription");

    assert_eq!(keyed_iface.sample_interval_ns, 5_000_000_000);
    assert!(compiled.has_on_change);
}

#[test]
fn routing_preset_keeps_all_bgp_prefix_dimensions() {
    use serviceradar_gnmi_collector::{
        CompiledProfile, MetricId, ProfilePreset, projection::visit_compiled,
    };

    let profile =
        CompiledProfile::from_preset(ProfilePreset::RoutingControlPlane, Duration::from_secs(5))
            .unwrap();
    let path = make_path(
        "openconfig",
        &[
            ("network-instances", &[]),
            ("network-instance", &[("name", "default")]),
            ("protocols", &[]),
            ("protocol", &[("identifier", "BGP"), ("name", "blue")]),
            ("bgp", &[]),
            ("neighbors", &[]),
            ("neighbor", &[("neighbor-address", "192.0.2.15")]),
            ("afi-safis", &[]),
            ("afi-safi", &[("afi-safi-name", "IPV4_UNICAST")]),
            ("state", &[]),
            ("prefixes", &[]),
            ("received", &[]),
        ],
    );
    let bytes = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_000,
        update: vec![Update {
            path: Some(path),
            val: Some(TypedValue {
                value: Some(Value::UintVal(73)),
            }),
            ..Default::default()
        }],
        ..Default::default()
    }));
    let mut seen = 0;
    visit_compiled(
        &bytes,
        &profile,
        &mut |sample| {
            assert_eq!(sample.metric, MetricId::RoutingBgpPrefixesReceived);
            for pair in [
                ("network_instance", "default"),
                ("protocol_identifier", "BGP"),
                ("protocol_name", "blue"),
                ("neighbor", "192.0.2.15"),
                ("afi_safi", "IPV4_UNICAST"),
            ] {
                assert!(sample.attrs().contains(&pair));
            }
            seen += 1;
            Ok(())
        },
        &mut |_| Ok(()),
    )
    .unwrap();
    assert_eq!(seen, 1);
}

#[test]
fn routing_preset_keeps_six_dimensional_isis_and_ospf_identity_keys() {
    use serviceradar_gnmi_collector::{
        CompiledProfile, MetricId, OnChangeEventKind, ProfilePreset, projection::visit_compiled,
    };

    let profile =
        CompiledProfile::from_preset(ProfilePreset::RoutingControlPlane, Duration::from_secs(5))
            .unwrap();

    let isis_state = make_path(
        "openconfig",
        &[
            ("network-instances", &[]),
            ("network-instance", &[("name", "default")]),
            ("protocols", &[]),
            ("protocol", &[("identifier", "ISIS"), ("name", "core")]),
            ("isis", &[]),
            ("interfaces", &[]),
            ("interface", &[("interface-id", "Ethernet1/1")]),
            ("levels", &[]),
            ("level", &[("level-number", "2")]),
            ("adjacencies", &[]),
            ("adjacency", &[("system-id", "1920.0200.0002")]),
            ("state", &[]),
            ("adjacency-state", &[]),
        ],
    );
    let ospf_state = make_path(
        "openconfig",
        &[
            ("network-instances", &[]),
            ("network-instance", &[("name", "default")]),
            ("protocols", &[]),
            ("protocol", &[("identifier", "OSPF"), ("name", "1")]),
            ("ospfv2", &[]),
            ("areas", &[]),
            ("area", &[("identifier", "0.0.0.1")]),
            ("interfaces", &[]),
            ("interface", &[("id", "Ethernet1/2")]),
            ("neighbors", &[]),
            ("neighbor", &[("router-id", "198.51.100.2")]),
            ("state", &[]),
            ("adjacency-state", &[]),
        ],
    );
    let ospfv3_state = make_path(
        "openconfig",
        &[
            ("network-instances", &[]),
            ("network-instance", &[("name", "default")]),
            ("protocols", &[]),
            ("protocol", &[("identifier", "OSPF3"), ("name", "1")]),
            ("ospfv3", &[]),
            ("areas", &[]),
            ("area", &[("identifier", "0.0.0.0")]),
            ("interfaces", &[]),
            ("interface", &[("id", "Ethernet1/3")]),
            ("neighbors", &[]),
            ("neighbor", &[("router-id", "198.51.100.3")]),
            ("state", &[]),
            ("adjacency-state", &[]),
        ],
    );
    let bgp_prefixes_rx = make_path(
        "openconfig",
        &[
            ("network-instances", &[]),
            ("network-instance", &[("name", "default")]),
            ("protocols", &[]),
            ("protocol", &[("identifier", "BGP"), ("name", "64500")]),
            ("bgp", &[]),
            ("neighbors", &[]),
            ("neighbor", &[("neighbor-address", "198.51.100.2")]),
            ("afi-safis", &[]),
            ("afi-safi", &[("afi-safi-name", "IPV4_UNICAST")]),
            ("state", &[]),
            ("prefixes", &[]),
            ("received", &[]),
        ],
    );
    let bgp_updates_rx = make_path(
        "openconfig",
        &[
            ("network-instances", &[]),
            ("network-instance", &[("name", "default")]),
            ("protocols", &[]),
            ("protocol", &[("identifier", "BGP"), ("name", "64500")]),
            ("bgp", &[]),
            ("neighbors", &[]),
            ("neighbor", &[("neighbor-address", "198.51.100.2")]),
            ("state", &[]),
            ("messages", &[]),
            ("received", &[]),
            ("UPDATE", &[]),
        ],
    );

    let bytes = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_000,
        update: vec![
            Update {
                path: Some(isis_state),
                val: Some(TypedValue {
                    value: Some(Value::StringVal("UP".into())),
                }),
                ..Default::default()
            },
            Update {
                path: Some(ospf_state),
                val: Some(TypedValue {
                    value: Some(Value::StringVal("FULL".into())),
                }),
                ..Default::default()
            },
            Update {
                path: Some(ospfv3_state),
                val: Some(TypedValue {
                    value: Some(Value::StringVal("FULL".into())),
                }),
                ..Default::default()
            },
            Update {
                path: Some(bgp_prefixes_rx),
                val: Some(TypedValue {
                    value: Some(Value::UintVal(420)),
                }),
                ..Default::default()
            },
            Update {
                path: Some(bgp_updates_rx),
                val: Some(TypedValue {
                    value: Some(Value::UintVal(85)),
                }),
                ..Default::default()
            },
        ],
        ..Default::default()
    }));

    let mut samples = Vec::new();
    let mut events = Vec::new();
    visit_compiled(
        &bytes,
        &profile,
        &mut |sample| {
            samples.push((
                sample.metric,
                sample
                    .attrs()
                    .iter()
                    .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
                    .collect::<Vec<_>>(),
            ));
            Ok(())
        },
        &mut |ev| {
            events.push((
                ev.kind,
                ev.attrs()
                    .iter()
                    .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
                    .collect::<Vec<_>>(),
            ));
            Ok(())
        },
    )
    .unwrap();

    assert_eq!(events.len(), 3);
    assert_eq!(events[0].0, OnChangeEventKind::IsisAdjacencyState);
    assert_eq!(events[0].1.len(), 6);
    assert!(
        events[0]
            .1
            .contains(&("system_id".into(), "1920.0200.0002".into()))
    );
    assert_eq!(events[1].0, OnChangeEventKind::OspfNeighborState);
    assert_eq!(events[1].1.len(), 6);
    assert!(
        events[1]
            .1
            .contains(&("router_id".into(), "198.51.100.2".into()))
    );
    assert_eq!(events[2].0, OnChangeEventKind::Ospfv3NeighborState);
    assert_eq!(events[2].1.len(), 6);
    assert!(
        events[2]
            .1
            .contains(&("router_id".into(), "198.51.100.3".into()))
    );

    assert_eq!(samples.len(), 2);
    assert_eq!(samples[0].0, MetricId::RoutingBgpPrefixesReceived);
    assert!(
        samples[0]
            .1
            .contains(&("neighbor".into(), "198.51.100.2".into()))
    );
    assert!(
        samples[0]
            .1
            .contains(&("afi_safi".into(), "IPV4_UNICAST".into()))
    );
    assert_eq!(samples[1].0, MetricId::RoutingBgpUpdatesReceived);
    assert!(
        samples[1]
            .1
            .contains(&("neighbor".into(), "198.51.100.2".into()))
    );
}
