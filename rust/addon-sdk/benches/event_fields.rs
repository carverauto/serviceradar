// Licensed under the Apache License, Version 2.0

//! Exercise the actual owned add-on record path. Keep construction and
//! cloning of the synthetic input outside the timed loop.

use addon_sdk::ocsf_event_record;
use criterion::{BatchSize, BenchmarkId, Criterion, Throughput, criterion_group, criterion_main};
use serde_json::json;
use std::hint::black_box;

fn event_fields(c: &mut Criterion) {
    let mut group = c.benchmark_group("ocsf_protobuf");
    for count in [0_usize, 4, 64] {
        let fields = json!({
            "class_uid": 4003, "type_uid": 400301, "category_uid": 4,
            "activity_id": 1, "time": 1_750_000_000_000_000_001_i64,
            "query": {"hostname": "host.example.org", "type": "A"},
            "answers": (0..count).map(|n| json!({"rdata": format!("192.0.2.{}", n + 1), "ttl": 300})).collect::<Vec<_>>(),
            "unmapped": {"cached": false, "latency": 0.125, "policy": null}
        });
        let fields = fields.as_object().unwrap();
        let encode = |record| ocsf_event_record("synthetic", 1, 2, record);
        let size = encode(fields.clone()).payload.len();
        group.throughput(Throughput::Bytes(size as u64));
        group.bench_function(BenchmarkId::new("answers", count), |b| {
            b.iter_batched(
                || fields.clone(),
                |record| encode(black_box(record)),
                BatchSize::SmallInput,
            );
        });
    }
    group.finish();
}

criterion_group!(benches, event_fields);
criterion_main!(benches);
