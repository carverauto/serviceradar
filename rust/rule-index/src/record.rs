use serde::ser::{Serialize, SerializeMap, SerializeSeq, Serializer};
use serde_json::Value;

#[derive(Default, Debug)]
struct Slot {
    key: String,
    text: Value,
    scalar: Value,
    kind: u8,
    span: std::ops::Range<usize>,
    len: usize,
    first: usize,
    next: usize,
}

#[derive(Default, Debug)]
pub struct RecordArena {
    slots: Vec<Slot>,
    order: Vec<usize>,
    used: usize,
    pub duplicate_root_keys: bool,
}

#[derive(Clone, Copy, Debug)]
pub struct Node<'a>(Repr<'a>);

#[derive(Clone, Copy, Debug)]
enum Repr<'a> {
    Json(&'a Value),
    Flat(&'a [Slot]),
}

impl<'a> From<&'a Value> for Node<'a> {
    fn from(value: &'a Value) -> Self {
        Self(Repr::Json(value))
    }
}

impl<'a> Node<'a> {
    fn flat(slots: &'a [Slot]) -> Self {
        let head = &slots[0];
        match head.kind {
            b'{' | b'[' => Self(Repr::Flat(&slots[..head.len])),
            b'"' => (&head.text).into(),
            _ => (&head.scalar).into(),
        }
    }

    pub fn scalar(self) -> Option<&'a Value> {
        match self.0 {
            Repr::Json(v) => Some(v),
            _ => None,
        }
    }

    pub(crate) fn empty() -> Self {
        static EMPTY: std::sync::LazyLock<Value> =
            std::sync::LazyLock::new(|| Value::Object(Default::default()));
        Self::from(&*EMPTY)
    }

    pub fn as_str(self) -> Option<&'a str> {
        self.scalar()?.as_str()
    }

    pub(crate) fn as_f64(self) -> Option<f64> {
        self.scalar()?.as_f64()
    }

    pub fn is_object(self) -> bool {
        match self.0 {
            Repr::Json(v) => v.is_object(),
            Repr::Flat(s) => s[0].kind == b'{',
        }
    }

    pub fn raw_container(self, json: &'a str) -> Option<&'a str> {
        let Repr::Flat(slots) = self.0 else {
            return None;
        };
        json.get(slots[0].span.clone())
    }

    pub fn as_object(self) -> Option<Self> {
        self.is_object().then_some(self)
    }

    pub fn is_null(self) -> bool {
        self.scalar().is_some_and(Value::is_null)
    }

    pub fn is_empty(self) -> bool {
        match self.0 {
            Repr::Json(v) => v.as_object().is_some_and(|m| m.is_empty()),
            Repr::Flat(s) => s.len() == 1,
        }
    }

    pub fn write_json(self, dst: &mut String) {
        struct Output<'a>(&'a mut String);
        impl std::io::Write for Output<'_> {
            fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
                self.0
                    .push_str(std::str::from_utf8(bytes).map_err(std::io::Error::other)?);
                Ok(bytes.len())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        serde_json::to_writer(Output(dst), &self).expect("JSON record");
    }

    pub fn for_each_field(self, mut visit: impl FnMut(&'a str, Self)) {
        match self.0 {
            Repr::Json(Value::Object(map)) => {
                for (key, value) in map {
                    visit(key, Self::from(value));
                }
            }
            Repr::Flat(s) if self.is_object() => {
                for (key, value) in children(s) {
                    visit(key, value);
                }
            }
            _ => {}
        }
    }

    pub fn get(self, key: &str) -> Option<Self> {
        match self.0 {
            Repr::Json(v) => v.get(key).map(Self::from),
            Repr::Flat(s) if s[0].kind == b'{' => {
                children(s).find_map(|(k, v)| (k == key).then_some(v))
            }
            _ => None,
        }
    }
}

fn children(slots: &[Slot]) -> impl Iterator<Item = (&str, Node<'_>)> {
    let mut i = slots[0].first;
    std::iter::from_fn(move || {
        if i == 0 {
            return None;
        }
        let child = &slots[i..];
        i = child[0].next;
        Some((child[0].key.as_str(), Node::flat(child)))
    })
}

impl PartialEq<Value> for Node<'_> {
    fn eq(&self, other: &Value) -> bool {
        match self.0 {
            Repr::Json(v) => v == other,
            Repr::Flat(s) if self.is_object() => other.as_object().is_some_and(|map| {
                children(s).count() == map.len()
                    && children(s).all(|(k, v)| map.get(k).is_some_and(|expected| v.eq(expected)))
            }),
            Repr::Flat(s) => other.as_array().is_some_and(|a| {
                children(s).count() == a.len()
                    && children(s).zip(a).all(|((_, v), expected)| v.eq(expected))
            }),
        }
    }
}

impl Serialize for Node<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self.0 {
            Repr::Json(v) => v.serialize(serializer),
            Repr::Flat(s) if self.is_object() => {
                let mut map = serializer.serialize_map(None)?;
                for (key, value) in children(s) {
                    map.serialize_entry(key, &value)?;
                }
                map.end()
            }
            Repr::Flat(s) => {
                let mut seq = serializer.serialize_seq(None)?;
                for (_, value) in children(s) {
                    seq.serialize_element(&value)?;
                }
                seq.end()
            }
        }
    }
}

impl RecordArena {
    pub fn root(&self) -> Node<'_> {
        if self.used == 0 {
            return Node::from(&Value::Null);
        }
        Node::flat(&self.slots[..self.used])
    }

    pub fn decode(&mut self, json: &str) -> bool {
        self.used = 0;
        self.duplicate_root_keys = false;
        let mut decoder = Decoder {
            rest: json,
            size: json.len(),
            arena: self,
        };
        if decoder.read(0, false).is_some() && decoder.peek().is_none() {
            true
        } else {
            self.used = 0;
            false
        }
    }

    fn link(&mut self, index: usize) {
        let slots = &mut self.slots;
        let order = &mut self.order;
        order.clear();
        let mut child = index + 1;
        while child < self.used {
            order.push(child);
            child += slots[child].len;
        }
        if slots[index].kind == b'{' {
            order.sort_unstable_by(|&a, &b| slots[a].key.cmp(&slots[b].key).then(b.cmp(&a)));
            let count = order.len();
            order.dedup_by(|a, b| slots[*a].key == slots[*b].key);
            if index == 0 {
                self.duplicate_root_keys = order.len() != count;
            }
        }
        let mut next = 0;
        for &i in order.iter().rev() {
            slots[i].next = next;
            next = i - index;
        }
        slots[index].first = next;
    }
}

struct Decoder<'a> {
    rest: &'a str,
    size: usize,
    arena: &'a mut RecordArena,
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

    fn read(&mut self, depth: usize, keyed: bool) -> Option<()> {
        let index = self.arena.used;
        if index == self.arena.slots.len() {
            self.arena.slots.push(Slot::default());
        }
        self.arena.used += 1;
        if keyed {
            self.peek()?;
            read_string(&mut self.rest, &mut self.arena.slots[index].key)?;
            if !self.take(b':') {
                return None;
            }
        }
        let kind = self.peek()?;
        self.arena.slots[index].kind = kind;
        match kind {
            b'"' => {
                let text = &mut self.arena.slots[index].text;
                if text.is_null() {
                    *text = Value::String(String::new());
                }
                let Value::String(dst) = text else {
                    unreachable!()
                };
                read_string(&mut self.rest, dst)?;
            }
            b'{' | b'[' if depth >= 127 => return None,
            b'{' | b'[' => {
                let start = self.size - self.rest.len();
                self.rest = &self.rest[1..];
                let close = if kind == b'{' { b'}' } else { b']' };
                while !self.take(close) {
                    if self.arena.used != index + 1 && !self.take(b',') {
                        return None;
                    }
                    self.read(depth + 1, kind == b'{')?;
                }
                self.arena.slots[index].span = start..self.size - self.rest.len();
                self.arena.link(index);
            }
            b'n' | b'f' | b't' | b'-' | b'0'..=b'9' => {
                let mut scalar = serde_json::Deserializer::from_str(self.rest).into_iter::<Value>();
                self.arena.slots[index].scalar = scalar.next()?.ok()?;
                self.rest = &self.rest[scalar.byte_offset()..];
            }
            _ => return None,
        }
        self.arena.slots[index].len = self.arena.used - index;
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
        let n = rest
            .bytes()
            .position(|b| matches!(b, b'"' | b'\\' | 0..=31))?;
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
