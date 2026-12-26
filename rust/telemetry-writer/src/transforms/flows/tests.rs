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

use serde_json::Value;
use snapshot_client::SnapshotRegistry;

use super::*;
use crate::arena::SinkFormat;
use crate::tables::TableId;
use crate::transforms::events::sink_for;

fn make_sinks() -> Vec<TableRowSink> {
    TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksNdJson, 4096, 16))
        .collect()
}

type Transform = fn(
    &MessageView<'_>,
    &TransformContext<'_>,
    &mut ScratchArena,
    &mut [TableRowSink],
    &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError>;

fn run(
    transform: Transform,
    subject: &str,
    payload: &[u8],
) -> (TransformOutcome, Vec<TableRowSink>) {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let msg = MessageView {
        subject,
        payload,
        nats_msg_id: None,
        stream: "FLOWS",
        stream_seq: 1,
        ingest_identity: "core",
        ingest_agent_id: "",
        ingest_partition: "default",
        log_schema: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        received_at_us: 1_750_000_000_000_000,
    };
    let mut sinks = make_sinks();
    let res = transform(
        &msg,
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    (res, sinks)
}

fn only_row(sinks: &mut [TableRowSink], table: TableId) -> Value {
    serde_json::from_slice(sink_for(sinks, table).unwrap().bytes()).unwrap()
}

fn reason(res: &TransformOutcome) -> &str {
    match res {
        TransformOutcome::DeadLetter { reason, .. } => reason,
        other => panic!("expected DeadLetter, got {other:?}"),
    }
}

#[test]
fn json_flow_id_matches_elixir_observation_hash() {
    let payload = br#"{"timestamp":1750000000,"src_addr":"192.0.2.10","src_port":443,"dst_addr":"198.51.100.20","dst_port":51000,"protocol":6,"bytes":1000,"packets":10}"#;
    let (res, mut sinks) = run(transform_flows, "flows.raw.netflow", payload);
    assert_eq!(res, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
    assert_eq!(row["id"], "obs-29eb618863679c99957091c8dcec42d1");
    assert_eq!(row["src_endpoint_port"], 443);
    assert_eq!(row["dst_endpoint_port"], 51000);
    assert_eq!(row["bytes_total"], 1000);
}

#[test]
fn json_flow_counter_beyond_bigint_is_dead_lettered() {
    let payload = br#"{"timestamp":1750000000,"src_addr":"192.0.2.10","dst_addr":"198.51.100.20","protocol":17,"bytes":18446744073709551615,"packets":1}"#;
    let (res, mut sinks) = run(transform_flows, "flows.raw.netflow", payload);
    assert_eq!(reason(&res), "flow_field_out_of_range");
    assert_eq!(
        sink_for(&mut sinks, TableId::OcsfNetworkActivity)
            .unwrap()
            .row_count(),
        0
    );
}

#[test]
fn attribution_update_without_device_uid_is_dead_lettered() {
    let payload =
        br#"{"id":"obs-0001","time":"2026-02-01T00:00:00Z","attribution_version":3,"pid":42}"#;
    let (res, mut sinks) = run(
        transform_attribution_updates,
        "events.flow.attribution",
        payload,
    );
    assert_eq!(reason(&res), "flow_attribution_update_requires_full_row");
    assert_eq!(
        sink_for(&mut sinks, TableId::OcsfNetworkActivity)
            .unwrap()
            .row_count(),
        0
    );
}

#[test]
fn attribution_update_with_full_row_keeps_version_and_wide_uid() {
    let payload = br#"{"id":"obs-0002","time":"2026-02-01T00:00:00Z","device_uid":"sr:dev-01","attribution_version":5000000000,"uid":3000000000,"partition":"default","workload_identity":{"kind":"pod"}}"#;
    let (res, mut sinks) = run(
        transform_attribution_updates,
        "events.flow.attribution",
        payload,
    );
    assert_eq!(res, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
    assert_eq!(row["attribution_version"], 5_000_000_000i64);
    assert_eq!(row["uid"], 3_000_000_000i64);
    assert_eq!(row["event_type"], ATTRIBUTED_EVENT_TYPE);
    assert_eq!(row["device_uid"], "sr:dev-01");
}

#[test]
fn attribution_update_with_scalar_document_is_dead_lettered() {
    let payload = br#"{"id":"obs-0003","time":"2026-02-01T00:00:00Z","device_uid":"sr:dev-01","attribution_version":1,"workload_identity":7}"#;
    let (res, _) = run(
        transform_attribution_updates,
        "events.flow.attribution",
        payload,
    );
    assert_eq!(reason(&res), "invalid_flow_attribution_update");
}

#[test]
fn attribution_observations_reject_scalar_documents_and_missing_rows() {
    let payload = br#"{"rows":[{"observed_at":"2026-02-01T00:00:00Z","partition":"default","proto":6,"local_ip":"192.0.2.10","local_port":443,"remote_ip":"198.51.100.20","remote_port":51000,"attribution_key":"k","workload_identity":"pod"}]}"#;
    let (res, mut sinks) = run(
        transform_attribution_observations,
        "flows.attribution.observations",
        payload,
    );
    assert_eq!(reason(&res), "invalid_flow_attribution_observation");
    assert_eq!(
        sink_for(&mut sinks, TableId::FlowProcessAttributionObservations)
            .unwrap()
            .row_count(),
        0
    );
    let (res, _) = run(
        transform_attribution_observations,
        "flows.attribution.observations",
        b"[]",
    );
    assert_eq!(reason(&res), "invalid_flow_attribution_observations");
}
