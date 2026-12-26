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

//! RUM beacons (`rum.beacons.>`) transform — zero-copy protobuf with JSON fallback.

use std::borrow::Cow;
use std::net::IpAddr;

use serde::Deserialize;
use serde_json::{Map, Value};

use crate::arena::{RowError, ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::{non_empty_trimmed, parse_timestamp_micros, sink_for};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::mtr_scans::row_rejected;
use super::rum_proto::{RumBeaconView, decode_rum_beacon_proto};

const MAX_SIGNED_INT: i32 = i32::MAX;

fn looks_like_json_object(data: &[u8]) -> bool {
    data.iter()
        .find(|c| !c.is_ascii_whitespace())
        .is_some_and(|&c| c == b'{')
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct RumBeaconJson<'a> {
    #[serde(borrow)]
    web_property_id: Option<Cow<'a, str>>,
    #[serde(borrow)]
    beacon_id: Option<Cow<'a, str>>,
    #[serde(borrow)]
    observed_at: Option<Cow<'a, str>>,
    observed_at_unix_ms: Option<i64>,
    #[serde(borrow)]
    canonical_origin: Option<Cow<'a, str>>,
    #[serde(borrow)]
    environment: Option<Cow<'a, str>>,
    #[serde(borrow)]
    url: Option<Cow<'a, str>>,
    #[serde(borrow)]
    host: Option<Cow<'a, str>>,
    #[serde(borrow)]
    path: Option<Cow<'a, str>>,
    #[serde(borrow)]
    metric_path: Option<Cow<'a, str>>,
    #[serde(borrow)]
    referrer: Option<Cow<'a, str>>,
    #[serde(borrow)]
    page_group: Option<Cow<'a, str>>,
    #[serde(borrow)]
    initiator: Option<Cow<'a, str>>,
    #[serde(borrow)]
    trace_id: Option<Cow<'a, str>>,
    #[serde(borrow)]
    span_id: Option<Cow<'a, str>>,
    #[serde(borrow)]
    session_id: Option<Cow<'a, str>>,
    #[serde(borrow)]
    user_agent: Option<Cow<'a, str>>,
    #[serde(borrow)]
    device_type: Option<Cow<'a, str>>,
    #[serde(borrow)]
    browser: Option<Cow<'a, str>>,
    #[serde(borrow)]
    os: Option<Cow<'a, str>>,
    lcp_ms: Option<f64>,
    inp_ms: Option<f64>,
    cls: Option<f64>,
    fcp_ms: Option<f64>,
    ttfb_ms: Option<f64>,
    page_load_ms: Option<f64>,
    dns_ms: Option<f64>,
    connect_ms: Option<f64>,
    tls_ms: Option<f64>,
    dom_ready_ms: Option<f64>,
    rage_clicks: Option<i64>,
    js_errors: Option<i64>,
    http_status: Option<i64>,
    has_error: Option<bool>,
    #[serde(borrow)]
    cdn_provider: Option<Cow<'a, str>>,
    #[serde(borrow)]
    cdn_cache_status: Option<Cow<'a, str>>,
    cdn_edge_rtt_ms: Option<f64>,
    cdn_origin_rtt_ms: Option<f64>,
    #[serde(borrow)]
    cdn_pop: Option<Cow<'a, str>>,
    #[serde(borrow)]
    server_timing_raw: Option<Cow<'a, str>>,
    #[serde(borrow)]
    client_ip: Option<Cow<'a, str>>,
    client_ip_anonymized: Option<bool>,
    #[serde(borrow)]
    country: Option<Cow<'a, str>>,
    #[serde(borrow)]
    region: Option<Cow<'a, str>>,
    #[serde(borrow)]
    city: Option<Cow<'a, str>>,
    asn: Option<i64>,
    #[serde(borrow)]
    as_org: Option<Cow<'a, str>>,
    #[serde(borrow)]
    prefix_tag: Option<Cow<'a, str>>,
    attributes: Option<Value>,
}

fn write_rum_beacon_row(
    sink: &mut TableRowSink,
    msg_idx: u32,
    b: &RumBeaconView<'_>,
    observed_at_us: i64,
    attrs_json: &str,
    ctx: &TransformContext<'_>,
    created_at_us: i64,
) -> Result<(), RowError> {
    // Enrich missing geo/asn/prefix_tag from `network_tries` snapshot.
    let mut country = b.country;
    let mut region = b.region;
    let mut city = b.city;
    let mut asn = b.asn;
    let mut prefix_tag = b.prefix_tag;

    let tries_guard = ctx.snapshots.network_tries.load();
    if let (Some(ip_str), Some(tries)) = (b.client_ip, tries_guard.as_deref())
        && let Ok(ip) = ip_str.parse::<IpAddr>()
    {
        if let Some(geo) = tries.value.geo_for(ip) {
            country = country.or(geo.country_code.as_deref());
            region = region.or(geo.region.as_deref());
            city = city.or(geo.city.as_deref());
            asn = asn.or_else(|| {
                geo.asn
                    .and_then(|a| i32::try_from(a).ok())
                    .filter(|&a| a > 0)
            });
        }
        if prefix_tag.is_none()
            && let Some(tags) = tries.value.prefix_tags_for(ip)
        {
            prefix_tag = tags.first().map(String::as_str);
        }
    }

    sink.begin_row(msg_idx);
    sink.push_str(b.web_property_id.unwrap_or("")); // 0 web_property_id
    sink.push_timestamp_micros(observed_at_us); // 1 observed_at
    sink.push_str(b.beacon_id.unwrap_or("")); // 2 beacon_id
    sink.push_opt_str(b.canonical_origin); // 3 canonical_origin
    sink.push_opt_str(b.environment); // 4 environment
    sink.push_opt_str(b.url); // 5 url
    sink.push_opt_str(b.host); // 6 host
    sink.push_opt_str(b.path); // 7 path
    sink.push_opt_str(b.metric_path); // 8 metric_path
    sink.push_opt_str(b.referrer); // 9 referrer
    sink.push_opt_str(b.page_group); // 10 page_group
    sink.push_opt_str(b.initiator); // 11 initiator
    sink.push_opt_str(b.trace_id); // 12 trace_id
    sink.push_opt_str(b.span_id); // 13 span_id
    sink.push_opt_str(b.session_id); // 14 session_id
    sink.push_opt_str(b.user_agent); // 15 user_agent
    sink.push_opt_str(b.device_type); // 16 device_type
    sink.push_opt_str(b.browser); // 17 browser
    sink.push_opt_str(b.os); // 18 os
    sink.push_opt_f64(b.lcp_ms); // 19 lcp_ms
    sink.push_opt_f64(b.inp_ms); // 20 inp_ms
    sink.push_opt_f64(b.cls); // 21 cls
    sink.push_opt_f64(b.fcp_ms); // 22 fcp_ms
    sink.push_opt_f64(b.ttfb_ms); // 23 ttfb_ms
    sink.push_opt_f64(b.page_load_ms); // 24 page_load_ms
    sink.push_opt_f64(b.dns_ms); // 25 dns_ms
    sink.push_opt_f64(b.connect_ms); // 26 connect_ms
    sink.push_opt_f64(b.tls_ms); // 27 tls_ms
    sink.push_opt_f64(b.dom_ready_ms); // 28 dom_ready_ms
    sink.push_i32(b.rage_clicks); // 29 rage_clicks
    sink.push_i32(b.js_errors); // 30 js_errors
    sink.push_i32(b.http_status); // 31 http_status
    sink.push_bool(b.has_error); // 32 has_error
    sink.push_opt_str(b.cdn_provider); // 33 cdn_provider
    sink.push_opt_str(b.cdn_cache_status); // 34 cdn_cache_status
    sink.push_opt_f64(b.cdn_edge_rtt_ms); // 35 cdn_edge_rtt_ms
    sink.push_opt_f64(b.cdn_origin_rtt_ms); // 36 cdn_origin_rtt_ms
    sink.push_opt_str(b.cdn_pop); // 37 cdn_pop
    sink.push_opt_str(b.server_timing_raw); // 38 server_timing_raw
    sink.push_opt_str(b.client_ip); // 39 client_ip
    sink.push_bool(b.client_ip_anonymized); // 40 client_ip_anonymized
    sink.push_opt_str(country); // 41 country
    sink.push_opt_str(region); // 42 region
    sink.push_opt_str(city); // 43 city
    sink.push_opt_i32(asn); // 44 asn
    sink.push_opt_str(b.as_org); // 45 as_org
    sink.push_opt_str(prefix_tag); // 46 prefix_tag
    sink.push_json_raw(attrs_json); // 47 attributes
    sink.push_timestamp_micros(created_at_us); // 48 created_at
    sink.end_row()
}

/// Transforms `rum.beacons.>` protobuf (`RumBeaconV1`) or JSON beacons into `TableId::RumBeacons`.
pub fn transform_rum_beacons(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    _outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if !looks_like_json_object(msg.payload) {
        let b = match decode_rum_beacon_proto(msg.payload) {
            Ok(b) => b,
            Err(detail) => {
                return Ok(TransformOutcome::DeadLetter {
                    reason: "invalid_rum_beacon".to_owned(),
                    detail: detail.to_owned(),
                });
            }
        };
        if b.web_property_id.is_none() || b.beacon_id.is_none() {
            return Ok(TransformOutcome::DeadLetter {
                reason: "missing_rum_key".to_owned(),
                detail: "web_property_id and beacon_id are required".to_owned(),
            });
        }
        if b.observed_at_unix_ms <= 0 {
            return Ok(TransformOutcome::DeadLetter {
                reason: "missing_observed_at".to_owned(),
                detail: "observed_at_unix_ms required".to_owned(),
            });
        }
        let Some(observed_at_us) = b.observed_at_unix_ms.checked_mul(1_000) else {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_timestamp".to_owned(),
                detail: "observed_at_unix_ms overflow".to_owned(),
            });
        };
        arena.reset_scratch();
        if b.attributes.is_empty() {
            arena.scratch_str.push_str("{}");
        } else {
            let mut map = Map::with_capacity(b.attributes.len());
            for &(k, v) in &b.attributes {
                map.insert(k.to_owned(), Value::String(v.to_owned()));
            }
            arena.scratch_str = serde_json::to_string(&map).unwrap_or_else(|_| "{}".to_owned());
        }
        if let Some(sink) = sink_for(sinks, TableId::RumBeacons)
            && let Err(err) = write_rum_beacon_row(
                sink,
                ctx.msg_idx,
                &b,
                observed_at_us,
                &arena.scratch_str,
                ctx,
                msg.received_at_us,
            )
        {
            return Ok(row_rejected(&err));
        }
        return Ok(TransformOutcome::Stored);
    }

    let j: RumBeaconJson<'_> = match serde_json::from_slice(msg.payload) {
        Ok(p) => p,
        Err(_) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_rum_beacon".to_owned(),
                detail: "payload is not a valid JSON RUM beacon object".to_owned(),
            });
        }
    };
    let (Some(web_property_id), Some(beacon_id)) = (
        non_empty_trimmed(j.web_property_id.as_deref()),
        non_empty_trimmed(j.beacon_id.as_deref()),
    ) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_rum_key".to_owned(),
            detail: "web_property_id and beacon_id are required".to_owned(),
        });
    };
    let observed_at_us = j
        .observed_at
        .as_deref()
        .and_then(parse_timestamp_micros)
        .or_else(|| {
            j.observed_at_unix_ms
                .filter(|&ms| ms > 0)
                .and_then(|ms| ms.checked_mul(1_000))
        });
    let Some(observed_at_us) = observed_at_us else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_observed_at".to_owned(),
            detail: "observed_at or observed_at_unix_ms required".to_owned(),
        });
    };

    let clamp_i32 = |v: Option<i64>| v.unwrap_or(0).clamp(0, i64::from(MAX_SIGNED_INT)) as i32;
    let view = RumBeaconView {
        beacon_id: Some(beacon_id),
        observed_at_unix_ms: observed_at_us / 1_000,
        web_property_id: Some(web_property_id),
        canonical_origin: non_empty_trimmed(j.canonical_origin.as_deref()),
        environment: non_empty_trimmed(j.environment.as_deref()),
        url: non_empty_trimmed(j.url.as_deref()),
        host: non_empty_trimmed(j.host.as_deref()),
        path: non_empty_trimmed(j.path.as_deref()),
        metric_path: non_empty_trimmed(j.metric_path.as_deref()),
        referrer: non_empty_trimmed(j.referrer.as_deref()),
        page_group: non_empty_trimmed(j.page_group.as_deref()),
        initiator: non_empty_trimmed(j.initiator.as_deref()),
        trace_id: non_empty_trimmed(j.trace_id.as_deref()),
        span_id: non_empty_trimmed(j.span_id.as_deref()),
        session_id: non_empty_trimmed(j.session_id.as_deref()),
        user_agent: non_empty_trimmed(j.user_agent.as_deref()),
        device_type: non_empty_trimmed(j.device_type.as_deref()),
        browser: non_empty_trimmed(j.browser.as_deref()),
        os: non_empty_trimmed(j.os.as_deref()),
        lcp_ms: j.lcp_ms,
        inp_ms: j.inp_ms,
        cls: j.cls,
        fcp_ms: j.fcp_ms,
        ttfb_ms: j.ttfb_ms,
        page_load_ms: j.page_load_ms,
        dns_ms: j.dns_ms,
        connect_ms: j.connect_ms,
        tls_ms: j.tls_ms,
        dom_ready_ms: j.dom_ready_ms,
        rage_clicks: clamp_i32(j.rage_clicks),
        js_errors: clamp_i32(j.js_errors),
        http_status: clamp_i32(j.http_status),
        has_error: j.has_error.unwrap_or(false),
        cdn_provider: non_empty_trimmed(j.cdn_provider.as_deref()),
        cdn_cache_status: non_empty_trimmed(j.cdn_cache_status.as_deref()),
        cdn_edge_rtt_ms: j.cdn_edge_rtt_ms,
        cdn_origin_rtt_ms: j.cdn_origin_rtt_ms,
        cdn_pop: non_empty_trimmed(j.cdn_pop.as_deref()),
        server_timing_raw: non_empty_trimmed(j.server_timing_raw.as_deref()),
        client_ip: non_empty_trimmed(j.client_ip.as_deref()),
        client_ip_anonymized: j.client_ip_anonymized.unwrap_or(true),
        country: non_empty_trimmed(j.country.as_deref()),
        region: non_empty_trimmed(j.region.as_deref()),
        city: non_empty_trimmed(j.city.as_deref()),
        asn: j
            .asn
            .filter(|&a| a > 0 && a <= i64::from(MAX_SIGNED_INT))
            .map(|a| a as i32),
        as_org: non_empty_trimmed(j.as_org.as_deref()),
        prefix_tag: non_empty_trimmed(j.prefix_tag.as_deref()),
        attributes: Vec::new(),
    };
    let attrs_json = j
        .attributes
        .as_ref()
        .filter(|v| v.is_object())
        .and_then(|v| serde_json::to_string(v).ok())
        .unwrap_or_else(|| "{}".to_owned());

    if let Some(sink) = sink_for(sinks, TableId::RumBeacons)
        && let Err(err) = write_rum_beacon_row(
            sink,
            ctx.msg_idx,
            &view,
            observed_at_us,
            &attrs_json,
            ctx,
            msg.received_at_us,
        )
    {
        return Ok(row_rejected(&err));
    }

    Ok(TransformOutcome::Stored)
}
