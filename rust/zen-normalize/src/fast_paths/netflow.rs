//! Digest-gated native fast path for the bundled `netflow_to_ocsf` Zen rule.

use serde_json::{Map, Number, Value};

pub(super) fn apply_netflow_to_ocsf(obj: &mut Map<String, Value>) -> bool {
    // Require integer nanosecond timestamps and ports/counters so Zen decimal
    // division matches exactly; anything exotic falls back to zen-engine.
    let Some(time_received_ns) = get_i64(obj, "time_received_ns") else {
        return false;
    };
    // The JDM compares these with `> 0`, which zen-engine rejects for null, so
    // a missing or null value must take the zen-engine path.
    let Some(time_flow_end_ns) = get_i64(obj, "time_flow_end_ns") else {
        return false;
    };
    let Some(time_flow_start_ns) = get_i64(obj, "time_flow_start_ns") else {
        return false;
    };
    // Exact integer division when divisible by 1_000_000; otherwise fall back so
    // Zen's 96-bit decimal division formatting stays bit-identical.
    if time_received_ns % 1_000_000 != 0
        || time_flow_end_ns % 1_000_000 != 0
        || time_flow_start_ns % 1_000_000 != 0
    {
        return false;
    }

    let Some(src_as) = get_i64(obj, "src_as") else {
        return false;
    };
    let Some(dst_as) = get_i64(obj, "dst_as") else {
        return false;
    };
    let Some(in_if) = get_i64(obj, "in_if") else {
        return false;
    };
    let Some(out_if) = get_i64(obj, "out_if") else {
        return false;
    };
    let Some(proto) = get_i64_or_zero(obj, "proto") else {
        return false;
    };
    let Some(bytes) = get_opt_value(obj, "bytes") else {
        return false;
    };
    let Some(packets) = get_opt_value(obj, "packets") else {
        return false;
    };

    let protocol_name = match obj.get("protocol_name") {
        Some(Value::String(s)) if !s.is_empty() => Value::String(s.clone()),
        Some(Value::String(_)) => Value::String(
            match proto {
                1 => "ICMP",
                6 => "TCP",
                17 => "UDP",
                47 => "GRE",
                50 => "ESP",
                58 => "ICMPv6",
                _ => "Unknown",
            }
            .to_owned(),
        ),
        // `protocol_name != ''` is true for null, so the JDM re-emits null.
        None | Some(Value::Null) => Value::Null,
        _ => return false,
    };

    let time_ms = if time_flow_end_ns > 0 {
        time_flow_end_ns / 1_000_000
    } else {
        time_received_ns / 1_000_000
    };
    // zen-engine drops top-level null results, so a null time leaves the
    // record's existing key (or its absence) untouched.
    let start_time = (time_flow_start_ns > 0)
        .then(|| Value::Number(Number::from(time_flow_start_ns / 1_000_000)));
    let end_time =
        (time_flow_end_ns > 0).then(|| Value::Number(Number::from(time_flow_end_ns / 1_000_000)));

    let mut src_endpoint = Map::new();
    src_endpoint.insert("ip".to_owned(), clone_or_null(obj, "src_addr"));
    src_endpoint.insert("port".to_owned(), clone_or_null(obj, "src_port"));
    src_endpoint.insert(
        "autonomous_system".to_owned(),
        if src_as > 0 {
            let mut m = Map::new();
            m.insert("number".to_owned(), Value::Number(Number::from(src_as)));
            Value::Object(m)
        } else {
            Value::Null
        },
    );
    src_endpoint.insert(
        "interface_uid".to_owned(),
        if in_if > 0 {
            Value::String(in_if.to_string())
        } else {
            Value::Null
        },
    );

    let mut dst_endpoint = Map::new();
    dst_endpoint.insert("ip".to_owned(), clone_or_null(obj, "dst_addr"));
    dst_endpoint.insert("port".to_owned(), clone_or_null(obj, "dst_port"));
    dst_endpoint.insert(
        "autonomous_system".to_owned(),
        if dst_as > 0 {
            let mut m = Map::new();
            m.insert("number".to_owned(), Value::Number(Number::from(dst_as)));
            Value::Object(m)
        } else {
            Value::Null
        },
    );
    dst_endpoint.insert(
        "interface_uid".to_owned(),
        if out_if > 0 {
            Value::String(out_if.to_string())
        } else {
            Value::Null
        },
    );

    let mut conn = Map::new();
    conn.insert("protocol_num".to_owned(), clone_or_null(obj, "proto"));
    conn.insert("protocol_name".to_owned(), protocol_name);
    conn.insert("tcp_flags".to_owned(), clone_or_null(obj, "tcp_flags"));
    conn.insert("direction_id".to_owned(), Value::Number(Number::from(0)));
    conn.insert("boundary_id".to_owned(), Value::Number(Number::from(0)));

    let mut traffic = Map::new();
    traffic.insert("bytes".to_owned(), bytes.clone());
    traffic.insert("packets".to_owned(), packets.clone());
    traffic.insert("bytes_in".to_owned(), bytes);
    traffic.insert("bytes_out".to_owned(), Value::Number(Number::from(0)));

    let mut net_ep = Map::new();
    net_ep.insert("ip".to_owned(), clone_or_null(obj, "next_hop"));

    let mut obs = Map::new();
    obs.insert(
        "name".to_owned(),
        Value::String("sampler_address".to_owned()),
    );
    obs.insert("type_id".to_owned(), Value::Number(Number::from(2)));
    obs.insert("value".to_owned(), clone_or_null(obj, "sampler_address"));

    let mut cloud = Map::new();
    cloud.insert("provider".to_owned(), Value::String("on_prem".to_owned()));

    let mut product = Map::new();
    product.insert("name".to_owned(), Value::String("ServiceRadar".to_owned()));
    product.insert(
        "vendor_name".to_owned(),
        Value::String("Carver Automation".to_owned()),
    );
    product.insert("version".to_owned(), Value::String("1.0.0".to_owned()));

    let mut metadata = Map::new();
    metadata.insert("product".to_owned(), Value::Object(product));
    metadata.insert("version".to_owned(), Value::String("1.7.0".to_owned()));
    metadata.insert(
        "original_time".to_owned(),
        Value::String(time_received_ns.to_string()),
    );

    let mut unmapped = Map::new();
    for key in [
        "flow_type",
        "sampling_rate",
        "ip_tos",
        "vlan_id",
        "observation_domain_id",
        "sequence_num",
        "src_vlan",
        "dst_vlan",
        "src_mac",
        "dst_mac",
        "forwarding_status",
        "icmp_type",
        "icmp_code",
        "ipv6_flow_label",
        "fragment_id",
        "fragment_offset",
        "src_net",
        "dst_net",
        "bgp_next_hop",
        "bgp_communities",
        "as_path",
        "mpls_label",
        "mpls_ttl",
        "etype",
        "ip_ttl",
        "ip_flags",
        "next_hop_as",
    ] {
        unmapped.insert(key.to_owned(), clone_or_null(obj, key));
    }

    // Apply overlay semantics: nested objects merge key-by-key; scalars/arrays replace.
    overlay_key(obj, "class_uid", Value::Number(Number::from(4001)));
    overlay_key(obj, "category_uid", Value::Number(Number::from(4)));
    overlay_key(obj, "activity_id", Value::Number(Number::from(6)));
    overlay_key(obj, "type_uid", Value::Number(Number::from(400106)));
    overlay_key(obj, "severity_id", Value::Number(Number::from(1)));
    overlay_key(obj, "time", Value::Number(Number::from(time_ms)));
    if let Some(start_time) = start_time {
        overlay_key(obj, "start_time", start_time);
    }
    if let Some(end_time) = end_time {
        overlay_key(obj, "end_time", end_time);
    }
    overlay_key(obj, "src_endpoint", Value::Object(src_endpoint));
    overlay_key(obj, "dst_endpoint", Value::Object(dst_endpoint));
    overlay_key(obj, "connection_info", Value::Object(conn));
    overlay_key(obj, "traffic", Value::Object(traffic));
    overlay_key(obj, "network_endpoint", Value::Object(net_ep));
    overlay_key(obj, "observables", Value::Array(vec![Value::Object(obs)]));
    overlay_key(obj, "cloud", Value::Object(cloud));
    overlay_key(obj, "metadata", Value::Object(metadata));
    overlay_key(obj, "unmapped", Value::Object(unmapped));
    overlay_key(obj, "osint", Value::Array(Vec::new()));
    true
}

fn get_i64(obj: &Map<String, Value>, key: &str) -> Option<i64> {
    obj.get(key).and_then(Value::as_i64)
}

fn get_i64_or_zero(obj: &Map<String, Value>, key: &str) -> Option<i64> {
    match obj.get(key) {
        None | Some(Value::Null) => Some(0),
        Some(Value::Number(n)) => n.as_i64(),
        Some(_) => None,
    }
}

fn get_opt_value(obj: &Map<String, Value>, key: &str) -> Option<Value> {
    match obj.get(key) {
        None | Some(Value::Null) => Some(Value::Null),
        Some(Value::Number(n)) => n.as_i64().map(|i| Value::Number(Number::from(i))),
        Some(_) => None,
    }
}

fn clone_or_null(obj: &Map<String, Value>, key: &str) -> Value {
    obj.get(key).cloned().unwrap_or(Value::Null)
}

fn overlay_key(target: &mut Map<String, Value>, key: &str, value: Value) {
    match (target.get_mut(key), value) {
        (Some(Value::Object(existing)), Value::Object(changes)) => {
            for (k, v) in changes {
                overlay_key(existing, &k, v);
            }
        }
        (_, v) => {
            target.insert(key.to_owned(), v);
        }
    }
}
