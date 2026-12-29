// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Hegel property tests for borrowed OpenConfig gNMI projection and MetricBatch encoding.

#[path = "support/oracle.rs"]
mod oracle;

use bytes::BytesMut;
use hegel::{TestCase, generators as gs};
use oracle::{
    build_elems, draw_distinct_slash_interfaces, draw_invalid_interface, draw_leaf, draw_timestamp,
    draw_u64_boundary, draw_valid_interface, encode_unknown_field, frame_for, oracle_parse,
    single_update, to_oracle, wrap_notification,
};
use prost::Message;
use serviceradar_gnmi_collector::{
    batch::Route,
    gnmi::{
        self, Error as GnmiError, Notification, Path as GnmiPath, SubscribeResponse, TypedValue,
        Update, subscribe_response::Response as Body, typed_value::Value,
    },
    gnmi_ext,
    projection::{Leaf, Response, parse},
};
use serviceradar_metric_proto::{MetricBatch, MetricKind, MetricTemporality, MetricValueType};

#[hegel::test]
fn borrowed_projection_and_metric_batch_match_independent_oracle(tc: TestCase) {
    let (leaf, leaf_name, depth) = draw_leaf(&tc);
    let interface = draw_valid_interface(&tc);
    let split = tc.draw(gs::integers::<usize>().min_value(0).max_value(depth));
    let value = draw_u64_boundary(&tc, leaf);
    let timestamp = draw_timestamp(&tc);
    let prefix_origin = if tc.draw(gs::booleans()) {
        "openconfig"
    } else {
        ""
    };
    let rel_origin = if tc.draw(gs::booleans()) {
        "openconfig"
    } else {
        ""
    };
    let atomic = tc.draw(gs::booleans());
    let duplicates = tc.draw(gs::integers::<u32>());
    let prefix_after_update = tc.draw(gs::booleans());
    let include_unknown = tc.draw(gs::booleans());

    let mut prefix_elems = build_elems(&interface, leaf_name);
    let rel_elems = prefix_elems.split_off(split);
    let prefix = GnmiPath {
        origin: prefix_origin.into(),
        elem: prefix_elems,
        ..Default::default()
    };
    let update = Update {
        path: Some(GnmiPath {
            origin: rel_origin.into(),
            elem: rel_elems,
            ..Default::default()
        }),
        val: Some(TypedValue {
            value: Some(Value::UintVal(value)),
        }),
        duplicates,
        ..Default::default()
    };

    let mut frame = if prefix_after_update {
        let mut raw = Notification {
            timestamp,
            update: vec![update],
            atomic,
            ..Default::default()
        }
        .encode_to_vec();
        Notification {
            prefix: Some(prefix),
            ..Default::default()
        }
        .encode(&mut raw)
        .unwrap();
        wrap_notification(&raw)
    } else {
        frame_for(Notification {
            timestamp,
            prefix: Some(prefix),
            update: vec![update],
            atomic,
            ..Default::default()
        })
    };
    if include_unknown {
        let extra = tc.draw(gs::binary().max_size(16));
        encode_unknown_field(100, &extra, &mut frame);
    }

    let expected = oracle_parse(&frame).expect("valid synthetic frame");
    let actual = parse(&frame).expect("borrowed parser must accept valid frame");
    assert_eq!(to_oracle(actual), expected);

    let Response::Sample(sample) = actual else {
        panic!("expected sample response")
    };
    let route = Route::new("rack.a", "collector-1", "device/7").unwrap();
    let mut out = BytesMut::with_capacity(Route::MAX_BATCH_BYTES);
    let received_ns = sample.timestamp_ns.saturating_add(10);
    let emitted_ns = received_ns.saturating_add(5);
    route
        .encode(sample, "msg-prop-1", received_ns, emitted_ns, &mut out)
        .expect("reserved buffer must fit encoded MetricBatch");
    assert_eq!(out.capacity(), Route::MAX_BATCH_BYTES);

    let batch = MetricBatch::decode(&out[..]).expect("encoded batch must decode cleanly");
    assert_eq!(batch.schema_version, "serviceradar.metric.v1");
    assert_eq!(batch.ingress_id, "msg-prop-1");
    assert_eq!(batch.ingress_timestamp_unix_nano, received_ns);
    assert_eq!(batch.emitted_at_unix_nano, emitted_ns);
    let resource = batch.resource.as_ref().expect("resource");
    assert_eq!(resource.partition, "rack.a");
    assert_eq!(resource.device_id, "device/7");
    let ingest = batch.ingest_identity.as_ref().expect("ingest identity");
    assert_eq!(ingest.source, "gnmi");
    assert_eq!(ingest.producer_id, "collector-1");
    assert_eq!(ingest.producer_kind, "collector");

    let [metric] = batch.metrics.as_slice() else {
        panic!("expected one metric")
    };
    let (expected_name, expected_kind) = match leaf {
        Leaf::InOctets => ("gnmi.interface.in_octets", MetricKind::Sum),
        Leaf::OutOctets => ("gnmi.interface.out_octets", MetricKind::Sum),
        Leaf::Mtu => ("gnmi.interface.mtu", MetricKind::Gauge),
    };
    assert_eq!(metric.name, expected_name);
    assert_eq!(metric.metric_type, "gnmi");
    assert_eq!(metric.kind(), expected_kind);
    assert_eq!(metric.unit, "By");
    if expected_kind == MetricKind::Sum {
        assert_eq!(metric.temporality(), MetricTemporality::Cumulative);
        assert!(metric.is_monotonic);
        assert_eq!(metric.counter_width, 64);
    } else {
        assert!(!metric.is_monotonic);
        assert_eq!(metric.counter_width, 0);
    }

    let [point] = metric.points.as_slice() else {
        panic!("expected one point")
    };
    assert_eq!(point.observed_at_unix_nano, timestamp as u64);
    assert_eq!(point.value, value as f64);
    assert_eq!(point.raw_value, value.to_string());
    assert_eq!(point.raw_value_type(), MetricValueType::Uint64);
    let [attr] = point.attributes.as_slice() else {
        panic!("expected one interface attribute")
    };
    assert_eq!(attr.key, "interface");
    assert_eq!(attr.value, interface);
}

#[hegel::test]
fn distinct_slash_interfaces_never_collapse(tc: TestCase) {
    let (iface_a, iface_b) = draw_distinct_slash_interfaces(&tc);
    let (leaf, leaf_name, _) = draw_leaf(&tc);
    let value = draw_u64_boundary(&tc, leaf);
    let ts = draw_timestamp(&tc);
    let route = Route::new("rack.a", "collector-1", "device/7").unwrap();
    let mut out = BytesMut::with_capacity(Route::MAX_BATCH_BYTES);

    let decode_attr = |iface: &str, out: &mut BytesMut| {
        let frame = single_update(ts, build_elems(iface, leaf_name), value);
        let Response::Sample(sample) = parse(&frame).expect("valid slash interface") else {
            panic!("expected sample")
        };
        route
            .encode(sample, "msg-slash", ts as u64, ts as u64, out)
            .unwrap();
        let batch = MetricBatch::decode(&out[..]).unwrap();
        batch.metrics[0].points[0].attributes[0].value.clone()
    };

    let attr_a = decode_attr(&iface_a, &mut out);
    let attr_b = decode_attr(&iface_b, &mut out);
    assert_eq!(attr_a, iface_a);
    assert_eq!(attr_b, iface_b);
    assert_ne!(attr_a, attr_b);
}

#[allow(deprecated)]
#[hegel::test]
fn rejects_invalid_ambiguous_delete_and_extension_frames(tc: TestCase) {
    let (leaf, leaf_name, depth) = draw_leaf(&tc);
    let interface = draw_valid_interface(&tc);
    let split = tc.draw(gs::integers::<usize>().min_value(0).max_value(depth));
    let mut prefix_elems = build_elems(&interface, leaf_name);
    let rel_elems = prefix_elems.split_off(split);
    let valid_value = draw_u64_boundary(&tc, leaf);
    let valid_ts = draw_timestamp(&tc);
    let valid_notif = Notification {
        timestamp: valid_ts,
        prefix: Some(GnmiPath {
            origin: "openconfig".into(),
            elem: prefix_elems,
            ..Default::default()
        }),
        update: vec![Update {
            path: Some(GnmiPath {
                elem: rel_elems.clone(),
                ..Default::default()
            }),
            val: Some(TypedValue {
                value: Some(Value::UintVal(valid_value)),
            }),
            ..Default::default()
        }],
        ..Default::default()
    };

    let frame = match tc.draw(gs::integers::<u8>().max_value(14)) {
        0 => {
            let mut n = valid_notif;
            n.update.clear();
            n.delete.push(GnmiPath {
                elem: rel_elems,
                ..Default::default()
            });
            frame_for(n)
        }
        1 => {
            if tc.draw(gs::booleans()) {
                let mut raw = Notification {
                    timestamp: valid_ts,
                    prefix: valid_notif.prefix,
                    delete: vec![GnmiPath {
                        elem: rel_elems,
                        ..Default::default()
                    }],
                    ..Default::default()
                }
                .encode_to_vec();
                Notification {
                    update: valid_notif.update,
                    ..Default::default()
                }
                .encode(&mut raw)
                .unwrap();
                wrap_notification(&raw)
            } else {
                let mut n = valid_notif;
                n.delete.push(GnmiPath {
                    elem: rel_elems,
                    ..Default::default()
                });
                frame_for(n)
            }
        }
        2 => {
            let mut n = valid_notif;
            n.atomic = tc.draw(gs::booleans());
            n.update.push(n.update[0].clone());
            frame_for(n)
        }
        3 => {
            let mut n = valid_notif;
            n.update.clear();
            frame_for(n)
        }
        4 => {
            let mut n = valid_notif;
            n.timestamp = if tc.draw(gs::booleans()) {
                0
            } else {
                tc.draw(gs::integers::<i64>().min_value(i64::MIN).max_value(-1))
            };
            frame_for(n)
        }
        5 => {
            let over = tc.draw(
                gs::integers::<u64>()
                    .min_value(u64::from(u16::MAX) + 1)
                    .max_value(u64::MAX),
            );
            single_update(valid_ts, build_elems(&interface, "mtu"), over)
        }
        6 => {
            let bad_iface = draw_invalid_interface(&tc);
            single_update(valid_ts, build_elems(&bad_iface, leaf_name), valid_value)
        }
        7 => {
            let bad_val = match tc.draw(gs::integers::<u8>().max_value(5)) {
                0 => Some(TypedValue {
                    value: Some(Value::IntVal(1)),
                }),
                1 => Some(TypedValue {
                    value: Some(Value::StringVal("1".into())),
                }),
                2 => Some(TypedValue {
                    value: Some(Value::JsonVal(b"1".to_vec())),
                }),
                3 => Some(TypedValue {
                    value: Some(Value::JsonIetfVal(b"1".to_vec())),
                }),
                4 => Some(TypedValue {
                    value: Some(Value::DoubleVal(1.0)),
                }),
                _ => None,
            };
            let mut n = valid_notif;
            n.update[0].val = bad_val;
            frame_for(n)
        }
        8 => {
            let mut n = valid_notif;
            if tc.draw(gs::booleans()) {
                n.prefix.as_mut().unwrap().origin = "ietf".into();
            } else {
                n.prefix.as_mut().unwrap().target = "proxy-target".into();
            }
            frame_for(n)
        }
        9 => {
            let mut n = valid_notif;
            if tc.draw(gs::booleans()) {
                n.prefix.as_mut().unwrap().element.push("interfaces".into());
            } else {
                n.update[0].value = Some(gnmi::Value {
                    value: b"1".to_vec(),
                    r#type: gnmi::Encoding::Proto as i32,
                });
            }
            frame_for(n)
        }
        10 => {
            let cut = tc.draw(gs::integers::<usize>().min_value(0).max_value(depth - 1));
            let mut elems = build_elems(&interface, leaf_name);
            elems.truncate(cut);
            single_update(valid_ts, elems, valid_value)
        }
        11 => match tc.draw(gs::integers::<u8>().max_value(2)) {
            0 => {
                let mut bytes = frame_for(valid_notif);
                SubscribeResponse {
                    response: Some(Body::SyncResponse(true)),
                    ..Default::default()
                }
                .encode(&mut bytes)
                .unwrap();
                bytes
            }
            1 => SubscribeResponse {
                response: Some(Body::SyncResponse(false)),
                ..Default::default()
            }
            .encode_to_vec(),
            _ => SubscribeResponse {
                response: Some(Body::Error(GnmiError {
                    code: 13,
                    message: "synthetic error".into(),
                    ..Default::default()
                })),
                ..Default::default()
            }
            .encode_to_vec(),
        },
        12 => {
            let mut raw = valid_notif.encode_to_vec();
            Notification {
                timestamp: valid_ts,
                ..Default::default()
            }
            .encode(&mut raw)
            .unwrap();
            wrap_notification(&raw)
        }
        13 => {
            let mut bytes = if tc.draw(gs::booleans()) {
                SubscribeResponse {
                    response: Some(Body::SyncResponse(true)),
                    ..Default::default()
                }
                .encode_to_vec()
            } else {
                frame_for(valid_notif)
            };
            match tc.draw(gs::integers::<u8>().max_value(2)) {
                0 => bytes.extend_from_slice(&[0x2a, 0x01, 0xff]),
                1 => bytes.extend_from_slice(&[0x28, 0x01]),
                _ => SubscribeResponse {
                    extension: vec![gnmi_ext::Extension::default()],
                    ..Default::default()
                }
                .encode(&mut bytes)
                .unwrap(),
            }
            bytes
        }
        _ => {
            let mut bytes = frame_for(valid_notif);
            let cut = tc.draw(
                gs::integers::<usize>()
                    .min_value(0)
                    .max_value(bytes.len() - 1),
            );
            bytes.truncate(cut);
            bytes
        }
    };

    assert!(
        parse(&frame).is_err(),
        "expected invalid frame to be rejected"
    );
}

#[hegel::test]
fn arbitrary_wire_bytes_never_panic_and_accepted_frames_agree_with_prost(tc: TestCase) {
    let bytes = tc.draw(gs::binary().max_size(256));
    if let Ok(parsed) = parse(&bytes) {
        let expected = oracle_parse(&bytes)
            .expect("every accepted frame must decode identically under the prost oracle");
        assert_eq!(to_oracle(parsed), expected);
        if let Response::Sample(sample) = parsed {
            assert!(!sample.interface.is_empty());
            assert_eq!(sample.interface.trim(), sample.interface);
            assert_ne!(sample.interface, "*");
        }
    }
}
