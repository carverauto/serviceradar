#[derive(Default)]
pub(super) struct RuleRecord {
    pub json: String,
    pub value: serviceradar_rule_index::RecordArena,
    pub indexes: Vec<usize>,
}

impl RuleRecord {
    pub fn load(&mut self, encode: impl FnOnce(&mut String)) -> bool {
        self.json.clear();
        encode(&mut self.json);
        self.value.decode(&self.json)
    }
}

#[test]
fn escaped_keys_and_values_decode_without_changing_candidate_json() {
    let mut record = RuleRecord::default();
    let json = r#"{"a\"b": ["\"line\"\n\\\t\u00e9\uD83D\uDE80",true,null,-1.25e2]}"#;
    for _ in 0..2 {
        assert!(record.load(|s| s.push_str(json)));
        assert_eq!(record.json, json);
        assert_eq!(
            record.value.root().get("a\"b").unwrap(),
            serde_json::json!(["\"line\"\n\\\té🚀", true, null, -125.0])
        );
    }
    for invalid in [
        r#""\uD800""#,
        r#""\uDC00""#,
        r#""\uD800\u0041""#,
        r#""\q""#,
        "[1,]",
        "{}x",
    ] {
        assert!(!record.load(|s| s.push_str(invalid)));
    }
}

#[test]
fn missing_fields_cannot_match_values_from_a_previous_record() {
    let mut record = RuleRecord::default();
    for _ in 0..3 {
        assert!(record.load(|s| {
            s.push_str(r#"{"unit":"bytes","attributes":{"zone":"west"},"tags":["a","b"]}"#)
        }));
        assert_eq!(
            record.value.root().get("unit").unwrap().as_str().unwrap(),
            "bytes"
        );
        assert_eq!(
            record
                .value
                .root()
                .get("attributes")
                .unwrap()
                .get("zone")
                .unwrap()
                .as_str()
                .unwrap(),
            "west"
        );
        assert!(record.load(|s| s.push_str(r#"{"attributes":{},"tags":["a"]}"#)));
        assert!(record.value.root().get("unit").is_none());
        assert!(
            record
                .value
                .root()
                .get("attributes")
                .unwrap()
                .as_object()
                .unwrap()
                .is_empty()
        );
        assert_eq!(
            record.value.root().get("tags").unwrap(),
            serde_json::json!(["a"])
        );
    }
}

#[test]
fn empty_log_attributes_allow_unmapped_fallback() {
    let mut record = RuleRecord::default();
    assert!(record.load(|s| s.push_str(r#"{"unmapped":{"log_attributes":{"zone":"west"}}}"#)));
    assert!(record.load(|s| s.push_str(r#"{"unmapped":{"log_attributes":{},"zone":"east"}}"#)));
    let clause = serde_json::json!({"attribute_equals":{"zone":"east"}});
    assert!(serviceradar_rule_index::event_matches(
        record.value.root(),
        clause.as_object().unwrap()
    ));
    assert_eq!(
        record.value.root().get("unmapped").unwrap(),
        serde_json::json!({"log_attributes":{}, "zone":"east"})
    );
}

#[test]
fn only_the_last_duplicate_field_participates_in_reuse() {
    let mut record = RuleRecord::default();
    for _ in 0..3 {
        assert!(record.load(|s| s.push_str(r#"{"a":1,"a":[{"zone":"east"}],"b":true}"#)));
        assert_eq!(
            record.value.root(),
            serde_json::json!({"a":[{"zone":"east"}],"b":true})
        );
    }
}
