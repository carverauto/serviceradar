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
        let mut decoder = Decoder {
            rest: &self.json,
            slots: &mut self.slots,
            order: &mut self.indexes,
        };
        decoder.read(&mut self.value, 0, 0).is_some() && decoder.peek().is_none()
    }
}

struct Decoder<'a> {
    rest: &'a str,
    slots: &'a mut Slots,
    order: &'a mut Vec<usize>,
}

impl Decoder<'_> {
    fn peek(&mut self) -> Option<u8> {
        self.rest = self.rest.trim_start_matches([' ', '\t', '\n', '\r']);
        self.rest.as_bytes().first().copied()
    }

    fn take(&mut self, byte: u8) -> bool {
        if self.peek() != Some(byte) {
            return false;
        }
        self.rest = &self.rest[1..];
        true
    }

    fn read(&mut self, value: &mut Value, base: usize, depth: usize) -> Option<()> {
        match self.peek()? {
            b'"' => {
                self.slots.reuse(value, Value::is_string, || Value::String(String::new()));
                let Value::String(text) = value else { unreachable!() };
                read_string(&mut self.rest, text)
            }
            b'{' | b'[' if depth >= 127 => None,
            b'{' => self.object(value, base, depth + 1),
            b'[' => self.array(value, base, depth + 1),
            b'n' | b'f' | b't' | b'-' | b'0'..=b'9' => {
                let mut scalar = serde_json::Deserializer::from_str(self.rest).into_iter::<Value>();
                let next = scalar.next()?.ok()?;
                self.rest = &self.rest[scalar.byte_offset()..];
                Slots::recycle(&mut self.slots.spare, std::mem::replace(value, next));
                Some(())
            }
            _ => None,
        }
    }

    fn object(&mut self, value: &mut Value, base: usize, depth: usize) -> Option<()> {
        self.rest = &self.rest[1..];
        self.slots.reuse(value, Value::is_object, || Value::Object(Default::default()));
        let fields = value.as_object_mut()?;
        let mut end = base;
        while !self.take(b'}') {
            if end != base && !self.take(b',') {
                return None;
            }
            self.peek()?;
            if end == self.slots.keys.len() {
                self.slots.keys.push(String::with_capacity(64));
                self.slots.spare.reserve(self.slots.keys.len());
                self.slots.spare_keys.reserve(self.slots.keys.len());
                self.slots.removed.reserve(64);
            }
            let key = &mut self.slots.keys[end];
            read_string(&mut self.rest, key)?;
            end += 1;
            if !fields.contains_key(key.as_str()) {
                let mut owned = self.slots.spare_keys.pop().unwrap_or_default();
                owned.clone_from(key);
                fields.insert(owned, Value::Null);
            }
            let field = fields.get_mut(key.as_str())?;
            if !self.take(b':') {
                return None;
            }
            self.read(field, end, depth)?;
        }
        let keys = &self.slots.keys[base..end];
        let order = &mut *self.order;
        order.clear();
        order.extend(0..keys.len());
        order.sort_unstable_by(|&a, &b| keys[a].cmp(&keys[b]));
        while let Some(key) = fields.keys().find(|key| {
            order.binary_search_by(|&i| keys[i].cmp(key)).is_err()
        }) {
            key.clone_into(&mut self.slots.removed);
            let (name, field) = fields.remove_entry(self.slots.removed.as_str()).unwrap();
            self.slots.spare_keys.push(name);
            Slots::recycle(&mut self.slots.spare, field);
        }
        Some(())
    }

    fn array(&mut self, value: &mut Value, base: usize, depth: usize) -> Option<()> {
        self.rest = &self.rest[1..];
        self.slots.reuse(value, Value::is_array, || Value::Array(Vec::new()));
        let items = value.as_array_mut()?;
        let mut i = 0;
        while !self.take(b']') {
            if i > 0 && !self.take(b',') {
                return None;
            }
            if i == items.len() {
                items.push(Value::Null);
            }
            self.read(&mut items[i], base, depth)?;
            i += 1;
        }
        for old in items.drain(i..) {
            Slots::recycle(&mut self.slots.spare, old);
        }
        Some(())
    }
}

fn hex_unit(rest: &mut &str) -> Option<u16> {
    let digits = rest.get(..4)?;
    if !digits.as_bytes().iter().all(u8::is_ascii_hexdigit) {
        return None;
    }
    *rest = &rest[4..];
    u16::from_str_radix(digits, 16).ok()
}

fn read_string(rest: &mut &str, dst: &mut String) -> Option<()> {
    *rest = rest.strip_prefix('"')?;
    dst.clear();
    loop {
        let n = rest.bytes().position(|b| matches!(b, b'"' | b'\\' | 0..=31))?;
        dst.push_str(&rest[..n]);
        let delimiter = rest.as_bytes()[n];
        *rest = &rest[n + 1..];
        match delimiter {
            b'"' => return Some(()),
            b'\\' => {}
            _ => return None,
        }
        let escape = *rest.as_bytes().first()?;
        *rest = rest.get(1..)?;
        dst.push(match escape {
            b'"' | b'\\' | b'/' => escape as char,
            b'b' => '\x08',
            b'f' => '\x0c',
            b'n' => '\n',
            b'r' => '\r',
            b't' => '\t',
            b'u' => {
                let first = hex_unit(rest)?;
                if (0xd800..=0xdbff).contains(&first) {
                    *rest = rest.strip_prefix("\\u")?;
                    char::decode_utf16([first, hex_unit(rest)?]).next()?.ok()?
                } else {
                    char::from_u32(u32::from(first))?
                }
            }
            _ => return None,
        });
    }
}

#[test]
fn escaped_keys_and_values_decode_without_changing_candidate_json() {
    let mut record = RuleRecord::default();
    let json = r#"{"a\"b": ["\"line\"\n\\\t\u00e9\uD83D\uDE80",true,null,-1.25e2]}"#;
    for _ in 0..2 {
        assert!(record.load(|s| s.push_str(json)));
        assert_eq!(record.json, json);
        assert_eq!(record.value["a\"b"], serde_json::json!(["\"line\"\n\\\té🚀", true, null, -125.0]));
    }
    for invalid in [r#""\uD800""#, r#""\uDC00""#, r#""\uD800\u0041""#, r#""\q""#, "[1,]", "{}x"] {
        assert!(!record.load(|s| s.push_str(invalid)));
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
