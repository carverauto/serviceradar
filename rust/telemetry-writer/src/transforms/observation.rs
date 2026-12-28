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

//! State envelopes reuse the frame buffer after the publisher returns it.
//! Each lane retains at most four small snapshots per collector. Oversized
//! deliveries still pass through once and release their capacity on completion.

use super::{MessageView, TransformOutputs};
use serviceradar_telemetry_proto::{StateFamily, StateInput, block_for_key, state_input::Payload};

#[derive(Default, Debug)]
pub(super) struct InventoryPool {
    pub(super) nodes: Vec<StateInput>,
    pub(super) endpoints: Vec<StateInput>,
    pub(super) reports: Vec<StateInput>,
}

impl InventoryPool {
    pub(super) fn recycle(&mut self, input: StateInput) {
        let (pool, fields) = match &input.payload {
            Some(Payload::K8sNodeSnapshotInput(s)) => (
                &mut self.nodes,
                s.snapshot_proto.capacity() + s.cluster_id.capacity(),
            ),
            Some(Payload::K8sPublicEndpointsInput(s)) => (
                &mut self.endpoints,
                s.snapshot_proto.capacity()
                    + s.cluster_id.capacity()
                    + s.source.capacity()
                    + s.ingest_partition.capacity(),
            ),
            Some(Payload::TrivyReportInput(r)) => (
                &mut self.reports,
                r.report_fields.capacity()
                    + [
                        &r.report_key,
                        &r.report_kind,
                        &r.cluster_id,
                        &r.namespace,
                        &r.resource_name,
                        &r.resource_kind,
                        &r.device_uid,
                        &r.content_digest,
                        &r.max_severity,
                        &r.observation_id,
                    ]
                    .into_iter()
                    .map(String::capacity)
                    .sum::<usize>(),
            ),
            _ => return,
        };
        let bytes = fields
            + input.idempotency_key.capacity()
            + input.source_stream.capacity()
            + input.source_subject.capacity();
        if pool.len() < 4 && bytes <= 64 * 1024 {
            pool.push(input);
        }
    }
}

impl TransformOutputs {
    pub(super) fn observation(
        pool: &mut Vec<StateInput>,
        msg: &MessageView<'_>,
        key: &str,
        family: StateFamily,
        payload: impl FnOnce() -> Payload,
    ) -> StateInput {
        let mut input = Self::state_envelope(pool, msg, key, family, payload);
        input.idempotency_key.push_str(key);
        input
    }

    /// Inventory partitions by stable entity. Callers fill in the per-delivery
    /// idempotency key and every field of the recycled payload before enqueueing.
    pub(super) fn state_envelope(
        pool: &mut Vec<StateInput>,
        msg: &MessageView<'_>,
        partition_key: &str,
        family: StateFamily,
        payload: impl FnOnce() -> Payload,
    ) -> StateInput {
        let mut input = pool.pop().unwrap_or_else(|| StateInput {
            contract_version: 1,
            family: family as i32,
            idempotency_key: String::with_capacity(256),
            source_stream: String::with_capacity(32),
            source_subject: String::with_capacity(64),
            payload: Some(payload()),
            ..Default::default()
        });
        input.idempotency_key.clear();
        input.block = u32::from(block_for_key(partition_key));
        msg.stream.clone_into(&mut input.source_stream);
        msg.subject.clone_into(&mut input.source_subject);
        input.source_sequence = msg.stream_seq;
        input.received_at_ns = msg.received_at_us.saturating_mul(1_000);
        input
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn snapshot(capacity: usize) -> StateInput {
        StateInput {
            payload: Some(Payload::K8sNodeSnapshotInput(
                serviceradar_telemetry_proto::K8sNodeSnapshotInput {
                    snapshot_proto: Vec::with_capacity(capacity),
                    ..Default::default()
                },
            )),
            ..Default::default()
        }
    }

    #[test]
    fn limit_retained_capacity_including_envelope_and_spare_bytes() {
        let mut pool = InventoryPool::default();
        let mut input = snapshot(64 * 1024);
        input.source_subject.push_str("inventory.k8s.nodes");
        pool.recycle(input);
        pool.recycle(snapshot(1024 * 1024));
        assert!(pool.nodes.is_empty());
        for _ in 0..32 {
            pool.recycle(snapshot(4096));
        }
        assert_eq!(pool.nodes.len(), 4);
        assert!(pool.endpoints.is_empty() && pool.reports.is_empty());
    }
}
