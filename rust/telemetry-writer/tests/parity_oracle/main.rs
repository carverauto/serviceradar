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
use serviceradar_telemetry_writer::tables::{TableId, trace_load_columns};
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
    let mut arena = ScratchArena::with_defaults();
    let mut sinks: Vec<TableRowSink> = TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::CnpgBinaryCopy, 64 * 1024, 128))
        .collect();
    let mut outputs = TransformOutputs::with_capacity(64);
    outputs.processing_time_us = Some(SYNTHETIC_TS_MICROS);

    let disabled_cases: Vec<&OracleCase> = manifest
        .cases
        .iter()
        .filter(|c| !c.starrocks_enabled)
        .collect();
    assert!(disabled_cases.len() >= 2);

    for case in disabled_cases {
        let snapshots = build_oracle_snapshots(case);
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
    let mut arena = ScratchArena::with_defaults();
    let mut outputs = TransformOutputs::with_capacity(64);
    outputs.processing_time_us = Some(SYNTHETIC_TS_MICROS);
    let mut failures = Vec::new();

    for (idx, case) in manifest.cases.iter().enumerate() {
        let snapshots = build_oracle_snapshots(case);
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

        assert_outputs(case, &outputs, &sinks);
        for expected_tbl in &case.expected.tables {
            let table = parse_table(&expected_tbl.table);
            let sink = &sinks[table.index()];
            let columns = table.starrocks_columns();
            if table == TableId::OtelTraces {
                let stored = case.stored_at_us.unwrap();
                assert_eq!(stored - case.published_at_us.unwrap(), 600_000_000);
                let expected = case.expected_created_at.as_deref().unwrap();
                let mapping = trace_load_columns(stored);
                assert_eq!(mapping[columns.len()], format!("created_at='{expected}'"));
                assert!(!columns.contains(&"created_at"));
                let copy = table.cnpg_copy_spec().unwrap();
                assert!(!copy.columns.iter().any(|col| col.name == "created_at"));
            }
            let rows = parse_csv_rows(sink.bytes());
            assert_eq!(sink.row_count(), expected_tbl.rows.len(), "{} {:?}", case.id, table);
            assert_eq!(rows.len(), expected_tbl.rows.len(), "{} {:?}", case.id, table);
            for (idx, (row, expected)) in rows.iter().zip(&expected_tbl.rows).enumerate() {
                assert_eq!(row.len(), columns.len());
                assert!(expected.keys().all(|k| columns.contains(&k.as_str())));
                for (&field, &actual) in columns.iter().zip(row) {
                    let want = expected.get(field).map(String::as_str).unwrap_or(r"\N");
                    if actual != want && !(want.starts_with(['{', '['])
                        && serde_json::from_str::<serde_json::Value>(actual).ok()
                            == Some(serde_json::from_str(want).unwrap())) {
                        failures.push(format!("{} {:?}[{idx}].{field}: expected {want:?}, got {actual:?}",
                                              case.id, table));
                    }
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
    let mut arena = ScratchArena::with_defaults();
    let mut outputs = TransformOutputs::with_capacity(64);
    outputs.processing_time_us = Some(SYNTHETIC_TS_MICROS);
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
        "control_signals_trivy",
        "edge_record_bulk_single_pass",
    ];
    let mut exercised = 0usize;

    for (idx, case) in manifest.cases.iter().enumerate() {
        if !cnpg_case_ids.contains(&case.id.as_str()) {
            continue;
        }
        exercised += 1;
        let snapshots = build_oracle_snapshots(case);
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
        assert_outputs(case, &outputs, &sinks);
        assert_eq!(outcome, TransformOutcome::Stored, "CNPG case '{}'", case.id);

        for expected_tbl in &case.expected.tables {
            let table = parse_table(&expected_tbl.table);
            let spec = table
                .cnpg_copy_spec()
                .unwrap_or_else(|| panic!("table '{}' missing CNPG spec", expected_tbl.table));
            let sink = &sinks[table.index()];
            assert!(
                sink.row_count() == expected_tbl.rows.len() && !sink.bytes().is_empty(),
                "CNPG case '{}' table '{}' expected {} non-empty rows, got {} ({} bytes)",
                case.id,
                expected_tbl.table,
                expected_tbl.rows.len(),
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

fn assert_outputs(case: &OracleCase, outputs: &TransformOutputs, sinks: &[TableRowSink]) {
    let publishes: Vec<_> = outputs.republishes.iter().map(|req| {
        let payload = if case.dataset == "edge_record" {
            serde_json::Value::from(std::str::from_utf8(&req.payload).unwrap())
        } else {
            serde_json::from_slice(&req.payload).unwrap()
        };
        serde_json::json!({"subject": req.subject, "headers": req.headers, "payload": payload})
    }).collect();
    assert_eq!(publishes, case.expected.publishes, "{} publications", case.id);
    assert_eq!(outputs.candidates.len() + outputs.deferred_candidates.len(),
               case.expected.candidates.len(), "{} candidates", case.id);
    for (c, expected) in outputs.candidates.iter().chain(&outputs.deferred_candidates).zip(&case.expected.candidates) {
        let subject = serviceradar_telemetry_proto::candidate_subject(c.block as u8, c.virtual_partition as u16);
        let actual = serde_json::json!({
            "rule": c.rule_id, "group": c.group_key, "id": hex::encode(&c.candidate_id),
            "kind": c.kind, "record": c.record_id, "signal": c.signal_type,
            "block": c.block, "vp": c.virtual_partition, "subject": subject,
            "reference": c.truncated_to_reference
        });
        assert_eq!(&actual, expected, "{}", case.id);
        assert_eq!(c.inline_payload_json.is_empty(), c.truncated_to_reference);
        assert_eq!(outputs.deferred_candidates.contains(c), c.truncated_to_reference);
    }
    let mut actual: Vec<_> = outputs.state_inputs.iter()
        .map(|si| state_payload_token(si.payload.as_ref().expect("state input without payload")))
        .collect();
    let mut expected: Vec<_> = case.expected.state_inputs.iter().map(String::as_str).collect();
    actual.sort_unstable();
    expected.sort_unstable();
    assert_eq!(actual, expected, "{} state", case.id);
    for sink in sinks {
        let count = case.expected.tables.iter().find(|t| parse_table(&t.table) == sink.table())
            .map_or(0, |t| t.rows.len());
        assert_eq!(sink.row_count(), count, "{} {:?}", case.id, sink.table());
    }
}

#[test]
fn otlp_resource_lengths_that_look_like_json() {
    let manifest = load_manifest();
    for (span, dataset, subject) in [(false, "logs", "logs.otel"), (true, "otel_traces", "otel.traces.raw")] {
        let case = manifest.cases.iter().find(|c| c.dataset == dataset).unwrap();
        let snapshots = build_oracle_snapshots(case);
        let ctx = TransformContext { snapshots: &snapshots, starrocks_enabled: true, msg_idx: 1 };
        for size in [91, 123] {
            let bytes = encoders::ambiguous_export(span, size);
            assert_eq!(&bytes[..2], &[10, size as u8]);
            let mut msg = build_msg(case, &bytes, 1);
            msg.subject = subject;
            msg.log_schema = None;
            let mut sinks: Vec<_> = TableId::ALL.iter()
                .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksCsv, 65536, 8)).collect();
            let outcome = dispatch_dataset(parse_dataset(dataset), &msg, &ctx,
                &mut ScratchArena::with_defaults(), &mut sinks, &mut TransformOutputs::with_capacity(8)).unwrap();
            assert_eq!(outcome, TransformOutcome::Stored);
            assert_eq!(sinks.iter().map(|s| s.row_count()).sum::<usize>(), 1);
        }
    }
}
