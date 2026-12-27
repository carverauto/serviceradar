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

//! Version-3 canonical semantic-envelope digest for `EdgeRecordV1`.
//!
//! Byte-for-byte peer of `go/pkg/edge/edgerecord/semantic.go` and
//! `ServiceRadar.Edge.SemanticDigest.compute/1` in Elixir. Streams directly
//! into a SHA-256 hasher using length-prefixed framing and explicit presence
//! markers with no protobuf re-encoding at any depth.

use sha2::{Digest, Sha256};

use crate::transforms::ids::encode_hex_lower;
use crate::transforms::logs::wire::{WIRE_LEN_DELIM, WIRE_VARINT, WireReader};

use super::envelope::{DecodeResult, wire_err};
use super::semantic_digest_claims::{
    frame_collection_claims, frame_delivery_claims, frame_exec_grant_claims,
    frame_production_claims, frame_source_claims,
};

const SEMANTIC_DIGEST_VERSION: u64 = 3;

pub(super) struct DigestWriter(Sha256);

impl DigestWriter {
    fn new() -> Self {
        Self(Sha256::new())
    }

    #[inline]
    pub(super) fn u64(&mut self, v: u64) {
        self.0.update(v.to_be_bytes());
    }

    #[inline]
    pub(super) fn i64(&mut self, v: i64) {
        self.0.update((v as u64).to_be_bytes());
    }

    #[inline]
    pub(super) fn bytes(&mut self, b: &[u8]) {
        self.u64(b.len() as u64);
        self.0.update(b);
    }

    #[inline]
    pub(super) fn present(&mut self, p: bool) {
        self.0.update([u8::from(p)]);
    }

    #[inline]
    fn opt_u64(&mut self, v: Option<u64>) {
        self.present(v.is_some());
        self.u64(v.unwrap_or(0));
    }

    fn finish(self) -> [u8; 32] {
        self.0.finalize().into()
    }
}

/// Computes the 32-byte version-3 semantic-envelope SHA-256 from serialized
/// `EdgeRecordV1` wire bytes.
pub(super) fn compute_semantic_envelope_sha256(record_bytes: &[u8]) -> DecodeResult<[u8; 32]> {
    let mut event_id: &[u8] = &[];
    let mut payload_family = 0u64;
    let mut compression = 0u64;
    let mut encoded_size = 0u64;
    let mut uncompressed_size = 0u64;
    let mut payload_sha256: &[u8] = &[];
    let mut output_contract: Option<&[u8]> = None;
    let mut producer_context: Option<&[u8]> = None;
    let mut route_profile = 0u64;
    let mut traffic_class = 0u64;
    let mut network_scope_id: &[u8] = &[];
    let mut production_capability: Option<&[u8]> = None;
    let mut source_authorization: Option<&[u8]> = None;
    let mut projected_row_count = 0u64;
    let mut projected_write_bytes = 0u64;
    let mut cost_model_version = 0u64;

    let mut r = WireReader::new(record_bytes);
    while let Some((field, wt)) = r.next_tag().map_err(wire_err)? {
        match (field, wt) {
            (1, WIRE_LEN_DELIM) => event_id = r.read_len_delimited().map_err(wire_err)?,
            (2, WIRE_VARINT) => payload_family = r.read_varint().map_err(wire_err)?,
            (3, WIRE_VARINT) => compression = r.read_varint().map_err(wire_err)?,
            (4, WIRE_VARINT) => encoded_size = r.read_varint().map_err(wire_err)?,
            (5, WIRE_VARINT) => uncompressed_size = r.read_varint().map_err(wire_err)?,
            (6, WIRE_LEN_DELIM) => payload_sha256 = r.read_len_delimited().map_err(wire_err)?,
            (7, WIRE_LEN_DELIM) => {
                output_contract = Some(r.read_len_delimited().map_err(wire_err)?)
            }
            (8, WIRE_LEN_DELIM) => {
                producer_context = Some(r.read_len_delimited().map_err(wire_err)?)
            }
            (9, WIRE_VARINT) => route_profile = r.read_varint().map_err(wire_err)?,
            (10, WIRE_VARINT) => traffic_class = r.read_varint().map_err(wire_err)?,
            (11, WIRE_LEN_DELIM) => network_scope_id = r.read_len_delimited().map_err(wire_err)?,
            (12, WIRE_LEN_DELIM) => {
                production_capability = Some(r.read_len_delimited().map_err(wire_err)?)
            }
            (13, WIRE_LEN_DELIM) => {
                source_authorization = Some(r.read_len_delimited().map_err(wire_err)?)
            }
            (14, WIRE_VARINT) => projected_row_count = r.read_varint().map_err(wire_err)?,
            (15, WIRE_VARINT) => projected_write_bytes = r.read_varint().map_err(wire_err)?,
            (16, WIRE_VARINT) => cost_model_version = r.read_varint().map_err(wire_err)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }

    let mut d = DigestWriter::new();
    d.u64(SEMANTIC_DIGEST_VERSION);
    d.bytes(event_id);
    d.u64(payload_family);
    d.u64(compression);
    d.u64(encoded_size);
    d.u64(uncompressed_size);
    d.bytes(payload_sha256);
    frame_output_contract(&mut d, output_contract)?;
    frame_producer_context(&mut d, producer_context)?;
    d.u64(route_profile);
    d.u64(traffic_class);
    d.bytes(network_scope_id);
    frame_capability(&mut d, production_capability)?;
    frame_source_auth(&mut d, source_authorization)?;
    d.u64(projected_row_count);
    d.u64(projected_write_bytes);
    d.u64(cost_model_version);
    Ok(d.finish())
}

pub(super) fn digest_hex(digest: &[u8; 32]) -> [u8; 64] {
    let mut out = [0u8; 64];
    encode_hex_lower(digest, &mut out);
    out
}

fn frame_output_contract(d: &mut DigestWriter, raw: Option<&[u8]>) -> DecodeResult<()> {
    let Some(bytes) = raw else {
        d.present(false);
        return Ok(());
    };
    let (mut contract_id, mut contract_version, mut bundle_sha) = (&[][..], 0u64, &[][..]);
    let (mut registry_epoch, mut snapshot_sha, mut grant_sha) = (0u64, &[][..], &[][..]);
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_LEN_DELIM) => contract_id = r.read_len_delimited().map_err(wire_err)?,
            (2, WIRE_VARINT) => contract_version = r.read_varint().map_err(wire_err)?,
            (3, WIRE_LEN_DELIM) => bundle_sha = r.read_len_delimited().map_err(wire_err)?,
            (4, WIRE_VARINT) => registry_epoch = r.read_varint().map_err(wire_err)?,
            (5, WIRE_LEN_DELIM) => snapshot_sha = r.read_len_delimited().map_err(wire_err)?,
            (6, WIRE_LEN_DELIM) => grant_sha = r.read_len_delimited().map_err(wire_err)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    d.present(true);
    d.bytes(contract_id);
    d.u64(contract_version);
    d.bytes(bundle_sha);
    d.u64(registry_epoch);
    d.bytes(snapshot_sha);
    d.bytes(grant_sha);
    Ok(())
}

fn frame_producer_context(d: &mut DigestWriter, raw: Option<&[u8]>) -> DecodeResult<()> {
    let Some(bytes) = raw else {
        d.present(false);
        return Ok(());
    };
    let mut origin_kind = 0u64;
    let mut origin_principal: &[u8] = &[];
    let mut producer_instance: &[u8] = &[];
    let mut producer_assignment: &[u8] = &[];
    let mut run_id: &[u8] = &[];
    let mut run_shard = 0u64;
    let mut authority_epoch = None;
    let mut scope_id: &[u8] = &[];
    let mut scope_sha: &[u8] = &[];
    let mut package_id: &[u8] = &[];
    let mut package_sha: &[u8] = &[];

    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_VARINT) => origin_kind = r.read_varint().map_err(wire_err)?,
            (2, WIRE_LEN_DELIM) => origin_principal = r.read_len_delimited().map_err(wire_err)?,
            (3, WIRE_LEN_DELIM) => producer_instance = r.read_len_delimited().map_err(wire_err)?,
            (4, WIRE_LEN_DELIM) => {
                producer_assignment = r.read_len_delimited().map_err(wire_err)?
            }
            (5, WIRE_LEN_DELIM) => run_id = r.read_len_delimited().map_err(wire_err)?,
            (6, WIRE_VARINT) => run_shard = r.read_varint().map_err(wire_err)?,
            (7, WIRE_VARINT) => authority_epoch = Some(r.read_varint().map_err(wire_err)?),
            (8, WIRE_LEN_DELIM) => scope_id = r.read_len_delimited().map_err(wire_err)?,
            (9, WIRE_LEN_DELIM) => scope_sha = r.read_len_delimited().map_err(wire_err)?,
            (10, WIRE_LEN_DELIM) => package_id = r.read_len_delimited().map_err(wire_err)?,
            (11, WIRE_LEN_DELIM) => package_sha = r.read_len_delimited().map_err(wire_err)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    d.present(true);
    d.u64(origin_kind);
    d.bytes(origin_principal);
    d.bytes(producer_instance);
    d.bytes(producer_assignment);
    d.bytes(run_id);
    d.u64(run_shard);
    d.opt_u64(authority_epoch);
    d.bytes(scope_id);
    d.bytes(scope_sha);
    d.bytes(package_id);
    d.bytes(package_sha);
    Ok(())
}

fn frame_source_auth(d: &mut DigestWriter, raw: Option<&[u8]>) -> DecodeResult<()> {
    let Some(bytes) = raw else {
        d.present(false);
        return Ok(());
    };
    let (mut kind, mut cap, mut ctx_id, mut scope_id, mut scope_sha) =
        (0u64, None, &[][..], &[][..], &[][..]);
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_VARINT) => kind = r.read_varint().map_err(wire_err)?,
            (2, WIRE_LEN_DELIM) => cap = Some(r.read_len_delimited().map_err(wire_err)?),
            (3, WIRE_LEN_DELIM) => ctx_id = r.read_len_delimited().map_err(wire_err)?,
            (4, WIRE_LEN_DELIM) => scope_id = r.read_len_delimited().map_err(wire_err)?,
            (5, WIRE_LEN_DELIM) => scope_sha = r.read_len_delimited().map_err(wire_err)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    d.present(true);
    d.u64(kind);
    frame_capability(d, cap)?;
    d.bytes(ctx_id);
    d.bytes(scope_id);
    d.bytes(scope_sha);
    Ok(())
}

fn frame_capability(d: &mut DigestWriter, raw: Option<&[u8]>) -> DecodeResult<()> {
    let Some(bytes) = raw else {
        d.present(false);
        return Ok(());
    };
    let mut cap_ver = 0u64;
    let (mut issuer_id, mut key_id, mut alg, mut sig) = (&[][..], &[][..], &[][..], &[][..]);
    let (mut nbf, mut exp) = (0i64, 0i64);
    let mut claim: Option<(u64, &[u8])> = None;

    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_VARINT) => cap_ver = r.read_varint().map_err(wire_err)?,
            (2, WIRE_LEN_DELIM) => issuer_id = r.read_len_delimited().map_err(wire_err)?,
            (3, WIRE_LEN_DELIM) => key_id = r.read_len_delimited().map_err(wire_err)?,
            (4, WIRE_LEN_DELIM) => alg = r.read_len_delimited().map_err(wire_err)?,
            (5, WIRE_VARINT) => nbf = r.read_varint().map_err(wire_err)? as i64,
            (6, WIRE_VARINT) => exp = r.read_varint().map_err(wire_err)? as i64,
            (7 | 8 | 9 | 11 | 12, WIRE_LEN_DELIM) => {
                claim = Some((u64::from(f), r.read_len_delimited().map_err(wire_err)?));
            }
            (10, WIRE_LEN_DELIM) => sig = r.read_len_delimited().map_err(wire_err)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    d.present(true);
    d.u64(cap_ver);
    d.bytes(issuer_id);
    d.bytes(key_id);
    d.bytes(alg);
    d.i64(nbf);
    d.i64(exp);
    match claim {
        Some((7, c)) => {
            d.u64(7);
            frame_production_claims(d, c)?;
        }
        Some((8, c)) => {
            d.u64(8);
            frame_source_claims(d, c)?;
        }
        Some((9, c)) => {
            d.u64(9);
            frame_delivery_claims(d, c)?;
        }
        Some((11, c)) => {
            d.u64(11);
            frame_collection_claims(d, c)?;
        }
        Some((12, c)) => {
            d.u64(12);
            frame_exec_grant_claims(d, c)?;
        }
        _ => d.u64(0),
    }
    d.bytes(sig);
    Ok(())
}
