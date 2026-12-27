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

//! Field-by-field framers for the five `EdgeSignedCapabilityV1` `claims`
//! oneof variants, matching `go/pkg/edge/edgerecord/claims_framing.go` and
//! `ServiceRadar.Edge.ClaimsFraming`.

use crate::transforms::logs::wire::{WIRE_LEN_DELIM, WIRE_VARINT, WireReader};

use super::envelope::{DecodeResult, wire_err};
use super::semantic_digest::DigestWriter;

pub(super) fn frame_production_claims(d: &mut DigestWriter, bytes: &[u8]) -> DecodeResult<()> {
    let mut b = [&[][..]; 24];
    let mut u = [0u64; 24];
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f as usize, wt) {
            (n @ (1 | 3 | 5 | 6 | 10 | 11 | 12 | 15 | 16 | 17 | 18 | 19 | 23), WIRE_LEN_DELIM) => {
                b[n] = r.read_len_delimited().map_err(wire_err)?;
            }
            (n @ (2 | 4 | 7 | 8 | 9 | 13 | 14 | 20 | 21 | 22), WIRE_VARINT) => {
                u[n] = r.read_varint().map_err(wire_err)?;
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    d.bytes(b[1]);
    d.u64(u[2]);
    d.bytes(b[3]);
    d.u64(u[4]);
    d.bytes(b[5]);
    d.bytes(b[6]);
    d.u64(u[7]);
    d.u64(u[8]);
    d.u64(u[9]);
    d.bytes(b[10]);
    d.bytes(b[11]);
    d.bytes(b[12]);
    d.u64(u[13]);
    d.u64(u[14]);
    d.bytes(b[15]);
    d.bytes(b[16]);
    d.bytes(b[17]);
    d.bytes(b[18]);
    d.bytes(b[19]);
    d.u64(u[20]);
    d.u64(u[21]);
    d.u64(u[22]);
    d.bytes(b[23]);
    Ok(())
}

pub(super) fn frame_source_claims(d: &mut DigestWriter, bytes: &[u8]) -> DecodeResult<()> {
    let mut b = [&[][..]; 19];
    let mut u = [0u64; 19];
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f as usize, wt) {
            (n @ (2 | 3 | 4 | 5 | 8 | 9 | 10 | 11 | 16 | 17), WIRE_LEN_DELIM) => {
                b[n] = r.read_len_delimited().map_err(wire_err)?;
            }
            (n @ (1 | 6 | 7 | 12 | 13 | 14 | 15 | 18), WIRE_VARINT) => {
                u[n] = r.read_varint().map_err(wire_err)?;
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    d.u64(u[1]);
    d.bytes(b[2]);
    d.bytes(b[3]);
    d.bytes(b[4]);
    d.bytes(b[5]);
    d.u64(u[6]);
    d.u64(u[7]);
    d.bytes(b[8]);
    d.bytes(b[9]);
    d.bytes(b[10]);
    d.bytes(b[11]);
    d.u64(u[12]);
    d.u64(u[13]);
    d.u64(u[14]);
    d.u64(u[15]);
    d.bytes(b[16]);
    d.bytes(b[17]);
    d.u64(u[18]);
    Ok(())
}

pub(super) fn frame_delivery_claims(d: &mut DigestWriter, bytes: &[u8]) -> DecodeResult<()> {
    let (mut event_id, mut record_sha, mut spool_id, mut seq) = (&[][..], &[][..], &[][..], 0u64);
    let mut transition: Option<(u64, &[u8])> = None;
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_LEN_DELIM) => event_id = r.read_len_delimited().map_err(wire_err)?,
            (2, WIRE_LEN_DELIM) => record_sha = r.read_len_delimited().map_err(wire_err)?,
            (3, WIRE_LEN_DELIM) => spool_id = r.read_len_delimited().map_err(wire_err)?,
            (4, WIRE_VARINT) => seq = r.read_varint().map_err(wire_err)?,
            (5..=7, WIRE_LEN_DELIM) => {
                transition = Some((u64::from(f), r.read_len_delimited().map_err(wire_err)?));
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    d.bytes(event_id);
    d.bytes(record_sha);
    d.bytes(spool_id);
    d.u64(seq);
    match transition {
        Some((5, tb)) => {
            let (mut nbf, mut exp) = (0u64, 0u64);
            let mut tr = WireReader::new(tb);
            while let Some((tf, tw)) = tr.next_tag().map_err(wire_err)? {
                match (tf, tw) {
                    (1, WIRE_VARINT) => nbf = tr.read_varint().map_err(wire_err)?,
                    (2, WIRE_VARINT) => exp = tr.read_varint().map_err(wire_err)?,
                    _ => tr.skip(tw).map_err(wire_err)?,
                }
            }
            d.u64(5);
            d.u64(nbf);
            d.u64(exp);
        }
        Some((6, tb)) => {
            let (mut rec_id, mut prior_spool, mut prior_seq) = (&[][..], &[][..], 0u64);
            let mut tr = WireReader::new(tb);
            while let Some((tf, tw)) = tr.next_tag().map_err(wire_err)? {
                match (tf, tw) {
                    (1, WIRE_LEN_DELIM) => rec_id = tr.read_len_delimited().map_err(wire_err)?,
                    (2, WIRE_LEN_DELIM) => {
                        prior_spool = tr.read_len_delimited().map_err(wire_err)?
                    }
                    (3, WIRE_VARINT) => prior_seq = tr.read_varint().map_err(wire_err)?,
                    _ => tr.skip(tw).map_err(wire_err)?,
                }
            }
            d.u64(6);
            d.bytes(rec_id);
            d.bytes(prior_spool);
            d.u64(prior_seq);
        }
        Some((7, tb)) => {
            let (mut prod_at, mut epoch, mut pub_mode, mut reason) = (0u64, 0u64, 0u64, 0u64);
            let mut tr = WireReader::new(tb);
            while let Some((tf, tw)) = tr.next_tag().map_err(wire_err)? {
                match (tf, tw) {
                    (1, WIRE_VARINT) => prod_at = tr.read_varint().map_err(wire_err)?,
                    (2, WIRE_VARINT) => epoch = tr.read_varint().map_err(wire_err)?,
                    (3, WIRE_VARINT) => pub_mode = tr.read_varint().map_err(wire_err)?,
                    (4, WIRE_VARINT) => reason = tr.read_varint().map_err(wire_err)?,
                    _ => tr.skip(tw).map_err(wire_err)?,
                }
            }
            d.u64(7);
            d.u64(prod_at);
            d.u64(epoch);
            d.u64(pub_mode);
            d.u64(reason);
        }
        _ => d.u64(0),
    }
    Ok(())
}

pub(super) fn frame_collection_claims(d: &mut DigestWriter, bytes: &[u8]) -> DecodeResult<()> {
    let mut b = [&[][..]; 12];
    let mut u = [0u64; 12];
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f as usize, wt) {
            (n @ (2 | 3 | 4 | 5 | 8 | 10 | 11), WIRE_LEN_DELIM) => {
                b[n] = r.read_len_delimited().map_err(wire_err)?;
            }
            (n @ (1 | 6 | 7 | 9), WIRE_VARINT) => u[n] = r.read_varint().map_err(wire_err)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    d.u64(u[1]);
    d.bytes(b[2]);
    d.bytes(b[3]);
    d.bytes(b[4]);
    d.bytes(b[5]);
    d.u64(u[6]);
    d.u64(u[7]);
    d.bytes(b[8]);
    d.u64(u[9]);
    d.bytes(b[10]);
    d.bytes(b[11]);
    Ok(())
}

pub(super) fn frame_exec_grant_claims(d: &mut DigestWriter, bytes: &[u8]) -> DecodeResult<()> {
    let mut b = [&[][..]; 20];
    let mut u = [0u64; 20];
    let mut src_id: Option<&[u8]> = None;
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f as usize, wt) {
            (17, WIRE_LEN_DELIM) => src_id = Some(r.read_len_delimited().map_err(wire_err)?),
            (n @ (2..=6 | 9..=13 | 18 | 19), WIRE_LEN_DELIM) => {
                b[n] = r.read_len_delimited().map_err(wire_err)?;
            }
            (n @ (1 | 7 | 8 | 14 | 15 | 16), WIRE_VARINT) => {
                u[n] = r.read_varint().map_err(wire_err)?;
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    d.u64(u[1]);
    d.bytes(b[2]);
    d.bytes(b[3]);
    d.bytes(b[4]);
    d.bytes(b[5]);
    d.bytes(b[6]);
    d.u64(u[7]);
    d.u64(u[8]);
    d.bytes(b[9]);
    d.bytes(b[10]);
    d.bytes(b[11]);
    d.bytes(b[12]);
    d.bytes(b[13]);
    d.u64(u[14]);
    d.u64(u[15]);
    d.u64(u[16]);
    match src_id {
        None => d.present(false),
        Some(sb) => {
            let (mut kind, mut ctx_id, mut ss_id, mut ss_sha) = (0u64, &[][..], &[][..], &[][..]);
            let mut sr = WireReader::new(sb);
            while let Some((sf, sw)) = sr.next_tag().map_err(wire_err)? {
                match (sf, sw) {
                    (1, WIRE_VARINT) => kind = sr.read_varint().map_err(wire_err)?,
                    (2, WIRE_LEN_DELIM) => ctx_id = sr.read_len_delimited().map_err(wire_err)?,
                    (3, WIRE_LEN_DELIM) => ss_id = sr.read_len_delimited().map_err(wire_err)?,
                    (4, WIRE_LEN_DELIM) => ss_sha = sr.read_len_delimited().map_err(wire_err)?,
                    _ => sr.skip(sw).map_err(wire_err)?,
                }
            }
            d.present(true);
            d.u64(kind);
            d.bytes(ctx_id);
            d.bytes(ss_id);
            d.bytes(ss_sha);
        }
    }
    d.bytes(b[18]);
    d.bytes(b[19]);
    Ok(())
}
