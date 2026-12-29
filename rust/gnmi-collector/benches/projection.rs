// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use std::hint::black_box;

use bytes::BytesMut;
use criterion::{Criterion, criterion_group, criterion_main};
use prost::Message;
use serviceradar_gnmi_collector::{
    batch::Route,
    gnmi::{
        Notification, Path as GnmiPath, PathElem, SubscribeResponse, TypedValue, Update,
        subscribe_response::Response as Body, typed_value::Value,
    },
    projection::{Response, parse},
};

fn synthetic_frame(interface: &str, leaf: &str, split: usize, value: u64) -> Vec<u8> {
    let mut names = vec!["interfaces", "interface", "state"];
    if leaf != "mtu" {
        names.push("counters");
    }
    names.push(leaf);
    let mut prefix_elems: Vec<_> = names
        .into_iter()
        .map(|name| PathElem {
            name: name.into(),
            ..Default::default()
        })
        .collect();
    prefix_elems[1].key.insert("name".into(), interface.into());
    let rel_elems = prefix_elems.split_off(split);
    SubscribeResponse {
        response: Some(Body::Update(Notification {
            timestamp: 1_800_000_000_000_000_123,
            prefix: Some(GnmiPath {
                origin: "openconfig".into(),
                elem: prefix_elems,
                ..Default::default()
            }),
            update: vec![Update {
                path: Some(GnmiPath {
                    elem: rel_elems,
                    ..Default::default()
                }),
                val: Some(TypedValue {
                    value: Some(Value::UintVal(value)),
                }),
                ..Default::default()
            }],
            ..Default::default()
        })),
        ..Default::default()
    }
    .encode_to_vec()
}

fn projection_benchmarks(c: &mut Criterion) {
    let frame = synthetic_frame("port/1", "in-octets", 2, 9_007_199_254_740_993);
    let route = Route::new("rack.a", "reader+1", "device/7").unwrap();
    let Response::Sample(sample) = parse(&frame).unwrap() else {
        panic!("expected synthetic sample")
    };
    let mut out = BytesMut::with_capacity(Route::MAX_BATCH_BYTES);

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
}

criterion_group!(benches, projection_benchmarks);
criterion_main!(benches);
