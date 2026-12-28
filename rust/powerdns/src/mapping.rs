use super::*;

pub(super) fn map_message_to_record(
    message: &dnsmessage::PbdnsMessage,
    config: &Config,
) -> Option<pb::TelemetryRecord> {
    let response = message.response.as_ref();
    if config.rpz_only && !has_policy_hit(response) {
        return None;
    }

    let event_time_unix_nano = message_time_unix_nano(message);
    let event = map_message_to_ocsf(message, config, event_time_unix_nano)?;
    let event_id = event
        .get("id")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_owned();
    let serde_json::Value::Object(payload) = event else {
        return None;
    };

    let mut record = attach_signal_schema_ref(
        ocsf_event_record(event_id, event_time_unix_nano, now_unix_nano_i64(), payload),
        &SignalSchemaRef {
            producer_id: ADDON_ID.to_owned(),
            producer_version: ADDON_VERSION.to_owned(),
            schema_id: DNS_ACTIVITY_SCHEMA_ID.to_owned(),
            schema_version: DNS_ACTIVITY_SCHEMA_VERSION.to_owned(),
            display_contract_id: DNS_ACTIVITY_DISPLAY_CONTRACT_ID.to_owned(),
            display_contract_version: DNS_ACTIVITY_DISPLAY_CONTRACT_VERSION.to_owned(),
            display_contract: DNS_ACTIVITY_DISPLAY_CONTRACT_PATH.to_owned(),
            signal_type: "event".to_owned(),
            payload_kind: "ocsf_event".to_owned(),
        },
    );
    record.metadata.insert(
        "dns_id".to_owned(),
        message.id.unwrap_or_default().to_string(),
    );
    Some(record)
}

fn map_message_to_ocsf(
    message: &dnsmessage::PbdnsMessage,
    config: &Config,
    event_time_unix_nano: i64,
) -> Option<Value> {
    let activity_id = match message.r#type {
        value if value == dnsmessage::pbdns_message::Type::DnsQueryType as i32 => 1,
        value if value == dnsmessage::pbdns_message::Type::DnsResponseType as i32 => 2,
        _ => return None,
    };

    let response = message.response.as_ref();
    let (action_id, disposition_id, severity_id) = policy_control(response);
    let rcode = response.and_then(|r| r.rcode);
    let status_id = if rcode == Some(65536) { 2 } else { 1 };
    let event_message = dns_event_message(message, response, activity_id);
    let device_name = non_blank(message.device_name.as_deref())
        .or_else(|| non_blank(Some(config.source_instance.as_str())))
        .unwrap_or(SOURCE_TYPE);

    let mut event = json!({
        "id": stable_uuid(message, event_time_unix_nano),
        "time": event_time_unix_nano,
        "class_uid": 4003,
        "category_uid": 4,
        "type_uid": 400300 + activity_id,
        "activity_id": activity_id,
        "activity_name": if activity_id == 1 { "Query" } else { "Response" },
        "severity_id": severity_id,
        "severity": severity_name(severity_id),
        "message": event_message,
        "status_id": status_id,
        "status": if status_id == 1 { "Success" } else { "Failure" },
        "log_name": "pdns.ocsf",
        "log_provider": config.source_instance,
        "actor": {},
        "device": {
            "name": device_name
        },
        "observables": [],
        "query": dns_query(message),
        "src_endpoint": endpoint(message.from.as_deref(), message.from_port),
        "dst_endpoint": endpoint(message.to.as_deref(), message.to_port),
        "connection_info": connection_info(message),
        "metadata": {
            "version": "1.8.0",
            "product": {
                "name": "ServiceRadar PowerDNS Add-on",
                "vendor_name": "Carver Automation"
            }
        },
        "unmapped": source_extras(message)
    });

    if let Some(rcode_value) = rcode {
        event["rcode_id"] = json!(if rcode_value == 65536 {
            99
        } else {
            rcode_value
        });
        event["rcode"] = json!(rcode_name(rcode_value));
    }

    if let Some(response) = response {
        event["answers"] = json!(answers(response));
        event["firewall_rule"] = firewall_rule(response);
    }

    if let Some(object) = event.as_object_mut() {
        object.insert("action_id".to_owned(), json!(action_id));
        object.insert("disposition_id".to_owned(), json!(disposition_id));
    }

    Some(event)
}

fn dns_event_message(
    message: &dnsmessage::PbdnsMessage,
    response: Option<&dnsmessage::pbdns_message::DnsResponse>,
    activity_id: i32,
) -> String {
    let hostname = message
        .question
        .as_ref()
        .and_then(|question| question.q_name.as_deref())
        .map(trim_dns_name)
        .unwrap_or_else(|| "<unknown>".to_owned());

    if let Some(response) = response
        && has_policy_hit(Some(response))
    {
        let policy = non_blank(response.applied_policy.as_deref()).unwrap_or("unknown-policy");
        let kind = response
            .applied_policy_kind
            .and_then(policy_kind_name)
            .unwrap_or("policy");
        return format!("PowerDNS RPZ {kind} match for {hostname} via {policy}");
    }

    if activity_id == 1 {
        format!("PowerDNS DNS query for {hostname}")
    } else {
        let rcode = response
            .and_then(|response| response.rcode)
            .map(rcode_name)
            .unwrap_or("unknown rcode");
        format!("PowerDNS DNS response for {hostname} ({rcode})")
    }
}

fn dns_query(message: &dnsmessage::PbdnsMessage) -> Value {
    let question = message.question.as_ref();
    json!({
        "hostname": question.and_then(|q| q.q_name.as_ref()).map(|name| trim_dns_name(name)),
        "type": question.and_then(|q| q.q_type),
        "class": question.and_then(|q| q.q_class),
        "packet_uid": message.id.map(|id| id.to_string())
    })
}

fn endpoint(raw_ip: Option<&[u8]>, port: Option<u32>) -> Value {
    json!({
        "ip": raw_ip.and_then(ip_addr).map(|ip| ip.to_string()),
        "port": port
    })
}

fn connection_info(message: &dnsmessage::PbdnsMessage) -> Value {
    json!({
        "protocol_num": message.socket_protocol,
        "protocol_name": message.socket_protocol.and_then(protocol_name),
        "direction": "inbound",
        "family": message.socket_family.and_then(socket_family_name)
    })
}

fn answers(response: &dnsmessage::pbdns_message::DnsResponse) -> Vec<Value> {
    response
        .rrs
        .iter()
        .map(|rr| {
            json!({
                "name": rr.name.as_ref().map(|name| trim_dns_name(name)),
                "type": rr.r#type,
                "class": rr.class,
                "ttl": rr.ttl,
                "rdata": rr.rdata.as_ref().map(|data| rr_rdata(rr.r#type, data))
            })
        })
        .collect()
}

fn firewall_rule(response: &dnsmessage::pbdns_message::DnsResponse) -> Value {
    json!({
        "name": response.applied_policy,
        "category": response.applied_policy_type.and_then(policy_type_name),
        "type": response.applied_policy_kind.and_then(policy_kind_name),
        "condition": response.applied_policy_trigger,
        "match_details": match_details(response)
    })
}

fn match_details(response: &dnsmessage::pbdns_message::DnsResponse) -> Vec<Value> {
    response
        .applied_policy_hit
        .as_ref()
        .map(|hit| vec![json!({"value": hit})])
        .unwrap_or_default()
}

fn source_extras(message: &dnsmessage::PbdnsMessage) -> Value {
    let mut extras = BTreeMap::new();
    extras.insert("server_identity", bytes_to_string(&message.server_identity));
    extras.insert("message_id", message.message_id.as_ref().map(hex::encode));
    extras.insert("device_id", bytes_to_string(&message.device_id));
    extras.insert("device_name", message.device_name.clone());
    extras.insert(
        "newly_observed_domain",
        message.newly_observed_domain.map(|value| value.to_string()),
    );
    extras.insert("requestor_id", message.requestor_id.clone());
    json!(extras)
}

fn non_blank(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|value| !value.is_empty())
}

fn policy_control(response: Option<&dnsmessage::pbdns_message::DnsResponse>) -> (u32, u32, u32) {
    match response.and_then(|r| r.applied_policy_kind) {
        Some(kind) if kind == dnsmessage::pbdns_message::PolicyKind::NoAction as i32 => (1, 1, 1),
        Some(kind) if kind == dnsmessage::pbdns_message::PolicyKind::Drop as i32 => (2, 6, 3),
        Some(kind)
            if kind == dnsmessage::pbdns_message::PolicyKind::Nxdomain as i32
                || kind == dnsmessage::pbdns_message::PolicyKind::Nodata as i32
                || kind == dnsmessage::pbdns_message::PolicyKind::Truncate as i32 =>
        {
            (2, 2, 3)
        }
        Some(kind) if kind == dnsmessage::pbdns_message::PolicyKind::Custom as i32 => (2, 7, 3),
        _ => (1, 1, 1),
    }
}

fn has_policy_hit(response: Option<&dnsmessage::pbdns_message::DnsResponse>) -> bool {
    response
        .map(|response| {
            response
                .applied_policy
                .as_ref()
                .is_some_and(|value| !value.is_empty())
                || response
                    .applied_policy_hit
                    .as_ref()
                    .is_some_and(|value| !value.is_empty())
                || response.applied_policy_kind.is_some()
        })
        .unwrap_or(false)
}

fn message_time_unix_nano(message: &dnsmessage::PbdnsMessage) -> i64 {
    let seconds = message.time_sec.unwrap_or_default() as i64;
    let micros = message.time_usec.unwrap_or_default() as i64;
    seconds
        .saturating_mul(1_000_000_000)
        .saturating_add(micros.saturating_mul(1_000))
}

fn stable_uuid(message: &dnsmessage::PbdnsMessage, event_time_unix_nano: i64) -> String {
    let mut hasher = Sha256::new();
    hasher.update(message.server_identity.as_deref().unwrap_or_default());
    hasher.update(message.message_id.as_deref().unwrap_or_default());
    hasher.update(message.id.unwrap_or_default().to_be_bytes());
    hasher.update(event_time_unix_nano.to_be_bytes());
    if let Some(question) = &message.question
        && let Some(qname) = &question.q_name
    {
        hasher.update(qname.as_bytes());
    }
    let digest = hasher.finalize();
    let mut bytes = [0_u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    bytes[6] = (bytes[6] & 0x0f) | 0x50;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        bytes[0],
        bytes[1],
        bytes[2],
        bytes[3],
        bytes[4],
        bytes[5],
        bytes[6],
        bytes[7],
        bytes[8],
        bytes[9],
        bytes[10],
        bytes[11],
        bytes[12],
        bytes[13],
        bytes[14],
        bytes[15]
    )
}

fn ip_addr(raw: &[u8]) -> Option<IpAddr> {
    match raw.len() {
        4 => Some(IpAddr::from([raw[0], raw[1], raw[2], raw[3]])),
        16 => {
            let mut bytes = [0_u8; 16];
            bytes.copy_from_slice(raw);
            Some(IpAddr::from(bytes))
        }
        _ => None,
    }
}

fn rr_rdata(rr_type: Option<u32>, data: &[u8]) -> String {
    match (rr_type, ip_addr(data)) {
        (Some(1 | 28), Some(ip)) => ip.to_string(),
        _ => String::from_utf8_lossy(data)
            .trim_end_matches('.')
            .to_owned(),
    }
}

fn trim_dns_name(name: &str) -> String {
    name.trim_end_matches('.').to_owned()
}

fn bytes_to_string(value: &Option<Vec<u8>>) -> Option<String> {
    value.as_ref().map(|bytes| {
        String::from_utf8(bytes.clone())
            .unwrap_or_else(|_| hex::encode(bytes))
            .trim_end_matches('\0')
            .to_owned()
    })
}

fn severity_name(severity_id: u32) -> &'static str {
    match severity_id {
        1 => "Informational",
        2 => "Low",
        3 => "Medium",
        4 => "High",
        5 => "Critical",
        _ => "Unknown",
    }
}

fn rcode_name(rcode: u32) -> &'static str {
    match rcode {
        0 => "NOERROR",
        1 => "FORMERR",
        2 => "SERVFAIL",
        3 => "NXDOMAIN",
        4 => "NOTIMP",
        5 => "REFUSED",
        65536 => "NETWORK_ERROR",
        _ => "UNKNOWN",
    }
}

fn socket_family_name(value: i32) -> Option<&'static str> {
    match value {
        1 => Some("INET"),
        2 => Some("INET6"),
        _ => None,
    }
}

fn protocol_name(value: i32) -> Option<&'static str> {
    match value {
        1 => Some("UDP"),
        2 => Some("TCP"),
        3 => Some("DOT"),
        4 => Some("DOH"),
        5 => Some("DNSCryptUDP"),
        6 => Some("DNSCryptTCP"),
        7 => Some("DOQ"),
        _ => None,
    }
}

fn policy_type_name(value: i32) -> Option<&'static str> {
    match value {
        1 => Some("UNKNOWN"),
        2 => Some("QNAME"),
        3 => Some("CLIENTIP"),
        4 => Some("RESPONSEIP"),
        5 => Some("NSDNAME"),
        6 => Some("NSIP"),
        _ => None,
    }
}

fn policy_kind_name(value: i32) -> Option<&'static str> {
    match value {
        1 => Some("NoAction"),
        2 => Some("Drop"),
        3 => Some("NXDOMAIN"),
        4 => Some("NODATA"),
        5 => Some("Truncate"),
        6 => Some("Custom"),
        _ => None,
    }
}
