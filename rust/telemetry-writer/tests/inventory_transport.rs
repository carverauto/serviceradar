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

//! Test the bytes handed to Core through the actual dataset dispatch boundary.
#[path = "../fixtures/inventory.rs"]
mod inventory;

use hegel::{TestCase, generators as gs};
use inventory::{INPUTS, Writer, input};
use serviceradar_telemetry_proto::state_input::Payload;
use serviceradar_telemetry_writer::tables::DatasetId;
use serviceradar_telemetry_writer::transforms::TransformOutcome;

#[hegel::test]
fn collector_frames_retain_membership_and_values(tc: TestCase) {
    let n = tc.draw(gs::integers::<usize>().max_value(48));
    let port = tc.draw(gs::integers::<u16>().min_value(1));
    let mut writer = Writer::new();
    for dataset in INPUTS {
        let mut bytes = input(dataset, n, port);
        assert_eq!(writer.run(dataset, &bytes), TransformOutcome::Stored);
        let states = &writer.outputs.state_inputs;
        assert_eq!(
            states.len(),
            if dataset == DatasetId::Trivy { 2 } else { 1 }
        );
        let payload = states.last().unwrap().payload.as_ref().unwrap();
        let (frame, count) = match (dataset, payload) {
            (DatasetId::K8sNodes, Payload::K8sNodeSnapshotInput(s)) => {
                (&s.snapshot_proto, s.node_count)
            }
            (DatasetId::K8sPublicEndpoints, Payload::K8sPublicEndpointsInput(s)) => {
                assert_eq!(s.source, "direct");
                assert!(s.ingest_partition.is_empty());
                (&s.snapshot_proto, s.endpoint_count)
            }
            (DatasetId::Trivy, Payload::TrivyReportInput(r)) => {
                assert_eq!(r.severity_id, if n == 0 { 1 } else { 4 });
                (&r.report_fields, r.finding_count)
            }
            _ => panic!("wrong state family for {dataset:?}"),
        };
        assert_eq!(count as usize, n);
        assert_eq!(frame, &bytes);
        let expected_reason = if dataset == DatasetId::Trivy {
            "invalid_report_fields"
        } else {
            "invalid_k8s_snapshot"
        };
        if dataset != DatasetId::Trivy {
            let empty = input(dataset, 0, port);
            let header_only = &empty[..empty.len() - 2];
            assert!(matches!(
                writer.run(dataset, header_only),
                TransformOutcome::DeadLetter { ref reason, .. } if reason == expected_reason
            ));
            assert!(writer.outputs.state_inputs.is_empty());
            if n > 0 {
                let without_count = &bytes[..bytes.len() - 2];
                assert!(matches!(
                    writer.run(dataset, without_count),
                    TransformOutcome::DeadLetter { ref reason, .. } if reason == expected_reason
                ));
                assert!(writer.outputs.state_inputs.is_empty());
            }
        }
        bytes.pop();
        assert!(matches!(
            writer.run(dataset, &bytes),
            TransformOutcome::DeadLetter { ref reason, .. } if reason == expected_reason
        ));
        assert!(writer.outputs.state_inputs.is_empty());
    }
}

#[test]
fn a_complete_key_boundary_cannot_truncate_a_trivy_report() {
    let mut writer = Writer::new();
    let good = inventory::trivy_payload(2);
    let complete = input(DatasetId::Trivy, 2, 443);
    assert_eq!(
        writer.run(DatasetId::Trivy, &complete),
        TransformOutcome::Stored
    );
    let mut cut = good.clone();
    cut.as_object_mut()
        .unwrap()
        .retain(|key, _| key.as_str() <= "report_kind");
    let truncated = inventory::frames::fields(&cut);
    assert!(complete.starts_with(&truncated) && complete.len() > truncated.len());
    let mut invalid = vec![truncated];
    for field in [
        "event_id",
        "cluster_id",
        "name",
        "uid",
        "resource_version",
        "observed_at",
        "report_kind",
    ] {
        let mut missing = good.clone();
        missing.as_object_mut().unwrap().remove(field).unwrap();
        invalid.push(inventory::frames::fields(&missing));
        for bad in [serde_json::json!("  "), serde_json::json!(true)] {
            let mut wrong = good.clone();
            wrong[field] = bad;
            invalid.push(inventory::frames::fields(&wrong));
        }
    }
    let mut bad_time = good;
    bad_time["observed_at"] = "not-a-time".into();
    invalid.push(inventory::frames::fields(&bad_time));
    for bytes in invalid {
        assert!(matches!(writer.run(DatasetId::Trivy,&bytes),
            TransformOutcome::DeadLetter { ref reason, .. } if reason=="invalid_report_fields"
        ));
        assert!(writer.outputs.state_inputs.is_empty());
        assert_eq!(writer.rows(), 0);
    }
    assert_eq!(
        writer.run(DatasetId::Trivy, &complete),
        TransformOutcome::Stored
    );
}

#[test]
fn warmed_dispatch_reuses_all_state_buffers() {
    for dataset in INPUTS {
        let mut writer = Writer::new();
        let samples = [1, 64, 512].map(|n| {
            let bytes = input(dataset, n, 443);
            // The first clear returns catalog entries to the reusable pool.
            for _ in 0..2 {
                assert_eq!(writer.run(dataset, &bytes), TransformOutcome::Stored);
            }
            let count = allocations_of(|| {
                for _ in 0..100 {
                    assert_eq!(writer.run(dataset, &bytes), TransformOutcome::Stored);
                }
            });
            eprintln!("{dataset:?} rows={n} allocations/100={count}");
            count
        });
        assert_eq!(samples, [0; 3], "{dataset:?}");
    }
}

#[test]
fn recycled_inputs_replace_every_field_including_optional_values() {
    let mut writer = Writer::new();
    for dataset in INPUTS {
        // A large report carries a promotion digest, an empty one does not.
        for n in [64, 0, 1, 0] {
            let bytes = input(dataset, n, 65_535);
            assert_eq!(writer.run(dataset, &bytes), TransformOutcome::Stored);
            let mut fresh = Writer::new();
            assert_eq!(fresh.run(dataset, &bytes), TransformOutcome::Stored);
            assert_eq!(writer.outputs.state_inputs, fresh.outputs.state_inputs);
        }
    }
}

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

thread_local! {
    static ALLOCATIONS: Cell<usize> = const { Cell::new(0) };
}

struct Counting;

// SAFETY: every call is passed on unchanged to the system allocator. The counter is a
// constant-initialised thread local without a destructor, so it does not allocate.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        ALLOCATIONS.set(ALLOCATIONS.get() + 1);
        // SAFETY: the caller keeps the contract of `alloc`.
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, block: *mut u8, layout: Layout) {
        // SAFETY: the block came from `alloc`, which returns blocks of the system allocator.
        unsafe { System.dealloc(block, layout) }
    }
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

/// How often `work` allocates or grows a block on this thread.
pub fn allocations_of(work: impl FnOnce()) -> usize {
    let before = ALLOCATIONS.get();
    work();
    ALLOCATIONS.get() - before
}
