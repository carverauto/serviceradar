// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use std::{hint::black_box, time::Duration};

use bytes::BytesMut;
use criterion::{Criterion, criterion_group, criterion_main};
use prost::Message;
use serviceradar_gnmi_collector::{
    batch::{BatchBuilder, BatchConfig, Route},
    gnmi::{
        Notification, Path as GnmiPath, PathElem, SubscribeResponse, TypedValue, Update,
        subscribe_response::Response as Body, typed_value::Value,
    },
    projection::{Response, parse, visit},
};

fn synthetic_in_octets_frame() -> Vec<u8> {
    let mut elem: Vec<_> = ["interfaces", "interface", "state", "counters", "in-octets"]
        .into_iter()
        .map(|name| PathElem {
            name: name.into(),
            ..Default::default()
        })
        .collect();
    elem[1].key.insert("name".into(), "port/1".into());
    let rel_elems = elem.split_off(2);
    SubscribeResponse {
        response: Some(Body::Update(Notification {
            timestamp: 1_800_000_000_000_000_123,
            prefix: Some(GnmiPath {
                origin: "openconfig".into(),
                elem,
                ..Default::default()
            }),
            update: vec![Update {
                path: Some(GnmiPath {
                    elem: rel_elems,
                    ..Default::default()
                }),
                val: Some(TypedValue {
                    value: Some(Value::UintVal(9_007_199_254_740_993)),
                }),
                ..Default::default()
            }],
            ..Default::default()
        })),
        ..Default::default()
    }
    .encode_to_vec()
}

fn synthetic_48_update_frame() -> Vec<u8> {
    let mut updates = Vec::with_capacity(48);
    for i in 0..48usize {
        let (leaf, value) = match i % 3 {
            0 => ("in-octets", 9_007_199_254_740_993 + i as u64),
            1 => ("out-octets", 1_000_000_000_000 + i as u64),
            _ => ("mtu", 1500),
        };
        let mut names = vec!["interfaces", "interface", "state"];
        if leaf != "mtu" {
            names.push("counters");
        }
        names.push(leaf);
        let mut elem: Vec<_> = names
            .into_iter()
            .map(|name| PathElem {
                name: name.into(),
                ..Default::default()
            })
            .collect();
        elem[1]
            .key
            .insert("name".into(), format!("port/{}", i / 3 + 1));
        updates.push(Update {
            path: Some(GnmiPath {
                origin: "openconfig".into(),
                elem,
                ..Default::default()
            }),
            val: Some(TypedValue {
                value: Some(Value::UintVal(value)),
            }),
            ..Default::default()
        });
    }
    SubscribeResponse {
        response: Some(Body::Update(Notification {
            timestamp: 1_800_000_000_000_000_123,
            atomic: true,
            update: updates,
            ..Default::default()
        })),
        ..Default::default()
    }
    .encode_to_vec()
}

fn projection_benchmarks(c: &mut Criterion) {
    let frame = synthetic_in_octets_frame();
    let batch_frame = synthetic_48_update_frame();
    let route = Route::new("rack.a", "reader+1", "device/7").unwrap();
    let Response::Sample(sample) = parse(&frame).unwrap() else {
        panic!("expected synthetic sample")
    };
    let mut out = BytesMut::with_capacity(Route::MAX_BATCH_BYTES);
    let cfg = BatchConfig {
        max_points: 64,
        max_bytes: 32 * 1024,
        max_age: Duration::from_millis(100),
    };
    let mut builder = BatchBuilder::new(&route, cfg);
    let mut batch_out = BytesMut::with_capacity(cfg.max_bytes);

    c.bench_function("gnmi_projection/parse_borrowed", |b| {
        b.iter(|| black_box(parse(black_box(&frame)).unwrap()))
    });

    c.bench_function("gnmi_projection/encode_reserved", |b| {
        b.iter(|| {
            route
                .encode(
                    black_box(sample),
                    black_box("batch-1"),
                    1_800_000_000_000_000_200,
                    1_800_000_000_000_000_300,
                    &mut out,
                )
                .unwrap();
            black_box(&out[..]);
        })
    });

    c.bench_function("gnmi_projection/parse_and_encode_reserved", |b| {
        b.iter(|| {
            let Response::Sample(parsed) = parse(black_box(&frame)).unwrap() else {
                panic!("expected sample")
            };
            route
                .encode(
                    parsed,
                    black_box("batch-1"),
                    1_800_000_000_000_000_200,
                    1_800_000_000_000_000_300,
                    &mut out,
                )
                .unwrap();
            black_box(&out[..]);
        })
    });

    c.bench_function("gnmi_projection/visit_and_batch_48_updates", |b| {
        b.iter(|| {
            visit(black_box(&batch_frame), &mut |parsed| {
                builder
                    .push(parsed, 1_800_000_000_000_000_200)
                    .map_err(|_| "push failed")
            })
            .unwrap();
            builder
                .finish(
                    &route,
                    black_box("batch-48"),
                    1_800_000_000_000_000_300,
                    &mut batch_out,
                )
                .unwrap();
            black_box(&batch_out[..]);
        })
    });
}

criterion_group!(benches, projection_benchmarks);
criterion_main!(benches);
