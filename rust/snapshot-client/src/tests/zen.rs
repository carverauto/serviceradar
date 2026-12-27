use super::*;
use serviceradar_zen_normalize::{NativeFastPath, RuleExecutionKind};

#[test]
fn core_bundle_selects_native_plan_and_survives_invalid_replacement() {
    let registry = SnapshotRegistry::new();
    let name = SnapshotName::ZenBundle;
    let good = br##"{"bundles": [{"schema": "serviceradar.zen.ruleset.v1", "stream_name": "LOGS", "subject": "logs.syslog", "rules": [{"key": "strip", "jdm": "{\n  \"nodes\": [\n    { \"id\": \"inputNode\", \"type\": \"inputNode\", \"name\": \"Request\", \"position\": { \"x\": 80, \"y\": 150 } },\n    {\n      \"id\": \"stripFullMessage\",\n      \"type\": \"expressionNode\",\n      \"name\": \"Strip Full Message\",\n      \"position\": { \"x\": 300, \"y\": 150 },\n      \"content\": {\n        \"expressions\": [\n          { \"id\": \"expr1\", \"key\": \"serviceradar_remove_fields\", \"value\": \"['full_message']\" }\n        ]\n      }\n    },\n    { \"id\": \"outputNode\", \"type\": \"outputNode\", \"name\": \"Response\", \"position\": { \"x\": 560, \"y\": 150 } }\n  ],\n  \"edges\": [\n    { \"id\": \"e1\", \"sourceId\": \"inputNode\", \"targetId\": \"stripFullMessage\", \"type\": \"edge\" },\n    { \"id\": \"e2\", \"sourceId\": \"stripFullMessage\", \"targetId\": \"outputNode\", \"type\": \"edge\" },\n    { \"id\": \"e3\", \"sourceId\": \"inputNode\", \"targetId\": \"outputNode\", \"type\": \"edge\" }\n  ]\n}"}], "digest": "sha256:081779e2e1fef1d7eef62c992e2b7941dbe993fd627ab3656b896ee731009677"}]}"##;
    let bad = br##"{"bundles": [{"schema": "serviceradar.zen.ruleset.v1", "stream_name": "LOGS", "subject": "logs.syslog", "rules": [{"key": "strip", "jdm": "bad"}], "digest": "sha256:ce779068777c4c00e2f5364d4aa60692c64bb97548cf9d0ab3e33acb3d1f5168"}]}"##;
    registry.apply_snapshot_bytes(&manifest_for(name, 1, good), good).unwrap();
    assert!(registry.apply_snapshot_bytes(&manifest_for(name, 2, bad), bad).is_err());
    let active = registry.zen_bundle.load().unwrap();
    assert_eq!(active.version, 1);
    let entry = active.value.bundle_for("LOGS", "logs.syslog").unwrap();
    assert_eq!(entry.rules.plan()[0].kind,
        RuleExecutionKind::NativeFastPath(NativeFastPath::StripFullMessage));
}
