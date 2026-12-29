use criterion::{Criterion, criterion_group, criterion_main};
use serviceradar_workload_identity::docker::status::ContainerStatus;
use std::hint::black_box;

fn project(c: &mut Criterion) {
    let input = format!(
        r#"{{"Id":"{}","Name":"/example-worker-1","RestartCount":3,
      "Config":{{"Labels":{{"com.docker.compose.project":"example",
                           "com.docker.compose.service":"worker"}}}},
      "State":{{"Status":"running","Health":{{"Status":"healthy","Log":[]}}}}}}"#,
        "a".repeat(64)
    );
    c.bench_function("docker_status/decode_and_project", |b| {
        b.iter(|| {
            let row: ContainerStatus = serde_json::from_str(black_box(&input)).unwrap();
            black_box(row.into_lookup().unwrap())
        })
    });
    let input = r#"{
        "read":"1970-01-01T00:00:42Z",
        "cpu_stats":{"cpu_usage":{"total_usage":3100077,"usage_in_kernelmode":1000}},
        "blkio_stats":{"io_service_bytes_recursive":[
            {"op":"Read","value":16000},{"op":"Write","value":128},
            {"op":"Read","value":64000},{"op":"Total","value":80128}
        ]},
        "memory_stats":{"usage":8192},"pids_stats":{"current":7}
    }"#;
    let id = "a".repeat(64);
    c.bench_function("docker_stats/decode_and_project", |b| {
        b.iter(|| {
            let row: serviceradar_workload_identity::docker::stats::ContainerStats =
                serde_json::from_str(black_box(input)).unwrap();
            black_box(row.readings(&id, 1_000_000_000).unwrap())
        })
    });
}
criterion_group!(benches, project);
criterion_main!(benches);
