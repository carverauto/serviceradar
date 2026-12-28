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

//! Test-only input builder and reusable writer dispatch for the collector handoff.

#[path = "../src/test_collectors.rs"]
pub mod frames;

use serde_json::json;
use serviceradar_telemetry_writer::arena::{ScratchArena, SinkFormat, TableRowSink};
use serviceradar_telemetry_writer::tables::{DatasetId, TableId};
use serviceradar_telemetry_writer::transforms::{
    MessageView, TransformContext, TransformOutcome, TransformOutputs, dispatch_dataset,
};
use snapshot_client::SnapshotRegistry;

pub const INPUTS: [DatasetId; 3] = [
    DatasetId::K8sNodes,
    DatasetId::K8sPublicEndpoints,
    DatasetId::Trivy,
];

pub fn input(dataset: DatasetId, n: usize, port: u16) -> Vec<u8> {
    let mut snap = json!({"cluster_id":"example", "generated_at":"2030-01-01T00:00:00Z"});
    match dataset {
        DatasetId::K8sNodes => {
            snap["nodes"] = (0..n).map(|i| json!({
                "name":format!("node-{i}.example"), "internal_ip":"192.0.2.1", "ready": i%2 == 0
            })).collect::<Vec<_>>().into();
            frames::nodes(&snap)
        }
        DatasetId::K8sPublicEndpoints => {
            snap["endpoints"] = (0..n).map(|i| json!({
                "ip":"192.0.2.20","port":port,"protocol":"TCP","service_name": format!("svc-{i}")
            })).collect::<Vec<_>>().into();
            frames::endpoints(&snap)
        }
        DatasetId::Trivy => frames::fields(&trivy_payload(n)),
        _ => unreachable!(),
    }
}

pub fn trivy_payload(n: usize) -> serde_json::Value {
    json!({
        "event_id":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "api_version":"example.org/v1","uid":"report-01","resource_version":"8",
        "cluster_id": "example", "report_kind": "ConfigAuditReport",
        "name":"synthetic", "namespace":"example",
        "observed_at":"2030-01-01T00:00:00Z",
        "summary":{"highCount": n},
        "report":{"report":{"checks":vec![json!({"severity":"high", "success":false}); n]}}
    })
}

pub struct Writer {
    snapshots: SnapshotRegistry,
    scratch: ScratchArena,
    sinks: Vec<TableRowSink>,
    pub outputs: TransformOutputs,
}

impl Writer {
    pub fn new() -> Self {
        Self {
            snapshots: SnapshotRegistry::new(),
            scratch: ScratchArena::with_defaults(),
            sinks: TableId::ALL
                .iter()
                .map(|&id| TableRowSink::new(id, SinkFormat::CnpgBinaryCopy, 4096, 8))
                .collect(),
            outputs: TransformOutputs::with_capacity(4),
        }
    }

    pub fn rows(&self) -> usize {
        self.sinks.iter().map(TableRowSink::row_count).sum()
    }

    pub fn run(&mut self, dataset: DatasetId, payload: &[u8]) -> TransformOutcome {
        self.scratch.reset_scratch();
        self.sinks.iter_mut().for_each(TableRowSink::clear_reuse);
        self.outputs.clear();
        let subject = match dataset {
            DatasetId::K8sNodes => "inventory.k8s.nodes",
            DatasetId::K8sPublicEndpoints => "inventory.k8s.public_endpoints",
            DatasetId::Trivy => "trivy.report.configaudit",
            _ => unreachable!(),
        };
        let msg = MessageView {
            subject,
            payload,
            nats_msg_id: None,
            stream: if dataset == DatasetId::Trivy {
                "TRIVY"
            } else {
                "INVENTORY"
            },
            stream_seq: 7,
            ingest_identity: "",
            ingest_agent_id: "",
            ingest_partition: "",
            log_schema: None,
            content_type: None,
            otlp_signal: None,
            leaf_source: None,
            late_admission_grant: None,
            edge_transport_provenance: None,
            reply_to: None,
            ruleset_id: None,
            received_at_us: 1_893_456_000_000_000,
        };
        let ctx = TransformContext {
            snapshots: &self.snapshots,
            starrocks_enabled: false,
            msg_idx: 0,
        };
        dispatch_dataset(
            dataset,
            &msg,
            &ctx,
            &mut self.scratch,
            &mut self.sinks,
            &mut self.outputs,
        )
        .unwrap()
    }
}
