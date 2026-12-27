use serde_json::Value;

#[derive(Default)]
pub(super) struct RuleRecord {
    pub json: String,
    pub value: Value,
    pub indexes: Vec<usize>,
    slots: Slots,
}

#[derive(Default)]
struct Slot {
    key: String,
    value: Value,
    end: usize,
    shadowed: bool,
    text: String,
    items: Vec<Value>,
}

#[derive(Default)]
struct Slots {
    fields: Vec<Slot>,
    objects: Vec<serde_json::Map<String, Value>>,
}

impl Slots {
    fn recycle(&mut self, index: usize, value: Value) {
        let mut child = index + 1;
        match value {
            Value::String(text) => self.fields[index].text = text,
            Value::Array(mut items) => {
                for item in items.drain(..) {
                    self.recycle(child, item);
                    child = self.fields[child].end;
                }
                self.fields[index].items = items;
            }
            Value::Object(mut fields) if !fields.is_empty() => {
                while child < self.fields[index].end {
                    if !self.fields[child].shadowed
                        && let Some(value) = fields.get_mut(&self.fields[child].key)
                    {
                        self.recycle(child, value.take());
                    }
                    child = self.fields[child].end;
                }
                self.objects.push(fields);
            }
            _ => {}
        }
    }

    fn object(&mut self, order: &mut Vec<usize>, mut child: usize, end: usize) -> Value {
        if child == end {
            return Value::Object(Default::default());
        }
        let fields = &self.fields;
        order.clear();
        while child < end {
            order.push(child);
            child = fields[child].end;
        }
        order.sort_unstable_by(|&a, &b| fields[a].key.cmp(&fields[b].key).then(b.cmp(&a)));
        order.dedup_by(|a, b| {
            let duplicate = self.fields[*a].key == self.fields[*b].key;
            self.fields[*a].shadowed = duplicate;
            duplicate
        });
        let fields = &self.fields;
        let layout = self.objects.iter().rposition(|obj| {
            obj.len() == order.len() && obj.keys().eq(order.iter().map(|&i| &fields[i].key))
        });
        let mut obj = match layout {
            Some(i) => self.objects.swap_remove(i),
            None => order.iter().map(|&i| (fields[i].key.clone(), Value::Null)).collect(),
        };
        for (field, &i) in obj.values_mut().zip(order.iter()) {
            *field = self.fields[i].value.take();
        }
        Value::Object(obj)
    }
}

impl RuleRecord {
    pub fn load(&mut self, encode: impl FnOnce(&mut String)) -> bool {
        self.json.clear();
        encode(&mut self.json);
        self.slots.recycle(0, self.value.take());
        let mut decoder = Decoder {
            rest: &self.json,
            slots: &mut self.slots,
            order: &mut self.indexes,
            used: 0,
        };
        let loaded = decoder.read(0).is_some() && decoder.peek().is_none();
        if loaded {
            self.value = self.slots.fields[0].value.take();
        }
        let mut remaining = self.slots.fields.len();
        self.slots.objects.retain(|obj| {
            if obj.len() > remaining {
                return false;
            }
            remaining -= obj.len();
            true
        });
        self.slots.objects.reserve(self.slots.fields.len());
        loaded
    }
}

struct Decoder<'a> {
    rest: &'a str,
    slots: &'a mut Slots,
    order: &'a mut Vec<usize>,
    used: usize,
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

    fn read(&mut self, depth: usize) -> Option<()> {
        let index = self.used;
        if index == self.slots.fields.len() {
            self.slots.fields.push(Slot::default());
        }
        self.slots.fields[index].shadowed = false;
        self.used += 1;
        let value = match self.peek()? {
            b'"' => {
                let mut text = std::mem::take(&mut self.slots.fields[index].text);
                read_string(&mut self.rest, &mut text)?;
                Value::String(text)
            }
            b'{' | b'[' if depth >= 127 => return None,
            b'{' => {
                self.rest = &self.rest[1..];
                while !self.take(b'}') {
                    if self.used != index + 1 && !self.take(b',') {
                        return None;
                    }
                    self.peek()?;
                    let child = self.used;
                    if child == self.slots.fields.len() {
                        self.slots.fields.push(Slot::default());
                    }
                    read_string(&mut self.rest, &mut self.slots.fields[child].key)?;
                    if !self.take(b':') {
                        return None;
                    }
                    self.read(depth + 1)?;
                }
                self.slots.object(self.order, index + 1, self.used)
            }
            b'[' => {
                self.rest = &self.rest[1..];
                let mut items = std::mem::take(&mut self.slots.fields[index].items);
                while !self.take(b']') {
                    if !items.is_empty() && !self.take(b',') {
                        return None;
                    }
                    let child = self.used;
                    self.read(depth + 1)?;
                    items.push(self.slots.fields[child].value.take());
                }
                Value::Array(items)
            }
            b'n' | b'f' | b't' | b'-' | b'0'..=b'9' => {
                let mut scalar = serde_json::Deserializer::from_str(self.rest).into_iter::<Value>();
                let next = scalar.next()?.ok()?;
                self.rest = &self.rest[scalar.byte_offset()..];
                next
            }
            _ => return None,
        };
        self.slots.fields[index].end = self.used;
        self.slots.fields[index].value = value;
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

#[test]
fn only_the_last_duplicate_field_participates_in_reuse() {
    let mut record = RuleRecord::default();
    for _ in 0..3 {
        assert!(record.load(|s| s.push_str(r#"{"a":1,"a":[{"zone":"east"}],"b":true}"#)));
        assert_eq!(record.value, serde_json::json!({"a":[{"zone":"east"}],"b":true}));
    }
}
