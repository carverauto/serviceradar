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
}
criterion_group!(benches, project);
criterion_main!(benches);
