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

//! Table metadata contract checks against the CNPG platform schema and the
//! StarRocks DDL migrations.

use super::{DatasetId, TableId};

// ---------------------------------------------------------------------------
// Table & Dataset metadata contract checks
// ---------------------------------------------------------------------------

#[test]
fn table_names_and_cnpg_specs_match_schema_contract() {
    assert_eq!(TableId::ALL.len(), TableId::COUNT);
    assert_eq!(TableId::Events.starrocks_table_name(), "events");
    assert_eq!(TableId::Events.cnpg_table_name(), Some("ocsf_events"));
    assert!(TableId::OcsfNetworkActivity.is_starrocks_only());
    assert!(TableId::ExposureFacts.is_starrocks_only());
    assert!(TableId::HorizonOutages.is_starrocks_only());

    for table in TableId::ALL {
        assert!(!table.starrocks_columns().is_empty());
        if let Some(spec) = table.cnpg_copy_spec() {
            assert!(spec.validate().is_ok());
            let mut remaining = table.starrocks_columns().iter();
            for col in &spec.columns {
                assert!(
                    remaining.any(|c| *c == col.name),
                    "{}.{} must be an in-order StarRocks column",
                    spec.table,
                    col.name
                );
            }
        } else {
            assert!(table.is_starrocks_only());
        }
    }

    for (table, mut expected) in cnpg_baseline_columns() {
        let spec = table.cnpg_copy_spec().unwrap();
        let mut actual: Vec<&str> = spec.columns.iter().map(|c| c.name.as_str()).collect();
        actual.sort_unstable();
        expected.sort_unstable();
        assert_eq!(
            actual, expected,
            "{table:?} CNPG columns differ from the platform schema"
        );
    }

    assert!(DatasetId::Logs.is_alert_feeding());
    assert!(DatasetId::Events.is_alert_feeding());
    assert!(!DatasetId::OtelTraces.is_alert_feeding());
    assert!(DatasetId::Flows.is_starrocks_only());
    assert!(!DatasetId::Logs.is_starrocks_only());
}

fn cnpg_baseline_columns() -> Vec<(TableId, Vec<&'static str>)> {
    vec![
        (
            TableId::Events,
            vec![
                "id",
                "time",
                "class_uid",
                "category_uid",
                "type_uid",
                "activity_id",
                "activity_name",
                "severity_id",
                "severity",
                "message",
                "status_id",
                "status",
                "status_code",
                "status_detail",
                "metadata",
                "observables",
                "trace_id",
                "span_id",
                "actor",
                "device",
                "src_endpoint",
                "dst_endpoint",
                "log_name",
                "log_provider",
                "log_level",
                "log_version",
                "unmapped",
                "raw_data",
                "created_at",
            ],
        ),
        (
            TableId::OtelMetrics,
            vec![
                "timestamp",
                "trace_id",
                "span_id",
                "service_name",
                "span_name",
                "span_kind",
                "duration_ms",
                "duration_seconds",
                "metric_type",
                "http_method",
                "http_route",
                "http_status_code",
                "grpc_service",
                "grpc_method",
                "grpc_status_code",
                "is_slow",
                "component",
                "level",
                "unit",
                "created_at",
                "ingest_identity",
                "ingest_agent_id",
                "ingest_partition",
            ],
        ),
        (
            TableId::OtelMetricPoints,
            vec![
                "timestamp",
                "metric_name",
                "metric_type",
                "unit",
                "temporality",
                "is_monotonic",
                "service_name",
                "attributes",
                "attributes_hash",
                "value",
                "count",
                "sum",
                "bucket_counts",
                "explicit_bounds",
                "created_at",
                "start_time_unix_nano",
                "scope_name",
                "service_instance_id",
                "ingest_identity",
                "ingest_agent_id",
                "ingest_partition",
            ],
        ),
    ]
}

#[test]
fn exposure_starrocks_columns_match_ddl_migrations() {
    let facts = TableId::ExposureFacts.starrocks_columns();
    assert_eq!(facts.len(), 19);
    assert_eq!(facts[17], "device_lifecycle_seq");
    assert_eq!(facts[18], "payload_compacted");
    assert_eq!(
        TableId::ExposureCveDim.starrocks_columns(),
        &[
            "cve_ord",
            "cve_id",
            "epss_score",
            "updated_at",
            "transition_seq"
        ]
    );
    let pkg = TableId::ExposurePackageDim.starrocks_columns();
    assert_eq!(pkg.len(), 7);
    assert_eq!(pkg[6], "transition_seq");
}
