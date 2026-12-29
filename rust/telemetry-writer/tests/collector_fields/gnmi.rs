// Licensed under the Apache License, Version 2.0

//! A generated-prost field list exercises the same dispatch boundary as a broker delivery.
use super::gnmi_fixture::{SUBJECT, event};
use super::*;
use addon_sdk::ocsf::common::{KeyValueList, any_value::Value as Field};
use prost::Message;
use snapshot_client::{SnapshotManifest, SnapshotStorage, sha256_hex};

const ROUTES: [&str; 3] = [SUBJECT, "events.v1.b127.ocsf.gnmi", "events.ocsf.gnmi"];

fn projector(format: SinkFormat) -> Projector {
    let p = Projector::new(format);
    let rules = br#"{"event_rules":[{
        "rule_id":"019ca010-d000-7000-8000-000000000456","signal":"event",
        "enabled":true, "match":{"subject_prefix":"events.ocsf.gnmi.","attribute_equals":{"state":"DOWN"}}
    }]}"#;
    let manifest = SnapshotManifest {
        name: "rule_set".into(),
        version: 1,
        sha256: sha256_hex(rules),
        published_at_ns: 1_772_345_000_000_000_000,
        storage: SnapshotStorage::Kv {
            bucket: "synthetic".into(),
            key: "rule_set".into(),
        },
    };
    p.snapshots.apply_snapshot_bytes(&manifest, rules).unwrap();
    p
}

#[test]
fn gnmi_storage_and_rule_identity_survive_partition_normalization() {
    for format in [SinkFormat::CnpgBinaryCopy, SinkFormat::StarRocksCsv] {
        let mut p = projector(format);
        for (class, category, activity, provider) in [
            (1008, 1, 1, "gnmi-collector"),
            (1008, 1, 2, "gnmi-collector"),
            (1008, 1, 3, "gnmi-collector"),
            (4001, 4, 4, "gnmi-collector"),
            (4001, 4, 6, "gnmi-collector"),
            (6007, 6, 2, "gnmi-capabilities"),
            (6007, 6, 6, "gnmi-capabilities"),
        ] {
            let fields = event(class, category, activity, provider);
            let bytes = frame(&fields);
            let mut reference = None;
            for subject in ROUTES {
                assert_eq!(
                    p.project(DatasetId::Events, subject, &bytes),
                    TransformOutcome::Stored
                );
                let sink = &p.sinks[TableId::Events.index()];
                assert_eq!(sink.row_count(), 1);
                let [candidate] = p.outputs.candidates.as_slice() else {
                    panic!("expected one matching rule")
                };
                assert_eq!(candidate.record_id, fields["id"]);
                assert_eq!(candidate.record_timestamp_ns, 1_772_345_678_901_000_000);
                let projected: Value =
                    serde_json::from_str(&candidate.inline_payload_json).unwrap();
                assert_eq!(projected["subject_prefix"], SUBJECT);
                assert_eq!(projected["attributes.state"], fields["unmapped"]["state"]);
                let row = (sink.bytes().to_vec(), candidate.candidate_id.clone());
                assert_eq!(reference.get_or_insert_with(|| row.clone()), &row);
            }
        }
    }
}

#[hegel::test]
fn gnmi_typed_projection_and_nested_key_validation(tc: TestCase) {
    let counter = tc.draw(gs::integers::<u64>()) | (1u64 << 63);
    let path = tc.draw(gs::vecs(gs::integers::<u32>()).max_size(16));
    let mut fields = event(4001, 4, 3, "gnmi-collector");
    fields["unmapped"]["dropped"] = json!(counter);
    fields["device"]["details"] = json!({"path":path,"enabled":true,"ratio":1.25});
    let payload = frame(&fields);
    let subject = tc.draw(gs::sampled_from(&ROUTES));
    let mut p = Projector::new(SinkFormat::StarRocksNdJson);
    assert_eq!(
        p.project(DatasetId::Events, subject, &payload),
        TransformOutcome::Stored
    );
    let row = p.row(TableId::Events);
    let expected = addon_sdk::ocsf::decode(&payload).unwrap();
    assert_eq!(row["unmapped"]["dropped"], counter.to_string());
    for key in [
        "id",
        "class_uid",
        "category_uid",
        "activity_id",
        "type_uid",
        "device",
        "metadata",
        "observables",
        "unmapped",
    ] {
        assert_eq!(row[key], expected[key], "{key}");
    }

    let mut list = KeyValueList::decode(payload.as_slice()).unwrap();
    let device = list
        .values
        .iter_mut()
        .find(|kv| kv.key == "device")
        .unwrap();
    let Some(Field::KvlistValue(map)) = &mut device.value.as_mut().unwrap().value else {
        unreachable!()
    };
    match tc.draw(gs::sampled_from(&["duplicate", "unsorted", "empty"])) {
        "duplicate" => map.values.insert(0, map.values[0].clone()),
        "unsorted" => map.values.swap(0, 1),
        _ => map.values[0].key.clear(),
    }
    reject(&mut p, subject, &list.encode_to_vec());
}

fn reject(p: &mut Projector, subject: &str, payload: &[u8]) {
    let outcome = p.project(DatasetId::Events, subject, payload);
    assert!(
        matches!(outcome, TransformOutcome::DeadLetter { .. }),
        "{subject}: {outcome:?}"
    );
    assert!(p.sinks.iter().all(TableRowSink::is_empty));
    assert!(p.outputs.is_empty());
}

#[test]
fn gnmi_rejects_json_and_malformed_protobuf_before_storage_or_rules() {
    let mut p = projector(SinkFormat::CnpgBinaryCopy);
    let fields = event(6007, 6, 2, "gnmi-capabilities");
    let bytes = frame(&fields);
    for subject in ROUTES {
        reject(&mut p, subject, &serde_json::to_vec(&fields).unwrap());
        reject(&mut p, subject, &bytes[..bytes.len() - 1]);
        reject(&mut p, subject, b"\x0a\x16serviceradar.metric.v1");
    }
    for key in [
        "id",
        "time",
        "class_uid",
        "category_uid",
        "activity_id",
        "type_uid",
        "severity_id",
        "severity",
        "status_id",
        "status",
        "device",
        "observables",
        "log_name",
        "log_provider",
        "metadata",
    ] {
        let mut missing = fields.clone();
        missing.as_object_mut().unwrap().remove(key);
        reject(&mut p, SUBJECT, &frame(&missing));
    }
    for (key, value) in [
        ("id", json!("019ca010-d000-4000-8000-000000000123")),
        ("category_uid", json!(4)),
        ("class_uid", json!(6007.5)),
        ("type_uid", json!(600701)),
        ("activity_id", json!("2")),
        ("severity_id", json!(i64::MAX)),
        ("time", json!(0)),
        ("device", json!("{}")),
        ("observables", json!({})),
        ("metadata", json!({"version":"1.6.0"})),
        ("metadata", json!({"nested":{"version":"1.7.0"}})),
        ("status", json!(" ")),
        ("log_provider", json!("gnmi-collector")),
        ("points", json!([])),
        ("schema", json!("serviceradar.metric.v1")),
    ] {
        let mut malformed = fields.clone();
        malformed[key] = value;
        reject(&mut p, SUBJECT, &frame(&malformed));
    }
}
