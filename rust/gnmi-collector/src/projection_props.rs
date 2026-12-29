// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Hegel property test for `pub(crate) fn visit_compiled_from` deferred `skip_updates`.

use std::time::Duration;

use hegel::{TestCase, generators as gs};
use prost::{
    Message,
    encoding::{WireType, encode_key, encode_varint},
};

use super::{CompiledVisitOutcome, EventValue, SampleValue, visit_compiled_from};
use crate::{
    config::{CompiledProfile, MetricId, OnChangeEventKind, ProfilePreset},
    gnmi::{
        Notification, Path as GnmiPath, PathElem, SubscribeResponse, TypedValue, Update,
        subscribe_response::Response as Body, typed_value::Value,
    },
};

#[derive(Clone, Debug, PartialEq)]
enum ExpectedItem {
    Sample(MetricId, u64, Vec<(String, String)>),
    Event(OnChangeEventKind, String, Vec<(String, String)>),
    Unmapped,
}

fn draw_iface(tc: &TestCase) -> String {
    let slot = tc.draw(gs::integers::<u8>().max_value(15));
    let port = tc.draw(gs::integers::<u8>().max_value(63));
    format!("Ethernet{slot}/{port}")
}

fn make_path(elems: &[(&str, &[(&str, String)])]) -> GnmiPath {
    GnmiPath {
        origin: "openconfig".into(),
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

fn push_raw_field(tag: u32, payload: &[u8], out: &mut Vec<u8>) {
    encode_key(tag, WireType::LengthDelimited, out);
    encode_varint(payload.len() as u64, out);
    out.extend_from_slice(payload);
}

#[hegel::test]
fn visit_compiled_from_skip_updates_matches_oracle_across_all_tiers(tc: TestCase) {
    let profile = CompiledProfile::from_preset(ProfilePreset::AiFabricFull, Duration::from_secs(5))
        .expect("AiFabricFull preset");
    let count = match tc.draw(gs::integers::<u8>().max_value(3)) {
        0 => 1,
        1 => tc.draw(gs::integers::<usize>().min_value(2).max_value(8)),
        2 => tc.draw(gs::integers::<usize>().min_value(9).max_value(64)),
        _ => tc.draw(gs::integers::<usize>().min_value(65).max_value(80)),
    };
    let timestamp = tc.draw(gs::integers::<i64>().min_value(1).max_value(i64::MAX));
    let atomic = tc.draw(gs::booleans());
    let delete_count = tc.draw(gs::integers::<usize>().min_value(0).max_value(2));
    let delete_before_prefix = tc.draw(gs::booleans());

    let mut updates = Vec::with_capacity(count);
    let mut expected = Vec::with_capacity(count);
    let base_iface = draw_iface(&tc);
    for i in 0..count {
        let iface = if i % 2 == 0 {
            base_iface.clone()
        } else {
            draw_iface(&tc)
        };
        match tc.draw(gs::integers::<u8>().max_value(3)) {
            0 => {
                let val = tc.draw(gs::integers::<u64>());
                updates.push(Update {
                    path: Some(make_path(&[
                        ("interfaces", &[]),
                        ("interface", &[("name", iface.clone())]),
                        ("state", &[]),
                        ("counters", &[]),
                        ("in-octets", &[]),
                    ])),
                    val: Some(TypedValue {
                        value: Some(Value::UintVal(val)),
                    }),
                    ..Default::default()
                });
                expected.push(ExpectedItem::Sample(
                    MetricId::InterfaceInOctets,
                    val,
                    vec![("interface".into(), iface)],
                ));
            }
            1 => {
                let state = if tc.draw(gs::booleans()) {
                    "UP"
                } else {
                    "DOWN"
                };
                updates.push(Update {
                    path: Some(make_path(&[
                        ("interfaces", &[]),
                        ("interface", &[("name", iface.clone())]),
                        ("state", &[]),
                        ("oper-status", &[]),
                    ])),
                    val: Some(TypedValue {
                        value: Some(Value::StringVal(state.into())),
                    }),
                    ..Default::default()
                });
                expected.push(ExpectedItem::Event(
                    OnChangeEventKind::InterfaceOperStatus,
                    state.into(),
                    vec![("interface".into(), iface)],
                ));
            }
            2 => {
                let id = format!("ev-{i}");
                let reason = "TTL_EXPIRED";
                updates.push(Update {
                    path: Some(make_path(&[
                        ("system", &[]),
                        ("wjh", &[]),
                        ("events", &[]),
                        ("event", &[("id", id.clone())]),
                        ("state", &[]),
                        ("drop-reason", &[]),
                    ])),
                    val: Some(TypedValue {
                        value: Some(Value::StringVal(reason.into())),
                    }),
                    ..Default::default()
                });
                expected.push(ExpectedItem::Event(
                    OnChangeEventKind::HardwareDropWjh,
                    reason.into(),
                    vec![("event_id".into(), id)],
                ));
            }
            _ => {
                updates.push(Update {
                    path: Some(make_path(&[("vendor", &[]), ("ignored", &[])])),
                    val: Some(TypedValue {
                        value: Some(Value::UintVal(1)),
                    }),
                    ..Default::default()
                });
                expected.push(ExpectedItem::Unmapped);
            }
        }
    }

    let deletes: Vec<GnmiPath> = (0..delete_count)
        .map(|k| {
            make_path(&[
                ("interfaces", &[]),
                ("interface", &[("name", format!("del-{k}"))]),
            ])
        })
        .collect();

    let frame = if delete_before_prefix && !deletes.is_empty() {
        let mut raw_notif = Vec::new();
        for d in &deletes {
            push_raw_field(5, &d.encode_to_vec(), &mut raw_notif);
        }
        Notification {
            timestamp,
            prefix: Some(make_path(&[])),
            update: updates,
            atomic,
            ..Default::default()
        }
        .encode(&mut raw_notif)
        .unwrap();
        let mut top = Vec::new();
        push_raw_field(1, &raw_notif, &mut top);
        top
    } else {
        SubscribeResponse {
            response: Some(Body::Update(Notification {
                timestamp,
                prefix: Some(make_path(&[])),
                update: updates,
                delete: deletes,
                atomic,
            })),
            ..Default::default()
        }
        .encode_to_vec()
    };

    let skip = tc.draw(gs::integers::<usize>().min_value(0).max_value(count + 2));
    let mut is_atomic = false;
    let mut got_samples = Vec::new();
    let mut got_events = Vec::new();
    let outcome = visit_compiled_from(
        &frame,
        &profile,
        skip,
        &mut is_atomic,
        &mut |idx, s| {
            let SampleValue::Uint64(v) = s.value else {
                return Err("expected uint64");
            };
            assert!(idx >= skip);
            assert_eq!(s.timestamp_ns, timestamp as u64);
            let attrs = s
                .attrs()
                .iter()
                .map(|&(k, v)| (k.to_owned(), v.to_owned()))
                .collect();
            got_samples.push((idx, s.metric, v, attrs));
            Ok(())
        },
        &mut |idx, ev| {
            let EventValue::Text(t) = ev.value else {
                return Err("expected text event");
            };
            assert!(idx >= skip);
            assert_eq!(ev.timestamp_ns, timestamp as u64);
            let attrs = ev
                .attrs()
                .iter()
                .map(|&(k, v)| (k.to_owned(), v.to_owned()))
                .collect();
            got_events.push((idx, ev.kind, t.to_owned(), attrs));
            Ok(())
        },
    )
    .expect("valid compiled notification must succeed");

    let exp_slice = if skip < expected.len() {
        &expected[skip..]
    } else {
        &[]
    };
    let mut exp_samples = Vec::new();
    let mut exp_events = Vec::new();
    let mut exp_unmapped = 0usize;
    for (offset, item) in exp_slice.iter().enumerate() {
        let idx = skip + offset;
        match item {
            ExpectedItem::Sample(m, v, a) => exp_samples.push((idx, *m, *v, a.clone())),
            ExpectedItem::Event(k, t, a) => exp_events.push((idx, *k, t.clone(), a.clone())),
            ExpectedItem::Unmapped => exp_unmapped += 1,
        }
    }
    assert_eq!(is_atomic, atomic);
    assert_eq!(got_samples, exp_samples);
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
