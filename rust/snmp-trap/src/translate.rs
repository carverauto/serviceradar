//! Decision 11 trap translator: maps decoded traps through a [`LayeredCatalog`].
//!
//! Community strings are never included. Traps larger than
//! [`DEFAULT_OVERSIZED_LIMIT`] are emitted with their decoded fields and no MIB
//! translation so oversized traps are never dropped.

use crate::catalog::LayeredCatalog;
use crate::decoder::{Pdu, Trap, Undecoded, Version};
use crate::format::{display_value, raw_hex, readable_value, type_name};
use crate::oid::Oid;
use crate::value::Value;
use snmp_mib::Severity;
use std::collections::HashMap;
use std::fmt::Write as _;
use std::net::{Ipv4Addr, SocketAddr};

/// Traps larger than this byte length keep decoded fields without MIB translation.
pub const DEFAULT_OVERSIZED_LIMIT: usize = 16 * 1024;

const MAX_OID_ARCS: usize = 128;

/// Maps catalog [`Severity`] to OTLP `(severity_number, severity_text)`.
pub fn severity_to_otlp(severity: Severity) -> (i32, &'static str) {
    match severity {
        Severity::Informational => (9, "INFO"),
        Severity::Low => (10, "INFO"),
        Severity::Medium => (13, "WARN"),
        Severity::High => (17, "ERROR"),
        Severity::Critical => (19, "ERROR"),
        Severity::Fatal => (21, "FATAL"),
    }
}

/// Metadata identifying the trap notification itself (`attributes.snmp.trap`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrapIdentity {
    pub oid: Option<String>,
    pub name: Option<String>,
    pub module: Option<String>,
    pub resolved: bool,
    pub severity: Severity,
}

/// Header fields carried only by SNMPv1 traps.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrapV1Fields {
    pub enterprise: String,
    pub agent_address: Ipv4Addr,
    pub generic_trap: i64,
    pub specific_trap: i64,
}

/// One translated varbind (`attributes.snmp.varbinds[]`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TranslatedVarbind {
    pub oid: String,
    pub value: String,
    pub value_type: &'static str,
    pub name: Option<String>,
    pub instance: Option<String>,
    pub display_value: Option<String>,
    pub raw: Option<String>,
}

/// Fully translated trap record matching Decision 11.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TranslatedTrap {
    pub event_name: String,
    pub body: String,
    pub severity: Severity,
    pub severity_number: i32,
    pub severity_text: &'static str,
    pub pdu_type: &'static str,
    pub version: &'static str,
    pub source: String,
    pub source_ip: String,
    pub trap: TrapIdentity,
    pub uptime: Option<u32>,
    pub v1: Option<TrapV1Fields>,
    pub varbinds: Vec<TranslatedVarbind>,
    pub vars: Vec<(String, String)>,
    pub undecoded: Option<Undecoded>,
    pub oversized: bool,
    pub shipped_digest: Option<String>,
    pub operator_digest: Option<String>,
}

/// Translates a decoded [`Trap`] against `catalog` using [`DEFAULT_OVERSIZED_LIMIT`].
pub fn translate_trap(
    trap: &Trap<'_>,
    source: SocketAddr,
    datagram_len: usize,
    catalog: &LayeredCatalog,
) -> TranslatedTrap {
    translate_trap_with_limit(trap, source, datagram_len, catalog, DEFAULT_OVERSIZED_LIMIT)
}

/// Translates a decoded [`Trap`] against `catalog`, skipping MIB lookup when
/// `datagram_len > oversized_limit`.
pub fn translate_trap_with_limit(
    trap: &Trap<'_>,
    source: SocketAddr,
    datagram_len: usize,
    catalog: &LayeredCatalog,
    oversized_limit: usize,
) -> TranslatedTrap {
    let oversized = datagram_len > oversized_limit;
    let do_translate = !oversized && !catalog.is_empty();

    let version = match trap.version {
        Version::V1 => "V1",
        Version::V2c => "V2C",
    };
    let pdu_type = match trap.pdu {
        Pdu::TrapV1(_) => "trap-v1",
        Pdu::TrapV2 => "trap-v2",
        Pdu::Inform(_) => "inform",
    };
    let v1 = match &trap.pdu {
        Pdu::TrapV1(h) => Some(TrapV1Fields {
            enterprise: h.enterprise.to_string(),
            agent_address: h.agent_address,
            generic_trap: h.generic_trap,
            specific_trap: h.specific_trap,
        }),
        Pdu::TrapV2 | Pdu::Inform(_) => None,
    };

    let mut arcs_buf = [0u32; MAX_OID_ARCS];
    let (trap_oid_str, trap_name, trap_module, trap_resolved, severity) = match trap.oid() {
        Some(trap_oid) => {
            let oid_str = trap_oid.to_string();
            if do_translate {
                let len = collect_arcs(trap_oid.arcs(), &mut arcs_buf);
                let slice = &arcs_buf[..len];
                if let Some(entry) = catalog.get(slice) {
                    let module = (!entry.module().is_empty()).then(|| entry.module().to_string());
                    let name = entry.name().to_string();
                    let sev = resolve_severity(slice, catalog);
                    (Some(oid_str), Some(name), module, true, sev)
                } else if let Some((entry, inst_arcs)) = catalog.longest_prefix(slice)
                    && !entry.name().is_empty()
                    && slice.len().saturating_sub(inst_arcs.len()) >= 7
                {
                    let matched_len = slice.len() - inst_arcs.len();
                    let matched_slice = &slice[..matched_len];
                    let module = (!entry.module().is_empty()).then(|| entry.module().to_string());
                    let name = entry.name().to_string();
                    let sev = resolve_severity(matched_slice, catalog);
                    (Some(oid_str), Some(name), module, true, sev)
                } else {
                    (Some(oid_str), None, None, false, Severity::Informational)
                }
            } else {
                (Some(oid_str), None, None, false, Severity::Informational)
            }
        }
        None => (None, None, None, false, Severity::Informational),
    };

    let (severity_number, severity_text) = severity_to_otlp(severity);

    let event_name = match (
        trap_module.as_deref(),
        trap_name.as_deref(),
        trap_oid_str.as_deref(),
    ) {
        (Some(module), Some(name), _) => format!("{module}::{name}"),
        (None, Some(name), _) => name.to_string(),
        (_, None, Some(oid)) => oid.to_string(),
        _ => "snmp.trap".to_string(),
    };

    let mut varbinds = Vec::new();
    let mut undecoded = None;
    let mut raw_vars: Vec<(String, Option<String>, String)> = Vec::new();

    for item in trap.varbinds.clone() {
        match item {
            Ok(vb) if vb.value == Value::Withheld => {}
            Ok(vb) => {
                let oid_str = vb.oid.to_string();
                let value = readable_value(vb.value_type, vb.value);
                let raw = raw_hex(vb.value);
                let value_type = type_name(vb.value_type);

                let (name, instance, disp) = if do_translate {
                    let len = collect_arcs(vb.oid.arcs(), &mut arcs_buf);
                    if let Some((entry, inst_arcs)) = catalog.longest_prefix(&arcs_buf[..len]) {
                        let inst = (!inst_arcs.is_empty()).then(|| format_arcs(inst_arcs));
                        let obj_name = entry.name().to_string();
                        let dv = display_value(vb.value, Some(&entry));
                        if !is_metadata_oid(&vb.oid) {
                            raw_vars.push((obj_name.clone(), inst.clone(), dv.clone()));
                        }
                        (Some(obj_name), inst, Some(dv))
                    } else {
                        (None, None, None)
                    }
                } else {
                    (None, None, None)
                };

                varbinds.push(TranslatedVarbind {
                    oid: oid_str,
                    value,
                    value_type,
                    name,
                    instance,
                    display_value: disp,
                    raw,
                });
            }
            Err(stopped) => {
                undecoded = Some(stopped);
                break;
            }
        }
    }

    let vars = build_vars_map(raw_vars);
    let source_str = source.to_string();
    let source_ip = source.ip().to_string();
    let body = format_body(
        trap_name.as_deref(),
        trap_oid_str.as_deref(),
        &source_ip,
        &varbinds,
        oversized,
    );

    TranslatedTrap {
        event_name,
        body,
        severity,
        severity_number,
        severity_text,
        pdu_type,
        version,
        source: source_str,
        source_ip,
        trap: TrapIdentity {
            oid: trap_oid_str,
            name: trap_name,
            module: trap_module,
            resolved: trap_resolved,
            severity,
        },
        uptime: trap.uptime(),
        v1,
        varbinds,
        vars,
        undecoded,
        oversized,
        shipped_digest: catalog.shipped_digest().map(str::to_string),
        operator_digest: catalog.operator_digest().map(str::to_string),
    }
}

/// Operator severity takes precedence over shipped severity, defaulting to Informational.
fn resolve_severity(oid: &[u32], catalog: &LayeredCatalog) -> Severity {
    if let Some(sev) = catalog
        .operator()
        .and_then(|c| c.get(oid))
        .and_then(|e| e.severity())
    {
        return sev;
    }
    if let Some(sev) = catalog
        .shipped()
        .and_then(|c| c.get(oid))
        .and_then(|e| e.severity())
    {
        return sev;
    }
    Severity::Informational
}

fn is_metadata_oid(oid: &Oid<'_>) -> bool {
    *oid == Oid::SYS_UP_TIME || *oid == Oid::SNMP_TRAP_OID
}

fn build_vars_map(entries: Vec<(String, Option<String>, String)>) -> Vec<(String, String)> {
    let mut counts: HashMap<String, usize> = HashMap::with_capacity(entries.len());
    for (name, _, _) in &entries {
        *counts.entry(name.clone()).or_insert(0) += 1;
    }
    let mut out = Vec::with_capacity(entries.len());
    let mut seen: HashMap<String, usize> = HashMap::with_capacity(entries.len());
    for (name, instance, value) in entries {
        let key = if counts.get(&name).copied().unwrap_or(0) > 1 {
            if let Some(inst) = instance.filter(|i| !i.is_empty()) {
                format!("{name}.{inst}")
            } else {
                let n = seen.entry(name.clone()).or_insert(0);
                *n += 1;
                format!("{name}.{n}")
            }
        } else {
            name
        };
        out.push((key, value));
    }
    out
}

fn format_body(
    trap_name: Option<&str>,
    trap_oid: Option<&str>,
    source_ip: &str,
    varbinds: &[TranslatedVarbind],
    oversized: bool,
) -> String {
    let mut out = String::with_capacity(128);
    match (trap_name, trap_oid) {
        (Some(name), _) if !oversized => {
            let _ = write!(&mut out, "{name} from {source_ip}");
        }
        (_, Some(oid)) => {
            let _ = write!(&mut out, "{oid} from {source_ip}");
        }
        _ => {
            let _ = write!(&mut out, "{source_ip}");
        }
    }

    let mut wrote_any = false;
    let mut written = 0usize;
    for vb in varbinds {
        if written >= 6 {
            break;
        }
        let oid_trimmed = vb.oid.trim_start_matches('.');
        if oid_trimmed == "1.3.6.1.2.1.1.3.0" || oid_trimmed == "1.3.6.1.6.3.1.1.4.1.0" {
            continue;
        }
        if let (Some(name), Some(disp)) = (vb.name.as_deref(), vb.display_value.as_deref())
            && !disp.is_empty()
        {
            if !wrote_any {
                out.push_str(": ");
                wrote_any = true;
            } else {
                out.push_str(", ");
            }
            let _ = write!(&mut out, "{name} {disp}");
            written += 1;
            continue;
        }
        if !wrote_any
            && let Some((_, rest)) = vb.value.split_once(": ")
            && !rest.trim().is_empty()
            && !vb.value.starts_with("TIMETICKS")
            && !vb.value.starts_with("COUNTER32")
            && !vb.value.starts_with("COUNTER64")
            && !vb.value.starts_with("INTEGER")
            && !vb.value.starts_with("UNSIGNED32")
            && !vb.value.eq_ignore_ascii_case("NULL")
            && !rest.trim().chars().all(|ch| ch.is_ascii_digit())
        {
            let _ = write!(&mut out, ": {}", rest.trim());
            wrote_any = true;
            written += 1;
        }
    }
    out
}

fn collect_arcs(arcs: impl Iterator<Item = u32>, buf: &mut [u32; MAX_OID_ARCS]) -> usize {
    let mut len = 0;
    for arc in arcs {
        if len >= buf.len() {
            break;
        }
        buf[len] = arc;
        len += 1;
    }
    len
}

fn format_arcs(arcs: &[u32]) -> String {
    let mut out = String::with_capacity(arcs.len() * 4);
    for (idx, arc) in arcs.iter().enumerate() {
        if idx > 0 {
            out.push('.');
        }
        let _ = write!(&mut out, "{arc}");
    }
    out
}
