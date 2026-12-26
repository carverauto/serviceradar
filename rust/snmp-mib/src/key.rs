//! Encoded OIDs, the keys of the catalog.
//!
//! Every number is written in base 128, high group first, with the top bit set on all
//! but the last byte. This is the BER encoding without its special first byte, so an OID
//! of one number has a key too and a key is a prefix of the keys below it.

/// Most numbers in one OID (RFC 3416, section 4.1).
pub const MAX_OID_LEN: usize = 128;

pub(crate) const MAX_KEY_LEN: usize = MAX_OID_LEN * 5;

const HASH_START: u32 = 0x811c_9dc5;

/// FNV-1a. It is part of the file format.
fn hash_byte(hash: u32, byte: u8) -> u32 {
    (hash ^ u32::from(byte)).wrapping_mul(0x0100_0193)
}

/// The low bits of FNV-1a mix badly, and they select the slot.
fn finish(hash: u32) -> u32 {
    hash ^ (hash >> 15)
}

pub(crate) fn hash(key: &[u8]) -> u32 {
    finish(
        key.iter()
            .fold(HASH_START, |hash, byte| hash_byte(hash, *byte)),
    )
}

/// An encoded OID on the stack, with the hash of each of its prefixes.
pub(crate) struct Key {
    bytes: [u8; MAX_KEY_LEN],
    ends: [(u16, u32); MAX_OID_LEN],
    len: usize,
}

impl Key {
    /// Numbers after the first [`MAX_OID_LEN`] are left out.
    pub(crate) fn new(oid: &[u32]) -> Self {
        let mut key = Self {
            bytes: [0; MAX_KEY_LEN],
            ends: [(0, 0); MAX_OID_LEN],
            len: oid.len().min(MAX_OID_LEN),
        };
        let mut end = 0;
        let mut hash = HASH_START;
        for (number, slot) in oid.iter().zip(&mut key.ends) {
            let groups = (32 - number.leading_zeros()).div_ceil(7).max(1);
            for group in (0..groups).rev() {
                let more = if group == 0 { 0 } else { 0x80 };
                let byte = ((number >> (group * 7)) & 0x7f) as u8 | more;
                key.bytes[end] = byte;
                hash = hash_byte(hash, byte);
                end += 1;
            }
            *slot = (end as u16, finish(hash));
        }
        key
    }

    /// Key bytes and hash of the first `numbers` numbers. `numbers` is at least 1.
    pub(crate) fn prefix(&self, numbers: usize) -> (&[u8], u32) {
        let (end, hash) = self.ends[numbers - 1];
        (&self.bytes[..usize::from(end)], hash)
    }

    pub(crate) fn len(&self) -> usize {
        self.len
    }
}

/// The numbers of a valid key.
#[derive(Debug, Clone)]
pub(crate) struct Numbers<'a>(pub(crate) &'a [u8]);

impl Iterator for Numbers<'_> {
    type Item = u32;

    fn next(&mut self) -> Option<u32> {
        let mut number = 0;
        while let Some((byte, rest)) = self.0.split_first() {
            self.0 = rest;
            number = (number << 7) | u32::from(byte & 0x7f);
            if byte & 0x80 == 0 {
                return Some(number);
            }
        }
        None
    }
}

/// Whether `bytes` is a key that [`Key::new`] can produce for a whole OID.
pub(crate) fn is_valid(bytes: &[u8]) -> bool {
    let mut count = 0;
    let numbers = bytes.split_inclusive(|byte| byte & 0x80 == 0);
    for number in numbers {
        count += 1;
        let complete = number.last().is_some_and(|byte| byte & 0x80 == 0);
        let shortest = number[0] != 0x80;
        let fits = number.len() < 5 || (number.len() == 5 && number[0] <= 0x8f);
        if !(complete && shortest && fits) {
            return false;
        }
    }
    (1..=MAX_OID_LEN).contains(&count)
}
