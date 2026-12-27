//! Legacy JSON trap record fields, reusing `snmp_trap` formatters.

use serde::Serialize;
use snmp_trap::{Pdu, Trap, Type, Undecoded, Value, Varbind};
use std::net::Ipv4Addr;

/// Core stores a log record's `attributes` with the log.
#[derive(Serialize)]
pub struct Attributes {
    snmp: SnmpAttributes,
}

#[derive(Serialize)]
struct SnmpAttributes {
    pdu_type: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    trap: Option<TrapIdentity>,
    /// Hundredths of a second.
    #[serde(skip_serializing_if = "Option::is_none")]
    uptime: Option<u32>,
    #[serde(flatten)]
    v1: Option<V1Header>,
    #[serde(flatten)]
    partial: Option<Partial>,
}

#[derive(Serialize)]
struct TrapIdentity {
    oid: String,
}

#[derive(Serialize)]
struct V1Header {
    enterprise: String,
    agent_address: Ipv4Addr,
    generic_trap: i64,
    specific_trap: i64,
}

#[derive(Serialize)]
struct Partial {
    partial: bool,
    undecoded_varbind: usize,
    undecoded_bytes: usize,
}

impl Attributes {
    pub fn new(trap: &Trap<'_>, undecoded: Option<Undecoded>) -> Self {
        let v1 = match &trap.pdu {
            Pdu::TrapV1(header) => Some(V1Header {
                enterprise: header.enterprise.to_string(),
                agent_address: header.agent_address,
                generic_trap: header.generic_trap,
                specific_trap: header.specific_trap,
            }),
            Pdu::TrapV2 | Pdu::Inform(_) => None,
        };
        Self {
            snmp: SnmpAttributes {
                pdu_type: match trap.pdu {
                    Pdu::TrapV1(_) => "trap-v1",
                    Pdu::TrapV2 => "trap-v2",
                    Pdu::Inform(_) => "inform",
                },
                trap: trap.oid().map(|oid| TrapIdentity {
                    oid: oid.to_string(),
                }),
                uptime: trap.uptime(),
                v1,
                partial: undecoded.map(|undecoded| Partial {
                    partial: true,
                    undecoded_varbind: undecoded.position,
                    undecoded_bytes: undecoded.bytes_left,
                }),
            },
        }
    }
}

pub fn type_name(value_type: Type) -> &'static str {
    snmp_trap::type_name(value_type)
}

/// The value for people to read, after the name of its type.
pub fn readable(varbind: &Varbind<'_>) -> String {
    snmp_trap::readable_value(varbind.value_type, varbind.value)
}

/// The bytes of a value that [`readable`] does not show exactly, such as binary
/// data or text with trailing NULs.
pub fn raw<'a>(value: &Value<'a>) -> Option<&'a [u8]> {
    match value {
        Value::OctetString(octets) if snmp_trap::readable_octets(octets).as_bytes() != *octets => {
            Some(octets)
        }
        Value::Opaque(octets) => Some(octets),
        _ => None,
    }
}

#[cfg(test)]
mod tests;
