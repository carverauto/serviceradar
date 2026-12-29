// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Hegel property tests for multi-update `visit()` and multi-leaf `BatchBuilder`.

#[allow(dead_code)]
#[path = "support/oracle.rs"]
mod oracle;

use std::time::Duration;

use bytes::BytesMut;
use hegel::{TestCase, generators as gs};
use oracle::{
    build_elems, draw_leaf, draw_timestamp, draw_u64_boundary, draw_valid_interface, frame_for,
    wrap_notification,
};
use prost::Message;
use serviceradar_gnmi_collector::{
    batch::{BatchBuilder, BatchConfig, Route},
    gnmi::{Notification, Path as GnmiPath, TypedValue, Update, typed_value::Value},
    projection::{Leaf, VisitOutcome, visit},
};
use serviceradar_metric_proto::{MetricBatch, MetricValueType};

#[hegel::test]
fn multi_update_visit_and_batch_builder_round_trip(tc: TestCase) {
    let count = tc.draw(gs::integers::<usize>().min_value(1).max_value(72));
    let timestamp = draw_timestamp(&tc);
    let atomic = tc.draw(gs::booleans());
    let prefix_after = tc.draw(gs::booleans());
    let use_shared_prefix = tc.draw(gs::booleans());
    let base_iface = draw_valid_interface(&tc);

    let mut expected = Vec::with_capacity(count);
    let mut updates = Vec::with_capacity(count);
    for _ in 0..count {
        let (leaf, leaf_name, _) = draw_leaf(&tc);
        let iface = if use_shared_prefix {
            base_iface.clone()
        } else {
            draw_valid_interface(&tc)
        };
        let value = draw_u64_boundary(&tc, leaf);
        let mut elems = build_elems(&iface, leaf_name);
        if use_shared_prefix {
            elems = elems.split_off(2);
        }
        updates.push(Update {
            path: Some(GnmiPath {
                origin: "openconfig".into(),
                elem: elems,
                ..Default::default()
            }),
            val: Some(TypedValue {
                value: Some(Value::UintVal(value)),
            }),
            ..Default::default()
        });
        expected.push((iface, leaf, value, timestamp as u64));
    }

    let prefix = use_shared_prefix.then(|| GnmiPath {
        origin: "openconfig".into(),
        elem: build_elems(&base_iface, "in-octets")[..2].to_vec(),
        ..Default::default()
    });
    let frame = if prefix_after && prefix.is_some() {
        let mut raw = Notification {
            timestamp,
            update: updates,
            atomic,
            ..Default::default()
        }
        .encode_to_vec();
        Notification {
            prefix,
            ..Default::default()
        }
        .encode(&mut raw)
        .unwrap();
        wrap_notification(&raw)
    } else {
        frame_for(Notification {
            timestamp,
            prefix,
            update: updates,
            atomic,
            ..Default::default()
        })
    };

    let route = Route::new("rack.a", "collector-1", "device/7").unwrap();
    let cfg = BatchConfig {
        max_points: 128,
        max_bytes: 64 * 1024,
        max_age: Duration::from_millis(100),
    };
    let mut builder = BatchBuilder::new(&route, cfg);
    let mut visited = Vec::with_capacity(count);
    let outcome = visit(&frame, &mut |sample| {
        visited.push((
            sample.interface.to_owned(),
            sample.leaf,
            sample.value,
            sample.timestamp_ns,
        ));
        builder
            .push(sample, sample.timestamp_ns.saturating_add(5))
            .map_err(|_| "push failed")
    })
    .expect("valid multi-update frame must succeed");
    assert_eq!(outcome, VisitOutcome::Samples { count, atomic });
    assert_eq!(visited, expected);

    let mut out = BytesMut::with_capacity(cfg.max_bytes);
    let flushed = builder
        .finish(
            &route,
            "multi-batch-1",
            (timestamp as u64).saturating_add(10),
            &mut out,
        )
        .expect("finish must encode all samples");
    assert_eq!(flushed, count);

    let batch = MetricBatch::decode(&out[..]).expect("multi-leaf MetricBatch decode");
    let mut decoded_points = Vec::with_capacity(count);
    for metric in &batch.metrics {
        let leaf = match metric.name.as_str() {
            "gnmi.interface.in_octets" => Leaf::InOctets,
            "gnmi.interface.out_octets" => Leaf::OutOctets,
            "gnmi.interface.mtu" => Leaf::Mtu,
            other => panic!("unexpected metric {other}"),
        };
        for p in &metric.points {
            assert_eq!(p.raw_value_type(), MetricValueType::Uint64);
            assert_eq!(p.attributes[0].key, "interface");
            decoded_points.push((
                p.attributes[0].value.clone(),
                leaf,
                p.raw_value.parse::<u64>().unwrap(),
                p.observed_at_unix_nano,
            ));
        }
    }
    let key = |t: &(String, Leaf, u64, u64)| {
        let li = match t.1 {
            Leaf::InOctets => 0u8,
            Leaf::OutOctets => 1,
            Leaf::Mtu => 2,
        };
        (li, t.0.clone(), t.2, t.3)
    };
    expected.sort_by_key(key);
    decoded_points.sort_by_key(key);
    assert_eq!(decoded_points, expected);
}
