use super::*;

#[test]
fn direct_and_nested_snmp_text_points_emit_facts_without_numeric_rows() {
    use crate::transforms::logs::tests::pb;
    let mut point = Vec::new();
    pb::str(2, "router.example.com", &mut point);
    pb::bytes(21, &pb::string_entry("non_numeric", "true"), &mut point);
    pb::bytes(
        21,
        &pb::string_entry("oid", "1.3.6.1.2.1.1.5.0"),
        &mut point,
    );
    let mut metric = Vec::new();
    pb::str(1, "sysName", &mut metric);
    pb::str(2, "snmp", &mut metric);
    pb::bytes(20, &point, &mut metric);
    pb::bytes(
        31,
        &pb::string_entry("target_device_ip", "192.0.2.10"),
        &mut metric,
    );
    let mut batch = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut batch);
    pb::bytes(3, b"\x0a\x0csnmp-metrics", &mut batch);
    pb::bytes(20, &metric, &mut batch);
    let mut record = Vec::new();
    pb::uint(4, 7, &mut record);
    pb::bytes(5, &batch, &mut record);
    let mut nested = Vec::new();
    let mut source = Vec::new();
    pb::bytes(
        3,
        &pb::string_entry("serviceradar.producer_type", "addon"),
        &mut source,
    );
    pb::bytes(
        3,
        &pb::string_entry("serviceradar.producer_id", "test"),
        &mut source,
    );
    pb::bytes(1, &source, &mut nested);
    pb::bytes(2, &record, &mut nested);
    for frame in [
        wrap_edge_record("serviceradar.metrics.batch", 1, &batch),
        wrap_edge_record("serviceradar.telemetry.batch", 1, &nested),
    ] {
        let (res, out, sinks) = run_bulk(&frame);
        assert_eq!(res, TransformOutcome::Stored);
        assert_eq!(sinks[TableId::TimeseriesMetrics.index()].row_count(), 0);
        let Some(state_input::Payload::DeviceSnmpFact(fact)) = &out.state_inputs[0].payload else {
            panic!("missing SNMP fact");
        };
        let json: Value = serde_json::from_str(&fact.facts_json).unwrap();
        assert_eq!(json["oid"], "1.3.6.1.2.1.1.5.0");
        assert_eq!(json["value"], "router.example.com");
        assert!(out.republishes.is_empty());
    }
}

#[test]
fn bulk_plugin_uses_attested_assignment_and_agent() {
    use crate::transforms::logs::tests::pb;
    let mut source = Vec::new();
    pb::bytes(
        3,
        &pb::string_entry("serviceradar.producer_type", "plugin"),
        &mut source,
    );
    pb::bytes(
        3,
        &pb::string_entry("serviceradar.producer_id", "p"),
        &mut source,
    );
    let mut resource = Vec::new();
    pb::str(1, "ignored", &mut resource);
    pb::str(3, "ignored", &mut resource);
    pb::str(9, "example:1", &mut resource);
    let mut metric = Vec::new();
    pb::str(1, "cpu.usage", &mut metric);
    pb::str(2, "gauge", &mut metric);
    pb::bytes(20, &[9, 0, 0, 0, 0, 0, 0, 240, 63], &mut metric);
    let mut batch = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut batch);
    pb::bytes(2, &resource, &mut batch);
    pb::bytes(20, &metric, &mut batch);
    let mut record = Vec::new();
    pb::uint(4, 7, &mut record);
    pb::bytes(5, &batch, &mut record);
    let mut nested = Vec::new();
    pb::bytes(1, &source, &mut nested);
    pb::bytes(2, &record, &mut nested);
    let frame = wrap_edge_record("serviceradar.telemetry.batch", 1, &nested);
    let (result, _, sinks) = run_bulk(&frame);
    assert_eq!(result, TransformOutcome::Stored);
    let row: Value =
        serde_json::from_slice(sinks[TableId::TimeseriesMetrics.index()].bytes()).unwrap();
    assert_eq!(row["device_id"], "sr:ok");
    assert_eq!(row["agent_id"], "ag-1");
    assert_eq!(row["partition"], "example");
}

#[test]
fn relay_logs_use_the_attested_agent_and_scope_without_ingest_headers() {
    let mut record = Vec::new();
    enc_uint(4, 4, &mut record);
    enc_bytes(
        5,
        b"\x0a\x0b\x12\x09\x12\x07\x2a\x05\x0a\x03log",
        &mut record,
    );
    let mut batch = Vec::new();
    enc_bytes(2, &record, &mut batch);
    let mut relay = Vec::new();
    enc_bytes(2, &batch, &mut relay);
    let frame = wrap_edge_record("serviceradar.otlp.relay", 1, &relay);
    let (result, _, sinks) = run_bulk(&frame);
    assert_eq!(result, TransformOutcome::Stored);
    let row: Value = serde_json::from_slice(sinks[TableId::Logs.index()].bytes()).unwrap();
    assert_eq!(row["ingest_identity"], "agent:ag-1");
    assert_eq!(row["ingest_agent_id"], "ag-1");
    assert_eq!(row["ingest_partition"], "example");
}

#[test]
fn scope_resolution_and_revocation_precede_nested_projection() {
    let mut frame = wrap_edge_record("serviceradar.metrics.batch", 1, b"bad");
    enc_bytes(8, &[56, 1], &mut frame);
    for (payload, expected) in [
        (br#"{}"#.as_slice(), None),
        (
            br#"{"partitions":{"02020202-0202-0202-0202-020202020202":"example"},
            "revoked_intervals":[{"revocation_id":"rev","agent_id":"ag-1",
            "partition":"example","start_ns":0,"end_ns":2000000000000000000}]}"#
                .as_slice(),
            Some("certificate_revoked_interval"),
        ),
    ] {
        let reg = SnapshotRegistry::new();
        crate::transforms::metrics::tests::apply_test_snapshot(&reg, "edge_grants", payload);
        let ctx = TransformContext {
            snapshots: &reg,
            starrocks_enabled: true,
            msg_idx: 0,
        };
        let result = transform(
            &base_msg("telemetry.edge-record.v1.bulk", &frame),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut make_sinks(),
            &mut TransformOutputs::default(),
        )
        .unwrap();
        match expected {
            Some(reason) => assert_eq!(edge_refusal(&result), reason),
            None => {
                assert_eq!(result, TransformOutcome::DeferRetry);
                let audit = base_msg("telemetry.edge-record-audit.v1", &frame);
                let result = transform(
                    &audit,
                    &ctx,
                    &mut ScratchArena::with_defaults(),
                    &mut make_sinks(),
                    &mut TransformOutputs::default(),
                )
                .unwrap();
                assert_eq!(result, TransformOutcome::DeferRetry);
            }
        }
    }
}

#[test]
fn relay_acknowledges_summary_points_and_emits_the_ledger() {
    let mut record = Vec::new();
    enc_uint(4, 5, &mut record);
    enc_bytes(
        5,
        b"\x0a\x0a\x12\x08\x12\x06\x5a\x04\x0a\x00\x0a\x00",
        &mut record,
    );
    let mut batch = Vec::new();
    enc_bytes(2, &record, &mut batch);
    let mut relay = Vec::new();
    enc_bytes(2, &batch, &mut relay);
    let frame = wrap_edge_record("serviceradar.otlp.relay", 1, &relay);
    let (result, out, sinks) = run_bulk(&frame);
    assert_eq!(result, TransformOutcome::AckUnstored);
    assert_eq!(out.unstored_records, 2);
    assert_eq!(out.state_inputs.len(), 1);
    assert!(sinks.iter().all(|sink| sink.row_count() == 0));
}

#[test]
fn nested_logs_without_ids_have_distinct_replay_stable_keys_on_both_stores() {
    let mut batch = Vec::new();
    for text in [b"one", b"two", b"one"] {
        let mut log = b"\x0a\x0b\x12\x09\x12\x07\x2a\x05\x0a\x03".to_vec();
        log.extend_from_slice(text);
        let mut record = Vec::new();
        enc_uint(4, 4, &mut record);
        enc_bytes(5, &log, &mut record);
        enc_bytes(2, &record, &mut batch);
    }
    let mut relay = Vec::new();
    enc_bytes(2, &batch, &mut relay);
    for frame in [
        wrap_edge_record("serviceradar.telemetry.batch", 1, &batch),
        wrap_edge_record("serviceradar.otlp.relay", 1, &relay),
    ] {
        let reg = edge_registry();
        let run = |starrocks_enabled| {
            let ctx = TransformContext {
                snapshots: &reg,
                starrocks_enabled,
                msg_idx: 0,
            };
            let format = if starrocks_enabled {
                SinkFormat::StarRocksCsv
            } else {
                SinkFormat::CnpgBinaryCopy
            };
            let mut sinks = make_sinks();
            sinks[TableId::Logs.index()] = TableRowSink::new(TableId::Logs, format, 4096, 16);
            let outcome = transform(
                &base_msg("telemetry.edge-record.v1.bulk", &frame),
                &ctx,
                &mut ScratchArena::with_defaults(),
                &mut sinks,
                &mut TransformOutputs::default(),
            )
            .unwrap();
            assert_eq!(outcome, TransformOutcome::Stored);
            let logs = &sinks[TableId::Logs.index()];
            assert_eq!(logs.row_count(), 3);
            logs.slices()
                .iter()
                .map(|range| {
                    let row = &logs.bytes()[range.start..range.end];
                    let id = if starrocks_enabled {
                        uuid::Uuid::try_parse_ascii(row.split(|&b| b == 0x1f).next().unwrap())
                            .unwrap()
                    } else {
                        assert_eq!(&row[2..6], &16i32.to_be_bytes());
                        uuid::Uuid::from_slice(&row[6..22]).unwrap()
                    };
                    assert_eq!(id.get_version_num(), 7);
                    id
                })
                .collect::<Vec<_>>()
        };
        let ids = run(true);
        assert_eq!(
            ids.iter().collect::<std::collections::HashSet<_>>().len(),
            3
        );
        assert_eq!(run(false), ids);
        assert_eq!(run(true), ids);
    }
}
