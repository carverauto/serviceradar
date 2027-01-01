// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Borrowed projection of gNMI SubscribeResponse frames after gRPC deframing.
//! `parse` enforces the single-update profile. `visit` streams multi-update
//! notifications with all-or-nothing pre-validation before any callback runs.
//! `visit_compiled` extends the same zero-alloc borrowed pipeline to compiled
//! AI Fabric, Optics DOM, and ON_CHANGE event profiles.

use crate::{
    config::{
        CompiledProfile, CompiledSegment, MetricId, OnChangeEventKind, RequiredAttr, ValueTypeSpec,
    },
    wire::Fields,
};

pub const MAX_FRAME_BYTES: usize = 64 * 1024;
pub const MAX_INTERFACE_BYTES: usize = 128;
pub const MAX_PATH_ELEMS: usize = 16;
// Routing paths include a network instance, two protocol keys and two leaf dimensions.
pub const MAX_POINT_ATTRS: usize = 5;

const SMALL_UPDATES: usize = 8;
const INLINE_UPDATES: usize = 64;
const MAX_ELEM_KEYS: usize = 4;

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

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum SampleValue<'a> {
    Uint64(u64),
    Double(f64),
    Text(&'a str),
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct MappedSample<'a> {
    pub metric: MetricId,
    pub value: SampleValue<'a>,
    pub timestamp_ns: u64,
    pub attrs: [(&'a str, &'a str); MAX_POINT_ATTRS],
    pub attr_len: usize,
}

impl<'a> MappedSample<'a> {
    #[inline]
    pub fn attrs(&self) -> &[(&'a str, &'a str)] {
        &self.attrs[..self.attr_len]
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EventValue<'a> {
    Text(&'a str),
    Uint64(u64),
    Bool(bool),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ObservedEvent<'a> {
    pub kind: OnChangeEventKind,
    pub timestamp_ns: u64,
    pub value: EventValue<'a>,
    pub attrs: [(&'static str, &'a str); MAX_POINT_ATTRS],
    pub attr_len: usize,
}

impl<'a> ObservedEvent<'a> {
    #[inline]
    pub fn attrs(&self) -> &[(&'static str, &'a str)] {
        &self.attrs[..self.attr_len]
    }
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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CompiledVisitOutcome {
    Sync,
    Notification {
        samples: usize,
        events: usize,
        deletes: usize,
        unmapped: usize,
        atomic: bool,
    },
}

const EMPTY_SAMPLE: Sample<'static> = Sample {
    interface: "",
    leaf: Leaf::InOctets,
    value: 0,
    timestamp_ns: 0,
};

#[inline]
pub fn valid_interface(name: &str) -> bool {
    valid_attr_value(name)
}

#[inline]
pub fn valid_attr_value(name: &str) -> bool {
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
    let mut is_atomic = false;
    visit_from(frame, 0, &mut is_atomic, &mut |_, sample| on_sample(sample))
}

pub(crate) fn visit_from<'a, F>(
    frame: &'a [u8],
    skip_updates: usize,
    is_atomic: &mut bool,
    on_sample: &mut F,
) -> Parsed<VisitOutcome>
where
    F: FnMut(usize, Sample<'a>) -> Parsed<()>,
{
    match decode_top(frame)? {
        Top::Sync => {
            *is_atomic = false;
            Ok(VisitOutcome::Sync)
        }
        Top::Notif(bytes) => visit_notification(bytes, skip_updates, is_atomic, on_sample),
    }
}

/// Validate and project one complete SubscribeResponse against a compiled profile
/// without heap allocations. Supports mixed metric mappings, ON_CHANGE events,
/// and delete counting.
pub fn visit_compiled<'a, F, E>(
    frame: &'a [u8],
    profile: &CompiledProfile,
    on_sample: &mut F,
    on_event: &mut E,
) -> Parsed<CompiledVisitOutcome>
where
    F: FnMut(MappedSample<'a>) -> Parsed<()>,
    E: FnMut(ObservedEvent<'a>) -> Parsed<()>,
{
    let mut is_atomic = false;
    visit_compiled_from(
        frame,
        profile,
        0,
        &mut is_atomic,
        &mut |_, sample| on_sample(sample),
        &mut |_, ev| on_event(ev),
    )
}

pub(crate) fn visit_compiled_from<'a, F, E>(
    frame: &'a [u8],
    profile: &CompiledProfile,
    skip_updates: usize,
    is_atomic: &mut bool,
    on_sample: &mut F,
    on_event: &mut E,
) -> Parsed<CompiledVisitOutcome>
where
    F: FnMut(usize, MappedSample<'a>) -> Parsed<()>,
    E: FnMut(usize, ObservedEvent<'a>) -> Parsed<()>,
{
    match decode_top(frame)? {
        Top::Sync => {
            *is_atomic = false;
            Ok(CompiledVisitOutcome::Sync)
        }
        Top::Notif(bytes) => visit_compiled_notification(
            bytes,
            profile,
            skip_updates,
            is_atomic,
            on_sample,
            on_event,
        ),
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

fn visit_notification<'a, F>(
    bytes: &'a [u8],
    skip_updates: usize,
    is_atomic: &mut bool,
    on_sample: &mut F,
) -> Parsed<VisitOutcome>
where
    F: FnMut(usize, Sample<'a>) -> Parsed<()>,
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
                        skip_updates,
                        is_atomic,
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
    let atomic = atomic.unwrap_or(false);
    *is_atomic = atomic;
    if skip_updates == 0 {
        let sample = decode_update(member, base_path, timestamp_ns)?;
        on_sample(0, sample)?;
    }
    Ok(VisitOutcome::Samples { count: 1, atomic })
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
    skip_updates: usize,
    is_atomic: &mut bool,
    on_sample: &mut F,
) -> Parsed<VisitOutcome>
where
    F: FnMut(usize, Sample<'a>) -> Parsed<()>,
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
    *is_atomic = atomic;

    if update_count <= INLINE_UPDATES {
        if skip_updates == 0 {
            let mut samples = [EMPTY_SAMPLE; INLINE_UPDATES];
            for (i, member) in inline_updates[..update_count].iter().enumerate() {
                samples[i] = decode_update(member, base_path, timestamp_ns)?;
            }
            for (i, &sample) in samples[..update_count].iter().enumerate() {
                on_sample(i, sample)?;
            }
        } else {
            for (i, member) in inline_updates[..update_count]
                .iter()
                .enumerate()
                .skip(skip_updates)
            {
                let sample = decode_update(member, base_path, timestamp_ns)?;
                on_sample(i, sample)?;
            }
        }
    } else {
        if skip_updates == 0 {
            let mut pass1 = Fields(bytes);
            while let Some((tag, field)) = pass1.next()? {
                if tag == 4 {
                    let _ = decode_update(field.bytes()?, base_path, timestamp_ns)?;
                }
            }
        }
        let mut pass2 = Fields(bytes);
        let mut idx = 0usize;
        while let Some((tag, field)) = pass2.next()? {
            if tag == 4 {
                let raw = field.bytes()?;
                if idx >= skip_updates {
                    let sample = decode_update(raw, base_path, timestamp_ns)?;
                    on_sample(idx, sample)?;
                }
                idx += 1;
            }
        }
    }
    Ok(VisitOutcome::Samples {
        count: update_count,
        atomic,
    })
}

#[derive(Clone, Copy)]
enum CompiledItem<'a> {
    Sample(MappedSample<'a>),
    Event(ObservedEvent<'a>),
    Unmapped,
}

#[derive(Clone, Copy)]
struct RawPathElem<'a> {
    name: &'a [u8],
    keys: [(&'a [u8], &'a [u8]); MAX_ELEM_KEYS],
    key_len: u8,
}

impl<'a> RawPathElem<'a> {
    const EMPTY: Self = Self {
        name: &[],
        keys: [(&[], &[]); MAX_ELEM_KEYS],
        key_len: 0,
    };
}

#[derive(Clone, Copy)]
struct RawPath<'a> {
    origin: Option<&'a str>,
    elems: [RawPathElem<'a>; MAX_PATH_ELEMS],
    len: usize,
}

impl<'a> RawPath<'a> {
    const fn new() -> Self {
        Self {
            origin: None,
            elems: [RawPathElem::EMPTY; MAX_PATH_ELEMS],
            len: 0,
        }
    }

    fn extend(&mut self, bytes: &'a [u8]) -> Parsed<()> {
        let mut fields = Fields(bytes);
        let (mut origin, mut target) = (None, None);
        while let Some((tag, field)) = fields.next()? {
            match tag {
                1 => return Err("legacy gNMI path"),
                2 => once(&mut origin, field.bytes()?)?,
                3 => self.push_elem(field.bytes()?)?,
                4 => once(&mut target, field.bytes()?)?,
                _ => {}
            }
        }
        if let Some(orig) = origin {
            let orig_str = std::str::from_utf8(orig).map_err(|_| "invalid origin UTF-8")?;
            if !orig_str.is_empty() {
                if let Some(prev) = self.origin
                    && prev != orig_str
                {
                    return Err("conflicting gNMI origin");
                }
                self.origin = Some(orig_str);
            }
        }
        if !target.unwrap_or_default().is_empty() {
            return Err("unexpected gNMI target");
        }
        Ok(())
    }

    fn push_elem(&mut self, bytes: &'a [u8]) -> Parsed<()> {
        if self.len >= MAX_PATH_ELEMS {
            return Err("gNMI path exceeds max depth");
        }
        let mut name = None;
        let mut elem = RawPathElem::EMPTY;
        let mut fields = Fields(bytes);
        while let Some((tag, field)) = fields.next()? {
            match tag {
                1 => once(&mut name, field.bytes()?)?,
                2 => {
                    let (k, v) = parse_map_entry(field.bytes()?)?;
                    if usize::from(elem.key_len) >= MAX_ELEM_KEYS {
                        return Err("too many keys in path element");
                    }
                    elem.keys[usize::from(elem.key_len)] = (k, v);
                    elem.key_len += 1;
                }
                _ => {}
            }
        }
        elem.name = name.ok_or("missing path elem name")?;
        self.elems[self.len] = elem;
        self.len += 1;
        Ok(())
    }
}

fn parse_map_entry(bytes: &[u8]) -> Parsed<(&[u8], &[u8])> {
    let (mut k, mut v) = (None, None);
    let mut fields = Fields(bytes);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 => once(&mut k, field.bytes()?)?,
            2 => once(&mut v, field.bytes()?)?,
            _ => {}
        }
    }
    Ok((k.unwrap_or_default(), v.unwrap_or_default()))
}

fn validate_deletes<'a>(
    bytes: &'a [u8],
    base_path: &mut RawPath<'a>,
    first_delete: Option<&'a [u8]>,
    deletes: usize,
) -> Parsed<()> {
    let base_len = base_path.len;
    let base_origin = base_path.origin;
    if deletes == 1
        && let Some(del) = first_delete
    {
        let res = base_path.extend(del);
        base_path.len = base_len;
        base_path.origin = base_origin;
        return res;
    }
    if deletes > 1 {
        let mut del_fields = Fields(bytes);
        while let Some((tag, field)) = del_fields.next()? {
            if tag == 5 {
                let res = base_path.extend(field.bytes()?);
                base_path.len = base_len;
                base_path.origin = base_origin;
                res?;
            }
        }
    }
    Ok(())
}

fn emit_compiled_item<'a, F, E>(
    idx: usize,
    item: CompiledItem<'a>,
    on_sample: &mut F,
    on_event: &mut E,
    samples_emitted: &mut usize,
    events_emitted: &mut usize,
    unmapped: &mut usize,
) -> Parsed<()>
where
    F: FnMut(usize, MappedSample<'a>) -> Parsed<()>,
    E: FnMut(usize, ObservedEvent<'a>) -> Parsed<()>,
{
    match item {
        CompiledItem::Sample(s) => {
            on_sample(idx, s)?;
            *samples_emitted += 1;
        }
        CompiledItem::Event(ev) => {
            on_event(idx, ev)?;
            *events_emitted += 1;
        }
        CompiledItem::Unmapped => *unmapped += 1,
    }
    Ok(())
}

fn visit_compiled_notification<'a, F, E>(
    bytes: &'a [u8],
    profile: &CompiledProfile,
    skip_updates: usize,
    is_atomic: &mut bool,
    on_sample: &mut F,
    on_event: &mut E,
) -> Parsed<CompiledVisitOutcome>
where
    F: FnMut(usize, MappedSample<'a>) -> Parsed<()>,
    E: FnMut(usize, ObservedEvent<'a>) -> Parsed<()>,
{
    let (mut timestamp, mut prefix, mut atomic) = (None, None, None);
    let mut deletes = 0usize;
    let mut first_delete: Option<&'a [u8]> = None;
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
                    return visit_compiled_notification_multi(
                        bytes,
                        fields,
                        profile,
                        timestamp,
                        prefix,
                        atomic,
                        first_delete,
                        deletes,
                        first_update.unwrap_or_default(),
                        member,
                        skip_updates,
                        is_atomic,
                        on_sample,
                        on_event,
                    );
                }
            }
            5 => {
                if !profile.allow_deletes {
                    return Err("unsupported delete notification");
                }
                let del = field.bytes()?;
                if first_delete.is_none() {
                    first_delete = Some(del);
                }
                deletes += 1;
            }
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
    let mut base_path = RawPath::new();
    if let Some(p) = prefix {
        base_path.extend(p)?;
    }
    validate_deletes(bytes, &mut base_path, first_delete, deletes)?;
    let atomic = atomic.unwrap_or(false);
    *is_atomic = atomic;
    if update_count == 0 && deletes == 0 {
        return Err("empty notification");
    }

    let mut samples_emitted = 0usize;
    let mut events_emitted = 0usize;
    let mut unmapped = 0usize;

    if let Some(member) = first_update
        && skip_updates == 0
    {
        let item = decode_compiled_update(member, &mut base_path, timestamp_ns, profile)?;
        emit_compiled_item(
            0,
            item,
            on_sample,
            on_event,
            &mut samples_emitted,
            &mut events_emitted,
            &mut unmapped,
        )?;
    }

    Ok(CompiledVisitOutcome::Notification {
        samples: samples_emitted,
        events: events_emitted,
        deletes,
        unmapped,
        atomic,
    })
}

#[allow(clippy::too_many_arguments)]
fn visit_compiled_notification_multi<'a, F, E>(
    bytes: &'a [u8],
    mut rest: Fields<'a>,
    profile: &CompiledProfile,
    mut timestamp: Option<u64>,
    mut prefix: Option<&'a [u8]>,
    mut atomic: Option<bool>,
    mut first_delete: Option<&'a [u8]>,
    mut deletes: usize,
    first: &'a [u8],
    second: &'a [u8],
    skip_updates: usize,
    is_atomic: &mut bool,
    on_sample: &mut F,
    on_event: &mut E,
) -> Parsed<CompiledVisitOutcome>
where
    F: FnMut(usize, MappedSample<'a>) -> Parsed<()>,
    E: FnMut(usize, ObservedEvent<'a>) -> Parsed<()>,
{
    let mut updates = [&[][..]; INLINE_UPDATES];
    updates[0] = first;
    updates[1] = second;
    let mut update_count = 2usize;
    while let Some((tag, field)) = rest.next()? {
        match tag {
            1 => once(&mut timestamp, field.uint()?)?,
            2 => once(&mut prefix, field.bytes()?)?,
            4 => {
                let member = field.bytes()?;
                if update_count < INLINE_UPDATES {
                    updates[update_count] = member;
                }
                update_count += 1;
            }
            5 => {
                if !profile.allow_deletes {
                    return Err("unsupported delete notification");
                }
                let del = field.bytes()?;
                if first_delete.is_none() {
                    first_delete = Some(del);
                }
                deletes += 1;
            }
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
    let mut base_path = RawPath::new();
    if let Some(p) = prefix {
        base_path.extend(p)?;
    }
    validate_deletes(bytes, &mut base_path, first_delete, deletes)?;
    let atomic = atomic.unwrap_or(false);
    *is_atomic = atomic;

    let mut samples_emitted = 0usize;
    let mut events_emitted = 0usize;
    let mut unmapped = 0usize;

    if update_count <= INLINE_UPDATES {
        if skip_updates == 0 {
            if update_count <= SMALL_UPDATES {
                let mut decoded = [CompiledItem::Unmapped; SMALL_UPDATES];
                for (i, member) in updates[..update_count].iter().enumerate() {
                    decoded[i] =
                        decode_compiled_update(member, &mut base_path, timestamp_ns, profile)?;
                }
                for (i, &item) in decoded[..update_count].iter().enumerate() {
                    emit_compiled_item(
                        i,
                        item,
                        on_sample,
                        on_event,
                        &mut samples_emitted,
                        &mut events_emitted,
                        &mut unmapped,
                    )?;
                }
            } else {
                let mut decoded = [CompiledItem::Unmapped; INLINE_UPDATES];
                for (i, member) in updates[..update_count].iter().enumerate() {
                    decoded[i] =
                        decode_compiled_update(member, &mut base_path, timestamp_ns, profile)?;
                }
                for (i, &item) in decoded[..update_count].iter().enumerate() {
                    emit_compiled_item(
                        i,
                        item,
                        on_sample,
                        on_event,
                        &mut samples_emitted,
                        &mut events_emitted,
                        &mut unmapped,
                    )?;
                }
            }
        } else {
            for (i, member) in updates[..update_count]
                .iter()
                .enumerate()
                .skip(skip_updates)
            {
                let item = decode_compiled_update(member, &mut base_path, timestamp_ns, profile)?;
                emit_compiled_item(
                    i,
                    item,
                    on_sample,
                    on_event,
                    &mut samples_emitted,
                    &mut events_emitted,
                    &mut unmapped,
                )?;
            }
        }
    } else {
        if skip_updates == 0 {
            let mut pass1 = Fields(bytes);
            while let Some((tag, field)) = pass1.next()? {
                if tag == 4 {
                    let _ = decode_compiled_update(
                        field.bytes()?,
                        &mut base_path,
                        timestamp_ns,
                        profile,
                    )?;
                }
            }
        }
        let mut pass2 = Fields(bytes);
        let mut idx = 0usize;
        while let Some((tag, field)) = pass2.next()? {
            if tag == 4 {
                let raw = field.bytes()?;
                if idx >= skip_updates {
                    let item = decode_compiled_update(raw, &mut base_path, timestamp_ns, profile)?;
                    emit_compiled_item(
                        idx,
                        item,
                        on_sample,
                        on_event,
                        &mut samples_emitted,
                        &mut events_emitted,
                        &mut unmapped,
                    )?;
                }
                idx += 1;
            }
        }
    }

    Ok(CompiledVisitOutcome::Notification {
        samples: samples_emitted,
        events: events_emitted,
        deletes,
        unmapped,
        atomic,
    })
}

type MatchedAttrs<'a> = ([(&'static str, &'a str); MAX_POINT_ATTRS], usize);

fn match_segments<'a>(
    path: &RawPath<'a>,
    expected_origin: Option<&str>,
    segments: &[CompiledSegment],
) -> Parsed<Option<MatchedAttrs<'a>>> {
    if path.len != segments.len() {
        return Ok(None);
    }
    match (expected_origin, path.origin) {
        (Some(exp), Some(actual)) if exp != actual => return Ok(None),
        (None, Some(actual)) if !actual.is_empty() && actual != "openconfig" => return Ok(None),
        _ => {}
    }
    // Check leaf segment name first, then remaining names and key counts, before UTF-8/attr checks.
    for (raw_elem, seg) in path.elems[..path.len].iter().zip(segments.iter()).rev() {
        if raw_elem.name != seg.name.as_bytes() {
            return Ok(None);
        }
        if !seg.keys.is_empty() && usize::from(raw_elem.key_len) != seg.keys.len() {
            return Ok(None);
        }
    }

    let mut attrs = [("", ""); MAX_POINT_ATTRS];
    let mut attr_len = 0usize;

    for (raw_elem, seg) in path.elems[..path.len].iter().zip(segments.iter()) {
        if seg.keys.is_empty() {
            for &(k_bytes, raw_val) in &raw_elem.keys[..usize::from(raw_elem.key_len)] {
                let key_str = std::str::from_utf8(k_bytes).map_err(|_| "invalid UTF-8")?;
                let val_str = std::str::from_utf8(raw_val).map_err(|_| "invalid UTF-8")?;
                if !valid_attr_value(val_str) {
                    return Err("invalid path attribute key");
                }
                let attr_name = crate::config::map_attr_name(&seg.name, key_str);
                if let Some(existing) = attrs[..attr_len].iter_mut().find(|(k, _)| *k == attr_name)
                {
                    if existing.1 != val_str {
                        return Err("duplicate conflicting attribute key");
                    }
                } else {
                    if attr_len >= MAX_POINT_ATTRS {
                        return Err("too many point attributes");
                    }
                    attrs[attr_len] = (attr_name, val_str);
                    attr_len += 1;
                }
            }
            continue;
        }
        for km in &seg.keys {
            let Some((_, raw_val)) = raw_elem.keys[..usize::from(raw_elem.key_len)]
                .iter()
                .find(|(k, _)| *k == km.elem_key.as_bytes())
            else {
                return Ok(None);
            };
            let val_str = std::str::from_utf8(raw_val).map_err(|_| "invalid UTF-8")?;
            if !valid_attr_value(val_str) {
                return Err("invalid path attribute key");
            }
            if let Some(lit) = &km.literal_value
                && val_str != lit
            {
                return Ok(None);
            }
            if let Some(existing) = attrs[..attr_len]
                .iter_mut()
                .find(|(k, _)| *k == km.attr_name)
            {
                if existing.1 != val_str {
                    return Err("duplicate conflicting attribute key");
                }
            } else {
                if attr_len >= MAX_POINT_ATTRS {
                    return Err("too many point attributes");
                }
                attrs[attr_len] = (km.attr_name, val_str);
                attr_len += 1;
            }
        }
    }
    Ok(Some((attrs, attr_len)))
}

enum CompiledTarget<'a> {
    Metric(MetricId, [(&'static str, &'a str); MAX_POINT_ATTRS], usize),
    Event(
        OnChangeEventKind,
        [(&'static str, &'a str); MAX_POINT_ATTRS],
        usize,
    ),
    Unmapped,
}

fn match_compiled_path<'a>(
    path: &RawPath<'a>,
    profile: &CompiledProfile,
) -> Parsed<CompiledTarget<'a>> {
    for m in &profile.mappings {
        if let Some((attrs, attr_len)) = match_segments(path, m.origin.as_deref(), &m.segments)? {
            return Ok(CompiledTarget::Metric(m.metric, attrs, attr_len));
        }
    }
    for ev in &profile.event_mappings {
        if let Some((attrs, attr_len)) = match_segments(path, ev.origin.as_deref(), &ev.segments)? {
            return Ok(CompiledTarget::Event(ev.kind, attrs, attr_len));
        }
    }
    Ok(CompiledTarget::Unmapped)
}

fn decode_compiled_update<'a>(
    member: &'a [u8],
    path: &mut RawPath<'a>,
    timestamp_ns: u64,
    profile: &CompiledProfile,
) -> Parsed<CompiledItem<'a>> {
    let base_len = path.len;
    let base_origin = path.origin;
    let res = decode_compiled_update_inner(member, path, timestamp_ns, profile);
    path.len = base_len;
    path.origin = base_origin;
    res
}

fn decode_compiled_update_inner<'a>(
    member: &'a [u8],
    path: &mut RawPath<'a>,
    timestamp_ns: u64,
    profile: &CompiledProfile,
) -> Parsed<CompiledItem<'a>> {
    let (mut relative, mut val_bytes, mut duplicates) = (None, None, None);
    let mut fields = Fields(member);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 => once(&mut relative, field.bytes()?)?,
            2 => return Err("legacy gNMI value"),
            3 => once(&mut val_bytes, field.bytes()?)?,
            4 if u32::try_from(field.uint()?).is_ok() => once(&mut duplicates, ())?,
            4 => return Err("invalid duplicate count"),
            _ => {}
        }
    }
    path.extend(relative.ok_or("missing update path")?)?;
    let val_bytes = val_bytes.ok_or("missing update value")?;

    match match_compiled_path(path, profile)? {
        CompiledTarget::Metric(metric, attrs, attr_len) => {
            let def = metric.def();
            let has_attr = |name: &str| attrs[..attr_len].iter().any(|(k, _)| *k == name);
            match def.required_attr {
                RequiredAttr::Interface if !has_attr("interface") => {
                    return Err("missing interface key");
                }
                RequiredAttr::ComponentOrInterface
                    if !has_attr("component") && !has_attr("interface") =>
                {
                    return Err("missing component or interface key");
                }
                _ => {}
            }
            let value = decode_metric_value(val_bytes, def.value_spec)?;
            Ok(CompiledItem::Sample(MappedSample {
                metric,
                value,
                timestamp_ns,
                attrs,
                attr_len,
            }))
        }
        CompiledTarget::Event(kind, attrs, attr_len) => {
            let value = decode_event_value(val_bytes)?;
            Ok(CompiledItem::Event(ObservedEvent {
                kind,
                timestamp_ns,
                value,
                attrs,
                attr_len,
            }))
        }
        CompiledTarget::Unmapped => Ok(CompiledItem::Unmapped),
    }
}

fn decode_metric_value<'a>(bytes: &'a [u8], spec: ValueTypeSpec) -> Parsed<SampleValue<'a>> {
    let mut fields = Fields(bytes);
    let mut out = None;
    while let Some((tag, field)) = fields.next()? {
        match (tag, spec) {
            (1 | 12, ValueTypeSpec::Text) => {
                let s = std::str::from_utf8(field.bytes()?).map_err(|_| "invalid UTF-8")?;
                let trimmed = s.trim();
                validate_text_value(trimmed)?;
                once(&mut out, SampleValue::Text(trimmed))?;
            }
            (3, ValueTypeSpec::Uint64 | ValueTypeSpec::Uint16) => {
                let v = field.uint()?;
                if matches!(spec, ValueTypeSpec::Uint16) && v > u64::from(u16::MAX) {
                    return Err("out-of-range MTU");
                }
                once(&mut out, SampleValue::Uint64(v))?;
            }
            (14, ValueTypeSpec::Double | ValueTypeSpec::NonNegDouble) => {
                let v = f64::from_bits(field.fixed64()?);
                validate_double(v, spec)?;
                once(&mut out, SampleValue::Double(v))?;
            }
            (6, ValueTypeSpec::Double | ValueTypeSpec::NonNegDouble) => {
                let v = f64::from(f32::from_bits(field.fixed32()?));
                validate_double(v, spec)?;
                once(&mut out, SampleValue::Double(v))?;
            }
            (7, ValueTypeSpec::Double | ValueTypeSpec::NonNegDouble) => {
                let v = decode_decimal64(field.bytes()?)?;
                validate_double(v, spec)?;
                once(&mut out, SampleValue::Double(v))?;
            }
            (3, ValueTypeSpec::Double | ValueTypeSpec::NonNegDouble) => {
                let v = field.uint()? as f64;
                validate_double(v, spec)?;
                once(&mut out, SampleValue::Double(v))?;
            }
            (2, ValueTypeSpec::Double | ValueTypeSpec::NonNegDouble) => {
                let v = (field.uint()? as i64) as f64;
                validate_double(v, spec)?;
                once(&mut out, SampleValue::Double(v))?;
            }
            (10 | 11, _) => {
                let v = decode_json_scalar_metric(field.bytes()?, spec)?;
                once(&mut out, v)?;
            }
            (1..=14, _) => return Err("unsupported gNMI value type"),
            _ => {}
        }
    }
    out.ok_or("missing metric value")
}

#[inline]
fn validate_text_value(s: &str) -> Parsed<()> {
    let bytes = s.as_bytes();
    if bytes.is_empty() || bytes.len() > MAX_INTERFACE_BYTES {
        return Err("invalid text metric value");
    }
    if bytes[0] == b' ' || bytes[bytes.len() - 1] == b' ' {
        return Err("invalid text metric value");
    }
    if s.chars().any(char::is_control) {
        return Err("invalid text metric value");
    }
    Ok(())
}

#[inline]
fn validate_double(v: f64, spec: ValueTypeSpec) -> Parsed<()> {
    if !v.is_finite() {
        return Err("non-finite float value");
    }
    if matches!(spec, ValueTypeSpec::NonNegDouble) && v.is_sign_negative() {
        return Err("negative value disallowed for metric");
    }
    Ok(())
}

fn decode_decimal64(bytes: &[u8]) -> Parsed<f64> {
    let mut digits = 0i64;
    let mut precision = 0u32;
    let mut fields = Fields(bytes);
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 => digits = field.uint()? as i64,
            2 => {
                precision =
                    u32::try_from(field.uint()?).map_err(|_| "invalid decimal64 precision")?;
            }
            _ => {}
        }
    }
    if precision > 18 {
        return Err("decimal64 precision exceeds bounds");
    }
    let scale = 10f64.powi(precision as i32);
    Ok((digits as f64) / scale)
}

fn decode_event_value(bytes: &[u8]) -> Parsed<EventValue<'_>> {
    let mut fields = Fields(bytes);
    let mut out = None;
    while let Some((tag, field)) = fields.next()? {
        match tag {
            1 | 12 => {
                let s = std::str::from_utf8(field.bytes()?).map_err(|_| "invalid UTF-8")?;
                once(&mut out, EventValue::Text(s))?;
            }
            3 => once(&mut out, EventValue::Uint64(field.uint()?))?,
            4 => once(&mut out, EventValue::Bool(field.uint()? != 0))?,
            10 | 11 => once(&mut out, decode_json_scalar_event(field.bytes()?)?)?,
            1..=14 => return Err("unsupported gNMI event value type"),
            _ => {}
        }
    }
    out.ok_or("missing event value")
}

#[inline]
fn trim_ascii_ws(mut bytes: &[u8]) -> &[u8] {
    while let Some((&b, rest)) = bytes.split_first() {
        if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
            bytes = rest;
        } else {
            break;
        }
    }
    while let Some((&b, rest)) = bytes.split_last() {
        if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
            bytes = rest;
        } else {
            break;
        }
    }
    bytes
}

#[inline]
fn decode_json_plain_string(trimmed: &[u8]) -> Parsed<&str> {
    if trimmed.len() < 2 || trimmed[0] != b'"' || trimmed[trimmed.len() - 1] != b'"' {
        return Err("invalid JSON string");
    }
    let inner = &trimmed[1..trimmed.len() - 1];
    for &b in inner {
        if b == b'\\' {
            return Err("unsupported escaped JSON string");
        }
        if b == b'"' || b < 0x20 {
            return Err("invalid JSON string");
        }
    }
    std::str::from_utf8(inner).map_err(|_| "invalid JSON UTF-8")
}

fn decode_json_scalar_metric<'a>(
    raw: &'a [u8],
    spec: ValueTypeSpec,
) -> Parsed<SampleValue<'a>> {
    let trimmed = trim_ascii_ws(raw);
    let s = if trimmed.starts_with(b"\"") {
        decode_json_plain_string(trimmed)?
    } else {
        std::str::from_utf8(trimmed).map_err(|_| "invalid JSON UTF-8")?
    };
    match spec {
        ValueTypeSpec::Uint64 | ValueTypeSpec::Uint16 => {
            if s.starts_with('+') {
                return Err("invalid JSON uint metric");
            }
            let v = s.parse::<u64>().map_err(|_| "invalid JSON uint metric")?;
            if matches!(spec, ValueTypeSpec::Uint16) && v > u64::from(u16::MAX) {
                return Err("out-of-range MTU");
            }
            Ok(SampleValue::Uint64(v))
        }
        ValueTypeSpec::Double | ValueTypeSpec::NonNegDouble => {
            let v = s.parse::<f64>().map_err(|_| "invalid JSON float metric")?;
            validate_double(v, spec)?;
            Ok(SampleValue::Double(v))
        }
        ValueTypeSpec::Text => {
            let text = s.trim();
            validate_text_value(text)?;
            Ok(SampleValue::Text(text))
        }
    }
}

fn decode_json_scalar_event(raw: &[u8]) -> Parsed<EventValue<'_>> {
    let trimmed = trim_ascii_ws(raw);
    if trimmed == b"true" {
        return Ok(EventValue::Bool(true));
    }
    if trimmed == b"false" {
        return Ok(EventValue::Bool(false));
    }
    if trimmed.starts_with(b"\"") {
        return Ok(EventValue::Text(decode_json_plain_string(trimmed)?));
    }
    let s = std::str::from_utf8(trimmed).map_err(|_| "invalid JSON UTF-8")?;
    if !s.starts_with('+') {
        return s
            .parse::<u64>()
            .map(EventValue::Uint64)
            .map_err(|_| "unsupported gNMI JSON event value");
    }
    Err("unsupported gNMI JSON event value")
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

#[cfg(test)]
#[path = "projection_props.rs"]
mod props;
