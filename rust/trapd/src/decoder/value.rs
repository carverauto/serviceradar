//! The value types of SMIv2 (RFC 3416 section 3).

use super::ber::{self, Element, Error};
use super::oid::Oid;
use std::net::Ipv4Addr;

pub const IP_ADDRESS: u8 = 0x40;
const COUNTER32: u8 = 0x41;
const UNSIGNED32: u8 = 0x42;
pub const TIME_TICKS: u8 = 0x43;
const OPAQUE: u8 = 0x44;
const COUNTER64: u8 = 0x46;
const NO_SUCH_OBJECT: u8 = 0x80;
const NO_SUCH_INSTANCE: u8 = 0x81;
const END_OF_MIB_VIEW: u8 = 0x82;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Value<'a> {
    Integer(i64),
    OctetString(&'a [u8]),
    Null,
    ObjectIdentifier(Oid<'a>),
    IpAddress(Ipv4Addr),
    Counter32(u32),
    Unsigned32(u32),
    TimeTicks(u32),
    Opaque(&'a [u8]),
    Counter64(u64),
    NoSuchObject,
    NoSuchInstance,
    EndOfMibView,
}

impl<'a> Value<'a> {
    pub(super) fn parse(Element { tag, content }: Element<'a>) -> Result<Self, Error> {
        Ok(match tag {
            ber::INTEGER => Self::Integer(ber::integer(content)?),
            ber::OCTET_STRING => Self::OctetString(content),
            ber::NULL => empty(content, Self::Null)?,
            ber::OBJECT_IDENTIFIER => Self::ObjectIdentifier(Oid::parse(content)?),
            IP_ADDRESS => Self::IpAddress(ip_address(content)?),
            COUNTER32 => Self::Counter32(unsigned32(content)?),
            UNSIGNED32 => Self::Unsigned32(unsigned32(content)?),
            TIME_TICKS => Self::TimeTicks(unsigned32(content)?),
            OPAQUE => Self::Opaque(content),
            COUNTER64 => Self::Counter64(unsigned64(content)?),
            NO_SUCH_OBJECT => empty(content, Self::NoSuchObject)?,
            NO_SUCH_INSTANCE => empty(content, Self::NoSuchInstance)?,
            END_OF_MIB_VIEW => empty(content, Self::EndOfMibView)?,
            _ => return Err(Error::Type),
        })
    }
}

fn empty<'a>(content: &[u8], value: Value<'a>) -> Result<Value<'a>, Error> {
    if content.is_empty() {
        Ok(value)
    } else {
        Err(Error::Length)
    }
}

pub fn ip_address(content: &[u8]) -> Result<Ipv4Addr, Error> {
    let octets: [u8; 4] = content.try_into().map_err(|_| Error::Length)?;
    Ok(octets.into())
}

/// Some agents leave out the leading zero octet of a large number, which makes
/// it look negative. It is read as the 32 bits they meant.
pub fn unsigned32(content: &[u8]) -> Result<u32, Error> {
    let value = ber::integer(content)?;
    u32::try_from(value)
        .or_else(|_| i32::try_from(value).map(i32::cast_unsigned))
        .map_err(|_| Error::Range)
}

/// Accepts a large number without its leading zero octet, as [`unsigned32`]
/// does.
fn unsigned64(content: &[u8]) -> Result<u64, Error> {
    let octets = match content {
        [] => return Err(Error::Length),
        [0, octets @ ..] => octets,
        octets => octets,
    };
    if octets.len() > size_of::<u64>() {
        return Err(Error::Range);
    }
    Ok(octets
        .iter()
        .fold(0, |value, &octet| value << 8 | u64::from(octet)))
}
