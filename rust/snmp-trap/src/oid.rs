//! Object identifiers, kept in their BER form.

use crate::ber::Error;
use std::fmt;

/// Most arcs in one OID (RFC 3416 section 4.1).
const MAX_ARCS: usize = 128;

/// The first number of the encoding holds two arcs, the first of which adds at
/// most 80 to it.
const MAX_FIRST_NUMBER: u64 = u32::MAX as u64 + 80;

/// A checked object identifier: at most 128 arcs of 32 bits. Each OID has one
/// form here, so comparing the bytes compares the OIDs.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Oid<'a>(&'a [u8]);

impl<'a> Oid<'a> {
    /// `1.3.6.1.2.1.1.3.0`
    pub(crate) const SYS_UP_TIME: Oid<'static> = Oid(&[0x2b, 6, 1, 2, 1, 1, 3, 0]);
    /// `1.3.6.1.6.3.1.1.4.1.0`
    pub(crate) const SNMP_TRAP_OID: Oid<'static> = Oid(&[0x2b, 6, 1, 6, 3, 1, 1, 4, 1, 0]);
    /// `1.3.6.1.6.3.1.1.5`, the parent of the generic traps.
    pub(crate) const SNMP_TRAPS: Oid<'static> = Oid(&[0x2b, 6, 1, 6, 3, 1, 1, 5]);
    /// `1.3.6.1.6.3.18.1.4`, without its instance.
    pub(crate) const SNMP_TRAP_COMMUNITY: Oid<'static> = Oid(&[0x2b, 6, 1, 6, 3, 18, 1, 4]);

    pub(crate) fn parse(content: &'a [u8]) -> Result<Self, Error> {
        // Some agents send no content at all for the OID 0.0.
        if content.is_empty() {
            return Ok(Self(&[0]));
        }
        let mut arcs = 1;
        let mut limit = MAX_FIRST_NUMBER;
        let mut number = 0_u64;
        let mut inside_number = false;
        for &octet in content {
            // A leading 0x80 would only pad the number with zeros.
            if !inside_number && octet == 0x80 {
                return Err(Error::ObjectIdentifier);
            }
            number = number << 7 | u64::from(octet & 0x7f);
            if number > limit {
                return Err(Error::ObjectIdentifier);
            }
            inside_number = octet & 0x80 != 0;
            if !inside_number {
                arcs += 1;
                limit = u64::from(u32::MAX);
                number = 0;
            }
        }
        if inside_number || arcs > MAX_ARCS {
            return Err(Error::ObjectIdentifier);
        }
        Ok(Self(content))
    }

    pub fn arcs(self) -> impl Iterator<Item = u32> + 'a {
        let mut numbers = self
            .0
            .split_inclusive(|octet| octet & 0x80 == 0)
            .map(|octets| {
                octets.iter().fold(0_u64, |number, &octet| {
                    number << 7 | u64::from(octet & 0x7f)
                })
            });
        let first = numbers.next().unwrap_or_default();
        // The first arc is 0, 1 or 2, and only below 2 can it be told from the second.
        let root = (first / 40).min(2);
        [root, first - root * 40]
            .into_iter()
            .chain(numbers)
            // `parse` accepts no arc over 32 bits.
            .map(|arc| arc as u32)
    }

    pub(crate) fn starts_with(self, prefix: Oid<'_>) -> bool {
        self.0.starts_with(prefix.0)
    }
}

/// The dotted form.
impl fmt::Display for Oid<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write_dotted(f, self.arcs())
    }
}

impl fmt::Debug for Oid<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

pub(crate) fn write_dotted(
    f: &mut fmt::Formatter<'_>,
    arcs: impl Iterator<Item = u32>,
) -> fmt::Result {
    for (position, arc) in arcs.enumerate() {
        if position > 0 {
            f.write_str(".")?;
        }
        write!(f, "{arc}")?;
    }
    Ok(())
}
