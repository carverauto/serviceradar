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

//! Exclude fixture construction and measure through the state-queue handoff.
#[path = "../fixtures/inventory.rs"]
mod inventory;

use criterion::{BenchmarkId, Criterion, Throughput, criterion_group, criterion_main};
use inventory::{INPUTS, Writer, input};
use serviceradar_telemetry_writer::tables::DatasetId;
use serviceradar_telemetry_writer::transforms::TransformOutcome;
use std::hint::black_box;

fn inventory_bench(c: &mut Criterion) {
    for dataset in INPUTS {
        let mut group = c.benchmark_group(format!("inventory/{dataset:?}"));
        for n in [1, 64, 512] {
            let frame = input(dataset, n, 443);
            let mut writer = Writer::new();
            assert_eq!(writer.run(dataset, &frame), TransformOutcome::Stored);
            assert_eq!(writer.rows(), usize::from(dataset == DatasetId::Trivy));
            group.throughput(Throughput::Elements(n as u64));
            group.bench_with_input(BenchmarkId::from_parameter(n), &frame, |b, bytes| {
                b.iter(|| black_box(writer.run(dataset, black_box(bytes))));
            });
        }
        group.finish();
    }
}

criterion_group!(benches, inventory_bench);
criterion_main!(benches);

#[test]
fn smoke() {
    let mut writer = Writer::new();
    for dataset in INPUTS {
        let frame = input(dataset, 512, 443);
        assert_eq!(writer.run(dataset, &frame), TransformOutcome::Stored);
        assert!(!writer.outputs.state_inputs.is_empty());
    }
}
