// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Gate W1: Criterion transform floor benchmarks (records/core-second and ns/record).
//!
//! Budget floors (single core, release build):
//! - `logs_otlp_normalized`:  <= 5 µs/record  (>= 200,000 records/core-s)
//! - `snmp_traps_zstd_otlp`:  <= 5 µs/record  (>= 200,000 records/core-s)
//! - `metrics_batch_100pts`:  <= 1 µs/point   (>= 1,000,000 points/core-s)
//! - `otel_traces_proto`:     <= 5 µs/span    (>= 200,000 spans/core-s)
//! - `flows_netflow_proto`:   <= 2 µs/flow    (>= 500,000 flows/core-s)
//! - `pdns_ocsf_protobuf`:      <= 5 µs/event   (>= 200,000 events/core-s)
//!
//! All fixtures are strictly synthetic (RFC 5737 IPs, RFC 7042 MACs,
//! `example.com` / `host01.example.com`, synthetic UUIDs).

#[path = "../../fixtures/bmp.rs"]
mod bmp_fixture;
#[path = "../../fixtures/gnmi.rs"]
mod gnmi_fixture;
mod payloads;
#[allow(dead_code)]
#[path = "../../../telemetry-proto/schemas/update_capnp.rs"]
mod update_capnp;

use std::hint::black_box;

use criterion::{Criterion, Throughput, criterion_group, criterion_main};
use serviceradar_telemetry_writer::arena::{ScratchArena, TableRowSink};
use serviceradar_telemetry_writer::tables::DatasetId;
use serviceradar_telemetry_writer::transforms::{
    MessageView, TransformContext, TransformOutputs, dispatch_dataset,
};
use snapshot_client::SnapshotRegistry;

use payloads::{
    SYNTHETIC_TS_MICROS, build_flow_message_payload, build_metric_batch_payload,
    build_otel_trace_payload, build_otlp_logs_payload, build_pdns_ocsf_protobuf, build_snapshots,
    prealloc_sinks,
};

/// Documented Gate W1 latency ceilings per element (nanoseconds).
const BUDGET_NS_PER_ELEMENT: &[(&str, u64)] = &[
    ("logs_otlp_normalized", 5_000),
    ("snmp_traps_zstd_otlp", 5_000),
    ("metrics_batch_100pts", 1_000),
    ("otel_traces_proto", 5_000),
    ("flows_netflow_proto", 2_000),
    ("pdns_ocsf_protobuf", 5_000),
];

#[allow(clippy::too_many_arguments)]
fn bench_case(
    c: &mut Option<&mut Criterion>,
    name: &str,
    elements: u64,
    dataset: DatasetId,
    subject: &str,
    stream: &str,
    log_schema: Option<&str>,
    payload: &[u8],
    snapshots: &SnapshotRegistry,
) {
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = prealloc_sinks();
    let mut outputs = TransformOutputs::with_capacity(256);
    let msg = MessageView {
        subject,
        payload,
        nats_msg_id: Some("00000000-0000-4000-8000-000000000001"),
        stream,
        stream_seq: 1,
        ingest_identity: "agent-example-01",
        ingest_agent_id: "agent-example-01",
        ingest_partition: "default",
        log_schema,
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us: SYNTHETIC_TS_MICROS,
    };
    let ctx = TransformContext {
        snapshots,
        starrocks_enabled: true,
        msg_idx: 1,
    };

    // Guard against vacuous benchmarks: prove warmup produces exact expected rows.
    let warm = dispatch_dataset(dataset, &msg, &ctx, &mut arena, &mut sinks, &mut outputs)
        .expect("warmup transform must succeed");
    assert_eq!(
        warm,
        serviceradar_telemetry_writer::transforms::TransformOutcome::Stored,
        "bench '{name}' must store rows"
    );
    // Each BMP update emits both a routing row and an OCSF event.
    // Count throughput per source update.
    let expected_rows = if dataset == DatasetId::AnalyticsSignals {
        2 * elements
    } else {
        elements
    };
    let produced: usize = sinks.iter().map(TableRowSink::row_count).sum();
    assert_eq!(
        produced as u64, expected_rows,
        "bench '{name}' produced {produced} rows instead of {expected_rows}"
    );
    for sink in &mut sinks {
        if !sink.is_empty() {
            sink.clear_reuse();
        }
    }
    serviceradar_telemetry_writer::transforms::commit_seen_keys(&outputs.pending_seen_keys);
    outputs.clear();
    arena.reset_scratch();

    let mut run = || {
        let outcome = dispatch_dataset(
            black_box(dataset),
            black_box(&msg),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut outputs,
        )
        .unwrap();
        black_box(outcome);
        for sink in &mut sinks {
            if !sink.is_empty() {
                sink.clear_reuse();
            }
        }
        outputs.clear();
        arena.reset_scratch();
    };
    if let Some(c) = c {
        let mut group = c.benchmark_group("transform_floor");
        group.throughput(Throughput::Elements(elements));
        group.bench_function(name, |b| b.iter(&mut run));
        group.finish();
    } else {
        let budget = BUDGET_NS_PER_ELEMENT
            .iter()
            .find(|(case, _)| *case == name)
            .unwrap()
            .1;
        let limit = budget * if cfg!(debug_assertions) { 32 } else { 1 };
        let iterations = 2000 / elements;
        let mut samples = [0; 5];
        for sample in &mut samples {
            let start = core_time_ns();
            for _ in 0..iterations {
                run();
            }
            *sample = (core_time_ns() - start) / (iterations * elements);
        }
        samples.sort_unstable();
        eprintln!(
            "{name}: median={} ns/row (limit={limit}, samples={samples:?})",
            samples[2]
        );
        assert!(
            samples[2] <= limit,
            "{name}: {} ns/row exceeds {limit} ns/row",
            samples[2]
        );
    }
}

#[cfg(unix)]
fn core_time_ns() -> u64 {
    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    assert_eq!(
        unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut ts) },
        0
    );
    ts.tv_sec as u64 * 1_000_000_000 + ts.tv_nsec as u64
}

#[cfg(not(unix))]
fn core_time_ns() -> u64 {
    static START: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    START
        .get_or_init(std::time::Instant::now)
        .elapsed()
        .as_nanos() as u64
}

#[test]
fn transform_floor_gate() {
    run_cases(&mut None);
}

fn transform_floor_benches(c: &mut Criterion) {
    run_cases(&mut Some(c));
}

fn bmp_case(c: &mut Option<&mut Criterion>, snapshots: &SnapshotRegistry) {
    bench_case(
        c,
        "bmp_arancini_update",
        1,
        DatasetId::AnalyticsSignals,
        "arancini.updates.router.64496.ipv4",
        "EVENTS",
        None,
        &bmp_fixture::route(true),
        snapshots,
    );
}

// Bazel selects one ignored test per benchmark. Keep the shorter sampling
// window and sandbox output directory local to those tests, leaving Cargo's
// full Criterion group at its defaults.
macro_rules! bazel_transform_bench {
    ($name:ident, $cases:ident, $target:literal) => {
        #[test]
        #[ignore = $target]
        fn $name() {
            use std::time::Duration;
            let mut criterion = Criterion::default()
                .warm_up_time(Duration::from_millis(500))
                .measurement_time(Duration::from_secs(2))
                .sample_size(30);
            if let Ok(tmp) = std::env::var("TEST_TMPDIR") {
                criterion =
                    criterion.output_directory(&std::path::Path::new(&tmp).join("criterion"));
            }
            $cases(&mut Some(&mut criterion), &build_snapshots());
        }
    };
}

bazel_transform_bench!(
    bench_bmp_transform,
    bmp_case,
    "run with //rust/telemetry-writer:bmp_transform_bench"
);
bazel_transform_bench!(
    bench_pdns_transform,
    pdns_cases,
    "run with //rust/telemetry-writer:pdns_transform_bench"
);

bazel_transform_bench!(
    bench_gnmi_transform,
    gnmi_case,
    "run with //rust/telemetry-writer:gnmi_transform_bench"
);

fn gnmi_case(c: &mut Option<&mut Criterion>, snapshots: &SnapshotRegistry) {
    let mut event = gnmi_fixture::event(4001, 4, 4, "gnmi-collector");
    let bytes = addon_sdk::ocsf::encode(std::mem::take(event.as_object_mut().unwrap()));
    bench_case(
        c,
        "gnmi_ocsf_protobuf",
        1,
        DatasetId::Events,
        gnmi_fixture::SUBJECT,
        "EVENTS",
        None,
        &bytes,
        snapshots,
    );
}

fn run_cases(c: &mut Option<&mut Criterion>) {
    let snapshots = build_snapshots();

    const LOG_BATCH: u64 = 32;
    let logs_payload = build_otlp_logs_payload(
        "syslog.example.com",
        "accepted connection from 192.0.2.10",
        "192.0.2.10",
        LOG_BATCH,
    );
    let trap_raw = build_otlp_logs_payload(
        "snmptrapd.example.com",
        "linkDown interface eth0 on host01.example.com",
        "198.51.100.20",
        LOG_BATCH,
    );
    let trap_zstd = zstd::encode_all(trap_raw.as_slice(), 3).expect("zstd compress trap");
    let metrics_payload = build_metric_batch_payload(100);
    let traces_payload = build_otel_trace_payload();
    let flows_payload = build_flow_message_payload();

    if c.is_some() {
        bmp_case(c, &snapshots);
        gnmi_case(c, &snapshots);
    }

    bench_case(
        c,
        "logs_otlp_normalized",
        LOG_BATCH,
        DatasetId::Logs,
        "logs.normalized.syslog",
        "LOGS",
        Some("otlp-normalized-v1"),
        &logs_payload,
        &snapshots,
    );
    bench_case(
        c,
        "snmp_traps_zstd_otlp",
        LOG_BATCH,
        DatasetId::SnmpTraps,
        "traps.snmp.v1.default.b001",
        "SNMP_TRAPS",
        Some("otlp-normalized-v1"),
        &trap_zstd,
        &snapshots,
    );
    bench_case(
        c,
        "metrics_batch_100pts",
        100,
        DatasetId::Metrics,
        "metrics.sysmon",
        "METRICS",
        None,
        &metrics_payload,
        &snapshots,
    );
    bench_case(
        c,
        "otel_traces_proto",
        1,
        DatasetId::OtelTraces,
        "otel.traces.raw",
        "OTEL_TRACES",
        None,
        &traces_payload,
        &snapshots,
    );
    bench_case(
        c,
        "flows_netflow_proto",
        1,
        DatasetId::Flows,
        "flows.raw.netflow",
        "FLOWS",
        None,
        &flows_payload,
        &snapshots,
    );
    pdns_cases(c, &snapshots);
}

fn pdns_cases(c: &mut Option<&mut Criterion>, snapshots: &SnapshotRegistry) {
    bench_case(
        c,
        "pdns_ocsf_protobuf",
        1,
        DatasetId::PowerDns,
        "pdns.ocsf",
        "EVENTS",
        None,
        &build_pdns_ocsf_protobuf(),
        snapshots,
    );
    if c.is_some() {
        bench_case(
            c,
            "pdns_ocsf_nested",
            1,
            DatasetId::PowerDns,
            "pdns.ocsf",
            "EVENTS",
            None,
            &payloads::build_pdns_nested(),
            snapshots,
        );
    }
}

criterion_group!(benches, transform_floor_benches);
criterion_main!(benches);
