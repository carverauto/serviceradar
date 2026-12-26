use serde::de::{DeserializeSeed, Deserializer, MapAccess, SeqAccess, Visitor};
use serde_json::Value;

#[derive(Default)]
pub(super) struct RuleRecord {
    pub json: String,
    pub value: Value,
    pub indexes: Vec<usize>,
    slots: Slots,
}

#[derive(Default)]
struct Slots {
    keys: Vec<String>,
    spare: Vec<Value>,
    spare_keys: Vec<String>,
    removed: String,
}

impl Slots {
    fn recycle(spare: &mut Vec<Value>, value: Value) {
        if matches!(value, Value::String(_) | Value::Object(_) | Value::Array(_)) {
            spare.push(value);
        }
    }

    fn reuse(&mut self, value: &mut Value, kind: fn(&Value) -> bool, new: impl FnOnce() -> Value) {
        if !kind(value) {
            Self::recycle(&mut self.spare, value.take());
            *value = match self.spare.iter().position(kind) {
                Some(i) => self.spare.swap_remove(i),
                None => new(),
            };
        }
    }
}

impl RuleRecord {
    pub fn load(&mut self, encode: impl FnOnce(&mut String)) -> bool {
        self.json.clear();
        encode(&mut self.json);
        let mut decoder = serde_json::Deserializer::from_str(&self.json);
        let seed = Update(&mut self.value, &mut self.slots, 0, &mut self.indexes);
        seed.deserialize(&mut decoder).is_ok() && decoder.end().is_ok()
    }
}

struct Update<'a>(&'a mut Value, &'a mut Slots, usize, &'a mut Vec<usize>);

impl<'de> DeserializeSeed<'de> for Update<'_> {
    type Value = ();

    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<(), D::Error> {
        d.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for Update<'_> {
    type Value = ();

    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a rule record field")
    }

    fn visit_str<E>(self, s: &str) -> Result<(), E> {
        self.1.reuse(self.0, Value::is_string, || Value::String(String::new()));
        if let Value::String(text) = self.0 {
            s.clone_into(text);
        }
        Ok(())
    }

    fn visit_bool<E>(self, b: bool) -> Result<(), E> {
        Slots::recycle(&mut self.1.spare, self.0.take());
        *self.0 = b.into();
        Ok(())
    }

    fn visit_unit<E>(self) -> Result<(), E> {
        Slots::recycle(&mut self.1.spare, self.0.take());
        Ok(())
    }

    fn visit_u64<E>(self, n: u64) -> Result<(), E> {
        Slots::recycle(&mut self.1.spare, self.0.take());
        *self.0 = n.into();
        Ok(())
    }

    fn visit_i64<E>(self, n: i64) -> Result<(), E> {
        Slots::recycle(&mut self.1.spare, self.0.take());
        *self.0 = n.into();
        Ok(())
    }

    fn visit_f64<E>(self, n: f64) -> Result<(), E> {
        Slots::recycle(&mut self.1.spare, self.0.take());
        *self.0 = n.into();
        Ok(())
    }

    fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<(), M::Error> {
        self.1.reuse(self.0, Value::is_object, || Value::Object(Default::default()));
        let fields = self.0.as_object_mut().unwrap();
        let mut end = self.2;
        while let Some(key) = map.next_key::<&str>()? {
            if end == self.1.keys.len() {
                self.1.keys.push(String::with_capacity(64));
                self.1.spare.reserve(self.1.keys.len());
                self.1.spare_keys.reserve(self.1.keys.len());
                self.1.removed.reserve(64);
            }
            key.clone_into(&mut self.1.keys[end]);
            end += 1;
            if !fields.contains_key(key) {
                let mut owned = self.1.spare_keys.pop().unwrap_or_default();
                key.clone_into(&mut owned);
                fields.insert(owned, Value::Null);
            }
            map.next_value_seed(Update(fields.get_mut(key).unwrap(), self.1, end, self.3))?;
        }
        let keys = &self.1.keys[self.2..end];
        let order = self.3;
        order.clear();
        order.extend(0..keys.len());
        order.sort_unstable_by(|&a, &b| keys[a].cmp(&keys[b]));
        while let Some(key) = fields.keys().find(|key| {
            order.binary_search_by(|&i| keys[i].cmp(key)).is_err()
        }) {
            key.clone_into(&mut self.1.removed);
            let (name, field) = fields.remove_entry(self.1.removed.as_str()).unwrap();
            self.1.spare_keys.push(name);
            Slots::recycle(&mut self.1.spare, field);
        }
        Ok(())
    }

    fn visit_seq<S: SeqAccess<'de>>(self, mut seq: S) -> Result<(), S::Error> {
        self.1.reuse(self.0, Value::is_array, || Value::Array(Vec::new()));
        let items = self.0.as_array_mut().unwrap();
        let mut i = 0;
        loop {
            let mut next = Value::Null;
            let slot = items.get_mut(i).unwrap_or(&mut next);
            if seq.next_element_seed(Update(slot, self.1, self.2, self.3))?.is_none() {
                while items.len() > i {
                    Slots::recycle(&mut self.1.spare, items.pop().unwrap());
                }
                return Ok(());
            }
            if i == items.len() {
                items.push(next);
            }
            i += 1;
        }
    }
}

#[test]
fn missing_fields_cannot_match_values_from_a_previous_record() {
    let mut record = RuleRecord::default();
    for _ in 0..3 {
        assert!(record.load(|s| s.push_str(r#"{"unit":"bytes","attributes":{"zone":"west"},"tags":["a","b"]}"#)));
        assert_eq!(record.value["unit"], "bytes");
        assert_eq!(record.value["attributes"]["zone"], "west");
        assert!(record.load(|s| s.push_str(r#"{"attributes":{},"tags":["a"]}"#)));
        assert!(record.value.get("unit").is_none());
        assert!(record.value["attributes"].as_object().unwrap().is_empty());
        assert_eq!(record.value["tags"], serde_json::json!(["a"]));
    }
}

#[test]
fn empty_log_attributes_allow_unmapped_fallback() {
    let mut record = RuleRecord::default();
    assert!(record.load(|s| s.push_str(r#"{"unmapped":{"log_attributes":{"zone":"west"}}}"#)));
    assert!(record.load(|s| s.push_str(r#"{"unmapped":{"log_attributes":{},"zone":"east"}}"#)));
    let clause = serde_json::json!({"attribute_equals":{"zone":"east"}});
    assert!(serviceradar_rule_index::event_matches(&record.value, clause.as_object().unwrap()));
    assert_eq!(record.value["unmapped"], serde_json::json!({"log_attributes":{}, "zone":"east"}));
}
