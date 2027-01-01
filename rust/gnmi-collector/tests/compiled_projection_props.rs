// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Hegel property/fuzz tests for compiled-profile `visit_compiled` across all presets.

use std::time::Duration;

use hegel::{TestCase, generators as gs};
use prost::{
    Message,
    encoding::{WireType, encode_key, encode_varint},
};
use serviceradar_gnmi_collector::{
    config::{CompiledProfile, MetricId, OnChangeEventKind, ProfilePreset},
    gnmi::{
        Decimal64, Notification, Path as GnmiPath, PathElem, SubscribeResponse, TypedValue, Update,
        subscribe_response::Response as Body, typed_value::Value,
    },
    projection::{CompiledVisitOutcome, EventValue, SampleValue, visit_compiled},
};

#[derive(Clone, Debug, PartialEq)]
enum OracleSampleValue {
    Uint64(u64),
    Double(f64),
    Text(String),
}

#[derive(Clone, Debug, PartialEq)]
enum OracleItem {
    Sample {
        metric: MetricId,
        value: OracleSampleValue,
        attrs: Vec<(&'static str, String)>,
    },
    Event {
        kind: OnChangeEventKind,
        value: OracleEventValue,
        attrs: Vec<(&'static str, String)>,
    },
    Unmapped,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum OracleEventValue {
    Text(String),
    Uint64(u64),
    Bool(bool),
}

fn draw_preset(tc: &TestCase) -> ProfilePreset {
    match tc.draw(gs::integers::<u8>().max_value(5)) {
        0 => ProfilePreset::InOctetsOnly,
        1 => ProfilePreset::StandardInterface,
        2 => ProfilePreset::InterfaceExtended,
        3 => ProfilePreset::AiFabricRocev2,
        4 => ProfilePreset::OpticsDom,
        _ => ProfilePreset::AiFabricFull,
    }
}

fn draw_iface(tc: &TestCase) -> String {
    let slot = tc.draw(gs::integers::<u8>().max_value(15));
    let port = tc.draw(gs::integers::<u8>().max_value(63));
    format!("Ethernet{slot}/{port}")
}

fn make_path(origin: &str, elems: &[(&str, &[(&str, String)])]) -> GnmiPath {
    GnmiPath {
        origin: origin.into(),
        elem: elems
            .iter()
            .map(|&(name, keys)| PathElem {
                name: name.into(),
                key: keys.iter().map(|(k, v)| ((*k).into(), v.clone())).collect(),
            })
            .collect(),
        ..Default::default()
    }
}

fn push_ld(tag: u32, payload: &[u8], out: &mut Vec<u8>) {
    encode_key(tag, WireType::LengthDelimited, out);
    encode_varint(payload.len() as u64, out);
    out.extend_from_slice(payload);
}

#[allow(deprecated)]
fn draw_double_val(tc: &TestCase, non_neg: bool) -> (Value, f64) {
    match tc.draw(gs::integers::<u8>().max_value(3)) {
        0 => {
            let v = if non_neg {
                tc.draw(gs::integers::<u32>()) as f64 / 1000.0
            } else {
                (tc.draw(gs::integers::<i32>()) as f64) / 100.0
            };
            (Value::DoubleVal(v), v)
        }
        1 => {
            let raw = if non_neg {
                tc.draw(gs::integers::<u16>()) as f32 / 100.0
            } else {
                tc.draw(gs::integers::<i16>()) as f32 / 10.0
            };
            (Value::FloatVal(raw), f64::from(raw))
        }
        2 => {
            let precision = tc.draw(gs::integers::<u32>().min_value(0).max_value(6));
            let digits = if non_neg {
                tc.draw(gs::integers::<i64>().min_value(0).max_value(1_000_000_000))
            } else {
                tc.draw(
                    gs::integers::<i64>()
                        .min_value(-1_000_000_000)
                        .max_value(1_000_000_000),
                )
            };
            let v = (digits as f64) / 10f64.powi(precision as i32);
            (Value::DecimalVal(Decimal64 { digits, precision }), v)
        }
        _ => {
            let u = tc.draw(gs::integers::<u32>()) as u64;
            (Value::UintVal(u), u as f64)
        }
    }
}

fn make_update(elems: &[(&str, &[(&str, String)])], val: Value) -> Update {
    Update {
        path: Some(make_path("openconfig", elems)),
        val: Some(TypedValue { value: Some(val) }),
        ..Default::default()
    }
}

fn draw_update_for_preset(
    tc: &TestCase,
    preset: ProfilePreset,
    idx: usize,
) -> (Update, OracleItem) {
    let iface = draw_iface(tc);
    let comp = format!("Xcvr{}", tc.draw(gs::integers::<u8>().max_value(31)));
    let queue = format!("Q{}", tc.draw(gs::integers::<u8>().max_value(7)));
    let ch = tc
        .draw(gs::integers::<u8>().min_value(1).max_value(8))
        .to_string();
    let choice = tc.draw(gs::integers::<u8>().max_value(11));

    match (preset, choice) {
        (_, 0) => sample_item(
            &[
                ("interfaces", &[]),
                ("interface", &[("name", iface.clone())]),
                ("state", &[]),
                ("counters", &[]),
                ("in-octets", &[]),
            ],
            MetricId::InterfaceInOctets,
            Value::UintVal(tc.draw(gs::integers::<u64>())),
            vec![("interface", iface)],
        ),
        (
            ProfilePreset::StandardInterface
            | ProfilePreset::InterfaceExtended
            | ProfilePreset::AiFabricRocev2
            | ProfilePreset::AiFabricFull,
            1,
        ) => sample_item(
            &[
                ("interfaces", &[]),
                ("interface", &[("name", iface.clone())]),
                ("state", &[]),
                ("mtu", &[]),
            ],
            MetricId::InterfaceMtu,
            Value::UintVal(u64::from(tc.draw(gs::integers::<u16>()))),
            vec![("interface", iface)],
        ),
        (
            ProfilePreset::InterfaceExtended
            | ProfilePreset::AiFabricRocev2
            | ProfilePreset::AiFabricFull,
            2,
        ) => sample_item(
            &[
                ("interfaces", &[]),
                ("interface", &[("name", iface.clone())]),
                ("state", &[]),
                ("counters", &[]),
                ("in-fcs-errors", &[]),
            ],
            MetricId::InterfaceFcsErrors,
            Value::UintVal(tc.draw(gs::integers::<u64>())),
            vec![("interface", iface)],
        ),
        (
            ProfilePreset::InterfaceExtended
            | ProfilePreset::AiFabricRocev2
            | ProfilePreset::AiFabricFull,
            3,
        ) => {
            let (tv, exp) = match tc.draw(gs::integers::<u8>().max_value(2)) {
                0 => (
                    Value::StringVal("DOWN".into()),
                    OracleEventValue::Text("DOWN".into()),
                ),
                1 => (Value::UintVal(2), OracleEventValue::Uint64(2)),
                _ => (Value::BoolVal(true), OracleEventValue::Bool(true)),
            };
            let upd = make_update(
                &[
                    ("interfaces", &[]),
                    ("interface", &[("name", iface.clone())]),
                    ("state", &[]),
                    ("oper-status", &[]),
                ],
                tv,
            );
            (
                upd,
                OracleItem::Event {
                    kind: OnChangeEventKind::InterfaceOperStatus,
                    value: exp,
                    attrs: vec![("interface", iface)],
                },
            )
        }
        (ProfilePreset::AiFabricRocev2 | ProfilePreset::AiFabricFull, 4) => sample_item(
            &[
                ("qos", &[]),
                ("interfaces", &[]),
                ("interface", &[("interface-id", iface.clone())]),
                ("output", &[]),
                ("queues", &[]),
                ("queue", &[("name", queue.clone())]),
                ("state", &[]),
                ("ecn-marked-pkts", &[]),
            ],
            MetricId::QosEcnMarked,
            Value::UintVal(tc.draw(gs::integers::<u64>())),
            vec![("interface", iface), ("queue", queue)],
        ),
        (ProfilePreset::AiFabricRocev2 | ProfilePreset::AiFabricFull, 5) => {
            let id = format!("wjh-{idx}");
            let reason = "BUFFER_FULL";
            let upd = make_update(
                &[
                    ("system", &[]),
                    ("wjh", &[]),
                    ("events", &[]),
                    ("event", &[("id", id.clone())]),
                    ("state", &[]),
                    ("drop-reason", &[]),
                ],
                Value::StringVal(reason.into()),
            );
            (
                upd,
                OracleItem::Event {
                    kind: OnChangeEventKind::HardwareDropWjh,
                    value: OracleEventValue::Text(reason.into()),
                    attrs: vec![("event_id", id)],
                },
            )
        }
        (ProfilePreset::OpticsDom | ProfilePreset::AiFabricFull, 6) => {
            let (tv, exp) = draw_double_val(tc, false);
            (
                make_update(
                    &[
                        ("components", &[]),
                        ("component", &[("name", comp.clone())]),
                        ("transceiver", &[]),
                        ("physical-channels", &[]),
                        ("channel", &[("index", ch.clone())]),
                        ("state", &[]),
                        ("input-power", &[]),
                        ("instant", &[]),
                    ],
                    tv,
                ),
                OracleItem::Sample {
                    metric: MetricId::TransceiverRxPower,
                    value: OracleSampleValue::Double(exp),
                    attrs: vec![("component", comp), ("channel", ch)],
                },
            )
        }
        (ProfilePreset::OpticsDom | ProfilePreset::AiFabricFull, 7) => {
            let (tv, exp) = draw_double_val(tc, true);
            (
                make_update(
                    &[
                        ("components", &[]),
                        ("component", &[("name", comp.clone())]),
                        ("transceiver", &[]),
                        ("state", &[]),
                        ("pre-fec-ber", &[]),
                        ("instant", &[]),
                    ],
                    tv,
                ),
                OracleItem::Sample {
                    metric: MetricId::TransceiverPreFecBer,
                    value: OracleSampleValue::Double(exp),
                    attrs: vec![("component", comp)],
                },
            )
        }
        _ => (
            make_update(&[("other", &[]), ("ignored", &[])], Value::UintVal(9)),
            OracleItem::Unmapped,
        ),
    }
}

fn sample_item(
    elems: &[(&str, &[(&str, String)])],
    metric: MetricId,
    val: Value,
    attrs: Vec<(&'static str, String)>,
) -> (Update, OracleItem) {
    let sample_val = match val {
        Value::UintVal(v) => OracleSampleValue::Uint64(v),
        _ => unreachable!(),
    };
    (
        make_update(elems, val),
        OracleItem::Sample {
            metric,
            value: sample_val,
            attrs,
        },
    )
}

#[hegel::test]
fn visit_compiled_matches_prost_oracle_across_all_profiles_and_field_orders(tc: TestCase) {
    let preset = draw_preset(&tc);
    let profile = CompiledProfile::from_preset(preset, Duration::from_secs(5)).expect("preset");
    let count = match tc.draw(gs::integers::<u8>().max_value(3)) {
        0 => 1,
        1 => tc.draw(gs::integers::<usize>().min_value(2).max_value(8)),
        2 => tc.draw(gs::integers::<usize>().min_value(9).max_value(64)),
        _ => tc.draw(gs::integers::<usize>().min_value(65).max_value(76)),
    };
    let timestamp = tc.draw(gs::integers::<i64>().min_value(1).max_value(i64::MAX));
    let atomic = tc.draw(gs::booleans());
    let delete_count = if profile.allow_deletes {
        tc.draw(gs::integers::<usize>().min_value(0).max_value(3))
    } else {
        0
    };

    let mut updates = Vec::with_capacity(count);
    let mut exp_samples = Vec::new();
    let mut exp_events = Vec::new();
    let mut exp_unmapped = 0usize;
    for i in 0..count {
        let (upd, item) = draw_update_for_preset(&tc, preset, i);
        updates.push(upd);
        match item {
            OracleItem::Sample {
                metric,
                value,
                attrs,
            } => exp_samples.push((metric, value, attrs)),
            OracleItem::Event { kind, value, attrs } => exp_events.push((kind, value, attrs)),
            OracleItem::Unmapped => exp_unmapped += 1,
        }
    }
    if preset == ProfilePreset::OpticsDom {
        // OpticsDom does not map interfaces/counters/in-octets.
        let mut adjusted_samples = Vec::new();
        for s in exp_samples {
            if s.0 == MetricId::InterfaceInOctets {
                exp_unmapped += 1;
            } else {
                adjusted_samples.push(s);
            }
        }
        exp_samples = adjusted_samples;
    }

    let deletes: Vec<GnmiPath> = (0..delete_count)
        .map(|k| {
            make_path(
                "openconfig",
                &[
                    ("interfaces", &[]),
                    ("interface", &[("name", format!("gone-{k}"))]),
                ],
            )
        })
        .collect();

    // Randomly place tag 5 (delete) and tag 4 (update) before tag 2 (prefix) and tag 1 (timestamp).
    let scrambled = tc.draw(gs::booleans());
    let frame = if scrambled {
        let mut raw_notif = Vec::new();
        for d in &deletes {
            push_ld(5, &d.encode_to_vec(), &mut raw_notif);
        }
        for u in &updates {
            push_ld(4, &u.encode_to_vec(), &mut raw_notif);
        }
        Notification {
            timestamp,
            prefix: Some(make_path("openconfig", &[])),
            atomic,
            ..Default::default()
        }
        .encode(&mut raw_notif)
        .unwrap();
        let mut top = Vec::new();
        push_ld(1, &raw_notif, &mut top);
        top
    } else {
        SubscribeResponse {
            response: Some(Body::Update(Notification {
                timestamp,
                prefix: Some(make_path("openconfig", &[])),
                update: updates,
                delete: deletes,
                atomic,
            })),
            ..Default::default()
        }
        .encode_to_vec()
    };

    let mut got_samples = Vec::new();
    let mut got_events = Vec::new();
    let outcome = visit_compiled(
        &frame,
        &profile,
        &mut |s| {
            assert_eq!(s.timestamp_ns, timestamp as u64);
            let attrs: Vec<_> = s.attrs().iter().map(|&(k, v)| (k, v.to_owned())).collect();
            let v = match s.value {
                SampleValue::Uint64(u) => OracleSampleValue::Uint64(u),
                SampleValue::Double(d) => OracleSampleValue::Double(d),
                SampleValue::Text(t) => OracleSampleValue::Text(t.to_owned()),
            };
            got_samples.push((s.metric, v, attrs));
            Ok(())
        },
        &mut |ev| {
            assert_eq!(ev.timestamp_ns, timestamp as u64);
            let v = match ev.value {
                EventValue::Text(t) => OracleEventValue::Text(t.to_owned()),
                EventValue::Uint64(u) => OracleEventValue::Uint64(u),
                EventValue::Bool(b) => OracleEventValue::Bool(b),
            };
            let attrs = ev.attrs().iter().map(|&(k, v)| (k, v.to_owned())).collect();
            got_events.push((ev.kind, v, attrs));
            Ok(())
        },
    )
    .expect("valid compiled frame must succeed");

    // Verify independent prost decode agrees with the frame we sent.
    let decoded = SubscribeResponse::decode(&frame[..]).expect("prost decode");
    let Some(Body::Update(n)) = decoded.response else {
        panic!("expected update");
    };
    assert_eq!(n.update.len(), count);
    assert_eq!(n.delete.len(), delete_count);
    assert_eq!(n.atomic, atomic);

    assert_eq!(got_samples.len(), exp_samples.len());
    for (got, exp) in got_samples.iter().zip(exp_samples.iter()) {
        assert_eq!(got.0, exp.0);
        assert_eq!(got.2, exp.2);
        match (&got.1, &exp.1) {
            (OracleSampleValue::Uint64(a), OracleSampleValue::Uint64(b)) => assert_eq!(a, b),
            (OracleSampleValue::Double(a), OracleSampleValue::Double(b)) => {
                assert_eq!(a.to_bits(), b.to_bits());
            }
            (OracleSampleValue::Text(a), OracleSampleValue::Text(b)) => assert_eq!(a, b),
            other => panic!("sample value mismatch: {other:?}"),
        }
    }
    assert_eq!(got_events, exp_events);
    assert_eq!(
        outcome,
        CompiledVisitOutcome::Notification {
            samples: exp_samples.len(),
            events: exp_events.len(),
            deletes: delete_count,
            unmapped: exp_unmapped,
            atomic,
        }
    );
}

#[hegel::test]
fn arbitrary_bytes_never_panic_under_any_compiled_profile(tc: TestCase) {
    let preset = draw_preset(&tc);
    let profile = CompiledProfile::from_preset(preset, Duration::from_secs(5)).expect("preset");
    let bytes = tc.draw(gs::binary().max_size(320));
    let _ = visit_compiled(&bytes, &profile, &mut |_| Ok(()), &mut |_| Ok(()));
}
