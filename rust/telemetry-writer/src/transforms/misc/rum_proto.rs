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

//! `RumBeaconV1` protobuf decoding for `rum.beacons.>`.

use crate::transforms::events::non_empty_trimmed;
use crate::transforms::logs::wire::{
    WIRE_FIXED64, WIRE_LEN_DELIM, WIRE_VARINT, WireError, WireReader, read_string_map_entry,
};

const MAX_SIGNED_INT: i32 = i32::MAX;

#[derive(Default)]
pub(super) struct RumBeaconView<'a> {
    pub(super) beacon_id: Option<&'a str>,
    pub(super) observed_at_unix_ms: i64,
    pub(super) web_property_id: Option<&'a str>,
    pub(super) canonical_origin: Option<&'a str>,
    pub(super) environment: Option<&'a str>,
    pub(super) url: Option<&'a str>,
    pub(super) host: Option<&'a str>,
    pub(super) path: Option<&'a str>,
    pub(super) metric_path: Option<&'a str>,
    pub(super) referrer: Option<&'a str>,
    pub(super) page_group: Option<&'a str>,
    pub(super) initiator: Option<&'a str>,
    pub(super) trace_id: Option<&'a str>,
    pub(super) span_id: Option<&'a str>,
    pub(super) session_id: Option<&'a str>,
    pub(super) user_agent: Option<&'a str>,
    pub(super) device_type: Option<&'a str>,
    pub(super) browser: Option<&'a str>,
    pub(super) os: Option<&'a str>,
    pub(super) lcp_ms: Option<f64>,
    pub(super) inp_ms: Option<f64>,
    pub(super) cls: Option<f64>,
    pub(super) fcp_ms: Option<f64>,
    pub(super) ttfb_ms: Option<f64>,
    pub(super) page_load_ms: Option<f64>,
    pub(super) dns_ms: Option<f64>,
    pub(super) connect_ms: Option<f64>,
    pub(super) tls_ms: Option<f64>,
    pub(super) dom_ready_ms: Option<f64>,
    pub(super) rage_clicks: i32,
    pub(super) js_errors: i32,
    pub(super) http_status: i32,
    pub(super) has_error: bool,
    pub(super) cdn_provider: Option<&'a str>,
    pub(super) cdn_cache_status: Option<&'a str>,
    pub(super) cdn_edge_rtt_ms: Option<f64>,
    pub(super) cdn_origin_rtt_ms: Option<f64>,
    pub(super) cdn_pop: Option<&'a str>,
    pub(super) server_timing_raw: Option<&'a str>,
    pub(super) client_ip: Option<&'a str>,
    pub(super) client_ip_anonymized: bool,
    pub(super) country: Option<&'a str>,
    pub(super) region: Option<&'a str>,
    pub(super) city: Option<&'a str>,
    pub(super) asn: Option<i32>,
    pub(super) as_org: Option<&'a str>,
    pub(super) prefix_tag: Option<&'a str>,
    pub(super) attributes: Vec<(&'a str, &'a str)>,
}

pub(super) fn decode_rum_beacon_proto(data: &[u8]) -> Result<RumBeaconView<'_>, &'static str> {
    let mut b = RumBeaconView::default();
    let mut r = WireReader::new(data);
    let mut saw_field = false;
    let w = |e: WireError| e.msg();
    while let Some((field, wt)) = r.next_tag().map_err(w)? {
        saw_field = true;
        match (field, wt) {
            (1..=19 | 34 | 35 | 38..=40 | 42..=44 | 46 | 47, WIRE_LEN_DELIM) => {
                let v = non_empty_trimmed(Some(r.read_str().map_err(w)?));
                match field {
                    1 => b.beacon_id = v,
                    3 => b.web_property_id = v,
                    4 => b.canonical_origin = v,
                    5 => b.environment = v,
                    6 => b.url = v,
                    7 => b.host = v,
                    8 => b.path = v,
                    9 => b.metric_path = v,
                    10 => b.referrer = v,
                    11 => b.page_group = v,
                    12 => b.initiator = v,
                    13 => b.trace_id = v,
                    14 => b.span_id = v,
                    15 => b.session_id = v,
                    16 => b.user_agent = v,
                    17 => b.device_type = v,
                    18 => b.browser = v,
                    19 => b.os = v,
                    34 => b.cdn_provider = v,
                    35 => b.cdn_cache_status = v,
                    38 => b.cdn_pop = v,
                    39 => b.server_timing_raw = v,
                    40 => b.client_ip = v,
                    42 => b.country = v,
                    43 => b.region = v,
                    44 => b.city = v,
                    46 => b.as_org = v,
                    _ => b.prefix_tag = v,
                }
            }
            (2, WIRE_VARINT) => {
                b.observed_at_unix_ms = i64::try_from(r.read_varint().map_err(w)?)
                    .map_err(|_| "observed_at overflow")?
            }
            (20..=29 | 36 | 37, WIRE_FIXED64) => {
                let v = Some(r.read_f64().map_err(w)?);
                match field {
                    20 => b.lcp_ms = v,
                    21 => b.inp_ms = v,
                    22 => b.cls = v,
                    23 => b.fcp_ms = v,
                    24 => b.ttfb_ms = v,
                    25 => b.page_load_ms = v,
                    26 => b.dns_ms = v,
                    27 => b.connect_ms = v,
                    28 => b.tls_ms = v,
                    29 => b.dom_ready_ms = v,
                    36 => b.cdn_edge_rtt_ms = v,
                    _ => b.cdn_origin_rtt_ms = v,
                }
            }
            (30..=32, WIRE_VARINT) => {
                let v = r.read_varint().map_err(w)?.min(MAX_SIGNED_INT as u64) as i32;
                match field {
                    30 => b.rage_clicks = v,
                    31 => b.js_errors = v,
                    _ => b.http_status = v,
                }
            }
            (33, WIRE_VARINT) => b.has_error = r.read_varint().map_err(w)? != 0,
            (41, WIRE_VARINT) => b.client_ip_anonymized = r.read_varint().map_err(w)? != 0,
            (45, WIRE_VARINT) => {
                let v = r.read_varint().map_err(w)?;
                b.asn = (v > 0 && v <= MAX_SIGNED_INT as u64).then_some(v as i32);
            }
            (48, WIRE_LEN_DELIM) => {
                let entry = r.read_len_delimited().map_err(w)?;
                b.attributes.push(read_string_map_entry(entry).map_err(w)?);
            }
            _ => r.skip(wt).map_err(w)?,
        }
    }
    if !saw_field {
        return Err("empty RumBeaconV1 payload");
    }
    Ok(b)
}
