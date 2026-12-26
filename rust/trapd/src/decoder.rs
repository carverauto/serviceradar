//! Decodes SNMPv1 and SNMPv2c trap datagrams.
//!
//! The decoder performs no I/O, allocates nothing and borrows every value from
//! the datagram. Its errors never contain bytes of the datagram.

use std::fmt;
use std::net::Ipv4Addr;

mod ber;
mod oid;
mod value;

pub use ber::Error;
use ber::Reader;
pub use oid::Oid;
pub use value::Value;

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
    Inform,
}

/// The header fields that only an SNMPv1 trap has.
pub struct TrapV1<'a> {
    pub enterprise: Oid<'a>,
    pub agent_address: Ipv4Addr,
    pub generic_trap: i64,
    pub specific_trap: i64,
    pub uptime: u32,
}

/// The OID that says which trap this is. Its text form is the dotted OID.
#[derive(Clone, Copy, Debug)]
pub enum TrapOid<'a> {
    /// The value of the `snmpTrapOID.0` varbind.
    Notification(Oid<'a>),
    /// One of the generic SNMPv1 traps, by its arc below `snmpTraps`.
    Generic(i64),
    /// A vendor's SNMPv1 trap.
    Enterprise {
        enterprise: Oid<'a>,
        specific_trap: i64,
    },
}

#[derive(Clone, Copy)]
pub struct Varbind<'a> {
    pub oid: Oid<'a>,
    pub value: Value<'a>,
}

/// The varbinds in order. After one that cannot be decoded, the iterator
/// returns [`Undecoded`] and ends.
#[derive(Clone)]
pub struct Varbinds<'a> {
    list: Reader<'a>,
    position: usize,
}

/// Where decoding a varbind list stopped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Undecoded {
    /// The varbind that could not be decoded, counted from 1.
    pub position: usize,
    /// The bytes of the varbind list from the start of that varbind.
    pub bytes_left: usize,
}

impl<'a> Trap<'a> {
    /// Reads the message and PDU headers. Bytes after the varbind list are
    /// ignored, because some senders pad their datagrams.
    pub fn decode(datagram: &'a [u8]) -> Result<Self, Error> {
        let mut message = Reader::new(Reader::new(datagram).expect(ber::SEQUENCE)?);
        let version = match message.integer()? {
            0 => Version::V1,
            1 => Version::V2c,
            _ => return Err(Error::UnsupportedVersion),
        };
        // The community is a device credential, so it is checked and not kept.
        message.expect(ber::OCTET_STRING)?;

        let pdu = message.element()?;
        let mut body = Reader::new(pdu.content);
        let pdu = match (version, pdu.tag) {
            (Version::V1, TRAP_V1) => Pdu::TrapV1(TrapV1::decode(&mut body)?),
            (Version::V2c, TRAP_V2 | INFORM) => {
                let _request_id = body.integer()?;
                let _error_status = body.integer()?;
                let _error_index = body.integer()?;
                if pdu.tag == INFORM {
                    Pdu::Inform
                } else {
                    Pdu::TrapV2
                }
            }
            _ => return Err(Error::NotATrap),
        };

        Ok(Self {
            version,
            pdu,
            varbinds: Varbinds::new(body.expect(ber::SEQUENCE)?),
        })
    }

    /// Which trap this is. An SNMPv1 trap is mapped by RFC 3584 section 3.1.
    /// `None` when the sender did not say, or sent a code that has no mapping.
    pub fn oid(&self) -> Option<TrapOid<'a>> {
        match &self.pdu {
            Pdu::TrapV1(header) => header.oid(),
            Pdu::TrapV2 | Pdu::Inform => match self.value_of(Oid::SNMP_TRAP_OID)? {
                Value::ObjectIdentifier(oid) => Some(TrapOid::Notification(oid)),
                _ => None,
            },
        }
    }

    /// The sender's uptime in hundredths of a second.
    pub fn uptime(&self) -> Option<u32> {
        match &self.pdu {
            Pdu::TrapV1(header) => Some(header.uptime),
            Pdu::TrapV2 | Pdu::Inform => match self.value_of(Oid::SYS_UP_TIME)? {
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

impl<'a> TrapV1<'a> {
    fn decode(body: &mut Reader<'a>) -> Result<Self, Error> {
        Ok(Self {
            enterprise: Oid::parse(body.expect(ber::OBJECT_IDENTIFIER)?)?,
            agent_address: value::ip_address(body.expect(value::IP_ADDRESS)?)?,
            generic_trap: body.integer()?,
            specific_trap: body.integer()?,
            uptime: value::unsigned32(body.expect(value::TIME_TICKS)?)?,
        })
    }

    fn oid(&self) -> Option<TrapOid<'a>> {
        match self.generic_trap {
            generic @ 0..ENTERPRISE_SPECIFIC => Some(TrapOid::Generic(generic + 1)),
            ENTERPRISE_SPECIFIC if self.specific_trap >= 0 => Some(TrapOid::Enterprise {
                enterprise: self.enterprise,
                specific_trap: self.specific_trap,
            }),
            _ => None,
        }
    }
}

impl fmt::Display for TrapOid<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Notification(oid) => oid.fmt(f),
            Self::Generic(arc) => write!(f, "{}.{arc}", Oid::SNMP_TRAPS),
            Self::Enterprise {
                enterprise,
                specific_trap,
            } => write!(f, "{enterprise}.0.{specific_trap}"),
        }
    }
}

impl<'a> Varbinds<'a> {
    fn new(list: &'a [u8]) -> Self {
        Self {
            list: Reader::new(list),
            position: 0,
        }
    }

    fn varbind(&mut self) -> Result<Varbind<'a>, Error> {
        let mut pair = Reader::new(self.list.expect(ber::SEQUENCE)?);
        let oid = Oid::parse(pair.expect(ber::OBJECT_IDENTIFIER)?)?;
        let element = pair.element()?;
        if pair.bytes_left() != 0 {
            return Err(Error::Length);
        }
        Ok(Varbind {
            oid,
            value: Value::parse(element)?,
        })
    }
}

impl<'a> Iterator for Varbinds<'a> {
    type Item = Result<Varbind<'a>, Undecoded>;

    fn next(&mut self) -> Option<Self::Item> {
        let bytes_left = self.list.bytes_left();
        if bytes_left == 0 {
            return None;
        }
        self.position += 1;
        Some(self.varbind().map_err(|_| {
            self.list = Reader::new(&[]);
            Undecoded {
                position: self.position,
                bytes_left,
            }
        }))
    }
}

#[cfg(test)]
mod props;
#[cfg(test)]
mod tests;
#[cfg(test)]
pub mod wire;
