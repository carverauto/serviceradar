// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Delivery slot from the `Sr-Edge-Transport-Provenance` header.
//!
//! The header is base64url (no padding) of a field-framed envelope (grammar 8
//! of `ServiceRadar.Edge.PublicationIdentity` / `publication_identity.go`):
//! `str(domain) u64(version) u64(kind) slot bytes(record_sha256) ...`, where
//! an edge slot is `bytes(network_scope_id) bytes(agent) bytes(spool_id) u64(sequence)`.
//! Strings and byte fields are a big-endian u64 length followed by the bytes.
//! Only the prefix through `record_sha256` is read; decoding uses a stack buffer.

const DOMAIN: &[u8] = b"serviceradar.edge.transport-provenance";
const VERSION: u64 = 1;
const SLOT_EDGE: u64 = 1;
const SLOT_SERVICE: u64 = 2;
const MAX_HEADER: usize = 512;
const MAX_DECODED: usize = MAX_HEADER / 4 * 3;

/// The edge delivery slot a record was published under.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct EdgeSlot {
    pub(super) network_scope_id: [u8; 16],
    pub(super) spool_id: [u8; 16],
    pub(super) sequence: u64,
    pub(super) delivery_mode: u64,
}

/// Decodes the edge slot and checks it names `expected_agent`.
pub(super) fn decode_edge_slot(
    header: &str,
    expected_agent: &str,
) -> Result<EdgeSlot, &'static str> {
    let mut buf = [0u8; MAX_DECODED];
    let raw = decode_b64url(header.as_bytes(), &mut buf)?;
    let mut r = Reader(raw);
    if r.bytes()? != DOMAIN {
        return Err("provenance domain");
    }
    if r.u64()? != VERSION {
        return Err("provenance version");
    }
    match r.u64()? {
        SLOT_EDGE => {}
        SLOT_SERVICE => return Err("service slots are not accepted on the edge-record route"),
        _ => return Err("provenance slot kind"),
    }
    let scope = r.bytes()?;
    let agent = r.bytes()?;
    let spool = r.bytes()?;
    let sequence = r.u64()?;
    let record_sha = r.bytes()?;
    let network_scope_id: [u8; 16] = scope.try_into().map_err(|_| "provenance network scope")?;
    let spool_id: [u8; 16] = spool.try_into().map_err(|_| "provenance spool_id length")?;
    if spool_id[6] >> 4 != 7 || spool_id[8] & 0xC0 != 0x80 {
        return Err("provenance spool_id is not a UUIDv7");
    }
    if sequence == 0 {
        return Err("provenance sequence");
    }
    if record_sha.len() != 32 {
        return Err("provenance record digest length");
    }
    if agent.is_empty() || agent != expected_agent.as_bytes() {
        return Err("provenance agent does not match the record");
    }
    Ok(EdgeSlot {
        network_scope_id,
        spool_id,
        sequence,
        delivery_mode: r.u64()?,
    })
}

struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn u64(&mut self) -> Result<u64, &'static str> {
        let (head, rest) = self
            .0
            .split_first_chunk::<8>()
            .ok_or("provenance truncated")?;
        self.0 = rest;
        Ok(u64::from_be_bytes(*head))
    }

    fn bytes(&mut self) -> Result<&'a [u8], &'static str> {
        let len = usize::try_from(self.u64()?).map_err(|_| "provenance length prefix")?;
        if len > self.0.len() {
            return Err("provenance length prefix");
        }
        let (field, rest) = self.0.split_at(len);
        self.0 = rest;
        Ok(field)
    }
}

fn b64_value(c: u8) -> Option<u8> {
    match c {
        b'A'..=b'Z' => Some(c - b'A'),
        b'a'..=b'z' => Some(c - b'a' + 26),
        b'0'..=b'9' => Some(c - b'0' + 52),
        b'-' => Some(62),
        b'_' => Some(63),
        _ => None,
    }
}

/// Strict unpadded base64url: rejects padding, foreign bytes, a dangling
/// single character, and non-zero trailing bits.
fn decode_b64url<'b>(input: &[u8], out: &'b mut [u8]) -> Result<&'b [u8], &'static str> {
    if input.is_empty() || input.len() > MAX_HEADER || input.len() % 4 == 1 {
        return Err("provenance encoding");
    }
    let mut acc = 0u32;
    let mut bits = 0u32;
    let mut n = 0usize;
    for &c in input {
        acc = (acc << 6) | u32::from(b64_value(c).ok_or("provenance encoding")?);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            *out.get_mut(n).ok_or("provenance too large")? = (acc >> bits) as u8;
            n += 1;
            acc &= (1 << bits) - 1;
        }
    }
    if acc != 0 {
        return Err("provenance non-canonical encoding");
    }
    Ok(&out[..n])
}

/// A UUIDv7 spool id for tests.
#[cfg(test)]
pub(super) const TEST_SPOOL_ID: [u8; 16] = [
    0x01, 0x93, 0x00, 0x00, 0x00, 0x00, 0x70, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
];

#[cfg(test)]
pub(super) fn encode_edge_provenance_for_test(
    scope: [u8; 16],
    agent: &str,
    spool: [u8; 16],
    sequence: u64,
) -> String {
    fn field(out: &mut Vec<u8>, b: &[u8]) {
        out.extend_from_slice(&(b.len() as u64).to_be_bytes());
        out.extend_from_slice(b);
    }
    let mut raw = Vec::new();
    field(&mut raw, DOMAIN);
    raw.extend_from_slice(&VERSION.to_be_bytes());
    raw.extend_from_slice(&SLOT_EDGE.to_be_bytes());
    field(&mut raw, &scope);
    field(&mut raw, agent.as_bytes());
    field(&mut raw, &spool);
    raw.extend_from_slice(&sequence.to_be_bytes());
    field(&mut raw, &[0xAB; 32]);
    raw.extend_from_slice(&1u64.to_be_bytes());
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut s = String::new();
    for chunk in raw.chunks(3) {
        let v = chunk
            .iter()
            .enumerate()
            .fold(0u32, |acc, (i, &b)| acc | (u32::from(b) << (16 - 8 * i)));
        for i in 0..=chunk.len() {
            s.push(char::from(ALPHABET[((v >> (18 - 6 * i)) & 63) as usize]));
        }
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    const SPOOL: [u8; 16] = TEST_SPOOL_ID;

    #[test]
    fn decodes_the_edge_slot() {
        let header = encode_edge_provenance_for_test([0x02; 16], "ag-1", SPOOL, 7);
        let slot = decode_edge_slot(&header, "ag-1").expect("valid header");
        assert_eq!(slot.spool_id, SPOOL);
        assert_eq!(slot.sequence, 7);
        assert_eq!(slot.network_scope_id, [0x02; 16]);
    }

    #[test]
    fn refuses_wrong_agent_bad_encoding_and_non_v7_spool() {
        let header = encode_edge_provenance_for_test([0x02; 16], "ag-1", SPOOL, 7);
        assert!(decode_edge_slot(&header, "ag-2").is_err());
        assert!(decode_edge_slot(&format!("{header}="), "ag-1").is_err());
        assert!(decode_edge_slot("", "ag-1").is_err());
        let mut v4 = SPOOL;
        v4[6] = 0x40;
        let bad = encode_edge_provenance_for_test([0x02; 16], "ag-1", v4, 7);
        assert!(decode_edge_slot(&bad, "ag-1").is_err());
        let zero = encode_edge_provenance_for_test([0x02; 16], "ag-1", SPOOL, 0);
        assert!(decode_edge_slot(&zero, "ag-1").is_err());
    }
}
