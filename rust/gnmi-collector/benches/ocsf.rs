// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use std::hint::black_box;

use criterion::{Criterion, Throughput};
use serviceradar_gnmi_collector::{
    CapabilitiesReport, OnChangeEventKind,
    ocsf::{
        build_capabilities_probe_event, build_lifecycle_gap_event, build_notification_ocsf_event,
    },
};

fn prepared_events(c: &mut Criterion) {
    let mut group = c.benchmark_group("gnmi_ocsf");
    group.throughput(Throughput::Elements(1));
    let mut out = Vec::with_capacity(4096);
    let report = CapabilitiesReport {
        endpoint: "switch.example:9339".into(),
        supported: true,
        has_proto: true,
        openconfig_interfaces_supported: true,
        openconfig_qos: false,
        openconfig_platform_transceiver: true,
        wjh_supported: false,
        supported_encodings: vec!["PROTO".into(), "ASCII".into()],
        supported_models: vec![],
        gnmi_version: "0.10.0".into(),
        latency_ms: 9,
        error_code: None,
        error_detail: None,
    };
    group.bench_function("probe", |b| {
        b.iter(|| {
            out.clear();
            let id = build_capabilities_probe_event(
                &mut out,
                "pool",
                "replica",
                Some("unit"),
                black_box(&report),
            )
            .unwrap();
            black_box((id, out.as_slice()));
        })
    });
    group.bench_function("lifecycle", |b| {
        b.iter(|| {
            out.clear();
            let id = build_lifecycle_gap_event(
                &mut out,
                "pool",
                "replica",
                "unit",
                Some("switch.example:9339"),
                2,
                3,
                2,
                "stream paused",
                "overflow",
                black_box(37),
            )
            .unwrap();
            black_box((id, out.as_slice()));
        })
    });
    let attrs = [
        ("neighbor".into(), "192.0.2.6".into()),
        ("interface".into(), "link/1".into()),
    ];
    group.bench_function("transition", |b| {
        b.iter(|| {
            out.clear();
            let id = build_notification_ocsf_event(
                &mut out,
                "pool",
                "replica",
                "unit",
                Some("dialout://[2001:db8::5]:9339"),
                OnChangeEventKind::BgpSessionState,
                1_800_000_000_002_123_456,
                "ESTABLISHED",
                black_box(&attrs),
            )
            .unwrap();
            black_box((id, out.as_slice()));
        })
    });
    group.finish();
}

fn main() {
    // Bazel invokes the benchmark binary without Cargo's --bench switch.
    // Parsing that empty argument list would run each case just once.
    let mut criterion = if let Some(tmp) = std::env::var_os("TEST_TMPDIR") {
        Criterion::default()
            .output_directory(&std::path::Path::new(&tmp).join("criterion"))
            .warm_up_time(std::time::Duration::from_millis(500))
            .measurement_time(std::time::Duration::from_secs(2))
            .sample_size(30)
    } else {
        Criterion::default().configure_from_args()
    };
    prepared_events(&mut criterion);
    criterion.final_summary();
}
