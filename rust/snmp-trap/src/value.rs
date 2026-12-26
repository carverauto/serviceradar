//! The value types of SMIv2 (RFC 3416 section 3).

use crate::ber::{self, Error};
use crate::oid::Oid;
use std::net::Ipv4Addr;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Type {
    Integer = ber::INTEGER,
    OctetString = ber::OCTET_STRING,
    Null = 0x05,
    ObjectIdentifier = ber::OBJECT_IDENTIFIER,
    IpAddress = 0x40,
    Counter32 = 0x41,
    /// Also `Gauge32`, which has the same encoding.
    Unsigned32 = 0x42,
    TimeTicks = 0x43,
    Opaque = 0x44,
    Counter64 = 0x46,
    NoSuchObject = 0x80,
    NoSuchInstance = 0x81,
    EndOfMibView = 0x82,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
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
    /// The value is a community string, which is never given out.
    Withheld,
}

impl Type {
    const ALL: [Self; 13] = [
        Self::Integer,
        Self::OctetString,
        Self::Null,
        Self::ObjectIdentifier,
        Self::IpAddress,
        Self::Counter32,
        Self::Unsigned32,
        Self::TimeTicks,
        Self::Opaque,
        Self::Counter64,
        Self::NoSuchObject,
        Self::NoSuchInstance,
        Self::EndOfMibView,
    ];

    pub(crate) fn from_tag(tag: u8) -> Result<Self, Error> {
        Self::ALL
            .into_iter()
            .find(|value_type| *value_type as u8 == tag)
            .ok_or(Error::Type)
    }
}

impl<'a> Value<'a> {
    pub(crate) fn parse(value_type: Type, content: &'a [u8]) -> Result<Self, Error> {
        Ok(match value_type {
            Type::Integer => Self::Integer(ber::integer(content)?),
            Type::OctetString => Self::OctetString(content),
            Type::Null => empty(content, Self::Null)?,
            Type::ObjectIdentifier => Self::ObjectIdentifier(Oid::parse(content)?),
            Type::IpAddress => Self::IpAddress(ip_address(content)?),
            Type::Counter32 => Self::Counter32(unsigned32(content)?),
            Type::Unsigned32 => Self::Unsigned32(unsigned32(content)?),
            Type::TimeTicks => Self::TimeTicks(unsigned32(content)?),
            Type::Opaque => Self::Opaque(content),
            Type::Counter64 => Self::Counter64(unsigned64(content)?),
            Type::NoSuchObject => empty(content, Self::NoSuchObject)?,
            Type::NoSuchInstance => empty(content, Self::NoSuchInstance)?,
            Type::EndOfMibView => empty(content, Self::EndOfMibView)?,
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

pub(crate) fn ip_address(content: &[u8]) -> Result<Ipv4Addr, Error> {
    let octets: [u8; 4] = content.try_into().map_err(|_| Error::Length)?;
    Ok(octets.into())
}

/// Some agents leave out the leading zero octet of a large number, which makes
/// it look negative. It is read as the 32 bits they meant.
pub(crate) fn unsigned32(content: &[u8]) -> Result<u32, Error> {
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
