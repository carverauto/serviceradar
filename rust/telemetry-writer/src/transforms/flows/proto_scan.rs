// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Zero-copy protobuf wire scanners for raw and attributed flow messages.

use std::fmt::Write as _;

use crate::transforms::logs::wire;

use super::ATTRIBUTED_EVENT_TYPE;

#[derive(Clone, Copy)]
pub(super) enum RepeatedSource<'a> {
    Flow(&'a [u8]),
    Attributed(&'a [u8]),
}

impl Default for RepeatedSource<'_> {
    fn default() -> Self {
        Self::Flow(&[])
    }
}

#[derive(Default)]
pub(super) struct DecodedFlow<'a> {
    pub(super) flow_type: u64,
    pub(super) time_received_ns: u64,
    pub(super) time_flow_start_ns: u64,
    pub(super) time_flow_end_ns: u64,
    pub(super) sampling_rate: u64,
    pub(super) sampler_addr: &'a [u8],
    pub(super) bytes: u64,
    pub(super) packets: u64,
    pub(super) bytes_in: u64,
    pub(super) bytes_out: u64,
    pub(super) packets_in: u64,
    pub(super) packets_out: u64,
    pub(super) src_addr: &'a [u8],
    pub(super) dst_addr: &'a [u8],
    pub(super) proto: u32,
    pub(super) src_port: u32,
    pub(super) dst_port: u32,
    pub(super) in_if: u32,
    pub(super) out_if: u32,
    pub(super) src_mac: u64,
    pub(super) dst_mac: u64,
    pub(super) tcp_flags: u32,
    pub(super) src_as: u32,
    pub(super) dst_as: u32,
    pub(super) bgp_next_hop: &'a [u8],
    pub(super) protocol_name: &'a str,
    pub(super) has_as_path: bool,
    pub(super) as_path_source: RepeatedSource<'a>,
}

#[derive(Default)]
pub(super) struct DecodedAttribution<'a> {
    pub(super) event_type: &'a str,
    pub(super) agent_id: &'a str,
    pub(super) partition: &'a str,
    pub(super) pid: u32,
    pub(super) comm: &'a str,
    pub(super) cmdline: &'a str,
    pub(super) uid: u32,
    pub(super) container_id: &'a str,
}

#[inline]
fn read_ip_bytes<'a>(r: &mut wire::WireReader<'a>) -> Result<&'a [u8], wire::WireError> {
    let bytes = r.read_len_delimited()?;
    match bytes.len() {
        0 | 4 | 16 => Ok(bytes),
        _ => Err(wire::WireError::new("invalid flow IP byte length")),
    }
}

#[inline]
fn checked_u32(value: u64) -> Result<u32, wire::WireError> {
    u32::try_from(value).map_err(|_| wire::WireError::new("FlowMessage uint32 overflow"))
}

#[inline]
fn validate_enum(value: u64) -> Result<(), wire::WireError> {
    // Proto3 enums are open int32s. Negative values are sign-extended to 64 bits.
    i32::try_from(value.cast_signed())
        .map(|_| ())
        .map_err(|_| wire::WireError::new("FlowMessage enum overflow"))
}

#[inline]
fn validate_packed_varints(tag: u32, bytes: &[u8]) -> Result<(), wire::WireError> {
    let mut pr = wire::WireReader::new(bytes);
    while !pr.is_eof() {
        let value = pr.read_varint()?;
        if tag == 103 {
            validate_enum(value)?;
        } else {
            checked_u32(value)?;
        }
    }
    Ok(())
}

#[inline(always)]
pub(super) fn scan_flow_message<'a>(bytes: &'a [u8]) -> Result<DecodedFlow<'a>, wire::WireError> {
    let mut f = DecodedFlow {
        as_path_source: RepeatedSource::Flow(bytes),
        ..DecodedFlow::default()
    };
    let mut saw_flow_field = false;
    scan_flow_message_into(bytes, &mut f, &mut saw_flow_field)?;
    if !saw_flow_field {
        return Err(wire::WireError::new("no recognized FlowMessage fields"));
    }
    Ok(f)
}

#[inline(always)]
fn scan_flow_message_into<'a>(
    bytes: &'a [u8],
    f: &mut DecodedFlow<'a>,
    saw_flow_field: &mut bool,
) -> Result<(), wire::WireError> {
    let mut r = wire::WireReader::new(bytes);
    while let Some((tag, wt)) = r.next_tag()? {
        if wt == wire::WIRE_VARINT {
            let value = r.read_varint()?;
            match tag {
                1 => {
                    validate_enum(value)?;
                    f.flow_type = value;
                    *saw_flow_field = true;
                }
                3 => {
                    f.sampling_rate = value;
                    *saw_flow_field = true;
                }
                9 => f.bytes = value,
                10 => f.packets = value,
                14 => f.src_as = checked_u32(value)?,
                15 => f.dst_as = checked_u32(value)?,
                18 => {
                    f.in_if = checked_u32(value)?;
                    *saw_flow_field = true;
                }
                19 => {
                    f.out_if = checked_u32(value)?;
                    *saw_flow_field = true;
                }
                20 => {
                    f.proto =
                        u32::try_from(value).map_err(|_| wire::WireError::new("invalid proto"))?;
                    *saw_flow_field = true;
                }
                21 => {
                    f.src_port = u32::try_from(value)
                        .map_err(|_| wire::WireError::new("invalid src_port"))?;
                    *saw_flow_field = true;
                }
                22 => {
                    f.dst_port = u32::try_from(value)
                        .map_err(|_| wire::WireError::new("invalid dst_port"))?;
                    *saw_flow_field = true;
                }
                26 => {
                    f.tcp_flags = checked_u32(value)?;
                    *saw_flow_field = true;
                }
                27 => {
                    f.src_mac = value;
                    *saw_flow_field = true;
                }
                28 => {
                    f.dst_mac = value;
                    *saw_flow_field = true;
                }
                110 => {
                    f.time_received_ns = value;
                    *saw_flow_field = true;
                }
                111 => {
                    f.time_flow_start_ns = value;
                    *saw_flow_field = true;
                }
                112 => {
                    f.time_flow_end_ns = value;
                    *saw_flow_field = true;
                }
                113 => {
                    f.bytes_in = value;
                    *saw_flow_field = true;
                }
                114 => {
                    f.bytes_out = value;
                    *saw_flow_field = true;
                }
                115 => {
                    f.packets_in = value;
                    *saw_flow_field = true;
                }
                116 => {
                    f.packets_out = value;
                    *saw_flow_field = true;
                }
                102 => {
                    checked_u32(value)?;
                    f.has_as_path = true;
                    *saw_flow_field = true;
                }
                103 => validate_enum(value)?,
                4 | 13 | 16 | 17 | 23..=25 | 29..=38 | 70 | 71 | 80 | 81 | 101 | 104 | 106 => {
                    checked_u32(value)?;
                }
                6 | 7 | 11 | 12 | 82 | 100 | 105 | 107 => {
                    return Err(wire::WireError::new(
                        "unexpected wire type for FlowMessage field",
                    ));
                }
                _ => {}
            }
            continue;
        }
        match (tag, wt) {
            (6, wire::WIRE_LEN_DELIM) => {
                f.src_addr = read_ip_bytes(&mut r)?;
                if !f.src_addr.is_empty() {
                    *saw_flow_field = true;
                }
            }
            (7, wire::WIRE_LEN_DELIM) => {
                f.dst_addr = read_ip_bytes(&mut r)?;
                if !f.dst_addr.is_empty() {
                    *saw_flow_field = true;
                }
            }
            (11, wire::WIRE_LEN_DELIM) => {
                f.sampler_addr = read_ip_bytes(&mut r)?;
                if !f.sampler_addr.is_empty() {
                    *saw_flow_field = true;
                }
            }
            (100, wire::WIRE_LEN_DELIM) => {
                f.bgp_next_hop = read_ip_bytes(&mut r)?;
                if !f.bgp_next_hop.is_empty() {
                    *saw_flow_field = true;
                }
            }
            (80 | 81 | 101..=104, wire::WIRE_LEN_DELIM) => {
                let packed = r.read_len_delimited()?;
                validate_packed_varints(tag, packed)?;
                if tag == 102 && !packed.is_empty() {
                    f.has_as_path = true;
                    *saw_flow_field = true;
                }
            }
            (107, wire::WIRE_LEN_DELIM) => {
                f.protocol_name = r.read_str()?;
                *saw_flow_field = true;
            }
            (12 | 82 | 105, wire::WIRE_LEN_DELIM) => {
                let _ = r.read_len_delimited()?;
            }
            (1 | 3 | 4 | 6 | 7 | 9..=38 | 70 | 71 | 80..=82 | 100..=107 | 110..=116, _) => {
                return Err(wire::WireError::new(
                    "unexpected wire type for FlowMessage field",
                ));
            }
            (_, wire::WIRE_START_GROUP | wire::WIRE_END_GROUP) => {
                return Err(wire::WireError::new("groups are not valid in proto3"));
            }
            _ => r.skip(wt)?,
        }
    }
    Ok(())
}

fn scan_attribution_into<'a>(
    bytes: &'a [u8],
    attr: &mut DecodedAttribution<'a>,
) -> Result<(), wire::WireError> {
    let mut ar = wire::WireReader::new(bytes);
    while let Some((atag, awt)) = ar.next_tag()? {
        match (atag, awt) {
            (1, wire::WIRE_VARINT) => {
                attr.pid = u32::try_from(ar.read_varint()?)
                    .map_err(|_| wire::WireError::new("invalid attribution pid"))?
            }
            (2, wire::WIRE_LEN_DELIM) => attr.comm = truncate_utf8_bytes(ar.read_str()?, 16),
            (3, wire::WIRE_LEN_DELIM) => attr.cmdline = truncate_utf8_bytes(ar.read_str()?, 256),
            (4, wire::WIRE_VARINT) => {
                attr.uid = u32::try_from(ar.read_varint()?)
                    .map_err(|_| wire::WireError::new("invalid attribution uid"))?
            }
            (5, wire::WIRE_LEN_DELIM) => {
                attr.container_id = truncate_utf8_bytes(ar.read_str()?, 64)
            }
            (1..=5, _) => {
                return Err(wire::WireError::new(
                    "unexpected wire type for FlowAttribution field",
                ));
            }
            (_, wire::WIRE_START_GROUP | wire::WIRE_END_GROUP) => {
                return Err(wire::WireError::new("groups are not valid in proto3"));
            }
            _ => ar.skip(awt)?,
        }
    }
    Ok(())
}

pub(super) fn scan_attributed_flow<'a>(
    bytes: &'a [u8],
) -> Result<(DecodedFlow<'a>, DecodedAttribution<'a>), wire::WireError> {
    let mut r = wire::WireReader::new(bytes);
    let mut flow = DecodedFlow::default();
    let mut attr = DecodedAttribution::default();
    let mut flow_count = 0usize;
    let mut saw_flow_field = false;

    while let Some((tag, wt)) = r.next_tag()? {
        match (tag, wt) {
            (1, wire::WIRE_LEN_DELIM) => attr.event_type = r.read_str()?,
            (2, wire::WIRE_LEN_DELIM) => {
                let fb = r.read_len_delimited()?;
                scan_flow_message_into(fb, &mut flow, &mut saw_flow_field)?;
                flow_count += 1;
                flow.as_path_source = if flow_count == 1 {
                    RepeatedSource::Flow(fb)
                } else {
                    RepeatedSource::Attributed(bytes)
                };
            }
            (3, wire::WIRE_LEN_DELIM) => {
                let ab = r.read_len_delimited()?;
                scan_attribution_into(ab, &mut attr)?;
            }
            (4, wire::WIRE_LEN_DELIM) => attr.agent_id = r.read_str()?,
            (5, wire::WIRE_LEN_DELIM) => attr.partition = r.read_str()?,
            (1..=5, _) => {
                return Err(wire::WireError::new(
                    "unexpected wire type for AttributedFlowMessage field",
                ));
            }
            (_, wire::WIRE_START_GROUP | wire::WIRE_END_GROUP) => {
                return Err(wire::WireError::new("groups are not valid in proto3"));
            }
            _ => r.skip(wt)?,
        }
    }
    if attr.event_type != ATTRIBUTED_EVENT_TYPE {
        return Err(wire::WireError::new(
            "unexpected attributed flow event_type",
        ));
    }
    if flow_count == 0 {
        return Err(wire::WireError::new("missing flow in attributed envelope"));
    }
    if !saw_flow_field {
        return Err(wire::WireError::new("no recognized FlowMessage fields"));
    }
    Ok((flow, attr))
}

fn append_packed_u32_field_json(
    bytes: &[u8],
    field_num: u32,
    first: &mut bool,
    dst: &mut String,
) {
    let mut r = wire::WireReader::new(bytes);
    while let Ok(Some((tag, wt))) = r.next_tag() {
        if tag == field_num && wt == wire::WIRE_VARINT {
            if let Ok(v) = r.read_varint() {
                if !*first {
                    dst.push(',');
                }
                *first = false;
                let _ = write!(dst, "{v}");
            }
        } else if tag == field_num && wt == wire::WIRE_LEN_DELIM {
            if let Ok(packed) = r.read_len_delimited() {
                let mut pr = wire::WireReader::new(packed);
                while !pr.is_eof() {
                    let Ok(v) = pr.read_varint() else { break };
                    if !*first {
                        dst.push(',');
                    }
                    *first = false;
                    let _ = write!(dst, "{v}");
                }
            }
        } else if r.skip(wt).is_err() {
            break;
        }
    }
}

// This infallible rescan relies on scan_flow_message_into validating every
// packed and unpacked value in each embedded flow before emission.
pub(super) fn write_packed_u32_field_json(
    source: RepeatedSource<'_>,
    field_num: u32,
    dst: &mut String,
) {
    dst.push('[');
    let mut first = true;
    match source {
        RepeatedSource::Flow(bytes) => {
            append_packed_u32_field_json(bytes, field_num, &mut first, dst);
        }
        RepeatedSource::Attributed(envelope) => {
            let mut r = wire::WireReader::new(envelope);
            while let Ok(Some((tag, wt))) = r.next_tag() {
                if tag == 2 && wt == wire::WIRE_LEN_DELIM {
                    if let Ok(fb) = r.read_len_delimited() {
                        append_packed_u32_field_json(fb, field_num, &mut first, dst);
                    }
                } else if r.skip(wt).is_err() {
                    break;
                }
            }
        }
    }
    dst.push(']');
}

#[inline]
fn truncate_utf8_bytes(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}
