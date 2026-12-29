// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-allocation monotonic ingress message ID generator.

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Generates 32-byte lowercase hexadecimal IDs composed of a one-time 64-bit
/// random prefix and a monotonic 64-bit counter.
#[derive(Clone, Debug)]
pub struct IngressIdGenerator {
    prefix: [u8; 16],
    counter: u64,
}

impl IngressIdGenerator {
    /// Seeds a generator with 8 random bytes once from the OS CSPRNG.
    pub fn new() -> Self {
        Self::from_seed(rand::random::<[u8; 8]>())
    }

    /// Creates a deterministic generator from an explicit 8-byte prefix seed.
    pub fn from_seed(seed: [u8; 8]) -> Self {
        let mut prefix = [0u8; 16];
        write_hex_u64(u64::from_be_bytes(seed), &mut prefix);
        Self { prefix, counter: 0 }
    }

    /// Writes the next 32-byte lowercase hex ID into `out` and returns it as `&str`.
    ///
    /// Performs zero syscalls, zero locks, and zero heap allocations.
    pub fn next_into<'a>(&mut self, out: &'a mut [u8; 32]) -> &'a str {
        let seq = self.counter;
        self.counter = self.counter.wrapping_add(1);
        out[..16].copy_from_slice(&self.prefix);
        let suffix: &mut [u8; 16] = (&mut out[16..]).try_into().expect("16-byte suffix");
        write_hex_u64(seq, suffix);
        // Every byte written is an ASCII lowercase hex digit.
        std::str::from_utf8(out).expect("hex digits are valid UTF-8")
    }
}

impl Default for IngressIdGenerator {
    fn default() -> Self {
        Self::new()
    }
}

#[inline]
fn write_hex_u64(value: u64, out: &mut [u8; 16]) {
    let bytes = value.to_be_bytes();
    let mut i = 0;
    while i < 8 {
        let b = bytes[i];
        out[i * 2] = HEX_LOWER[(b >> 4) as usize];
        out[i * 2 + 1] = HEX_LOWER[(b & 0x0f) as usize];
        i += 1;
    }
}

#[cfg(test)]
mod tests {
    use super::IngressIdGenerator;

    #[test]
    fn from_seed_formats_expected_prefix_and_monotonic_counter() {
        let mut id_gen =
            IngressIdGenerator::from_seed([0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef]);
        let mut buf = [0u8; 32];
        assert_eq!(
            id_gen.next_into(&mut buf),
            "0123456789abcdef0000000000000000"
        );
        assert_eq!(
            id_gen.next_into(&mut buf),
            "0123456789abcdef0000000000000001"
        );
        assert_eq!(
            id_gen.next_into(&mut buf),
            "0123456789abcdef0000000000000002"
        );
    }

    #[test]
    fn default_seeds_distinct_prefixes() {
        let mut a = IngressIdGenerator::default();
        let mut b = IngressIdGenerator::default();
        let mut ba = [0u8; 32];
        let mut bb = [0u8; 32];
        assert_ne!(a.next_into(&mut ba), b.next_into(&mut bb));
    }
}
