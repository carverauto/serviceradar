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
    pub(super) as_path_bytes: &'a [u8],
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

pub(super) fn scan_flow_message<'a>(bytes: &'a [u8]) -> Result<DecodedFlow<'a>, wire::WireError> {
    let mut f = DecodedFlow {
        as_path_bytes: bytes,
        ..DecodedFlow::default()
    };
    let mut r = wire::WireReader::new(bytes);
    while let Some((tag, wt)) = r.next_tag()? {
        match (tag, wt) {
            (1, wire::WIRE_VARINT) => f.flow_type = r.read_varint()?,
            (3, wire::WIRE_VARINT) => f.sampling_rate = r.read_varint()?,
            (6, wire::WIRE_LEN_DELIM) => f.src_addr = r.read_len_delimited()?,
            (7, wire::WIRE_LEN_DELIM) => f.dst_addr = r.read_len_delimited()?,
            (9, wire::WIRE_VARINT) => f.bytes = r.read_varint()?,
            (10, wire::WIRE_VARINT) => f.packets = r.read_varint()?,
            (11, wire::WIRE_LEN_DELIM) => f.sampler_addr = r.read_len_delimited()?,
            (14, wire::WIRE_VARINT) => f.src_as = r.read_varint()? as u32,
            (15, wire::WIRE_VARINT) => f.dst_as = r.read_varint()? as u32,
            (18, wire::WIRE_VARINT) => f.in_if = r.read_varint()? as u32,
            (19, wire::WIRE_VARINT) => f.out_if = r.read_varint()? as u32,
            (20, wire::WIRE_VARINT) => f.proto = u32::try_from(r.read_varint()?).map_err(|_| wire::WireError::new("invalid proto"))?,
            (21, wire::WIRE_VARINT) => f.src_port = u32::try_from(r.read_varint()?).map_err(|_| wire::WireError::new("invalid src_port"))?,
            (22, wire::WIRE_VARINT) => f.dst_port = u32::try_from(r.read_varint()?).map_err(|_| wire::WireError::new("invalid dst_port"))?,
            (26, wire::WIRE_VARINT) => f.tcp_flags = r.read_varint()? as u32,
            (27, wire::WIRE_VARINT) => f.src_mac = r.read_varint()?,
            (28, wire::WIRE_VARINT) => f.dst_mac = r.read_varint()?,
            (100, wire::WIRE_LEN_DELIM) => f.bgp_next_hop = r.read_len_delimited()?,
            (102, wire::WIRE_VARINT) => {
                let _ = r.read_varint()?;
                f.has_as_path = true;
            }
            (102, wire::WIRE_LEN_DELIM) => {
                if !r.read_len_delimited()?.is_empty() {
                    f.has_as_path = true;
                }
            }
            (107, wire::WIRE_LEN_DELIM) => f.protocol_name = r.read_str()?,
            (110, wire::WIRE_VARINT) => f.time_received_ns = r.read_varint()?,
            (111, wire::WIRE_VARINT) => f.time_flow_start_ns = r.read_varint()?,
            (112, wire::WIRE_VARINT) => f.time_flow_end_ns = r.read_varint()?,
            (113, wire::WIRE_VARINT) => f.bytes_in = r.read_varint()?,
            (114, wire::WIRE_VARINT) => f.bytes_out = r.read_varint()?,
            (115, wire::WIRE_VARINT) => f.packets_in = r.read_varint()?,
            (116, wire::WIRE_VARINT) => f.packets_out = r.read_varint()?,
            _ => r.skip(wt)?,
        }
    }
    Ok(f)
}

pub(super) fn try_scan_attributed<'a>(
    bytes: &'a [u8],
) -> Result<Option<(DecodedFlow<'a>, DecodedAttribution<'a>)>, wire::WireError> {
    let mut r = wire::WireReader::new(bytes);
    let mut event_type = "";
    let mut flow_bytes: Option<&'a [u8]> = None;
    let mut attr_bytes: Option<&'a [u8]> = None;
    let mut agent_id = "";
    let mut partition = "";

    while let Some((tag, wt)) = r.next_tag()? {
        match (tag, wt) {
            (1, wire::WIRE_LEN_DELIM) => event_type = r.read_str()?,
            (2, wire::WIRE_LEN_DELIM) => flow_bytes = Some(r.read_len_delimited()?),
            (3, wire::WIRE_LEN_DELIM) => attr_bytes = Some(r.read_len_delimited()?),
            (4, wire::WIRE_LEN_DELIM) => agent_id = r.read_str()?,
            (5, wire::WIRE_LEN_DELIM) => partition = r.read_str()?,
            _ => r.skip(wt)?,
        }
    }
    if event_type != ATTRIBUTED_EVENT_TYPE {
        return Ok(None);
    }
    let Some(fb) = flow_bytes else {
        return Ok(None);
    };
    let flow = scan_flow_message(fb)?;
    let mut attr = DecodedAttribution {
        event_type,
        agent_id,
        partition,
        ..DecodedAttribution::default()
    };
    if let Some(ab) = attr_bytes {
        let mut ar = wire::WireReader::new(ab);
        while let Some((atag, awt)) = ar.next_tag()? {
            match (atag, awt) {
                (1, wire::WIRE_VARINT) => attr.pid = ar.read_varint()? as u32,
                (2, wire::WIRE_LEN_DELIM) => attr.comm = truncate_utf8_bytes(ar.read_str()?, 16),
                (3, wire::WIRE_LEN_DELIM) => {
                    attr.cmdline = truncate_utf8_bytes(ar.read_str()?, 256)
                }
                (4, wire::WIRE_VARINT) => attr.uid = ar.read_varint()? as u32,
                (5, wire::WIRE_LEN_DELIM) => {
                    attr.container_id = truncate_utf8_bytes(ar.read_str()?, 64)
                }
                _ => ar.skip(awt)?,
            }
        }
    }
    Ok(Some((flow, attr)))
}

pub(super) fn write_packed_u32_field_json(bytes: &[u8], field_num: u32, dst: &mut String) {
    dst.push('[');
    let mut r = wire::WireReader::new(bytes);
    let mut first = true;
    while let Ok(Some((tag, wt))) = r.next_tag() {
        if tag == field_num && wt == wire::WIRE_VARINT {
            if let Ok(v) = r.read_varint() {
                if !first {
                    dst.push(',');
                }
                first = false;
                let _ = write!(dst, "{v}");
            }
        } else if tag == field_num && wt == wire::WIRE_LEN_DELIM {
            if let Ok(packed) = r.read_len_delimited() {
                let mut pr = wire::WireReader::new(packed);
                while !pr.is_eof() {
                    let Ok(v) = pr.read_varint() else { break };
                    if !first {
                        dst.push(',');
                    }
                    first = false;
                    let _ = write!(dst, "{v}");
                }
            }
        } else if r.skip(wt).is_err() {
            break;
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
