//! Object identifiers, kept in their BER form.

use super::Error;
use std::fmt;

/// A checked object identifier. Each OID has exactly one accepted encoding, so
/// comparing the bytes compares the OIDs.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Oid<'a>(&'a [u8]);

impl<'a> Oid<'a> {
    /// `1.3.6.1.2.1.1.3.0`
    pub const SYS_UP_TIME: Oid<'static> = Oid(&[0x2b, 6, 1, 2, 1, 1, 3, 0]);
    /// `1.3.6.1.6.3.1.1.4.1.0`
    pub const SNMP_TRAP_OID: Oid<'static> = Oid(&[0x2b, 6, 1, 6, 3, 1, 1, 4, 1, 0]);
    /// `1.3.6.1.6.3.1.1.5`, the parent of the generic traps.
    pub const SNMP_TRAPS: Oid<'static> = Oid(&[0x2b, 6, 1, 6, 3, 1, 1, 5]);
    /// `1.3.6.1.6.3.18.1.4`, without its instance.
    pub const SNMP_TRAP_COMMUNITY: Oid<'static> = Oid(&[0x2b, 6, 1, 6, 3, 18, 1, 4]);

    pub(super) fn parse(content: &'a [u8]) -> Result<Self, Error> {
        let mut arc = 0_u64;
        let mut inside_arc = false;
        for &octet in content {
            // A leading 0x80 would only pad the arc with zeros.
            if (!inside_arc && octet == 0x80) || arc > u64::MAX >> 7 {
                return Err(Error::ObjectIdentifier);
            }
            arc = arc << 7 | u64::from(octet & 0x7f);
            inside_arc = octet & 0x80 != 0;
            if !inside_arc {
                arc = 0;
            }
        }
        if inside_arc {
            return Err(Error::ObjectIdentifier);
        }
        Ok(Self(content))
    }

    pub fn starts_with(self, prefix: Oid<'_>) -> bool {
        self.0.starts_with(prefix.0)
    }

    #[cfg(test)]
    pub fn as_bytes(self) -> &'a [u8] {
        self.0
    }
}

impl fmt::Display for Oid<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        // Some agents send no content at all for the OID 0.0.
        if self.0.is_empty() {
            return f.write_str("0.0");
        }
        let mut first = true;
        for octets in self.0.split_inclusive(|octet| octet & 0x80 == 0) {
            let arc = octets
                .iter()
                .fold(0_u64, |arc, &octet| arc << 7 | u64::from(octet & 0x7f));
            if first {
                // The first two arcs share one number. The first is 0, 1 or 2.
                let root = (arc / 40).min(2);
                write!(f, "{root}.{}", arc - root * 40)?;
                first = false;
            } else {
                write!(f, ".{arc}")?;
            }
        }
        Ok(())
    }
}

impl fmt::Debug for Oid<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}
