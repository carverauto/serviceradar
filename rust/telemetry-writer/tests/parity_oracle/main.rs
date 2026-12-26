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

//! Gate W2: Behavior parity oracle across all 10 transform families.
//!
//! Loads synthetic fixtures from `fixtures/oracle/manifest.json` and verifies:
//! - Independent golden RFC 9562 UUIDv7, SHA-256 `key_id`, RFC 1321 MD5
//!   `otlp_attributes_hash_v2`, and promotion-alert UUIDv7 fire keys.
//! - Per-table delimited StarRocks CSV (`\x1e` / `\x1f`) column counts and
//!   exact column values, plus CNPG binary `COPY` tuple framing.
//! - Concrete `StateInput` payload variant matching, D10 no-redaction checks,
//!   StarRocks-only `AckUnstored` gating, OTel zero-trace-id rejection, and
//!   EdgeRecord refusal/recovery.

mod encoders;
mod runner;

use serviceradar_telemetry_proto::state_input::Payload as StatePayload;
use serviceradar_telemetry_proto::{fire_key_uuidv7, fire_key_uuidv7_for_event};
use serviceradar_telemetry_writer::arena::{ScratchArena, SinkFormat, TableRowSink};
use serviceradar_telemetry_writer::tables::TableId;
use serviceradar_telemetry_writer::transforms::ids::{
    deterministic_uuid_v7, length_prefixed_key_id, otel_span_id_hex, otel_trace_id_hex,
    otlp_attributes_hash_v2, timestamp_ms_from_micros,
};
use serviceradar_telemetry_writer::transforms::{
    TransformContext, TransformOutcome, TransformOutputs, dispatch_dataset,
};

use encoders::encode_payload;
use runner::{
    OracleCase, SYNTHETIC_TS_MICROS, build_msg, build_oracle_snapshots, load_manifest,
    parse_csv_rows, parse_dataset, parse_pgcopy_tuples, parse_table, state_payload_token,
};

#[test]
fn oracle_manifest_covers_all_10_families_and_deterministic_ids() {
    let manifest = load_manifest();
    let required_families = [
        "logs",
        "metrics",
        "otel_metrics",
        "otel_traces",
        "flows",
        "events",
        "misc",
        "exposure",
        "control_signals",
        "edge_record",
    ];
    for fam in required_families {
        assert!(
            manifest.cases.iter().any(|c| c.family == fam),
            "oracle manifest missing transform family '{fam}'"
        );
    }

    for case in &manifest.cases {
        for expected_tbl in &case.expected.tables {
            let table = parse_table(&expected_tbl.table);
            if let Some(expected_cols) = expected_tbl.column_count {
                let actual_cols = table.starrocks_columns().len();
                assert_eq!(
                    actual_cols, expected_cols,
                    "case '{}' table '{}' column_count mismatch: expected {expected_cols}, got {actual_cols}",
                    case.id, expected_tbl.table
                );
            }
        }
    }

    let v = &manifest.deterministic_id_vectors;

    let mut v7_a = [0u8; 36];
    let mut v7_b = [0u8; 36];
    deterministic_uuid_v7(
        v.deterministic_v7_log_ts_a_ms,
        v.deterministic_v7_log_seed.as_bytes(),
        &mut v7_a,
    );
    deterministic_uuid_v7(
        v.deterministic_v7_log_ts_b_ms,
        v.deterministic_v7_log_seed.as_bytes(),
        &mut v7_b,
    );
    assert_eq!(
        std::str::from_utf8(&v7_a).unwrap(),
        v.deterministic_v7_log_expected_a,
        "deterministic_uuid_v7 log vector A mismatch"
    );
    assert_eq!(
        std::str::from_utf8(&v7_b).unwrap(),
        v.deterministic_v7_log_expected_b,
        "deterministic_uuid_v7 log vector B mismatch"
    );
    assert_eq!(v7_a[14], b'7');
    assert!(matches!(v7_a[19], b'8' | b'9' | b'a' | b'b'));
    assert!(
        v7_a < v7_b,
        "deterministic_uuid_v7 must sort chronologically for t1 < t2"
    );

    let mut v7_evt = [0u8; 36];
    deterministic_uuid_v7(
        timestamp_ms_from_micros(SYNTHETIC_TS_MICROS),
        v.deterministic_v7_evt_seed.as_bytes(),
        &mut v7_evt,
    );
    assert_eq!(
        timestamp_ms_from_micros(SYNTHETIC_TS_MICROS),
        v.deterministic_v7_evt_ts_ms
    );
    assert_eq!(
        std::str::from_utf8(&v7_evt).unwrap(),
        v.deterministic_v7_evt_expected,
        "deterministic_uuid_v7 event vector mismatch"
    );

    let key_parts: Vec<Option<&[u8]>> = v
        .key_id_parts
        .iter()
        .map(|opt| opt.as_deref().map(str::as_bytes))
        .collect();
    let mut key_id = [0u8; 64];
    length_prefixed_key_id(&key_parts, &mut key_id);
    assert_eq!(
        std::str::from_utf8(&key_id).unwrap(),
        v.key_id_expected_sha256,
        "length_prefixed_key_id mismatch against independent SHA-256 golden vector"
    );

    let mut attr_hash = [0u8; 32];
    otlp_attributes_hash_v2(
        v.otlp_attributes_hash_v2.canonical_attrs.as_bytes(),
        &v.otlp_attributes_hash_v2.service_instance,
        &v.otlp_attributes_hash_v2.scope_name,
        &mut attr_hash,
    );
    assert_eq!(
        std::str::from_utf8(&attr_hash).unwrap(),
        v.otlp_attributes_hash_v2.expected_md5_hex,
        "otlp_attributes_hash_v2 mismatch against independent RFC 1321 MD5 golden vector"
    );

    let fk = &v.promotion_alert_fire_key;
    let fk1 = fire_key_uuidv7(fk.ts_ms, &fk.rule_id, &fk.event_id);
    assert_eq!(fk1.get_version_num(), 7);
    assert_eq!(
        fk1.to_string(),
        fk.expected_uuid,
        "fire_key_uuidv7 golden vector mismatch"
    );
    let fk_embedded = fire_key_uuidv7_for_event(&fk.rule_id, &fk.embedded_event_id_v7, 0);
    assert_eq!(
        fk_embedded.to_string(),
        fk.expected_for_embedded_v7,
        "fire_key_uuidv7_for_event must embed event UUIDv7 timestamp"
    );
    let fk_oracle = fire_key_uuidv7(fk.oracle_ts_ms, &fk.oracle_rule_id, &fk.oracle_event_id);
    assert_eq!(fk_oracle.to_string(), fk.oracle_expected_uuid);
    assert!(fk1 < fk_embedded && fk_embedded < fk_oracle);

    let trace_bytes = hex::decode(&v.valid_trace_id_hex).unwrap();
    let span_bytes = hex::decode(&v.valid_span_id_hex).unwrap();
    let mut trace_out = [0u8; 32];
    let mut span_out = [0u8; 16];
    assert!(otel_trace_id_hex(&trace_bytes, &mut trace_out));
    assert_eq!(
        std::str::from_utf8(&trace_out).unwrap(),
        v.valid_trace_id_hex
    );
    assert!(otel_span_id_hex(&span_bytes, &mut span_out));
    assert_eq!(std::str::from_utf8(&span_out).unwrap(), v.valid_span_id_hex);
    assert!(!otel_trace_id_hex(&[0u8; 16], &mut trace_out));
    assert!(!otel_span_id_hex(&[0u8; 8], &mut span_out));
}

#[test]
fn oracle_starrocks_only_datasets_return_ack_unstored_when_disabled() {
    let manifest = load_manifest();
    let snapshots = build_oracle_snapshots();
    let mut arena = ScratchArena::with_defaults();
    let mut sinks: Vec<TableRowSink> = TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::CnpgBinaryCopy, 64 * 1024, 128))
        .collect();
    let mut outputs = TransformOutputs::with_capacity(64);

    let disabled_cases: Vec<&OracleCase> = manifest
        .cases
        .iter()
        .filter(|c| !c.starrocks_enabled)
        .collect();
    assert!(disabled_cases.len() >= 2);

    for case in disabled_cases {
        let payload = encode_payload(case);
        let msg = build_msg(case, &payload, 1);
        let ctx = TransformContext {
            snapshots: &snapshots,
            starrocks_enabled: false,
            msg_idx: 1,
        };
        let outcome = dispatch_dataset(
            parse_dataset(&case.dataset),
            &msg,
            &ctx,
            &mut arena,
            &mut sinks,
            &mut outputs,
        )
        .unwrap_or_else(|e| panic!("case '{}' failed dispatch: {e}", case.id));
        assert_eq!(outcome, TransformOutcome::AckUnstored, "case '{}'", case.id);
        assert!(sinks.iter().all(TableRowSink::is_empty));
    }
}

#[test]
fn oracle_all_10_families_transform_parity() {
    let manifest = load_manifest();
    let snapshots = build_oracle_snapshots();
    let mut arena = ScratchArena::with_defaults();
    let mut outputs = TransformOutputs::with_capacity(64);
    let mut failures = Vec::new();

    for (idx, case) in manifest.cases.iter().enumerate() {
        let payload = encode_payload(case);
        let format = if case.starrocks_enabled {
            SinkFormat::StarRocksCsv
        } else {
            SinkFormat::CnpgBinaryCopy
        };
        let mut sinks: Vec<TableRowSink> = TableId::ALL
            .iter()
            .map(|&t| TableRowSink::new(t, format, 64 * 1024, 128))
            .collect();
        outputs.clear();
        arena.reset_scratch();

        let msg = build_msg(case, &payload, (idx + 1) as u64);
        let ctx = TransformContext {
            snapshots: &snapshots,
            starrocks_enabled: case.starrocks_enabled,
            msg_idx: (idx + 1) as u32,
        };

        let outcome = match dispatch_dataset(
            parse_dataset(&case.dataset),
            &msg,
            &ctx,
            &mut arena,
            &mut sinks,
            &mut outputs,
        ) {
            Ok(o) => o,
            Err(err) => {
                failures.push(format!("{}: dispatch error: {err}", case.id));
                continue;
            }
        };

        let outcome_ok = match case.expected.outcome.as_str() {
            "stored" => matches!(outcome, TransformOutcome::Stored),
            "ack_unstored" => matches!(outcome, TransformOutcome::AckUnstored),
            "ack_unstored_or_dead_letter" => matches!(
                outcome,
                TransformOutcome::AckUnstored | TransformOutcome::DeadLetter { .. }
            ),
            "edge_dead_letter" => matches!(outcome, TransformOutcome::EdgeDeadLetter { .. }),
            "defer_retry" => matches!(outcome, TransformOutcome::DeferRetry),
            other => panic!("unknown expected outcome '{other}' in case {}", case.id),
        };
        if !outcome_ok {
            failures.push(format!(
                "{}: outcome expected '{}', got {outcome:?}",
                case.id, case.expected.outcome
            ));
        }

        for expected_tbl in &case.expected.tables {
            let table = parse_table(&expected_tbl.table);
            let sink = &sinks[table.index()];
            let columns = table.starrocks_columns();
            let rows = parse_csv_rows(sink.bytes());
            if sink.row_count() < expected_tbl.min_rows || rows.len() != sink.row_count() {
                failures.push(format!(
                    "{}: table '{}' rows mismatch: min={}, sink_count={}, parsed={}",
                    case.id,
                    expected_tbl.table,
                    expected_tbl.min_rows,
                    sink.row_count(),
                    rows.len()
                ));
                continue;
            }
            for (row_idx, row) in rows.iter().enumerate() {
                if row.len() != columns.len() {
                    failures.push(format!(
                        "{}: table '{}' row {row_idx} expected {} CSV cols, got {}",
                        case.id,
                        expected_tbl.table,
                        columns.len(),
                        row.len()
                    ));
                }
            }
            for (col_name, expected_val) in &expected_tbl.column_values {
                let col_idx = columns
                    .iter()
                    .position(|&c| c == col_name)
                    .unwrap_or_else(|| {
                        panic!("unknown column '{col_name}' in {}", expected_tbl.table)
                    });
                if !rows
                    .iter()
                    .any(|r| r.get(col_idx) == Some(&expected_val.as_str()))
                {
                    let got: Vec<_> = rows.iter().filter_map(|r| r.get(col_idx)).collect();
                    failures.push(format!(
                        "{}: table '{}' col '{col_name}' expected '{expected_val}', got {got:?}",
                        case.id, expected_tbl.table
                    ));
                }
            }
            if case.expected.d10_no_redaction
                && rows.iter().flatten().any(|f| f.contains("[REDACTED]"))
            {
                failures.push(format!(
                    "{}: D10 violation in table '{}': '[REDACTED]' found",
                    case.id, expected_tbl.table
                ));
            }
        }

        if outputs.candidates.len() < case.expected.candidates {
            failures.push(format!(
                "{}: candidates expected >= {}, got {}",
                case.id,
                case.expected.candidates,
                outputs.candidates.len()
            ));
        }

        if let Some(expected_rule_id) = case.expected.promotion_rule_id.as_deref() {
            let found = outputs.state_inputs.iter().any(|si| {
                matches!(
                    si.payload.as_ref(),
                    Some(StatePayload::PromotionAlertRequest(req))
                        if req.promotion_rule_id == expected_rule_id
                )
            });
            if !found {
                failures.push(format!(
                    "{}: missing PromotionAlertRequest for '{expected_rule_id}'",
                    case.id
                ));
            }
        }

        let actual_tokens: Vec<&str> = outputs
            .state_inputs
            .iter()
            .filter_map(|si| si.payload.as_ref().map(state_payload_token))
            .collect();
        for expected_token in &case.expected.state_inputs {
            if !actual_tokens.contains(&expected_token.as_str()) {
                failures.push(format!(
                    "{}: missing StateInput payload variant '{expected_token}', got {actual_tokens:?}",
                    case.id
                ));
            }
        }
    }

    assert!(
        failures.is_empty(),
        "parity oracle reported {} mismatch(es):\n  - {}",
        failures.len(),
        failures.join("\n  - ")
    );
}

#[test]
fn oracle_cnpg_binary_copy_framing_for_dual_backend_cases() {
    let manifest = load_manifest();
    let snapshots = build_oracle_snapshots();
    let mut arena = ScratchArena::with_defaults();
    let mut outputs = TransformOutputs::with_capacity(64);
    let cnpg_case_ids = [
        "logs_otlp_normalized",
        "logs_snmp_traps_zstd",
        "logs_json_unredacted_d10_and_promotion",
        "metrics_numeric_batch",
        "otel_metrics_points_and_hash_v2",
        "otel_metrics_derived",
        "otel_traces_valid_span",
        "events_powerdns_class_4003",
        "events_axis_mqtt",
        "events_falco_dual_logs_and_events",
        "misc_rum_beacon",
        "misc_availability_transition",
        "misc_mtr_trace_and_hops",
        "control_signals_bmp_peer_event",
        "edge_record_bulk_single_pass",
    ];
    let mut exercised = 0usize;

    for (idx, case) in manifest.cases.iter().enumerate() {
        if !cnpg_case_ids.contains(&case.id.as_str()) {
            continue;
        }
        exercised += 1;
        let payload = encode_payload(case);
        let mut sinks: Vec<TableRowSink> = TableId::ALL
            .iter()
            .map(|&t| TableRowSink::new(t, SinkFormat::CnpgBinaryCopy, 64 * 1024, 128))
            .collect();
        outputs.clear();
        arena.reset_scratch();
        let msg = build_msg(case, &payload, (idx + 1) as u64);
        let ctx = TransformContext {
            snapshots: &snapshots,
            starrocks_enabled: false,
            msg_idx: (idx + 1) as u32,
        };
        let outcome = dispatch_dataset(
            parse_dataset(&case.dataset),
            &msg,
            &ctx,
            &mut arena,
            &mut sinks,
            &mut outputs,
        )
        .unwrap_or_else(|e| panic!("CNPG case '{}' failed dispatch: {e}", case.id));
        assert_eq!(outcome, TransformOutcome::Stored, "CNPG case '{}'", case.id);

        for expected_tbl in &case.expected.tables {
            let table = parse_table(&expected_tbl.table);
            let spec = table
                .cnpg_copy_spec()
                .unwrap_or_else(|| panic!("table '{}' missing CNPG spec", expected_tbl.table));
            let sink = &sinks[table.index()];
            assert!(
                sink.row_count() >= expected_tbl.min_rows && !sink.bytes().is_empty(),
                "CNPG case '{}' table '{}' expected >= {} non-empty rows, got {} ({} bytes)",
                case.id,
                expected_tbl.table,
                expected_tbl.min_rows,
                sink.row_count(),
                sink.byte_len()
            );
            let tuples = parse_pgcopy_tuples(sink.bytes(), spec.columns.len() as i16);
            assert_eq!(
                tuples.len(),
                sink.row_count(),
                "CNPG case '{}' table '{}' tuple count mismatch",
                case.id,
                expected_tbl.table
            );
        }
    }
    assert_eq!(exercised, cnpg_case_ids.len());
}
