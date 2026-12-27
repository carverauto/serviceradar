use crate::transforms::ids::{deterministic_uuid_v7_bytes, format_uuid_bytes_lower};
use crate::transforms::{MessageView, TransformContext};
use serde_json::{Value, json};

fn compact(v: &mut Value) {
    if let Some(map) = v.as_object_mut() {
        map.retain(|_, item| {
            compact(item);
            !item.is_null()
                && item.as_str() != Some("")
                && !item.as_object().is_some_and(|o| o.is_empty())
        });
    }
}

fn tactic(tag: &str) -> Option<Value> {
    let key = tag.to_lowercase().replace(['.', ':', '-'], "_");
    let key = key
        .strip_prefix("attack_")
        .or_else(|| key.strip_prefix("mitre_"))
        .unwrap_or(&key);
    let (uid, name) = match key.strip_prefix("tactic_").unwrap_or(key) {
        "reconnaissance" => ("TA0043", "Reconnaissance"),
        "resource_development" => ("TA0042", "Resource Development"),
        "initial_access" => ("TA0001", "Initial Access"),
        "execution" => ("TA0002", "Execution"),
        "persistence" => ("TA0003", "Persistence"),
        "privilege_escalation" => ("TA0004", "Privilege Escalation"),
        "defense_evasion" => ("TA0005", "Defense Evasion"),
        "credential_access" => ("TA0006", "Credential Access"),
        "discovery" => ("TA0007", "Discovery"),
        "lateral_movement" => ("TA0008", "Lateral Movement"),
        "collection" => ("TA0009", "Collection"),
        "command_and_control" => ("TA0011", "Command and Control"),
        "exfiltration" => ("TA0010", "Exfiltration"),
        "impact" => ("TA0040", "Impact"),
        _ => return None,
    };
    Some(json!({"uid":uid,"name":name}))
}

fn attacks(values: &[String]) -> Vec<Value> {
    let mut tactics = None;
    let mut techniques = Vec::new();
    for value in values {
        tactics = tactics.or_else(|| tactic(value));
        for part in value.split(|c: char| !c.is_ascii_alphanumeric() && c != '.') {
            let part = part.trim_matches('.').to_ascii_uppercase();
            let digits = |s: &str| s.len() == 4 && s.bytes().all(|b| b.is_ascii_digit());
            if part.strip_prefix("TA").is_some_and(digits) && tactics.is_none() {
                tactics = Some(json!({"uid":part}));
            }
            if let Some(code) = part.strip_prefix('T') {
                let (base, sub) = code.split_once('.').unwrap_or((code, ""));
                if digits(base)
                    && (sub.is_empty() || sub.len() == 3 && sub.bytes().all(|b| b.is_ascii_digit()))
                    && !techniques.contains(&part)
                {
                    techniques.push(part);
                }
            }
        }
    }
    if techniques.is_empty() {
        return tactics.into_iter().map(|v| json!({"tactic":v})).collect();
    }
    techniques
        .into_iter()
        .map(|uid| {
            let mut v = json!({"technique":{"uid":uid},"tactic":tactics});
            compact(&mut v);
            v
        })
        .collect()
}

pub(super) fn project(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    hostname: Option<&str>,
    log_id: &str,
    ts_ms: u64,
) -> (i32, String, String, String) {
    let p: Value = serde_json::from_slice(msg.payload).unwrap_or_default();
    let mut fields = serde_json::Map::new();
    for key in ["output_fields", "custom_fields", "templated_fields"] {
        if let Some(map) = p[key].as_object() {
            fields.extend(map.clone());
        }
    }
    let text = |keys: &[&str]| {
        keys.iter()
            .find_map(|k| fields.get(*k)?.as_str().filter(|s| !s.is_empty()))
    };
    let field = |keys: &[&str]| {
        keys.iter()
            .find_map(|k| fields.get(*k).cloned())
            .unwrap_or_default()
    };
    let agent = p["agent_id"]
        .as_str()
        .filter(|v| !v.is_empty())
        .or_else(|| {
            text(&[
                "service_radar.agent_id",
                "serviceradar.agent_id",
                "agent_id",
            ])
        })
        .unwrap_or(msg.ingest_agent_id);
    let snap = ctx.snapshots.device_attribution.load();
    let uid = ["device_uid", "device_id"]
        .iter()
        .find_map(|k| p[*k].as_str().filter(|s| !s.is_empty()))
        .or_else(|| {
            text(&[
                "service_radar.device_uid",
                "service_radar.device.uid",
                "service_radar.device_id",
                "serviceradar.device_uid",
                "serviceradar.device.uid",
                "device_uid",
            ])
        })
        .or_else(|| snap.as_ref()?.value.device_by_agent_id(agent))
        .or_else(|| {
            snap.as_ref()?
                .value
                .device_by_confirmed_ip_str(msg.ingest_partition, hostname?)
        });
    let mut device = json!({"hostname":hostname,"name":hostname,"uid":uid});
    compact(&mut device);
    let mut tags: Vec<String> = p["tags"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_lowercase)
        .collect();
    let class_uid = [
        &p["ocsf_class_uid"],
        &p["class_uid"],
        &field(&["falco.ocsf.class_uid", "ocsf.class_uid"]),
    ]
    .into_iter()
    .find_map(|v| v.as_i64().or_else(|| v.as_str()?.parse().ok()))
    .filter(|v| matches!(*v, 2002 | 2003 | 2004 | 2007))
    .unwrap_or_else(|| {
        if tags
            .iter()
            .any(|t| ["vuln", "cve", "cvss"].iter().any(|s| t.contains(*s)))
        {
            2002
        } else if tags.iter().any(|t| {
            t.contains("compliance")
                || ["cis", "pci", "nist", "soc2", "gdpr"]
                    .iter()
                    .any(|s| t.starts_with(*s))
        }) {
            2003
        } else if tags.iter().any(|t| {
            t.starts_with("config")
                || ["posture", "configuration", "hardening"]
                    .iter()
                    .any(|s| t.contains(*s))
        }) {
            2007
        } else {
            2004
        }
    }) as i32;
    for k in [
        "falco.mitre.tactic",
        "mitre.tactic",
        "attack.tactic",
        "falco.mitre.technique",
        "mitre.technique",
        "attack.technique",
        "rule.mitre.technique",
    ] {
        if let Some(v) = text(&[k]) {
            tags.push(v.to_owned());
        }
    }
    let attacks = attacks(&tags);
    let ns = text(&["k8s.ns.name"]);
    let pod = text(&["k8s.pod.name"]);
    let container = text(&["container.name"]);
    let cid = text(&["container.id"]);
    let mut dims = json!({"rule":p["rule"],"source":p["source"],"subject":msg.subject,
        "class_uid":class_uid,"hostname":hostname,"namespace":ns,"pod":pod,"container_id":cid});
    compact(&mut dims);
    let group = dims.to_string();
    let mut id = [0; 36];
    format_uuid_bytes_lower(
        &deterministic_uuid_v7_bytes(ts_ms, format!("falco:finding:{group}").as_bytes()),
        &mut id,
    );
    let id = std::str::from_utf8(&id).unwrap();
    let finding = json!({"uid":id,"group_uid":id,"group_key":group,"dimensions":dims,"source":"falco",
        "type":"Falco Rule","type_id":99,"title":p["rule"].as_str().unwrap_or("Falco runtime finding")});
    let mut missing = Vec::new();
    if ns.is_none() {
        missing.push("kubernetes.namespace");
    }
    if pod.is_none() {
        missing.push("kubernetes.pod");
    }
    let status = if missing.is_empty() {
        "resolved"
    } else if missing.len() == 1 || container.is_some() || cid.is_some() {
        "partial"
    } else {
        "missing"
    };
    let mut diagnostics = json!({"rule":{"name":p["rule"],"priority":p["priority"],"source":p["source"],
        "uuid":p["uuid"],"tags":p["tags"],"references":p["references"]},"host":{"name":hostname},
        "kubernetes":{"namespace":ns,"pod":pod,"node":text(&["k8s.node.name"])},
        "container":{"id":cid,"name":container},"attribution":{"status":status,"missing":missing}});
    diagnostics["process"]["name"] = field(&["proc.name"]);
    diagnostics["process"]["short_name"] = field(&["proc.sname"]);
    diagnostics["process"]["executable"] = field(&["proc.exe", "proc.exepath"]);
    diagnostics["process"]["executable_path"] = field(&["proc.exepath"]);
    diagnostics["process"]["command"] = field(&["proc.cmdline", "proc.args"]);
    diagnostics["process"]["cwd"] = field(&["proc.cwd"]);
    diagnostics["process"]["tty"] = field(&["proc.tty"]);
    diagnostics["process"]["pid"] = field(&["proc.pid"]);
    diagnostics["process"]["executable_flags"]["upper_layer"] = field(&["proc.is_exe_upper_layer"]);
    diagnostics["process"]["executable_flags"]["from_memfd"] = field(&["proc.is_exe_from_memfd"]);
    diagnostics["process"]["executable_flags"]["from_disk"] = field(&["proc.is_exe_from_disk"]);
    diagnostics["process"]["executable_flags"]["lower_layer"] = field(&["proc.is_exe_lower_layer"]);
    diagnostics["process"]["executable_flags"]["evt_flags"] = field(&["evt.arg.flags"]);
    diagnostics["parent_process"]["name"] = field(&["proc.pname"]);
    diagnostics["parent_process"]["ancestor"] = field(&["proc.aname[2]", "proc.aname[3]"]);
    diagnostics["user"]["name"] = field(&["user.name"]);
    diagnostics["user"]["uid"] = field(&["user.uid"]);
    diagnostics["user"]["login_uid"] = field(&["user.loginuid"]);
    diagnostics["file"]["name"] = field(&["fd.name", "evt.arg.path", "evt.arg.name"]);
    diagnostics["file"]["directory"] = field(&["fd.directory"]);
    diagnostics["file"]["type"] = field(&["fd.type"]);
    diagnostics["file"]["num"] = field(&["fd.num"]);
    diagnostics["file"]["flags"] = field(&["evt.arg.flags", "fd.flags"]);
    diagnostics["network"]["source_ip"] = field(&["fd.sip", "evt.arg.sip"]);
    diagnostics["network"]["source_port"] = field(&["fd.sport", "evt.arg.sport"]);
    diagnostics["network"]["destination_ip"] = field(&["fd.dip", "evt.arg.dip"]);
    diagnostics["network"]["destination_port"] = field(&["fd.dport", "evt.arg.dport"]);
    diagnostics["network"]["l4_protocol"] = field(&["fd.l4proto"]);
    diagnostics["network"]["remote_ip"] = field(&["fd.rip"]);
    diagnostics["network"]["remote_port"] = field(&["fd.rport"]);
    diagnostics["container"]["image"] = field(&["container.image"]);
    diagnostics["container"]["image_repository"] = field(&["container.image.repository"]);
    diagnostics["container"]["image_tag"] = field(&["container.image.tag"]);
    diagnostics["container"]["image_digest"] = field(&["container.image.digest"]);
    diagnostics["event"]["type"] = field(&["evt.type"]);
    diagnostics["event"]["flags"] = field(&["evt.arg.flags"]);
    diagnostics["event"]["time"] = fields.get("evt.time").unwrap_or(&p["time"]).clone();
    let mut obs = Vec::new();
    for (value, kind, type_id) in [
        (hostname, "Hostname", 1),
        (p["rule"].as_str(), "Falco Rule", 99),
        (ns, "Kubernetes Namespace", 99),
        (pod, "Kubernetes Pod", 99),
        (container, "Container Name", 99),
        (cid, "Container ID", 99),
        (text(&["fd.sip", "evt.arg.sip"]), "Source IP", 2),
        (text(&["fd.dip", "evt.arg.dip"]), "Destination IP", 2),
        (text(&["fd.rip"]), "Remote IP", 2),
    ] {
        if let Some(name) = value {
            obs.push(json!({"name":name,"type":kind,"type_id":type_id}));
        }
    }
    let mut meta = json!({"version":"1.9.0-dev","product":{"name":"Falco","vendor_name":"The Falco Authors"},
        "source":"falco","subject":msg.subject,"source_type":p["source"],"uuid":p["uuid"],"rule":p["rule"],
        "priority":p["priority"],"hostname":hostname,"tags":p["tags"],"output_fields":fields,
        "finding_info":finding,"attacks":attacks,"security_signal":{"kind":"runtime","source":"falco",
        "rule":p["rule"],"priority":p["priority"],"uuid":p["uuid"],"finding_uid":id,"attacks":attacks,
        "diagnostics":diagnostics},"service_radar":{"source_log_id":log_id,"promotion":"falco_priority_auto",
        "source_type":"falco","agent_id":agent,"device_uid":uid,"device_hostname":hostname,
        "node_name":text(&["k8s.node.name"]),"container_id":cid,"container_name":container,"pod_name":pod,"namespace":ns}});
    compact(&mut meta);
    (
        class_uid,
        device.to_string(),
        meta.to_string(),
        Value::Array(obs).to_string(),
    )
}
