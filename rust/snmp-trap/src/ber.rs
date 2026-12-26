//! A strict reader for the part of BER that SNMP uses (RFC 3417 section 8):
//! one-byte tags and definite lengths.

use std::fmt;

pub const INTEGER: u8 = 0x02;
pub const OCTET_STRING: u8 = 0x04;
pub const OBJECT_IDENTIFIER: u8 = 0x06;
pub const SEQUENCE: u8 = 0x30;

/// Why a datagram, or a part of it, was refused. It never holds bytes of the
/// datagram.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    Truncated,
    Length,
    Type,
    Range,
    ObjectIdentifier,
    UnsupportedVersion,
    NotATrap,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Truncated => "the data ends too early",
            Self::Length => "invalid length",
            Self::Type => "unexpected type",
            Self::Range => "number out of range",
            Self::ObjectIdentifier => "invalid object identifier",
            Self::UnsupportedVersion => "unsupported SNMP version",
            Self::NotATrap => "not a trap or an inform",
        })
    }
}

impl std::error::Error for Error {}

#[derive(Clone, Copy)]
pub struct Element<'a> {
    pub tag: u8,
    pub content: &'a [u8],
}

#[derive(Clone)]
pub struct Reader<'a> {
    rest: &'a [u8],
}

impl<'a> Reader<'a> {
    pub fn new(bytes: &'a [u8]) -> Self {
        Self { rest: bytes }
    }

    pub fn bytes_left(&self) -> usize {
        self.rest.len()
    }

    pub fn element(&mut self) -> Result<Element<'a>, Error> {
        let (&tag, rest) = self.rest.split_first().ok_or(Error::Truncated)?;
        let (length, rest) = split_length(rest)?;
        let (content, rest) = rest.split_at_checked(length).ok_or(Error::Truncated)?;
        self.rest = rest;
        Ok(Element { tag, content })
    }

    /// The content of the next element, which must have this tag.
    pub fn expect(&mut self, tag: u8) -> Result<&'a [u8], Error> {
        let element = self.element()?;
        if element.tag == tag {
            Ok(element.content)
        } else {
            Err(Error::Type)
        }
    }

    pub fn integer(&mut self) -> Result<i64, Error> {
        integer(self.expect(INTEGER)?)
    }
}

/// Splits a length off the front. The long form may use more octets than it
/// needs, which many SNMP agents do.
fn split_length(bytes: &[u8]) -> Result<(usize, &[u8]), Error> {
    let (&first, rest) = bytes.split_first().ok_or(Error::Truncated)?;
    if first < 0x80 {
        return Ok((usize::from(first), rest));
    }
    let octets = usize::from(first & 0x7f);
    // Zero octets is the indefinite form, which SNMP does not allow.
    if octets == 0 || octets > size_of::<usize>() {
        return Err(Error::Length);
    }
    let (length, rest) = rest.split_at_checked(octets).ok_or(Error::Truncated)?;
    let length = length
        .iter()
        .fold(0, |length, &octet| length << 8 | usize::from(octet));
    Ok((length, rest))
}

/// A two's complement INTEGER of at most 64 bits.
pub fn integer(content: &[u8]) -> Result<i64, Error> {
    let first = *content.first().ok_or(Error::Length)?;
    if content.len() > size_of::<i64>() {
        return Err(Error::Range);
    }
    let sign = if first < 0x80 { 0 } else { -1 };
    Ok(content
        .iter()
        .fold(sign, |value, &octet| value << 8 | i64::from(octet)))
}
