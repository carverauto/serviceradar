// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Borrowed projection of gNMI SubscribeResponse frames after gRPC deframing.
//! `parse` enforces the single-update profile. `visit` streams multi-update
//! notifications with all-or-nothing pre-validation before any callback runs.

use crate::wire::Fields;

pub const MAX_FRAME_BYTES: usize = 64 * 1024;
pub const MAX_INTERFACE_BYTES: usize = 128;

const INLINE_UPDATES: usize = 64;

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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VisitOutcome {
    Sync,
    Samples { count: usize, atomic: bool },
}

const EMPTY_SAMPLE: Sample<'static> = Sample {
    interface: "",
    leaf: Leaf::InOctets,
    value: 0,
    timestamp_ns: 0,
};

#[inline]
pub fn valid_interface(name: &str) -> bool {
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.len() > MAX_INTERFACE_BYTES || bytes == b"*" {
        return false;
    }
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b >= 0x80 {
            return name.trim() == name && !name.chars().any(char::is_control);
        }
        if b < 0x20 || b == 0x7f {
            return false;
        }
        i += 1;
    }
    bytes[0] != b' ' && bytes[bytes.len() - 1] != b' '
}

pub type Parsed<T> = Result<T, &'static str>;

/// Parse one complete single-update message or SyncResponse.
/// All errors are fixed diagnostics, never device data.
pub fn parse(frame: &[u8]) -> Parsed<Response<'_>> {
    match decode_top(frame)? {
        Top::Sync => Ok(Response::Sync),
        Top::Notif(bytes) => parse_single_notification(bytes),
    }
}

/// Validate one complete message (SyncResponse or 1..=N update Notification)
/// before invoking `on_sample` for any sample. Zero heap allocations.
pub fn visit<'a, F>(frame: &'a [u8], on_sample: &mut F) -> Parsed<VisitOutcome>
where
    F: FnMut(Sample<'a>) -> Parsed<()>,
{
    match decode_top(frame)? {
        Top::Sync => Ok(VisitOutcome::Sync),
        Top::Notif(bytes) => visit_notification(bytes, on_sample),
    }
}

#[derive(Clone, Copy)]
enum Top<'a> {
    Sync,
    Notif(&'a [u8]),
}

#[inline]
fn decode_top(frame: &[u8]) -> Parsed<Top<'_>> {
    if frame.len() > MAX_FRAME_BYTES {
        return Err("oversized gNMI frame");
    }
    let mut response = None;
    let mut fields = Fields(frame);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 => once(&mut response, Top::Notif(field.bytes()?))?,
            3 if field.uint()? == 1 => once(&mut response, Top::Sync)?,
            3 => return Err("invalid sync response"),
            4 => return Err("gNMI error response"),
            5 => return Err("unsupported gNMI extension"),
            _ => {}
        }
    }
    response.ok_or("missing subscription response")
}

fn parse_single_notification(bytes: &[u8]) -> Parsed<Response<'_>> {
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
    let timestamp_ns = validate_timestamp(timestamp)?;
    let mut base_path = Path::default();
    base_path.extend(prefix.unwrap_or_default())?;
    let member = update.ok_or("empty notification")?;
    Ok(Response::Sample(decode_update(
        member,
        base_path,
        timestamp_ns,
    )?))
}

fn visit_notification<'a, F>(bytes: &'a [u8], on_sample: &mut F) -> Parsed<VisitOutcome>
where
    F: FnMut(Sample<'a>) -> Parsed<()>,
{
    let (mut timestamp, mut prefix, mut atomic) = (None, None, None);
    let mut first_update: Option<&'a [u8]> = None;
    let mut update_count = 0usize;
    let mut fields = Fields(bytes);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 => once(&mut timestamp, field.uint()?)?,
            2 => once(&mut prefix, field.bytes()?)?,
            4 => {
                let member = field.bytes()?;
                if first_update.is_none() {
                    first_update = Some(member);
                }
                update_count += 1;
                if update_count == 2 {
                    return visit_notification_multi(
                        bytes,
                        fields,
                        timestamp,
                        prefix,
                        atomic,
                        first_update.unwrap_or_default(),
                        member,
                        on_sample,
                    );
                }
            }
            5 => return Err("unsupported delete notification"),
            6 => {
                let flag = field.uint()?;
                if flag > 1 {
                    return Err("invalid atomic flag");
                }
                once(&mut atomic, flag == 1)?;
            }
            _ => {}
        }
    }
    let timestamp_ns = validate_timestamp(timestamp)?;
    let mut base_path = Path::default();
    base_path.extend(prefix.unwrap_or_default())?;
    let member = first_update.ok_or("empty notification")?;
    let sample = decode_update(member, base_path, timestamp_ns)?;
    on_sample(sample)?;
    Ok(VisitOutcome::Samples {
        count: 1,
        atomic: atomic.unwrap_or(false),
    })
}

#[allow(clippy::too_many_arguments)]
fn visit_notification_multi<'a, F>(
    bytes: &'a [u8],
    mut rest: Fields<'a>,
    mut timestamp: Option<u64>,
    mut prefix: Option<&'a [u8]>,
    mut atomic: Option<bool>,
    first: &'a [u8],
    second: &'a [u8],
    on_sample: &mut F,
) -> Parsed<VisitOutcome>
where
    F: FnMut(Sample<'a>) -> Parsed<()>,
{
    let mut inline_updates = [&[][..]; INLINE_UPDATES];
    inline_updates[0] = first;
    inline_updates[1] = second;
    let mut update_count = 2usize;
    while let Some((tag, field)) = rest.next()? {
        match tag {
            1 => once(&mut timestamp, field.uint()?)?,
            2 => once(&mut prefix, field.bytes()?)?,
            4 => {
                let member = field.bytes()?;
                if update_count < INLINE_UPDATES {
                    inline_updates[update_count] = member;
                }
                update_count += 1;
            }
            5 => return Err("unsupported delete notification"),
            6 => {
                let flag = field.uint()?;
                if flag > 1 {
                    return Err("invalid atomic flag");
                }
                once(&mut atomic, flag == 1)?;
            }
            _ => {}
        }
    }
    let timestamp_ns = validate_timestamp(timestamp)?;
    let mut base_path = Path::default();
    base_path.extend(prefix.unwrap_or_default())?;
    let atomic = atomic.unwrap_or(false);

    if update_count <= INLINE_UPDATES {
        let mut samples = [EMPTY_SAMPLE; INLINE_UPDATES];
        for (i, member) in inline_updates[..update_count].iter().enumerate() {
            samples[i] = decode_update(member, base_path, timestamp_ns)?;
        }
        for &sample in &samples[..update_count] {
            on_sample(sample)?;
        }
    } else {
        // Two-pass validation for large notifications avoids heap allocation.
        let mut pass1 = Fields(bytes);
        while let Some((tag, field)) = pass1.next()? {
            if tag == 4 {
                let _ = decode_update(field.bytes()?, base_path, timestamp_ns)?;
            }
        }
        let mut pass2 = Fields(bytes);
        while let Some((tag, field)) = pass2.next()? {
            if tag == 4 {
                let sample = decode_update(field.bytes()?, base_path, timestamp_ns)?;
                on_sample(sample)?;
            }
        }
    }
    Ok(VisitOutcome::Samples {
        count: update_count,
        atomic,
    })
}

#[inline]
fn validate_timestamp(timestamp: Option<u64>) -> Parsed<u64> {
    timestamp
        .filter(|&ns| ns > 0 && ns <= i64::MAX as u64)
        .ok_or("invalid observation timestamp")
}

#[inline]
fn decode_update<'a>(
    member: &'a [u8],
    mut path: Path<'a>,
    timestamp_ns: u64,
) -> Parsed<Sample<'a>> {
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
    Ok(Sample {
        interface: path.interface.ok_or("missing interface key")?,
        leaf,
        value,
        timestamp_ns,
    })
}

#[inline]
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

#[derive(Clone, Copy, Default)]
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
#[derive(Clone, Copy, Default)]
struct Path<'a> {
    node: Node,
    interface: Option<&'a str>,
}

impl<'a> Path<'a> {
    #[inline]
    fn extend(&mut self, bytes: &'a [u8]) -> Parsed<()> {
        let mut fields = Fields(bytes);
        let (mut origin, mut target) = (None, None);
        while let Some((tag, field)) = fields.next()? {
            match tag {
                1 => return Err("legacy gNMI path"),
                2 => once(&mut origin, field.bytes()?)?,
                3 => self.push(field.bytes()?)?,
                4 => once(&mut target, field.bytes()?)?,
                _ => {}
            }
        }
        if !matches!(origin, None | Some(b"" | b"openconfig")) {
            return Err("unsupported gNMI origin");
        }
        // This profile dials one inventory device and never requests a proxy target.
        if !target.unwrap_or_default().is_empty() {
            return Err("unexpected gNMI target");
        }
        Ok(())
    }

    #[inline]
    fn push(&mut self, bytes: &'a [u8]) -> Parsed<()> {
        let (mut name, mut key) = (None, None);
        let mut fields = Fields(bytes);
        while let Some((tag, field)) = fields.next()? {
            match tag {
                1 => once(&mut name, field.bytes()?)?,
                2 => once(&mut key, interface_key(field.bytes()?)?)?,
                _ => {}
            }
        }
        self.node = match (self.node, name, key) {
            (Node::Root, Some(b"interfaces"), None) => Node::Interfaces,
            (Node::Interfaces, Some(b"interface"), Some(key)) => {
                self.interface = Some(key);
                Node::Interface
            }
            (Node::Interface, Some(b"state"), None) => Node::State,
            (Node::State, Some(b"mtu"), None) => Node::Leaf(Leaf::Mtu),
            (Node::State, Some(b"counters"), None) => Node::Counters,
            (Node::Counters, Some(b"in-octets"), None) => Node::Leaf(Leaf::InOctets),
            (Node::Counters, Some(b"out-octets"), None) => Node::Leaf(Leaf::OutOctets),
            _ => return Err("unsupported OpenConfig path"),
        };
        Ok(())
    }
}

#[inline]
fn interface_key(bytes: &[u8]) -> Parsed<&str> {
    let (mut name, mut value) = (None, None);
    let mut fields = Fields(bytes);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 => once(&mut name, field.bytes()?)?,
            2 => once(&mut value, field.bytes()?)?,
            _ => {}
        }
    }
    match (name, value) {
        (Some(b"name"), Some(raw)) => {
            let text = std::str::from_utf8(raw).map_err(|_| "invalid UTF-8")?;
            if valid_interface(text) {
                Ok(text)
            } else {
                Err("invalid interface key")
            }
        }
        _ => Err("invalid interface key"),
    }
}

// Never apply protobuf's last-one-wins semantics to ambiguous attributes or
// oneof members. The single-point profile also uses this for update.
#[inline]
fn once<T>(slot: &mut Option<T>, value: T) -> Parsed<()> {
    if slot.replace(value).is_some() {
        return Err("multiple gNMI fields");
    }
    Ok(())
}
