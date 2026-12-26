//! Decodes SNMPv1 and SNMPv2c traps and informs.
//!
//! The decoder allocates nothing and borrows every value from the datagram. Its
//! work is bounded by the length of the datagram, and it does not recurse.

use crate::ber::{self, Error, Reader};
use crate::oid::{self, Oid};
use crate::value::{self, Type, Value};
use std::fmt;
use std::net::Ipv4Addr;
use std::ops::Range;

const RESPONSE: u8 = 0xa2;
const TRAP_V1: u8 = 0xa4;
const INFORM: u8 = 0xa6;
const TRAP_V2: u8 = 0xa7;

const ENTERPRISE_SPECIFIC: i64 = 6;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Version {
    V1,
    V2c,
}

/// A decoded trap or inform.
pub struct Trap<'a> {
    pub version: Version,
    pub pdu: Pdu<'a>,
    pub varbinds: Varbinds<'a>,
}

pub enum Pdu<'a> {
    TrapV1(TrapV1<'a>),
    TrapV2,
    Inform(Inform<'a>),
}

/// The header fields that only an SNMPv1 trap has.
pub struct TrapV1<'a> {
    pub enterprise: Oid<'a>,
    pub agent_address: Ipv4Addr,
    pub generic_trap: i64,
    pub specific_trap: i64,
    /// Hundredths of a second.
    pub uptime: u32,
}

/// What it takes to answer an inform.
///
/// The borrowed message includes the community, so it stays private and this
/// type has no `Debug` form. The response in [`crate::Answer`] repeats the
/// community and must never be logged or stored.
pub struct Inform<'a> {
    pub request_id: i64,
    pub(crate) message: &'a [u8],
    pdu_tag: usize,
    error_status: Range<usize>,
    error_index: Range<usize>,
}

/// The OID that says which trap this is. Its text form is the dotted OID.
#[derive(Clone, Copy)]
pub struct TrapOid<'a> {
    base: Oid<'a>,
    /// The arcs that RFC 3584 adds to the base for an SNMPv1 trap.
    added: [Option<u32>; 2],
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Varbind<'a> {
    pub oid: Oid<'a>,
    pub value_type: Type,
    pub value: Value<'a>,
    /// The bytes of the value as sent, without its type and length. Empty when
    /// the value is withheld.
    pub content: &'a [u8],
}

/// The varbinds in order. At one that cannot be decoded, or at bytes that follow
/// the list inside the message, the iterator returns [`Undecoded`] and ends.
#[derive(Clone)]
pub struct Varbinds<'a> {
    list: Reader<'a>,
    /// The bytes between the end of the list and the end of the message. A valid
    /// message has none.
    bytes_after_list: usize,
    position: usize,
}

/// Where decoding the varbinds stopped before the end of the message.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Undecoded {
    /// The varbind that could not be decoded, counted from 1. For bytes that follow
    /// the list, the position after the last varbind.
    pub position: usize,
    /// The bytes of the message from there on.
    pub bytes_left: usize,
}

impl<'a> Trap<'a> {
    /// Reads the message and PDU headers. Bytes after the message are ignored,
    /// because some senders pad their datagrams.
    pub fn decode(datagram: &'a [u8]) -> Result<Self, Error> {
        let mut outer = Reader::new(datagram);
        let mut fields = Reader::new(outer.expect(ber::SEQUENCE)?);
        let message = &datagram[..datagram.len() - outer.bytes_left()];

        let version = match fields.integer()? {
            0 => Version::V1,
            1 => Version::V2c,
            _ => return Err(Error::UnsupportedVersion),
        };
        let _community = fields.expect(ber::OCTET_STRING)?;

        let pdu_tag = message.len() - fields.bytes_left();
        let pdu = fields.element()?;
        let mut body = Reader::new(pdu.content);
        let body_end = message.len() - fields.bytes_left();
        let pdu = match pdu.tag {
            TRAP_V1 => Pdu::TrapV1(TrapV1::decode(&mut body)?),
            TRAP_V2 | INFORM => {
                let request_id = body.integer()?;
                let error_status = integer_position(&mut body, body_end)?;
                let error_index = integer_position(&mut body, body_end)?;
                if pdu.tag == INFORM {
                    Pdu::Inform(Inform {
                        request_id,
                        message,
                        pdu_tag,
                        error_status,
                        error_index,
                    })
                } else {
                    Pdu::TrapV2
                }
            }
            _ => return Err(Error::NotATrap),
        };

        let list = Reader::new(body.expect(ber::SEQUENCE)?);
        Ok(Self {
            version,
            pdu,
            varbinds: Varbinds {
                list,
                bytes_after_list: body.bytes_left() + fields.bytes_left(),
                position: 0,
            },
        })
    }

    /// Which trap this is. An SNMPv1 trap is mapped by RFC 3584 section 3.1.
    /// `None` when the sender did not say, or sent a code that has no mapping.
    pub fn oid(&self) -> Option<TrapOid<'a>> {
        match &self.pdu {
            Pdu::TrapV1(header) => header.oid(),
            Pdu::TrapV2 | Pdu::Inform(_) => match self.value_of(Oid::SNMP_TRAP_OID)? {
                Value::ObjectIdentifier(base) => Some(TrapOid {
                    base,
                    added: [None, None],
                }),
                _ => None,
            },
        }
    }

    /// The sender's uptime in hundredths of a second.
    pub fn uptime(&self) -> Option<u32> {
        match &self.pdu {
            Pdu::TrapV1(header) => Some(header.uptime),
            Pdu::TrapV2 | Pdu::Inform(_) => match self.value_of(Oid::SYS_UP_TIME)? {
                Value::TimeTicks(ticks) => Some(ticks),
                _ => None,
            },
        }
    }

    fn value_of(&self, oid: Oid<'_>) -> Option<Value<'a>> {
        self.varbinds
            .clone()
            .flatten()
            .find(|varbind| varbind.oid == oid)
            .map(|varbind| varbind.value)
    }
}

/// Reads an integer and gives the position of its content in the message, where
/// the PDU ends at `end`.
fn integer_position(body: &mut Reader<'_>, end: usize) -> Result<Range<usize>, Error> {
    let content = body.expect(ber::INTEGER)?;
    ber::integer(content)?;
    let content_end = end - body.bytes_left();
    Ok(content_end - content.len()..content_end)
}

impl<'a> TrapV1<'a> {
    fn decode(body: &mut Reader<'a>) -> Result<Self, Error> {
        Ok(Self {
            enterprise: Oid::parse(body.expect(ber::OBJECT_IDENTIFIER)?)?,
            agent_address: value::ip_address(body.expect(Type::IpAddress as u8)?)?,
            generic_trap: body.integer()?,
            specific_trap: body.integer()?,
            uptime: value::unsigned32(body.expect(Type::TimeTicks as u8)?)?,
        })
    }

    fn oid(&self) -> Option<TrapOid<'a>> {
        match self.generic_trap {
            generic @ 0..ENTERPRISE_SPECIFIC => Some(TrapOid {
                base: Oid::SNMP_TRAPS,
                added: [u32::try_from(generic + 1).ok(), None],
            }),
            ENTERPRISE_SPECIFIC => Some(TrapOid {
                base: self.enterprise,
                added: [Some(0), Some(u32::try_from(self.specific_trap).ok()?)],
            }),
            _ => None,
        }
    }
}

impl Inform<'_> {
    /// The response of RFC 3416 section 4.2.7: the request with another PDU type
    /// and without an error. It is as long as the request, and it holds the
    /// community and the varbinds.
    pub(crate) fn response(&self) -> Vec<u8> {
        let mut response = self.message.to_vec();
        response[self.pdu_tag] = RESPONSE;
        response[self.error_status.clone()].fill(0);
        response[self.error_index.clone()].fill(0);
        response
    }
}

impl<'a> TrapOid<'a> {
    pub fn arcs(self) -> impl Iterator<Item = u32> + 'a {
        self.base.arcs().chain(self.added.into_iter().flatten())
    }
}

impl fmt::Display for TrapOid<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        oid::write_dotted(f, self.arcs())
    }
}

impl<'a> Varbinds<'a> {
    fn varbind(&mut self) -> Result<Varbind<'a>, Error> {
        let mut pair = Reader::new(self.list.expect(ber::SEQUENCE)?);
        let oid = Oid::parse(pair.expect(ber::OBJECT_IDENTIFIER)?)?;
        let element = pair.element()?;
        if pair.bytes_left() != 0 {
            return Err(Error::Length);
        }
        let value_type = Type::from_tag(element.tag)?;
        let value = Value::parse(value_type, element.content)?;
        let (value, content) = if oid.starts_with(Oid::SNMP_TRAP_COMMUNITY) {
            (Value::Withheld, &[][..])
        } else {
            (value, element.content)
        };
        Ok(Varbind {
            oid,
            value_type,
            value,
            content,
        })
    }
}

impl<'a> Iterator for Varbinds<'a> {
    type Item = Result<Varbind<'a>, Undecoded>;

    fn next(&mut self) -> Option<Self::Item> {
        let bytes_left = self.list.bytes_left() + self.bytes_after_list;
        if bytes_left == 0 {
            return None;
        }
        self.position += 1;
        Some(self.varbind().map_err(|_| {
            self.list = Reader::new(&[]);
            self.bytes_after_list = 0;
            Undecoded {
                position: self.position,
                bytes_left,
            }
        }))
    }
}
