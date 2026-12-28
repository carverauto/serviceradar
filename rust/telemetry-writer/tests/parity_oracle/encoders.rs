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

//! Protobuf wire encoders for parity oracle fixtures.

use sha2::{Digest, Sha256};

use crate::runner::{OracleCase, SYNTHETIC_TS_NANOS};

#[path = "../../src/test_collectors.rs"]
mod collectors;
#[path = "../../fixtures/wire.rs"]
mod wire;
use wire::*;

fn parse_mac_u64(raw: &str) -> u64 {
    raw.split(':')
        .filter_map(|part| u8::from_str_radix(part, 16).ok())
        .fold(0u64, |acc, b| (acc << 8) | u64::from(b))
}

fn encode_metric_batch_proto(p: &serde_json::Value) -> Vec<u8> {
    // serviceradar.metric.v1.MetricBatch (proto/metric/v1/metric.proto)
    let mut batch = Vec::new();
    encode_str_field(
        1,
        p["schema_version"]
            .as_str()
            .unwrap_or("serviceradar.metric.v1"),
        &mut batch,
    );

    let mut res = Vec::new();
    if let Some(v) = p["agent_id"].as_str() {
        encode_str_field(1, v, &mut res);
    }
    if let Some(v) = p["gateway_id"].as_str() {
        encode_str_field(2, v, &mut res);
    }
    if let Some(v) = p["partition"].as_str() {
        encode_str_field(3, v, &mut res);
    }
    if let Some(v) = p["service_name"].as_str() {
        encode_str_field(4, v, &mut res);
    }
    if let Some(v) = p["device_id"].as_str() {
        encode_str_field(9, v, &mut res);
    }
    if !res.is_empty() {
        encode_bytes_field(2, &res, &mut batch);
    }

    if let Some(source) = p["source"].as_str() {
        let mut identity = Vec::new();
        encode_str_field(1, source, &mut identity);
        encode_bytes_field(3, &identity, &mut batch);
    }
    let emitted_ns = p["emitted_at_unix_nano"]
        .as_u64()
        .unwrap_or(SYNTHETIC_TS_NANOS);
    encode_varint_field(6, emitted_ns, &mut batch);

    if let Some(metrics) = p["metrics"].as_array() {
        for m in metrics {
            let mut mb = Vec::new();
            if let Some(name) = m["metric_name"].as_str() {
                encode_str_field(1, name, &mut mb);
            }
            if let Some(mtype) = m["metric_type"].as_str() {
                encode_str_field(2, mtype, &mut mb);
            }
            if let Some(kind) = m["kind"].as_u64() {
                encode_varint_field(3, kind, &mut mb);
            }
            if let Some(unit) = m["unit"].as_str() {
                encode_str_field(6, unit, &mut mb);
            }

            if let Some(points) = m["points"].as_array() {
                for pt in points {
                    let mut pb = Vec::new();
                    if let Some(val) = pt["value"].as_f64() {
                        encode_f64_field(1, val, &mut pb);
                    }
                    if let Some(raw) = pt["raw_value"].as_str() {
                        encode_str_field(2, raw, &mut pb);
                    }
                    let obs_ns = pt["observed_at_unix_nano"].as_u64().unwrap_or(emitted_ns);
                    encode_varint_field(4, obs_ns, &mut pb);
                    if let Some(attrs) = pt["attributes"].as_object() {
                        for (k, v) in attrs {
                            if let Some(vs) = v.as_str() {
                                encode_bytes_field(20, &encode_string_map_entry(k, vs), &mut pb);
                            }
                        }
                    }
                    if let Some(meta) = pt["metadata"].as_object() {
                        for (k, v) in meta {
                            if let Some(vs) = v.as_str() {
                                encode_bytes_field(21, &encode_string_map_entry(k, vs), &mut pb);
                            }
                        }
                    }
                    encode_bytes_field(20, &pb, &mut mb);
                }
            }

            if let Some(tags) = m["tags"].as_object() {
                for (k, v) in tags {
                    if let Some(vs) = v.as_str() {
                        encode_bytes_field(30, &encode_string_map_entry(k, vs), &mut mb);
                    }
                }
            }
            if let Some(meta) = m["metadata"].as_object() {
                for (k, v) in meta {
                    if let Some(vs) = v.as_str() {
                        encode_bytes_field(31, &encode_string_map_entry(k, vs), &mut mb);
                    }
                }
            }
            encode_bytes_field(20, &mb, &mut batch);
        }
    }

    batch
}

fn encode_otlp_metrics_proto(p: &serde_json::Value) -> Vec<u8> {
    // opentelemetry.proto.collector.metrics.v1.ExportMetricsServiceRequest
    let ts_ns = p["time_unix_nano"].as_u64().unwrap_or(SYNTHETIC_TS_NANOS);
    let start_ns = p["start_time_unix_nano"]
        .as_u64()
        .unwrap_or(ts_ns.saturating_sub(1_000_000));

    let mut metric = Vec::new();
    encode_str_field(
        1,
        p["metric_name"].as_str().unwrap_or("http.server.duration"),
        &mut metric,
    );
    if let Some(unit) = p["unit"].as_str() {
        encode_str_field(3, unit, &mut metric);
    }

    match p["metric_type"].as_str().unwrap_or("gauge") {
        "histogram" => {
            let mut hdp = Vec::new();
            encode_fixed64_field(2, start_ns, &mut hdp);
            encode_fixed64_field(3, ts_ns, &mut hdp);
            encode_fixed64_field(4, p["count"].as_u64().unwrap_or(1), &mut hdp);
            encode_f64_field(5, p["value"].as_f64().unwrap_or(0.0), &mut hdp);
            let mut buckets_packed = Vec::new();
            if let Some(arr) = p["bucket_counts"].as_array() {
                for b in arr {
                    buckets_packed.extend_from_slice(&b.as_u64().unwrap_or(0).to_le_bytes());
                }
            }
            if !buckets_packed.is_empty() {
                encode_bytes_field(6, &buckets_packed, &mut hdp);
            }
            let mut bounds_packed = Vec::new();
            if let Some(arr) = p["explicit_bounds"].as_array() {
                for b in arr {
                    bounds_packed.extend_from_slice(&b.as_f64().unwrap_or(0.0).to_le_bytes());
                }
            }
            if !bounds_packed.is_empty() {
                encode_bytes_field(7, &bounds_packed, &mut hdp);
            }
            if let Some(attrs) = p["attributes"].as_object() {
                for (k, v) in attrs {
                    if let Some(vs) = v.as_str() {
                        encode_bytes_field(9, &encode_kv_string(k, vs), &mut hdp);
                    }
                }
            }
            let mut hist = Vec::new();
            encode_bytes_field(1, &hdp, &mut hist);
            encode_varint_field(
                2,
                p["aggregation_temporality"].as_u64().unwrap_or(2),
                &mut hist,
            );
            encode_bytes_field(9, &hist, &mut metric);
        }
        _ => {
            let mut ndp = Vec::new();
            encode_fixed64_field(2, start_ns, &mut ndp);
            encode_fixed64_field(3, ts_ns, &mut ndp);
            encode_f64_field(4, p["value"].as_f64().unwrap_or(0.0), &mut ndp);
            if let Some(attrs) = p["attributes"].as_object() {
                for (k, v) in attrs {
                    if let Some(vs) = v.as_str() {
                        encode_bytes_field(7, &encode_kv_string(k, vs), &mut ndp);
                    }
                }
            }
            let mut gauge = Vec::new();
            encode_bytes_field(1, &ndp, &mut gauge);
            encode_bytes_field(5, &gauge, &mut metric);
        }
    }

    let mut scope = Vec::new();
    encode_str_field(
        1,
        p["scope_name"].as_str().unwrap_or("otlp-normalized-v1"),
        &mut scope,
    );
    let mut sm = Vec::new();
    encode_bytes_field(1, &scope, &mut sm);
    encode_bytes_field(2, &metric, &mut sm);

    let mut resource = Vec::new();
    encode_bytes_field(
        1,
        &encode_kv_string(
            "service.name",
            p["service_name"].as_str().unwrap_or("unknown"),
        ),
        &mut resource,
    );
    if let Some(inst) = p["service_instance_id"].as_str() {
        encode_bytes_field(
            1,
            &encode_kv_string("service.instance.id", inst),
            &mut resource,
        );
    }

    let mut rm = Vec::new();
    encode_bytes_field(1, &resource, &mut rm);
    encode_bytes_field(2, &sm, &mut rm);

    let mut req = Vec::new();
    encode_bytes_field(1, &rm, &mut req);
    req
}

fn encode_edge_record_proto(p: &serde_json::Value) -> Vec<u8> {
    // serviceradar.edge.v1.EdgeRecordV1 (proto/edge/v1/record.proto)
    let contract_id = p["contract_id"]
        .as_str()
        .unwrap_or("serviceradar.metrics.batch");
    let contract_version = p["contract_version"].as_u64().unwrap_or(1);

    let inner_payload = if let Some(batch) = p.get("metric_batch") {
        encode_metric_batch_proto(batch)
    } else if let Some(addon) = p.get("addon") {
        let mut record = Vec::new();
        for (tag, key) in [(1, "id"), (2, "version"), (3, "instance"), (5, "body")] {
            encode_str_field(tag, addon[key].as_str().unwrap(), &mut record);
        }
        encode_varint_field(4, addon["seq"].as_u64().unwrap(), &mut record);
        record
    } else if let Some(raw) = p["payload_raw"].as_str() {
        raw.as_bytes().to_vec()
    } else {
        Vec::new()
    };
    let payload_sha = Sha256::digest(&inner_payload);

    let event_id_bytes = p["event_id"]
        .as_str()
        .and_then(|s| uuid::Uuid::parse_str(s).ok())
        .map(|u| *u.as_bytes())
        .unwrap_or([0x01; 16]);
    let scope_bytes = p["network_scope_id"]
        .as_str()
        .and_then(|s| uuid::Uuid::parse_str(s).ok())
        .map(|u| *u.as_bytes())
        .unwrap_or([0x02; 16]);

    let mut contract_ref = Vec::new();
    encode_str_field(1, contract_id, &mut contract_ref);
    encode_varint_field(2, contract_version, &mut contract_ref);

    let mut producer_ctx = Vec::new();
    encode_varint_field(1, 1, &mut producer_ctx); // EDGE_ORIGIN_KIND_AGENT
    encode_str_field(
        2,
        p["origin_principal_id"]
            .as_str()
            .unwrap_or("agent-example-01"),
        &mut producer_ctx,
    );

    let mut rec = Vec::new();
    encode_bytes_field(1, &event_id_bytes, &mut rec);
    encode_varint_field(2, 1, &mut rec); // EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1
    encode_varint_field(3, 1, &mut rec); // EDGE_RECORD_COMPRESSION_NONE
    encode_varint_field(4, inner_payload.len() as u64, &mut rec);
    encode_varint_field(5, inner_payload.len() as u64, &mut rec);
    encode_bytes_field(6, &payload_sha, &mut rec);
    encode_bytes_field(7, &contract_ref, &mut rec);
    encode_bytes_field(8, &producer_ctx, &mut rec);
    encode_bytes_field(11, &scope_bytes, &mut rec);
    encode_bytes_field(18, &inner_payload, &mut rec);
    rec
}

pub fn encode_payload(case: &OracleCase) -> Vec<u8> {
    match case.encoding.as_str() {
        "otlp_fields" => addon_sdk::ocsf::encode(case.payload.as_object().unwrap().clone()),
        "json" => serde_json::to_vec(&case.payload).unwrap(),
        // Frozen protoc output from the writer schema, independent of prost.
        "protobuf_hex" => hex::decode(case.payload_raw.as_ref().unwrap()).unwrap(),
        "trivy_fields" => collectors::fields(&case.payload),
        "node_snapshot" => collectors::nodes(&case.payload),
        "endpoint_snapshot" => collectors::endpoints(&case.payload),
        "raw_utf8" => case
            .payload_raw
            .as_deref()
            .unwrap_or("")
            .as_bytes()
            .to_vec(),
        "otlp_logs_proto" | "otlp_logs_zstd" => {
            let p = &case.payload;
            let mut rec = Vec::new();
            let ts = p["time_unix_nano"].as_u64().unwrap_or(SYNTHETIC_TS_NANOS);
            encode_fixed64_field(1, ts, &mut rec);
            encode_varint_field(2, p["severity_number"].as_u64().unwrap_or(9), &mut rec);
            encode_str_field(3, p["severity_text"].as_str().unwrap_or("INFO"), &mut rec);
            let mut body_av = Vec::new();
            encode_str_field(1, p["body"].as_str().unwrap_or(""), &mut body_av);
            encode_bytes_field(5, &body_av, &mut rec);
            let normalized = case.log_schema.as_deref() == Some("otlp-normalized-v1");
            if let Some(ip) = p["source_ip"].as_str() {
                encode_bytes_field(6, &encode_kv_string("source_ip", ip), &mut rec);
                if normalized {
                    let kv = encode_kv_string("serviceradar.column.source_ip", ip);
                    encode_bytes_field(6, &kv, &mut rec);
                }
            }
            if normalized && let Some(svc) = p["service_name"].as_str() {
                let kv = encode_kv_string("serviceradar.column.service_name", svc);
                encode_bytes_field(6, &kv, &mut rec);
            }
            if let Some(host) = p["host_name"].as_str() {
                encode_bytes_field(6, &encode_kv_string("host.name", host), &mut rec);
            }
            if let Some(tid) = p["trace_id_hex"].as_str()
                && let Ok(bytes) = hex::decode(tid)
            {
                encode_bytes_field(9, &bytes, &mut rec);
            }
            if let Some(sid) = p["span_id_hex"].as_str()
                && let Ok(bytes) = hex::decode(sid)
            {
                encode_bytes_field(10, &bytes, &mut rec);
            }
            let mut scope = Vec::new();
            encode_bytes_field(2, &rec, &mut scope);
            encode_str_field(3, "otlp-normalized-v1", &mut scope);
            let mut resource = Vec::new();
            encode_bytes_field(
                1,
                &encode_kv_string(
                    "service.name",
                    p["service_name"].as_str().unwrap_or("unknown"),
                ),
                &mut resource,
            );
            let mut rl = Vec::new();
            encode_bytes_field(1, &resource, &mut rl);
            encode_bytes_field(2, &scope, &mut rl);
            encode_str_field(3, "otlp-normalized-v1", &mut rl);
            let mut req = Vec::new();
            encode_bytes_field(1, &rl, &mut req);
            if case.encoding == "otlp_logs_zstd" {
                zstd::encode_all(req.as_slice(), 3).expect("zstd encode oracle trap")
            } else {
                req
            }
        }
        "otel_traces_proto" => {
            let p = &case.payload;
            let mut span = Vec::new();
            let tid = hex::decode(p["trace_id_hex"].as_str().unwrap()).unwrap();
            let sid = hex::decode(p["span_id_hex"].as_str().unwrap()).unwrap();
            encode_bytes_field(1, &tid, &mut span);
            encode_bytes_field(2, &sid, &mut span);
            encode_str_field(5, p["span_name"].as_str().unwrap_or("span"), &mut span);
            encode_varint_field(6, 2, &mut span);
            encode_fixed64_field(
                7,
                p["start_time_unix_nano"]
                    .as_u64()
                    .unwrap_or(SYNTHETIC_TS_NANOS),
                &mut span,
            );
            encode_fixed64_field(
                8,
                p["end_time_unix_nano"]
                    .as_u64()
                    .unwrap_or(SYNTHETIC_TS_NANOS + 1_000_000),
                &mut span,
            );
            let mut scope = Vec::new();
            encode_bytes_field(2, &span, &mut scope);
            let mut resource = Vec::new();
            encode_bytes_field(
                1,
                &encode_kv_string(
                    "service.name",
                    p["service_name"].as_str().unwrap_or("unknown"),
                ),
                &mut resource,
            );
            let mut rs = Vec::new();
            encode_bytes_field(1, &resource, &mut rs);
            encode_bytes_field(2, &scope, &mut rs);
            let mut req = Vec::new();
            encode_bytes_field(1, &rs, &mut req);
            req
        }
        "metric_batch_proto" => encode_metric_batch_proto(&case.payload),
        "otlp_metrics_proto" => encode_otlp_metrics_proto(&case.payload),
        "edge_record_proto" => encode_edge_record_proto(&case.payload),
        "flow_proto" => {
            let p = &case.payload;
            let src_ip: std::net::Ipv4Addr = p["src_ip"].as_str().unwrap().parse().unwrap();
            let dst_ip: std::net::Ipv4Addr = p["dst_ip"].as_str().unwrap().parse().unwrap();
            let sampler: std::net::Ipv4Addr = p["sampler_ip"].as_str().unwrap().parse().unwrap();
            let src_mac = p["src_mac"].as_str().map(parse_mac_u64).unwrap_or(0);
            let dst_mac = p["dst_mac"].as_str().map(parse_mac_u64).unwrap_or(0);
            let mut flow = Vec::new();
            encode_varint_field(1, p["flow_type"].as_u64().unwrap_or(3), &mut flow);
            encode_varint_field(3, p["sampling_rate"].as_u64().unwrap_or(1), &mut flow);
            encode_bytes_field(6, &src_ip.octets(), &mut flow);
            encode_bytes_field(7, &dst_ip.octets(), &mut flow);
            encode_varint_field(9, p["bytes"].as_u64().unwrap_or(0), &mut flow);
            encode_varint_field(10, p["packets"].as_u64().unwrap_or(0), &mut flow);
            encode_bytes_field(11, &sampler.octets(), &mut flow);
            if let Some(in_if) = p["in_if"].as_u64() {
                encode_varint_field(18, in_if, &mut flow);
            }
            if let Some(out_if) = p["out_if"].as_u64() {
                encode_varint_field(19, out_if, &mut flow);
            }
            encode_varint_field(20, p["proto"].as_u64().unwrap_or(6), &mut flow);
            encode_varint_field(21, p["src_port"].as_u64().unwrap_or(0), &mut flow);
            encode_varint_field(22, p["dst_port"].as_u64().unwrap_or(0), &mut flow);
            if src_mac != 0 {
                encode_varint_field(27, src_mac, &mut flow);
            }
            if dst_mac != 0 {
                encode_varint_field(28, dst_mac, &mut flow);
            }
            encode_varint_field(110, SYNTHETIC_TS_NANOS, &mut flow);
            flow
        }
        other => panic!("unsupported encoding '{other}' in case {}", case.id),
    }
}

pub fn ambiguous_export(span: bool, size: usize) -> Vec<u8> {
    let mut record = Vec::new();
    if span {
        encode_bytes_field(1, &[1; 16], &mut record);
        encode_bytes_field(2, &[2; 8], &mut record);
        encode_str_field(5, "operation", &mut record);
        encode_fixed64_field(7, SYNTHETIC_TS_NANOS, &mut record);
        encode_fixed64_field(8, SYNTHETIC_TS_NANOS + 1000, &mut record);
    } else {
        encode_fixed64_field(1, SYNTHETIC_TS_NANOS, &mut record);
        encode_str_field(3, "INFO", &mut record);
        encode_bytes_field(5, b"\x0a\x03log", &mut record);
    }
    let mut scope = Vec::new();
    encode_bytes_field(2, &record, &mut scope);
    let mut resource = Vec::new();
    encode_bytes_field(2, &scope, &mut resource);
    encode_str_field(3, &"s".repeat(size - resource.len() - 2), &mut resource);
    let mut export = Vec::new();
    encode_bytes_field(1, &resource, &mut export);
    export
}
