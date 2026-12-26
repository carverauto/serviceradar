//! The parts of a published trap record that come from the decoded trap.

use crate::decoder::{Oid, Pdu, Trap, Undecoded, Value, Varbind};
use serde::Serialize;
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
            Pdu::TrapV2 | Pdu::Inform => None,
        };
        Self {
            snmp: SnmpAttributes {
                pdu_type: match trap.pdu {
                    Pdu::TrapV1(_) => "trap-v1",
                    Pdu::TrapV2 => "trap-v2",
                    Pdu::Inform => "inform",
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

/// Whether this is the community that a proxy received the trap with (RFC 3584).
pub fn is_secret(varbind: &Varbind<'_>) -> bool {
    varbind.oid.starts_with(Oid::SNMP_TRAP_COMMUNITY)
}

pub fn type_name(value: &Value<'_>) -> &'static str {
    match value {
        Value::Integer(_) => "INTEGER",
        Value::OctetString(_) => "OCTET STRING",
        Value::Null => "NULL",
        Value::ObjectIdentifier(_) => "OBJECT IDENTIFIER",
        Value::IpAddress(_) => "IP ADDRESS",
        Value::Counter32(_) => "COUNTER32",
        Value::Unsigned32(_) => "UNSIGNED32",
        Value::TimeTicks(_) => "TIMETICKS",
        Value::Opaque(_) => "OPAQUE",
        Value::Counter64(_) => "COUNTER64",
        Value::NoSuchObject => "NO SUCH OBJECT",
        Value::NoSuchInstance => "NO SUCH INSTANCE",
        Value::EndOfMibView => "END OF MIB VIEW",
    }
}

/// The value for people to read, after the name of its type.
pub fn readable(value: &Value<'_>) -> String {
    let name = type_name(value);
    match value {
        Value::Integer(value) => format!("{name}: {value}"),
        Value::OctetString(octets) => format!("{name}: {}", readable_octets(octets)),
        Value::ObjectIdentifier(oid) => format!("{name}: {oid}"),
        Value::IpAddress(address) => format!("{name}: {address}"),
        Value::Counter32(value) | Value::Unsigned32(value) | Value::TimeTicks(value) => {
            format!("{name}: {value}")
        }
        Value::Opaque(octets) => format!("{name}: {octets:?}"),
        Value::Counter64(value) => format!("{name}: {value}"),
        Value::Null | Value::NoSuchObject | Value::NoSuchInstance | Value::EndOfMibView => {
            name.to_string()
        }
    }
}

/// The bytes of a value that [`readable`] does not show exactly, such as binary
/// data or text with trailing NULs. Text shown exactly is left out, and core
/// drops `raw` from a varbind whose text it redacts, so no copy escapes redaction.
pub fn raw<'a>(value: &Value<'a>) -> Option<&'a [u8]> {
    match value {
        Value::OctetString(octets) if readable_octets(octets).as_bytes() != *octets => Some(octets),
        Value::Opaque(octets) => Some(octets),
        _ => None,
    }
}

/// Text as text and anything else, such as a MAC address, as hex. An octet
/// string does not say which it holds. A control byte that is not white space
/// means binary data. Otherwise up to a quarter of the characters may be
/// unreadable: agents send text in old character sets.
fn readable_octets(octets: &[u8]) -> String {
    let end = octets
        .iter()
        .rposition(|&octet| octet != 0)
        .map_or(0, |last| last + 1);
    let binary = octets[..end]
        .iter()
        .any(|octet| octet.is_ascii_control() && !matches!(octet, b'\t' | b'\n' | b'\r'));
    let text = String::from_utf8_lossy(&octets[..end])
        .replace(|char| matches!(char, '\u{80}'..='\u{9f}'), "\u{fffd}");
    let unreadable = text.matches(char::REPLACEMENT_CHARACTER).count();
    if binary || unreadable * 4 > text.chars().count() || (end == 0 && !octets.is_empty()) {
        format!("0x{}", hex::encode(octets))
    } else {
        text
    }
}

#[cfg(test)]
mod tests;
