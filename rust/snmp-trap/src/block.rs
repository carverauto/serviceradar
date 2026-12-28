//! The fixed blocks that spread trap sources over subjects.

use std::fmt;
use std::net::IpAddr;

/// One of 128 blocks of 8 consecutive virtual partitions out of 1,024, the
/// layout that telemetry and alert subjects share
/// (`scale-alert-evaluation-pipeline`). Its text form is its subject token,
/// such as `b017`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Block(u8);

const VIRTUAL_PARTITIONS: u64 = 1024;
const PARTITIONS_PER_BLOCK: u64 = 8;

impl Block {
    pub const COUNT: usize = (VIRTUAL_PARTITIONS / PARTITIONS_PER_BLOCK) as usize;

    /// The block of a source address: FNV-1a (64 bits) over the address octets,
    /// modulo the virtual partitions. An IPv4 address that arrives on an IPv6
    /// socket has the block of the IPv4 address.
    ///
    /// Traps from one source stay in order only while its block stays the same,
    /// so this function never changes.
    pub fn of(source: IpAddr) -> Self {
        let hash = match source.to_canonical() {
            IpAddr::V4(address) => fnv1a(&address.octets()),
            IpAddr::V6(address) => fnv1a(&address.octets()),
        };
        Self((hash % VIRTUAL_PARTITIONS / PARTITIONS_PER_BLOCK) as u8)
    }

    /// Restore a block from a persisted spool directory.
    pub const fn from_index(index: u8) -> Option<Self> {
        if (index as usize) < Self::COUNT {
            Some(Self(index))
        } else {
            None
        }
    }

    pub const fn as_u8(self) -> u8 {
        self.0
    }

    pub(crate) fn index(self) -> usize {
        usize::from(self.0)
    }
}

fn fnv1a(octets: &[u8]) -> u64 {
    octets.iter().fold(0xcbf2_9ce4_8422_2325, |hash, &octet| {
        (hash ^ u64::from(octet)).wrapping_mul(0x0100_0000_01b3)
    })
}

impl fmt::Display for Block {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "b{:03}", self.0)
    }
}
