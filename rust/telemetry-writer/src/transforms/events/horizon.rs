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

//! Horizon fail-open StarRocks projection & NATS status forwarding.

use bytes::Bytes;
use chrono::{DateTime, Utc};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

use crate::arena::{RowError, TableRowSink};
use crate::tables::TableId;
use crate::transforms::ids::encode_hex_lower;
use crate::transforms::{RepublishRequest, TransformContext, TransformOutputs};

use super::helpers::{parse_value_timestamp_micros, sink_for, val_non_empty_str};

const HORIZON_STATUS_TTL_SECS: i64 = 900;
const HORIZON_STATUS_MAX_FUTURE_SKEW_SECS: i64 = 60;

#[allow(clippy::too_many_arguments)]
pub(super) fn project_horizon_event(
    log_name: &str,
    time_us: i64,
    unmapped: &Value,
    unmapped_json: &str,
    now_us: i64,
    ctx: &TransformContext<'_>,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<(), RowError> {
    let Some(obj) = unmapped.as_object() else {
        return Ok(());
    };

    if ctx.starrocks_enabled {
        match log_name {
            "horizon.outage" => {
                if let Some(outage_id) = val_non_empty_str(obj.get("outage_id"))
                    && let Some(sink) = sink_for(sinks, TableId::HorizonOutages)
                {
                    let correlated = obj
                        .get("correlated_bgp_event_ids")
                        .and_then(|v| serde_json::to_string(v).ok())
                        .unwrap_or_else(|| "[]".to_owned());
                    sink.begin_row(ctx.msg_idx);
                    sink.push_timestamp_micros(time_us); // 0 time
                    sink.push_str(outage_id); // 1 outage_id
                    sink.push_str(val_non_empty_str(obj.get("status")).unwrap_or("active")); // 2 status
                    sink.push_str(val_non_empty_str(obj.get("severity")).unwrap_or("warning")); // 3 severity
                    sink.push_str(val_non_empty_str(obj.get("entity_type")).unwrap_or("unknown")); // 4 entity_type
                    sink.push_str(val_non_empty_str(obj.get("entity_key")).unwrap_or("")); // 5 entity_key
                    sink.push_opt_str(val_non_empty_str(obj.get("region"))); // 6 region
                    sink.push_opt_str(val_non_empty_str(obj.get("covering_prefix"))); // 7 covering_prefix
                    sink.push_opt_i64(parse_asn(obj.get("affected_asn"))); // 8 origin_asn
                    sink.push_i32(val_i32(obj.get("corroborating_pop_count")).unwrap_or(0)); // 9 corroborating_pop_count
                    sink.push_opt_f64(val_f64(obj.get("avg_forwarding_loss_pct"))); // 10 avg_forwarding_loss_pct
                    sink.push_opt_f64(val_f64(obj.get("avg_synthetic_failure_pct"))); // 11 avg_synthetic_failure_pct
                    sink.push_opt_i64(val_i64(obj.get("window_start_unix_ms"))); // 12 window_start_ms
                    sink.push_opt_i64(val_i64(obj.get("window_end_unix_ms"))); // 13 window_end_ms
                    sink.push_json_raw(&correlated); // 14 correlated_bgp_event_ids
                    sink.push_json_raw(unmapped_json); // 15 raw_data
                    sink.end_row()?;
                }
            }
            "horizon.bgp_anomaly" => {
                if let (Some(event_id), Some(prefix)) = (
                    val_non_empty_str(obj.get("event_id")),
                    val_non_empty_str(obj.get("covering_prefix")),
                ) && let Some(sink) = sink_for(sinks, TableId::HorizonBgpEvents)
                {
                    let as_path = obj
                        .get("as_path")
                        .and_then(|v| serde_json::to_string(v).ok())
                        .unwrap_or_else(|| "[]".to_owned());
                    sink.begin_row(ctx.msg_idx);
                    sink.push_timestamp_micros(time_us); // 0 time
                    sink.push_str(event_id); // 1 event_id
                    sink.push_str(val_non_empty_str(obj.get("kind")).unwrap_or("anomaly")); // 2 kind
                    sink.push_str(val_non_empty_str(obj.get("level")).unwrap_or("warning")); // 3 level
                    sink.push_str(prefix); // 4 prefix
                    sink.push_opt_i64(val_i64(obj.get("origin_asn"))); // 5 origin_asn
                    sink.push_json_raw(&as_path); // 6 as_path
                    sink.push_opt_str(val_non_empty_str(obj.get("rpki_status"))); // 7 rpki_status
                    sink.push_opt_str(val_non_empty_str(obj.get("caida_leak_inference"))); // 8 caida_leak_inference
                    sink.push_null(); // 9 watchlist_id
                    sink.push_null(); // 10 client_label
                    sink.push_opt_f64(val_f64(obj.get("pathsense_score")).filter(|&s| s >= 0.0)); // 11 pathsense_score
                    sink.push_opt_str(val_non_empty_str(obj.get("pathsense_band"))); // 12 pathsense_band
                    sink.push_opt_str(val_non_empty_str(obj.get("pathsense_model_date"))); // 13 pathsense_model_date
                    sink.push_json_raw(unmapped_json); // 14 raw_data
                    sink.end_row()?;
                }
            }
            "horizon.bgp_watchlist" => {
                if let (Some(event_id), Some(prefix)) = (
                    val_non_empty_str(obj.get("event_id")),
                    val_non_empty_str(obj.get("observed_prefix")),
                ) && let Some(sink) = sink_for(sinks, TableId::HorizonBgpEvents)
                {
                    let as_path = obj
                        .get("observed_as_path")
                        .and_then(|v| serde_json::to_string(v).ok())
                        .unwrap_or_else(|| "[]".to_owned());
                    sink.begin_row(ctx.msg_idx);
                    sink.push_timestamp_micros(time_us); // 0 time
                    sink.push_str(event_id); // 1 event_id
                    sink.push_str("watchlist"); // 2 kind
                    sink.push_str(val_non_empty_str(obj.get("level")).unwrap_or("warning")); // 3 level
                    sink.push_str(prefix); // 4 prefix
                    sink.push_opt_i64(val_i64(obj.get("observed_origin_asn"))); // 5 origin_asn
                    sink.push_json_raw(&as_path); // 6 as_path
                    sink.push_null(); // 7 rpki_status
                    sink.push_null(); // 8 caida_leak_inference
                    sink.push_opt_str(val_non_empty_str(obj.get("watchlist_id"))); // 9 watchlist_id
                    sink.push_opt_str(val_non_empty_str(obj.get("label"))); // 10 client_label
                    sink.push_opt_f64(val_f64(obj.get("pathsense_score")).filter(|&s| s >= 0.0)); // 11 pathsense_score
                    sink.push_opt_str(val_non_empty_str(obj.get("pathsense_band"))); // 12 pathsense_band
                    sink.push_opt_str(val_non_empty_str(obj.get("pathsense_model_date"))); // 13 pathsense_model_date
                    sink.push_json_raw(unmapped_json); // 14 raw_data
                    sink.end_row()?;
                }
            }
            "horizon.bgp_zombie" => {
                if let (Some(episode_id), Some(prefix)) = (
                    val_non_empty_str(obj.get("episode_id")),
                    val_non_empty_str(obj.get("covering_prefix")),
                ) && let Some(sink) = sink_for(sinks, TableId::HorizonBgpZombies)
                {
                    let status = val_non_empty_str(obj.get("status")).unwrap_or("active");
                    let resolved_at = if status.eq_ignore_ascii_case("resolved")
                        || status.eq_ignore_ascii_case("cleared")
                    {
                        Some(time_us)
                    } else {
                        None
                    };
                    let first_seen_at =
                        obj.get("first_seen").and_then(parse_value_timestamp_micros);
                    let stuck = obj
                        .get("stuck_peer_asns")
                        .and_then(|v| serde_json::to_string(v).ok())
                        .unwrap_or_else(|| "[]".to_owned());
                    sink.begin_row(ctx.msg_idx);
                    sink.push_timestamp_micros(time_us); // 0 time
                    sink.push_str(episode_id); // 1 episode_id
                    sink.push_str(status); // 2 status
                    sink.push_str(prefix); // 3 prefix
                    sink.push_opt_i64(val_i64(obj.get("origin_asn"))); // 4 origin_asn
                    sink.push_opt_f64(val_f64(obj.get("divergence_pct"))); // 5 divergence_pct
                    sink.push_bool(val_bool(obj.get("is_beacon"))); // 6 is_beacon
                    sink.push_opt_i32(val_i32(obj.get("withdrawn_peers"))); // 7 withdrawn_peers
                    sink.push_opt_i32(val_i32(obj.get("total_peers"))); // 8 total_peers
                    sink.push_json_raw(&stuck); // 9 stuck_peer_asns
                    sink.push_opt_timestamp_micros(first_seen_at); // 10 first_seen_at
                    sink.push_opt_timestamp_micros(resolved_at); // 11 resolved_at
                    sink.push_json_raw(unmapped_json); // 12 raw_data
                    sink.end_row()?;
                }
            }
            "horizon.path_hop" => {
                if let (Some(round_id), Some(target_id), Some(pop_id), Some(hop_ttl)) = (
                    val_non_empty_str(obj.get("round_id")),
                    val_non_empty_str(obj.get("target_id")),
                    val_non_empty_str(obj.get("pop_id")),
                    val_i32(obj.get("hop_ttl")).filter(|&t| t >= 0),
                ) && let Some(sink) = sink_for(sinks, TableId::HorizonPathHops)
                {
                    sink.begin_row(ctx.msg_idx);
                    sink.push_timestamp_micros(time_us); // 0 time
                    sink.push_str(round_id); // 1 round_id
                    sink.push_str(target_id); // 2 target_id
                    sink.push_str(pop_id); // 3 pop_id
                    sink.push_i32(hop_ttl); // 4 hop_ttl
                    sink.push_opt_str(val_non_empty_str(obj.get("hop_ip"))); // 5 hop_ip
                    sink.push_opt_str(val_non_empty_str(obj.get("router_alias_id"))); // 6 router_alias_id
                    sink.push_opt_f64(val_f64(obj.get("alias_confidence"))); // 7 alias_confidence
                    sink.push_opt_i64(parse_asn(obj.get("asn"))); // 8 asn
                    sink.push_opt_str(val_non_empty_str(obj.get("as_org"))); // 9 as_org
                    sink.push_bool(val_bool(obj.get("is_cloud"))); // 10 is_cloud
                    sink.push_opt_str(val_non_empty_str(obj.get("cloud_provider"))); // 11 cloud_provider
                    sink.push_opt_str(val_non_empty_str(obj.get("cloud_region"))); // 12 cloud_region
                    sink.push_opt_f64(val_f64(obj.get("forwarding_loss_pct"))); // 13 forwarding_loss_pct
                    sink.push_opt_f64(val_f64(obj.get("avg_rtt_ms"))); // 14 avg_rtt_ms
                    sink.push_opt_i32(val_i32(obj.get("effective_path_mtu"))); // 15 effective_path_mtu
                    sink.push_bool(val_bool(obj.get("mtu_blackhole_detected"))); // 16 mtu_blackhole_detected
                    sink.push_opt_i32(val_i32(obj.get("blackhole_hop_ttl"))); // 17 blackhole_hop_ttl
                    sink.push_json_raw(unmapped_json); // 18 raw_data
                    sink.end_row()?;
                }
            }
            _ => {}
        }
    }

    // Emit NATS status republishes for fresh outage & bgp_anomaly events.
    let expires_us = time_us.saturating_add(HORIZON_STATUS_TTL_SECS * 1_000_000);
    let earliest_us = time_us.saturating_sub(HORIZON_STATUS_MAX_FUTURE_SKEW_SECS * 1_000_000);
    if !(earliest_us..=expires_us).contains(&now_us) {
        return Ok(());
    }
    let timestamp = DateTime::<Utc>::from_timestamp_micros(time_us)
        .map(|dt| dt.to_rfc3339())
        .unwrap_or_default();

    match log_name {
        "horizon.outage" => {
            let Some(outage_id) = val_non_empty_str(obj.get("outage_id")) else {
                return Ok(());
            };
            let entity_type = val_non_empty_str(obj.get("entity_type"));
            let raw_status = val_non_empty_str(obj.get("status"));
            let Some(raw_status) = raw_status else {
                return Ok(());
            };
            let outage_state = if raw_status.eq_ignore_ascii_case("cleared") {
                "up"
            } else {
                raw_status
            };
            let (entity_id, node_kind, origin_asn) = map_outage_entity(entity_type, obj);
            let Some(entity_id) = entity_id else {
                return Ok(());
            };
            let subject = format!(
                "serviceradar.horizon.outages.{}",
                subject_token(entity_type.unwrap_or("unknown"))
            );
            let msg_id = horizon_status_msg_id("outage", outage_id, &timestamp, outage_state);
            let mut status_obj = Map::new();
            status_obj.insert("entity_id".to_owned(), Value::String(entity_id));
            if let Some(k) = node_kind {
                status_obj.insert("kind".to_owned(), Value::String(k.to_owned()));
            }
            status_obj.insert(
                "outage_state".to_owned(),
                Value::String(outage_state.to_owned()),
            );
            if let Some(p) = val_non_empty_str(obj.get("covering_prefix")) {
                status_obj.insert("covering_prefix".to_owned(), Value::String(p.to_owned()));
            }
            if let Some(asn) = origin_asn {
                status_obj.insert("origin_asn".to_owned(), Value::from(asn));
            }
            status_obj.insert(
                "event_type".to_owned(),
                Value::String("horizon.outage".to_owned()),
            );
            status_obj.insert("timestamp".to_owned(), Value::String(timestamp));
            status_obj.insert("ttl_secs".to_owned(), Value::from(HORIZON_STATUS_TTL_SECS));
            if let Ok(encoded) = serde_json::to_vec(&Value::Object(status_obj)) {
                outputs.republishes.push(RepublishRequest {
                    horizon_expires_us: Some(expires_us),
                    subject,
                    payload: Bytes::from(encoded),
                    headers: vec![("Nats-Msg-Id".to_owned(), msg_id)],
                });
            }
        }
        "horizon.bgp_anomaly" => {
            let Some(event_id) = val_non_empty_str(obj.get("event_id")) else {
                return Ok(());
            };
            let kind = val_non_empty_str(obj.get("kind")).unwrap_or("anomaly");
            let covering_prefix = val_non_empty_str(obj.get("covering_prefix"));
            let origin_asn = parse_asn(obj.get("origin_asn"));
            let entity_id = if let Some(p) = covering_prefix {
                p.to_owned()
            } else if let Some(asn) = origin_asn.filter(|&a| a > 0) {
                format!("asn:{asn}")
            } else {
                return Ok(());
            };
            let node_kind = if entity_id.contains('/') {
                "Prefix"
            } else {
                "ASN"
            };
            let rtbh_active = val_bool(obj.get("rtbh_blackhole")) || kind == "rtbh_blackhole";
            let subject = format!("serviceradar.horizon.bgp.{}", subject_token(kind));
            let msg_id = horizon_status_msg_id("bgp", event_id, &timestamp, kind);
            let mut status_obj = Map::new();
            status_obj.insert("entity_id".to_owned(), Value::String(entity_id));
            status_obj.insert("kind".to_owned(), Value::String(node_kind.to_owned()));
            if let Some(p) = covering_prefix {
                status_obj.insert("covering_prefix".to_owned(), Value::String(p.to_owned()));
            }
            if let Some(asn) = origin_asn {
                status_obj.insert("origin_asn".to_owned(), Value::from(asn));
            }
            if let Some(rpki) = val_non_empty_str(obj.get("rpki_status")) {
                status_obj.insert("rpki_state".to_owned(), Value::String(rpki.to_owned()));
            }
            status_obj.insert("rtbh_active".to_owned(), Value::Bool(rtbh_active));
            status_obj.insert("event_type".to_owned(), Value::String(kind.to_owned()));
            status_obj.insert("timestamp".to_owned(), Value::String(timestamp));
            status_obj.insert("ttl_secs".to_owned(), Value::from(HORIZON_STATUS_TTL_SECS));
            if let Ok(encoded) = serde_json::to_vec(&Value::Object(status_obj)) {
                outputs.republishes.push(RepublishRequest {
                    horizon_expires_us: Some(expires_us),
                    subject,
                    payload: Bytes::from(encoded),
                    headers: vec![("Nats-Msg-Id".to_owned(), msg_id)],
                });
            }
        }
        _ => {}
    }
    Ok(())
}

fn map_outage_entity<'a>(
    entity_type: Option<&'a str>,
    obj: &'a Map<String, Value>,
) -> (Option<String>, Option<&'a str>, Option<i64>) {
    let entity_key = val_non_empty_str(obj.get("entity_key"));
    let affected_asn = parse_asn(obj.get("affected_asn"));
    match entity_type.map(|s| s.to_ascii_lowercase()).as_deref() {
        Some("asn") => {
            let asn = affected_asn.or_else(|| entity_key.and_then(parse_asn_str));
            if let Some(a) = asn.filter(|&v| v > 0) {
                (Some(format!("asn:{a}")), Some("ASN"), Some(a))
            } else {
                (None, None, None)
            }
        }
        Some("saas") => {
            let id = val_non_empty_str(obj.get("saas_service")).or(entity_key);
            (
                id.map(|v| prefix_id("saas:", v)),
                Some("SaasTarget"),
                affected_asn,
            )
        }
        Some("ixp") => {
            let id = val_non_empty_str(obj.get("ixp")).or(entity_key);
            (id.map(|v| prefix_id("ixp:", v)), Some("IXP"), affected_asn)
        }
        Some("pop" | "vantage") => (
            entity_key.map(|v| prefix_id("vantage:", v)),
            Some("Vantage"),
            affected_asn,
        ),
        Some("prefix") => {
            let cidr = val_non_empty_str(obj.get("covering_prefix")).or(entity_key);
            (cidr.map(str::to_owned), Some("Prefix"), affected_asn)
        }
        _ => (entity_key.map(str::to_owned), entity_type, affected_asn),
    }
}

fn prefix_id(prefix: &str, id: &str) -> String {
    if id.starts_with(prefix) {
        id.to_owned()
    } else {
        format!("{prefix}{id}")
    }
}

fn subject_token(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    let mut last_underscore = false;
    for ch in value.trim().chars() {
        let lower = ch.to_ascii_lowercase();
        if lower.is_ascii_alphanumeric() || lower == '-' || lower == '_' {
            out.push(lower);
            last_underscore = false;
        } else if !last_underscore && !out.is_empty() {
            out.push('_');
            last_underscore = true;
        }
    }
    let trimmed = out.trim_matches('_');
    if trimmed.is_empty() {
        "unknown".to_owned()
    } else {
        trimmed.to_owned()
    }
}

fn horizon_status_msg_id(kind: &str, id: &str, timestamp: &str, state: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"horizon.status:");
    hasher.update(kind.as_bytes());
    hasher.update(b":");
    hasher.update(id.as_bytes());
    hasher.update(b":");
    hasher.update(timestamp.as_bytes());
    hasher.update(b":");
    hasher.update(state.as_bytes());
    let digest = hasher.finalize();
    let mut hex = [0u8; 64];
    encode_hex_lower(&digest, &mut hex);
    format!("horizon-status-{}", std::str::from_utf8(&hex).unwrap_or(""))
}

fn val_i64(v: Option<&Value>) -> Option<i64> {
    match v? {
        Value::Number(n) => n.as_i64().or_else(|| n.as_f64().map(|f| f as i64)),
        Value::String(s) => s.trim().parse::<i64>().ok(),
        _ => None,
    }
}

fn val_i32(v: Option<&Value>) -> Option<i32> {
    val_i64(v).and_then(|i| i32::try_from(i).ok())
}

fn val_f64(v: Option<&Value>) -> Option<f64> {
    match v? {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => s.trim().parse::<f64>().ok(),
        _ => None,
    }
}

fn val_bool(v: Option<&Value>) -> bool {
    match v {
        Some(Value::Bool(b)) => *b,
        Some(Value::String(s)) => s == "true" || s == "1",
        _ => false,
    }
}

fn parse_asn(v: Option<&Value>) -> Option<i64> {
    match v? {
        Value::Number(n) => n.as_i64(),
        Value::String(s) => parse_asn_str(s),
        _ => None,
    }
}

fn parse_asn_str(s: &str) -> Option<i64> {
    let trimmed = s.trim();
    let stripped = trimmed
        .strip_prefix("AS")
        .or_else(|| trimmed.strip_prefix("as"))
        .unwrap_or(trimmed);
    stripped.parse::<i64>().ok()
}
