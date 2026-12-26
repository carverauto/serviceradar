use super::*;

#[test]
fn direct_and_nested_snmp_text_points_emit_facts_without_numeric_rows() {
    use crate::transforms::logs::tests::pb;
    let mut point = Vec::new();
    pb::str(2, "router.example.com", &mut point);
    pb::bytes(21, &pb::string_entry("non_numeric", "true"), &mut point);
    pb::bytes(21, &pb::string_entry("oid", "1.3.6.1.2.1.1.5.0"), &mut point);
    let mut metric = Vec::new();
    pb::str(1, "sysName", &mut metric);
    pb::str(2, "snmp", &mut metric);
    pb::bytes(20, &point, &mut metric);
    pb::bytes(31, &pb::string_entry("target_device_ip", "192.0.2.10"), &mut metric);
    let mut batch = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut batch);
    pb::bytes(3, b"\x0a\x0csnmp-metrics", &mut batch);
    pb::bytes(20, &metric, &mut batch);
    let mut record = Vec::new();
    pb::uint(4, 7, &mut record);
    pb::bytes(5, &batch, &mut record);
    let mut nested = Vec::new();
    let mut source = Vec::new();
    pb::bytes(3, &pb::string_entry("serviceradar.producer_type", "addon"), &mut source);
    pb::bytes(3, &pb::string_entry("serviceradar.producer_id", "test"), &mut source);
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
    pb::bytes(3, &pb::string_entry("serviceradar.producer_type", "plugin"), &mut source);
    pb::bytes(3, &pb::string_entry("serviceradar.producer_id", "p"), &mut source);
    let mut resource = Vec::new();
    pb::str(1, "ignored", &mut resource);
    pb::str(3, "ignored", &mut resource);
    pb::str(9, "example:1", &mut resource);
    let mut metric = Vec::new();
    pb::str(1, "cpu.usage", &mut metric);
    pb::str(2, "gauge", &mut metric);
    pb::bytes(20, &[9,0,0,0,0,0,0,240,63], &mut metric);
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
    let row: Value = serde_json::from_slice(sinks[TableId::TimeseriesMetrics.index()].bytes()).unwrap();
    assert_eq!(row["device_id"], "sr:ok");
    assert_eq!(row["agent_id"], "ag-1");
    assert_eq!(row["partition"], "default");
}
