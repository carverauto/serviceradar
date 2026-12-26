use serde::de::{DeserializeSeed, Deserializer, MapAccess, SeqAccess, Visitor};
use serde_json::Value;

#[derive(Default)]
pub(super) struct RuleRecord {
    pub json: String,
    pub value: Value,
    pub indexes: Vec<usize>,
    keys: Vec<String>,
}

impl RuleRecord {
    pub fn load(&mut self, encode: impl FnOnce(&mut String)) -> bool {
        self.json.clear();
        encode(&mut self.json);
        let mut decoder = serde_json::Deserializer::from_str(&self.json);
        let seed = Update(&mut self.value, &mut self.keys, 0, &mut self.indexes);
        seed.deserialize(&mut decoder).is_ok() && decoder.end().is_ok()
    }
}

struct Update<'a>(&'a mut Value, &'a mut Vec<String>, usize, &'a mut Vec<usize>);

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
        match self.0 {
            Value::String(text) => s.clone_into(text),
            slot => *slot = Value::String(s.into()),
        }
        Ok(())
    }

    fn visit_bool<E>(self, b: bool) -> Result<(), E> {
        *self.0 = b.into();
        Ok(())
    }

    fn visit_unit<E>(self) -> Result<(), E> {
        *self.0 = Value::Null;
        Ok(())
    }

    fn visit_u64<E>(self, n: u64) -> Result<(), E> {
        *self.0 = n.into();
        Ok(())
    }

    fn visit_i64<E>(self, n: i64) -> Result<(), E> {
        *self.0 = n.into();
        Ok(())
    }

    fn visit_f64<E>(self, n: f64) -> Result<(), E> {
        *self.0 = n.into();
        Ok(())
    }

    fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<(), M::Error> {
        if !self.0.is_object() {
            *self.0 = Value::Object(Default::default());
        }
        let fields = self.0.as_object_mut().unwrap();
        let mut end = self.2;
        while let Some(key) = map.next_key::<&str>()? {
            if end == self.1.len() {
                self.1.push(String::new());
            }
            key.clone_into(&mut self.1[end]);
            end += 1;
            if !fields.contains_key(key) {
                fields.insert(key.into(), Value::Null);
            }
            map.next_value_seed(Update(fields.get_mut(key).unwrap(), self.1, end, self.3))?;
        }
        let keys = &self.1[self.2..end];
        let order = self.3;
        order.clear();
        order.extend(0..keys.len());
        order.sort_unstable_by(|&a, &b| keys[a].cmp(&keys[b]));
        fields.retain(|key, _| order.binary_search_by(|&i| keys[i].cmp(key)).is_ok());
        Ok(())
    }

    fn visit_seq<S: SeqAccess<'de>>(self, mut seq: S) -> Result<(), S::Error> {
        if !self.0.is_array() {
            *self.0 = Value::Array(Vec::new());
        }
        let items = self.0.as_array_mut().unwrap();
        let mut i = 0;
        loop {
            let mut next = Value::Null;
            let slot = items.get_mut(i).unwrap_or(&mut next);
            if seq.next_element_seed(Update(slot, self.1, self.2, self.3))?.is_none() {
                items.truncate(i);
                return Ok(());
            }
            if i == items.len() {
                items.push(next);
            }
            i += 1;
        }
    }
}
