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

use super::*;

#[test]
fn disabled_observations_count_rows_without_writes() {
    let mut out = TransformOutputs::default();
    let (result, sinks) = run_with_store(
        transform_attribution_observations,
        "flows.attribution.observations",
        br#"{"rows":[{}, {}, {}]}"#,
        &mut out,
        false,
    );
    assert_eq!(result, TransformOutcome::AckUnstored);
    assert_eq!(out.unstored_records, 3);
    assert!(sinks.iter().all(TableRowSink::is_empty));
}

#[test]
fn attribution_update_without_device_uid_preserves_traffic() {
    let payload =
        br#"{"id":"019c1650-2400-7000-8000-000000000001","time":"2026-02-01T00:00:00Z","attribution_version":3,"pid":42}"#;
    let (res, mut sinks) = run(
        transform_attribution_updates,
        "events.flow.attribution",
        payload,
    );
    assert_eq!(res, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::FlowAttributionUpdate);
    assert_eq!(row["pid"], 42);
    assert!(row.get("device_uid").is_none());
}

#[test]
fn attribution_update_with_full_row_keeps_version_and_wide_uid() {
    let payload = br#"{"id":"019c1650-2400-7000-8000-000000000002","time":"2026-02-01T00:00:00Z","device_uid":"sr:dev-01","attribution_version":5000000000,"uid":3000000000,"partition":"default","workload_identity":{"kind":"pod"}}"#;
    let (res, mut sinks) = run(
        transform_attribution_updates,
        "events.flow.attribution",
        payload,
    );
    assert_eq!(res, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::FlowAttributionUpdate);
    assert_eq!(row["attribution_version"], 5_000_000_000i64);
    assert_eq!(row["uid"], 3_000_000_000i64);
    assert_eq!(row["event_type"], ATTRIBUTED_EVENT_TYPE);
    assert!(row.get("device_uid").is_none());
}

#[test]
fn attribution_update_with_scalar_document_is_dead_lettered() {
    let payload = br#"{"id":"019c1650-2400-7000-8000-000000000003","time":"2026-02-01T00:00:00Z","device_uid":"sr:dev-01","attribution_version":1,"workload_identity":7}"#;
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
