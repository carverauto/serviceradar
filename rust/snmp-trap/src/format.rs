//! Human-readable formatting of SNMP varbind values using catalog metadata.
//!
//! Produces:
//! - the raw typed string (`value`) compatible with existing trap records;
//! - an optional `raw` hex string when `value` does not show the exact bytes;
//! - a MIB-aware `display_value` using enumerations, `BITS` labels, display
//!   hints, and units when a catalog entry is available.

use crate::value::{Type, Value};
use snmp_mib::Entry;
use std::fmt::Write as _;

/// Returns the canonical uppercase type label for an SNMP value tag.
pub fn type_name(value_type: Type) -> &'static str {
    match value_type {
        Type::Integer => "INTEGER",
        Type::OctetString => "OCTET STRING",
        Type::Null => "NULL",
        Type::ObjectIdentifier => "OBJECT IDENTIFIER",
        Type::IpAddress => "IP ADDRESS",
        Type::Counter32 => "COUNTER32",
        Type::Unsigned32 => "UNSIGNED32",
        Type::TimeTicks => "TIMETICKS",
        Type::Opaque => "OPAQUE",
        Type::Counter64 => "COUNTER64",
        Type::NoSuchObject => "NO SUCH OBJECT",
        Type::NoSuchInstance => "NO SUCH INSTANCE",
        Type::EndOfMibView => "END OF MIB VIEW",
    }
}

/// Formats a varbind's value in the `TYPE: text` shape used by stored traps.
pub fn readable_value(value_type: Type, value: Value<'_>) -> String {
    let name = type_name(value_type);
    match value {
        Value::Integer(v) => format!("{name}: {v}"),
        Value::OctetString(octets) => format!("{name}: {}", readable_octets(octets)),
        Value::ObjectIdentifier(oid) => format!("{name}: {oid}"),
        Value::IpAddress(address) => format!("{name}: {address}"),
        Value::Counter32(v) | Value::Unsigned32(v) | Value::TimeTicks(v) => {
            format!("{name}: {v}")
        }
        Value::Opaque(octets) => format!("{name}: {octets:?}"),
        Value::Counter64(v) => format!("{name}: {v}"),
        Value::Null
        | Value::NoSuchObject
        | Value::NoSuchInstance
        | Value::EndOfMibView
        | Value::Withheld => name.to_string(),
    }
}

/// Returns the exact bytes when `readable_value` does not represent them losslessly.
pub fn raw_hex(value: Value<'_>) -> Option<String> {
    match value {
        Value::OctetString(octets) if readable_octets(octets).as_bytes() != octets => {
            Some(hex::encode(octets))
        }
        Value::Opaque(octets) => Some(hex::encode(octets)),
        _ => None,
    }
}

/// Renders an SNMP value using the catalog entry's enumeration, display hint,
/// and units when present.
pub fn display_value(value: Value<'_>, entry: Option<&Entry<'_>>) -> String {
    let base = match (value, entry) {
        (Value::Integer(v), Some(e)) => {
            if let Some(label) = e
                .enumeration()
                .and_then(|en| (!en.is_bits()).then(|| en.label(v)))
                .flatten()
            {
                return label.to_string();
            }
            if let Some(hint) = e.display_hint()
                && let Some(formatted) = format_int_hint(v, hint)
            {
                formatted
            } else {
                v.to_string()
            }
        }
        (Value::Integer(v), None) => v.to_string(),
        (Value::OctetString(octets), Some(e)) => {
            if let Some(en) = e.enumeration().filter(|en| en.is_bits())
                && let Some(bits) = format_bits(octets, &en)
            {
                return bits;
            }
            if let Some(hint) = e.display_hint()
                && let Some(formatted) = format_octet_hint(octets, hint)
            {
                formatted
            } else {
                readable_octets(octets)
            }
        }
        (Value::OctetString(octets), None) => readable_octets(octets),
        (Value::ObjectIdentifier(oid), _) => oid.to_string(),
        (Value::IpAddress(ip), _) => ip.to_string(),
        (Value::Counter32(v) | Value::Unsigned32(v), Some(e)) => {
            if let Some(hint) = e.display_hint()
                && let Some(formatted) = format_int_hint(i64::from(v), hint)
            {
                formatted
            } else {
                v.to_string()
            }
        }
        (Value::Counter32(v) | Value::Unsigned32(v), None) => v.to_string(),
        (Value::TimeTicks(ticks), _) => format_timeticks(ticks),
        (Value::Counter64(v), _) => v.to_string(),
        (Value::Opaque(octets), _) => format!("0x{}", hex::encode(octets)),
        (Value::Null, _) => "null".to_string(),
        (Value::NoSuchObject, _) => "noSuchObject".to_string(),
        (Value::NoSuchInstance, _) => "noSuchInstance".to_string(),
        (Value::EndOfMibView, _) => "endOfMibView".to_string(),
        (Value::Withheld, _) => String::new(),
    };
    if let Some(units) = entry.and_then(|e| e.units()).filter(|u| !u.is_empty())
        && matches!(
            value,
            Value::Integer(_) | Value::Counter32(_) | Value::Unsigned32(_) | Value::Counter64(_)
        )
    {
        format!("{base} {units}")
    } else {
        base
    }
}

/// Formats `OCTET STRING` bytes: readable text when printable, otherwise `0x<hex>`.
pub fn readable_octets(octets: &[u8]) -> String {
    let end = octets
        .iter()
        .rposition(|&b| b != 0)
        .map_or(0, |last| last + 1);
    let binary = octets[..end]
        .iter()
        .any(|b| b.is_ascii_control() && !matches!(b, b'\t' | b'\n' | b'\r'));
    let text = String::from_utf8_lossy(&octets[..end])
        .replace(|ch| matches!(ch, '\u{80}'..='\u{9f}'), "\u{fffd}");
    let unreadable = text.matches(char::REPLACEMENT_CHARACTER).count();
    if binary || unreadable * 4 > text.chars().count() || (end == 0 && !octets.is_empty()) {
        format!("0x{}", hex::encode(octets))
    } else {
        text
    }
}

fn format_timeticks(ticks: u32) -> String {
    let total_secs = u64::from(ticks) / 100;
    let hundredths = ticks % 100;
    let days = total_secs / 86_400;
    let hours = (total_secs % 86_400) / 3_600;
    let mins = (total_secs % 3_600) / 60;
    let secs = total_secs % 60;
    if days > 0 {
        format!("{days}d {hours:02}:{mins:02}:{secs:02}.{hundredths:02}")
    } else {
        format!("{hours:02}:{mins:02}:{secs:02}.{hundredths:02}")
    }
}

fn format_bits(octets: &[u8], enumeration: &snmp_mib::Enumeration<'_>) -> Option<String> {
    let mut out = String::new();
    for (byte_idx, &byte) in octets.iter().enumerate() {
        for bit in 0..8 {
            if byte & (0x80 >> bit) != 0 {
                let pos = (byte_idx * 8 + bit) as i64;
                if !out.is_empty() {
                    out.push(',');
                }
                if let Some(label) = enumeration.label(pos) {
                    out.push_str(label);
                } else {
                    let _ = write!(&mut out, "{pos}");
                }
            }
        }
    }
    Some(out)
}

fn format_int_hint(value: i64, hint: &str) -> Option<String> {
    match hint {
        "x" => Some(format!("{value:x}")),
        "o" => Some(format!("{value:o}")),
        "b" => Some(format!("{value:b}")),
        "d" => Some(value.to_string()),
        _ => {
            let scale_str = hint.strip_prefix("d-")?;
            let scale: usize = scale_str.parse().ok()?;
            if scale == 0 || scale > 18 {
                return None;
            }
            let neg = value < 0;
            let abs = value.unsigned_abs();
            let div = 10u128.pow(scale as u32);
            let whole = u128::from(abs) / div;
            let frac = u128::from(abs) % div;
            if neg {
                Some(format!("-{whole}.{frac:0scale$}"))
            } else {
                Some(format!("{whole}.{frac:0scale$}"))
            }
        }
    }
}

/// Supports common RFC 2579 `DISPLAY-HINT` patterns for octet strings
/// (e.g. `1x:` for MAC addresses, `255a` / `255t` for ASCII/UTF-8 text).
fn format_octet_hint(octets: &[u8], hint: &str) -> Option<String> {
    if octets.is_empty() {
        return Some(String::new());
    }
    if matches!(hint.as_bytes().last(), Some(b'a' | b't')) {
        return Some(readable_octets(octets));
    }
    let mut parts = hint.as_bytes();
    let repeat = parts.first() == Some(&b'*');
    if repeat {
        parts = &parts[1..];
    }
    let mut width_end = 0;
    while width_end < parts.len() && parts[width_end].is_ascii_digit() {
        width_end += 1;
    }
    if width_end == 0 || width_end >= parts.len() {
        return None;
    }
    let width: usize = std::str::from_utf8(&parts[..width_end])
        .ok()?
        .parse()
        .ok()?;
    if width == 0 || width > 8 {
        return None;
    }
    let fmt_ch = parts[width_end];
    let sep = parts
        .get(width_end + 1)
        .filter(|_| width_end + 2 == parts.len())
        .map(|&b| b as char);
    if !matches!(fmt_ch, b'x' | b'd') {
        return None;
    }
    let mut out = String::with_capacity(octets.len() * 3);
    let mut pos = 0;
    if repeat {
        // First byte gives repeat count (RFC 2579); skip if malformed.
        if octets[0] == 0 {
            return Some(String::new());
        }
        pos = 1;
    }
    let mut first = true;
    while pos < octets.len() {
        if !first && let Some(ch) = sep {
            out.push(ch);
        }
        first = false;
        let end = (pos + width).min(octets.len());
        match fmt_ch {
            b'x' => {
                for &b in &octets[pos..end] {
                    let _ = write!(&mut out, "{b:02x}");
                }
            }
            b'd' => {
                let mut val: u64 = 0;
                for &b in &octets[pos..end] {
                    val = (val << 8) | u64::from(b);
                }
                let _ = write!(&mut out, "{val}");
            }
            _ => unreachable!(),
        }
        pos = end;
    }
    Some(out)
}
