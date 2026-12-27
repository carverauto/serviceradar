//! Clean-room passive OT / ICS / BMS dissectors (Phase 2, #7954).
//!
//! All dissectors operate strictly on bounded slices (`<= MAX_SNAP_BYTES`),
//! use checked arithmetic with zero panics, require structural framing checks
//! (never port-only matching), and are opt-in (off by default).
//!
//! Identifying free-text fields (OT serial numbers, OPC UA full endpoint URLs,
//! and PROFINET NameOfStation) are skipped before copying unless explicitly
//! enabled via [`crate::classifier::CaptureFlags`].

pub mod bacnet_ip;
pub mod cea852_lonworks;
pub mod dnp3;
pub mod ethernet_ip_cip;
pub mod iec104;
pub mod modbus_tcp;
pub mod opc_ua;
pub mod profinet_dcp;
pub mod s7comm;

use crate::dpi::text_headers::{MAX_TOKEN_LEN, sanitize_bytes};

/// Sender/device role inferred from open-spec OT framing.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum OtRole {
    /// Controlled device / field server / PLC / RTU / IED / BMS controller (typically Purdue L1).
    Server,
    /// Controlling station / master / HMI / SCADA / engineering client (typically Purdue L2).
    Client,
    /// Valid OT frame whose direction alone does not distinguish server vs client.
    Unknown,
}

impl OtRole {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Server => "server",
            Self::Client => "client",
            Self::Unknown => "unknown",
        }
    }
}

#[inline]
pub(crate) fn read_u16_be(slice: &[u8], offset: usize) -> Option<u16> {
    let bytes = slice.get(offset..offset.checked_add(2)?)?;
    Some(u16::from_be_bytes([bytes[0], bytes[1]]))
}

#[inline]
pub(crate) fn read_u16_le(slice: &[u8], offset: usize) -> Option<u16> {
    let bytes = slice.get(offset..offset.checked_add(2)?)?;
    Some(u16::from_le_bytes([bytes[0], bytes[1]]))
}

#[inline]
pub(crate) fn read_u32_be(slice: &[u8], offset: usize) -> Option<u32> {
    let bytes = slice.get(offset..offset.checked_add(4)?)?;
    Some(u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
}

#[inline]
pub(crate) fn read_u32_le(slice: &[u8], offset: usize) -> Option<u32> {
    let bytes = slice.get(offset..offset.checked_add(4)?)?;
    Some(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
}

#[inline]
pub(crate) fn sanitize_ascii_field(raw: &[u8]) -> Option<String> {
    sanitize_ascii_field_capped(raw, MAX_TOKEN_LEN)
}

pub(crate) fn sanitize_ascii_field_capped(raw: &[u8], max_len: usize) -> Option<String> {
    // Trim trailing NUL padding common in fixed-width ICS records.
    let end = raw.iter().position(|&b| b == 0).unwrap_or(raw.len());
    let trimmed = &raw[..end];
    if trimmed.is_empty() || !trimmed.iter().all(|b| b.is_ascii()) {
        return None;
    }
    sanitize_bytes(trimmed, max_len)
}
