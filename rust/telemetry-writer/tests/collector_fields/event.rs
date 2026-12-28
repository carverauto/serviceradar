// Licensed under the Apache License, Version 2.0

//! Compare persisted rows, including raw_data, across both event producers.
use super::*;

fn assert_projection(value: &Value, stored: bool) {
    let encoded = frame(value);
    let internal = serde_json::to_vec(value).unwrap();
    for format in [SinkFormat::CnpgBinaryCopy, SinkFormat::StarRocksCsv] {
        let mut p = Projector::new(format);
        let outcome = p.project(DatasetId::Events, "events.internal", &internal);
        assert_eq!(outcome == TransformOutcome::Stored, stored, "{outcome:?}");
        let rows = p.sinks[TableId::Events.index()].bytes().to_vec();
        assert_eq!(rows.is_empty(), !stored);
        for (dataset, subject) in [
            (DatasetId::PowerDns, "pdns.ocsf"),
            (DatasetId::Events, "events.v1.b002.ocsf.collector.v1"),
        ] {
            assert_eq!(p.project(dataset, subject, &encoded), outcome);
            assert_eq!(p.sinks[TableId::Events.index()].bytes(), rows);
        }
    }
}

#[hegel::test]
fn typed_columns_and_nested_projections_match_internal_events(tc: TestCase) {
    let ts = tc.draw(gs::integers::<i64>());
    let status = tc.draw(gs::integers::<i32>());
    let text = tc.draw(gs::text());
    let flags = tc.draw(gs::vecs(gs::integers::<u8>()).max_size(12));
    let mut value = dns(json!({"flags": flags, "answer": "host.example.org.", "text": text}));
    value["log_name"] = json!("example");
    value["time"] = json!(ts);
    value["status_id"] = json!(status);
    value["message"] = json!("dns\tquery\n\"host\\name\"");
    value["severity_id"] = json!(" 2 ");
    value["src_endpoint"] = json!({"ip":"192.0.2.15","port":53});
    value["dst_endpoint"] = json!({"ip":"198.51.100.2"});
    value["metadata"]["event_type"] = json!("dns\"\\query");
    value["observables"] = json!([{"name":"query","type_id":2}]);
    value["device"] = json!("{\"name\":\"host\"}");
    value["actor"] = json!({});
    value["traceId"] = Value::Null;
    assert_projection(&value, true);
}

#[test]
fn aliases_explicit_raw_data_and_non_string_text_follow_the_same_rules() {
    let mut event = dns(json!({"number":1.25}));
    event["log_name"] = json!("synthetic");
    for (key, val, stored) in [
        ("traceId", Value::Null, true),
        ("trace_id", json!("alias"), false),
        ("spanId", json!("alias"), true),
        ("message", json!(false), false),
        ("raw_data", json!("text\u{0000}control"), true),
        ("raw_data", json!({"not":"text"}), true),
        ("time", json!(1234567890.25), true),
        ("severity_id", json!(-3.75), true),
        ("class_uid", json!(i64::MAX), false),
        ("points", json!([]), false),
        ("temporality", Value::Null, true),
    ] {
        let mut v = event.clone();
        v["traceId"] = Value::Null;
        v[key] = val;
        assert_projection(&v, stored);
    }
}

#[test]
fn larger_nested_maps_need_no_per_field_allocations_after_byte_buffers_are_warm() {
    // Warm with more bytes but fewer keys. A per-field copy or a second
    // record index would have to grow when the shape changes.
    let warm = frame(&dns(json!({"padding":"x".repeat(1536)})));
    let event = frame(&dns(json!({
        "query":{"name":"host.example.org","type":"A"},
        "answers":[{"ttl":60,"type":"A","address":"192.0.2.7"}],
        "flags":{"recursion":true, "authoritative":false}
    })));
    for format in [SinkFormat::CnpgBinaryCopy, SinkFormat::StarRocksCsv] {
        let mut p = Projector::new(format);
        let project =
            |p: &mut Projector, bytes: &[u8]| p.project(DatasetId::PowerDns, "pdns.ocsf", bytes);
        assert_eq!(project(&mut p, &warm), TransformOutcome::Stored);
        p.outputs.clear();
        assert_eq!(sealed(|| project(&mut p, &event)), TransformOutcome::Stored);
        assert_eq!(p.sinks[TableId::Events.index()].row_count(), 1);
    }
}

#[test]
fn indexed_projections_keep_encoded_bytes_and_nested_camera_state() {
    use addon_sdk::ocsf::common::{KeyValueList, any_value::Value as Field};
    use prost::Message;

    let mut v = dns(json!({"axis_ws_payload":{"params":{"notification":{
        "topic":"sensor/tampering", "message":{"data":{"active":true}}
    }}}}));
    v["log_name"] = json!("synthetic");
    v["log_provider"] = json!("axis-camera");
    assert_projection(&v, true);

    v["log_provider"] = json!("synthetic");
    v["src_endpoint"] = json!({"ip":"placeholder"});
    let mut list = KeyValueList::decode(frame(&v).as_slice()).unwrap();
    let entry = list
        .values
        .iter_mut()
        .find(|e| e.key == "src_endpoint")
        .unwrap();
    let Some(Field::KvlistValue(map)) = &mut entry.value.as_mut().unwrap().value else {
        panic!("expected src_endpoint map");
    };
    let ip = &mut map.values[0];
    assert_eq!(ip.key, "ip");
    ip.value.as_mut().unwrap().value = Some(Field::BytesValue(vec![0, 1, 2]));
    let mut p = Projector::new(SinkFormat::StarRocksNdJson);
    assert_eq!(
        p.project(
            DatasetId::Events,
            "events.ocsf.collector.v1",
            &list.encode_to_vec()
        ),
        TransformOutcome::Stored
    );
    let row = p.row(TableId::Events);
    assert_eq!(row["src_endpoint_ip"], "AAEC");
    assert_eq!(row["src_endpoint"]["ip"], "AAEC");
}
