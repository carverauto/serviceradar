use correlation_engine::subscriber::decode_prediction;
use criterion::{Criterion, criterion_group, criterion_main};
use std::hint::black_box;

fn prediction(c: &mut Criterion) {
    let value = serde_json::json!({
        "signal_type": "prediction", "event_type":"anomaly", "status":"open",
        "finding_info":{"uid":"example-finding","title":"example anomaly"},
        "device_uid":"device-example", "verdict_source":"edge-spike",
        "source_identity":{"series_key":"example-series","metric_class":"cpu"},
        "anomaly":{"observed_at_unix_nano":1_800_000_000_000_999_999_i64},
    });
    let bytes = addon_sdk::ocsf::encode(value.as_object().unwrap().clone());
    c.bench_function("correlation/edge_prediction", |b| {
        b.iter(|| {
            decode_prediction(
                "signals.analytics.predictions.v1.b007.edge.example",
                black_box(&bytes),
            )
            .unwrap()
            .unwrap()
        })
    });
}

criterion_group!(benches, prediction);
criterion_main!(benches);
