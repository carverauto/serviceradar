// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Borrowed projection of one gNMI SubscribeResponse after gRPC deframing.
//! The single-point profile rejects multi-member notifications as a whole.
//! A prefix can follow an update on the wire, so retain the two slices until
//! the full notification has been checked.

use prost::encoding::{WireType, decode_key, decode_length_delimiter, decode_varint};

pub const MAX_FRAME_BYTES: usize = 64 * 1024;
pub const MAX_INTERFACE_BYTES: usize = 128;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Leaf {
    InOctets,
    OutOctets,
    Mtu,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Sample<'a> {
    pub interface: &'a str,
    pub leaf: Leaf,
    pub value: u64,
    pub timestamp_ns: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Response<'a> {
    Sync,
    Sample(Sample<'a>),
}

pub fn valid_interface(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= MAX_INTERFACE_BYTES
        && name != "*"
        && name.trim() == name
        && !name.chars().any(char::is_control)
}

type Parsed<T> = Result<T, &'static str>;

/// Parse one complete message. All errors are fixed diagnostics, never device data.
pub fn parse(frame: &[u8]) -> Parsed<Response<'_>> {
    if frame.len() > MAX_FRAME_BYTES {
        return Err("oversized gNMI frame");
    }
    let mut response = None;
    let mut fields = Fields(frame);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 => once(&mut response, notification(field.bytes()?)?)?,
            3 if field.uint()? == 1 => once(&mut response, Response::Sync)?,
            3 => return Err("invalid sync response"),
            4 => return Err("gNMI error response"),
            5 => return Err("unsupported gNMI extension"),
            _ => {}
        }
    }
    response.ok_or("missing subscription response")
}

fn notification(bytes: &[u8]) -> Parsed<Response<'_>> {
    let (mut timestamp, mut prefix, mut update, mut atomic) = (None, None, None, None);
    let mut fields = Fields(bytes);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 => once(&mut timestamp, field.uint()?)?,
            2 => once(&mut prefix, field.bytes()?)?,
            4 => once(&mut update, field.bytes()?)?,
            5 => return Err("unsupported delete notification"),
            6 if field.uint()? <= 1 => once(&mut atomic, ())?,
            6 => return Err("invalid atomic flag"),
            _ => {}
        }
    }
    let timestamp_ns = timestamp
        .filter(|&ns| ns > 0 && ns <= i64::MAX as u64)
        .ok_or("invalid observation timestamp")?;
    let mut path = Path::default();
    path.extend(prefix.unwrap_or_default())?;
    let member = update.ok_or("empty notification")?;

    let (mut relative, mut value, mut duplicates) = (None, None, None);
    let mut fields = Fields(member);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 => once(&mut relative, field.bytes()?)?,
            2 => return Err("legacy gNMI value"),
            3 => once(&mut value, unsigned_value(field.bytes()?)?)?,
            4 if u32::try_from(field.uint()?).is_ok() => once(&mut duplicates, ())?,
            4 => return Err("invalid duplicate count"),
            _ => {}
        }
    }
    path.extend(relative.ok_or("missing update path")?)?;
    let Node::Leaf(leaf) = path.node else {
        return Err("incomplete OpenConfig leaf");
    };
    let value = value.ok_or("missing update value")?;
    if leaf == Leaf::Mtu && value > u64::from(u16::MAX) {
        return Err("out-of-range MTU");
    }
    Ok(Response::Sample(Sample {
        interface: path.interface.ok_or("missing interface key")?,
        leaf,
        value,
        timestamp_ns,
    }))
}

fn unsigned_value(bytes: &[u8]) -> Parsed<u64> {
    let mut value = None;
    let mut fields = Fields(bytes);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            3 => once(&mut value, field.uint()?)?,
            1 | 2 | 4..=14 => return Err("unsupported gNMI value type"),
            _ => {}
        }
    }
    value.ok_or("missing unsigned value")
}

#[derive(Default)]
enum Node {
    #[default]
    Root,
    Interfaces,
    Interface,
    State,
    Counters,
    Leaf(Leaf),
}

// Both the prefix and the relative path advance this same fixed-depth matcher.
#[derive(Default)]
struct Path<'a> {
    node: Node,
    interface: Option<&'a str>,
}

impl<'a> Path<'a> {
    fn extend(&mut self, bytes: &'a [u8]) -> Parsed<()> {
        let mut fields = Fields(bytes);
        let (mut origin, mut target) = (None, None);
        while let Some((tag, field)) = fields.next()? {
            match tag {
                1 => return Err("legacy gNMI path"),
                2 => once(&mut origin, field.text()?)?,
                3 => self.push(field.bytes()?)?,
                4 => once(&mut target, field.text()?)?,
                _ => {}
            }
        }
        if !matches!(origin, None | Some("" | "openconfig")) {
            return Err("unsupported gNMI origin");
        }
        // This profile dials one inventory device and never requests a proxy target.
        if !target.unwrap_or_default().is_empty() {
            return Err("unexpected gNMI target");
        }
        Ok(())
    }

    fn push(&mut self, bytes: &'a [u8]) -> Parsed<()> {
        let (mut name, mut key) = (None, None);
        let mut fields = Fields(bytes);
        while let Some((tag, field)) = fields.next()? {
            match tag {
                1 => once(&mut name, field.text()?)?,
                2 => once(&mut key, interface_key(field.bytes()?)?)?,
                _ => {}
            }
        }
        self.node = match (&self.node, name, key) {
            (Node::Root, Some("interfaces"), None) => Node::Interfaces,
            (Node::Interfaces, Some("interface"), Some(key)) => {
                self.interface = Some(key);
                Node::Interface
            }
            (Node::Interface, Some("state"), None) => Node::State,
            (Node::State, Some("mtu"), None) => Node::Leaf(Leaf::Mtu),
            (Node::State, Some("counters"), None) => Node::Counters,
            (Node::Counters, Some("in-octets"), None) => Node::Leaf(Leaf::InOctets),
            (Node::Counters, Some("out-octets"), None) => Node::Leaf(Leaf::OutOctets),
            _ => return Err("unsupported OpenConfig path"),
        };
        Ok(())
    }
}

fn interface_key(bytes: &[u8]) -> Parsed<&str> {
    let (mut name, mut value) = (None, None);
    let mut fields = Fields(bytes);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 => once(&mut name, field.text()?)?,
            2 => once(&mut value, field.text()?)?,
            _ => {}
        }
    }
    match (name, value) {
        (Some("name"), Some(value)) if valid_interface(value) => Ok(value),
        _ => Err("invalid interface key"),
    }
}

// Never apply protobuf's last-one-wins semantics to ambiguous attributes or
// oneof members. The single-point profile also uses this for update.
fn once<T>(slot: &mut Option<T>, value: T) -> Parsed<()> {
    if slot.replace(value).is_some() {
        return Err("multiple gNMI fields");
    }
    Ok(())
}

// Keep prost's checked tags and varints, but lend length-delimited fields
// to the fixed-depth profile instead of allocating nested messages and maps.
struct Fields<'a>(&'a [u8]);

impl<'a> Fields<'a> {
    fn next(&mut self) -> Parsed<Option<(u32, Field<'a>)>> {
        if self.0.is_empty() {
            return Ok(None);
        }
        let (tag, wire) = decode_key(&mut self.0).map_err(|_| "invalid protobuf key")?;
        let field = match wire {
            WireType::Varint => {
                Field::Uint(decode_varint(&mut self.0).map_err(|_| "invalid varint")?)
            }
            WireType::LengthDelimited => {
                let len = decode_length_delimiter(&mut self.0).map_err(|_| "invalid length")?;
                Field::Bytes(self.take(len)?)
            }
            WireType::ThirtyTwoBit | WireType::SixtyFourBit => {
                self.take(if wire == WireType::ThirtyTwoBit { 4 } else { 8 })?;
                Field::Fixed
            }
            WireType::StartGroup | WireType::EndGroup => return Err("unsupported protobuf group"),
        };
        Ok(Some((tag, field)))
    }

    fn take(&mut self, len: usize) -> Parsed<&'a [u8]> {
        let (data, tail) = self
            .0
            .split_at_checked(len)
            .ok_or("truncated protobuf field")?;
        self.0 = tail;
        Ok(data)
    }
}

#[derive(Clone, Copy)]
enum Field<'a> {
    Bytes(&'a [u8]),
    Uint(u64),
    Fixed,
}

impl<'a> Field<'a> {
    fn bytes(self) -> Parsed<&'a [u8]> {
        match self {
            Self::Bytes(bytes) => Ok(bytes),
            _ => Err("expected length-delimited field"),
        }
    }

    fn text(self) -> Parsed<&'a str> {
        std::str::from_utf8(self.bytes()?).map_err(|_| "invalid UTF-8")
    }

    fn uint(self) -> Parsed<u64> {
        match self {
            Self::Uint(value) => Ok(value),
            _ => Err("expected varint"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::gnmi::{
        Notification, Path as GnmiPath, PathElem, SubscribeResponse, TypedValue, Update,
        subscribe_response::Response as Body, typed_value::Value,
    };
    use prost::Message;

    fn frame(body: Body) -> Vec<u8> {
        SubscribeResponse {
            response: Some(body),
            ..Default::default()
        }
        .encode_to_vec()
    }

    fn observation(interface: &str, leaf: &str, split: usize, value: Value) -> Notification {
        let mut elements = vec!["interfaces", "interface", "state"];
        if leaf != "mtu" {
            elements.push("counters");
        }
        elements.push(leaf);
        let mut elem: Vec<_> = elements
            .into_iter()
            .map(|name| PathElem {
                name: name.into(),
                ..Default::default()
            })
            .collect();
        elem[1].key.insert("name".into(), interface.into());
        let relative = elem.split_off(split);
        Notification {
            timestamp: 1_800_000_000_000_000_123,
            prefix: Some(GnmiPath {
                origin: "openconfig".into(),
                elem,
                ..Default::default()
            }),
            update: vec![Update {
                path: Some(GnmiPath {
                    elem: relative,
                    ..Default::default()
                }),
                val: Some(TypedValue { value: Some(value) }),
                ..Default::default()
            }],
            ..Default::default()
        }
    }

    #[test]
    fn projects_generated_frames_at_each_prefix_boundary() {
        for (leaf, name, value, depth) in [
            (Leaf::InOctets, "in-octets", 9_007_199_254_740_993, 5),
            (Leaf::OutOctets, "out-octets", u64::MAX, 5),
            (Leaf::Mtu, "mtu", 1500, 4),
        ] {
            for split in 0..=depth {
                let input = frame(Body::Update(observation(
                    "test/1",
                    name,
                    split,
                    Value::UintVal(value),
                )));
                assert_eq!(
                    parse(&input),
                    Ok(Response::Sample(Sample {
                        interface: "test/1",
                        leaf,
                        value,
                        timestamp_ns: 1_800_000_000_000_000_123,
                    }))
                );
            }
        }
    }

    #[test]
    fn rejects_ambiguous_identity_invalid_types_and_partial_atomic_groups() {
        let valid = observation("test/2", "mtu", 2, Value::UintVal(1500));
        let mut cases = vec![
            observation("test/2", "mtu", 2, Value::UintVal(65_536)),
            observation("test/2", "mtu", 2, Value::JsonVal(b"1500".to_vec())),
            Notification {
                timestamp: -1,
                ..valid.clone()
            },
            Notification {
                atomic: true,
                update: vec![valid.update[0].clone(), valid.update[0].clone()],
                ..valid.clone()
            },
        ];
        for key in [
            "",
            " test/2",
            "test/2\u{2003}",
            "*",
            "test\0",
            &"x".repeat(MAX_INTERFACE_BYTES + 1),
        ] {
            cases.push(observation(key, "mtu", 2, Value::UintVal(1500)));
        }
        let mut extra_key = valid.clone();
        extra_key.prefix.as_mut().unwrap().elem[1]
            .key
            .insert("other".into(), "x".into());
        cases.push(extra_key);
        let mut wrong_origin = valid.clone();
        wrong_origin.update[0].path.as_mut().unwrap().origin = "other".into();
        cases.push(wrong_origin);
        let mut wrong_target = valid;
        wrong_target.prefix.as_mut().unwrap().target = "other".into();
        cases.push(wrong_target);
        for case in cases {
            assert!(parse(&frame(Body::Update(case))).is_err());
        }
    }

    #[test]
    fn control_frames_cannot_be_mistaken_for_samples() {
        let sync = frame(Body::SyncResponse(true));
        assert_eq!(parse(&sync), Ok(Response::Sync));
        assert!(parse(&frame(Body::SyncResponse(false))).is_err());
        let input = observation("test/3", "in-octets", 2, Value::UintVal(0));
        let mut ambiguous = frame(Body::Update(input.clone()));
        ambiguous.extend_from_slice(&sync);
        assert!(parse(&ambiguous).is_err());

        let mut delete_only = input.clone();
        delete_only.update.clear();
        delete_only.delete.push(GnmiPath::default());
        assert_eq!(
            parse(&frame(Body::Update(delete_only))),
            Err("unsupported delete notification")
        );

        let mut mixed = input;
        mixed.delete.push(GnmiPath::default());
        assert_eq!(
            parse(&frame(Body::Update(mixed))),
            Err("unsupported delete notification")
        );

        let sync_malformed_ext = [0x18, 0x01, 0x2a, 0x01, 0xff];
        assert_eq!(
            parse(&sync_malformed_ext),
            Err("unsupported gNMI extension")
        );

        let mut sample_malformed_ext = frame(Body::Update(observation(
            "test/3",
            "in-octets",
            2,
            Value::UintVal(7),
        )));
        sample_malformed_ext.extend_from_slice(&[0x2a, 0x01, 0xff]);
        assert_eq!(
            parse(&sample_malformed_ext),
            Err("unsupported gNMI extension")
        );

        let mut sample_wrong_wire_ext = frame(Body::Update(observation(
            "test/3",
            "in-octets",
            2,
            Value::UintVal(7),
        )));
        sample_wrong_wire_ext.extend_from_slice(&[0x28, 0x01]);
        assert_eq!(
            parse(&sample_wrong_wire_ext),
            Err("unsupported gNMI extension")
        );
    }

    #[test]
    fn rejects_truncation_and_skips_unknown_fields() {
        let mut input = frame(Body::Update(observation(
            "test/4",
            "out-octets",
            3,
            Value::UintVal(12),
        )));
        for end in 0..input.len() {
            assert!(parse(&input[..end]).is_err());
        }
        input.extend_from_slice(&[0xa2, 0x06, 2, 0xff, 0xff]); // unknown field 100
        assert!(matches!(
            parse(&input),
            Ok(Response::Sample(Sample { value: 12, .. }))
        ));
        input.resize(MAX_FRAME_BYTES + 1, 0);
        assert_eq!(parse(&input), Err("oversized gNMI frame"));
    }
}
