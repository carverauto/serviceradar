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

//! Scan full replacement snapshots in place. The state queue owns one copy
//! of the original frame, regardless of the number of rows or annotations.
use crate::arena::{ScratchArena, TableRowSink};
use crate::transforms::logs::wire::{
    WIRE_LEN_DELIM as LEN, WIRE_VARINT as INT, WireError, WireReader,
};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};
use serviceradar_telemetry_proto::{StateFamily, state_input};
use std::fmt::Write as _;

const NODES: &str = "serviceradar.k8s_nodes.v1";
const ENDPOINTS: &str = "serviceradar.k8s_public_endpoints.v1";
const INVALID: WireError = WireError::new("invalid inventory snapshot");

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Kind {
    Nodes,
    Endpoints,
}

#[derive(Debug)]
pub(super) struct Snapshot<'a> {
    pub cluster: &'a str,
    pub generated_us: i64,
    pub count: u32,
}

pub(super) fn scan(input: &[u8], kind: Kind) -> Result<Snapshot<'_>, WireError> {
    let mut r = WireReader::new(input);
    let mut schema = None;
    let mut cluster = None;
    let mut time = None;
    let mut declared_count = None;
    let mut count = 0u32;
    while let Some((tag, ty)) = r.next_tag()? {
        match (kind, tag, ty) {
            (_, 1, LEN) if schema.is_none() => schema = Some(r.read_str()?),
            (Kind::Nodes, 2, LEN) | (Kind::Endpoints, 3, LEN) if cluster.is_none() => {
                cluster = Some(r.read_str()?)
            }
            (Kind::Nodes, 3, LEN) | (Kind::Endpoints, 4, LEN) if time.is_none() => {
                time = Some(r.read_str()?)
            }
            (Kind::Nodes, 4, LEN) | (Kind::Endpoints, 6, LEN) => {
                r.read_len_delimited()?;
                count = count.checked_add(1).ok_or(INVALID)?;
            }
            (Kind::Nodes, 5, INT) | (Kind::Endpoints, 8, INT) if declared_count.is_none() => {
                declared_count = Some(u32::try_from(r.read_varint()?).map_err(|_| INVALID)?);
            }
            (Kind::Endpoints, 7, LEN) => flat(r.read_len_delimited()?, Child::Hint)?,
            // Direct snapshots carry no agent identity. An agent uses the
            // grant-bound edge record path instead.
            (Kind::Endpoints, 5, LEN) => {
                r.read_str()?;
            }
            _ => return Err(INVALID),
        }
    }
    let expected = match kind {
        Kind::Nodes => NODES,
        Kind::Endpoints => ENDPOINTS,
    };
    if schema != Some(expected) || declared_count != Some(count) {
        return Err(INVALID);
    }
    let cluster = cluster.filter(|s| !s.trim().is_empty()).ok_or(INVALID)?;
    let dt = chrono::DateTime::parse_from_rfc3339(time.ok_or(INVALID)?).map_err(|_| INVALID)?;
    let generated_us = dt.timestamp_micros();
    generated_us.checked_mul(1_000).ok_or(INVALID)?;

    // Protobuf does not require the cluster field to precede the rows.
    // Visit the rows after resolving the header, without buffering references.
    let mut r = WireReader::new(input);
    let row = if kind == Kind::Nodes { 4 } else { 6 };
    while let Some((tag, ty)) = r.next_tag()? {
        if tag == row {
            validate_row(r.read_len_delimited()?, kind, cluster)?;
        } else {
            r.skip(ty)?;
        }
    }
    Ok(Snapshot {
        cluster,
        generated_us,
        count,
    })
}

fn validate_row(bytes: &[u8], kind: Kind, cluster: &str) -> Result<(), WireError> {
    let mut r = WireReader::new(bytes);
    let mut name = false;
    let mut port = false;
    let mut ip = false;
    let mut hostname = false;
    while let Some((tag, ty)) = r.next_tag()? {
        match (kind, tag, ty) {
            (_, 1, LEN) => {
                if r.read_str()? != cluster {
                    return Err(INVALID);
                }
            }
            (Kind::Nodes, 2, LEN) => name = !r.read_str()?.trim().is_empty(),
            (Kind::Nodes, 5 | 8, INT) => {
                if r.read_varint()? > 1 {
                    return Err(INVALID);
                }
            }
            (Kind::Nodes, 3 | 4 | 6 | 7 | 9..=13, LEN) => {
                r.read_str()?;
            }
            (Kind::Endpoints, 2, LEN) => ip = !r.read_str()?.trim().is_empty(),
            (Kind::Endpoints, 3, LEN) => hostname = !r.read_str()?.trim().is_empty(),
            (Kind::Endpoints, 4, INT) => port = (1..=65535).contains(&r.read_varint()?),
            (Kind::Endpoints, 18, LEN) => flat(r.read_len_delimited()?, Child::Backend)?,
            (Kind::Endpoints, 19, LEN) => flat(r.read_len_delimited()?, Child::Target)?,
            (Kind::Endpoints, 22, LEN) => flat(r.read_len_delimited()?, Child::Annotation)?,
            (Kind::Endpoints, 20, INT) => {
                r.read_varint()?;
            }
            (Kind::Endpoints, 5..=17 | 21 | 23, LEN) => {
                r.read_str()?;
            }
            _ => return Err(INVALID),
        }
    }
    match kind {
        Kind::Nodes if name => Ok(()),
        Kind::Endpoints if port && (ip || hostname) => Ok(()),
        _ => Err(INVALID),
    }
}

#[derive(Clone, Copy)]
enum Child {
    Annotation,
    Backend,
    Target,
    Hint,
}

fn flat(bytes: &[u8], child: Child) -> Result<(), WireError> {
    let mut r = WireReader::new(bytes);
    while let Some((tag, ty)) = r.next_tag()? {
        match (child, tag, ty) {
            (Child::Annotation, 1 | 2, LEN)
            | (Child::Backend, 1..=4, LEN)
            | (Child::Target, 1 | 3..=6, LEN)
            | (Child::Hint, 1 | 2 | 4 | 5 | 7..=15, LEN) => {
                r.read_str()?;
            }
            (Child::Backend, 5 | 6, INT)
            | (Child::Target, 2 | 7, INT)
            | (Child::Hint, 3 | 6, INT) => {
                r.read_varint()?;
            }
            _ => return Err(INVALID),
        }
    }
    Ok(())
}

pub fn transform_k8s_nodes(
    msg: &MessageView<'_>,
    _ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    _sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    Ok(dispatch(msg, Kind::Nodes, outputs))
}

pub fn transform_k8s_public_endpoints(
    msg: &MessageView<'_>,
    _ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    _sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    Ok(dispatch(msg, Kind::Endpoints, outputs))
}

pub(super) fn dispatch(
    msg: &MessageView<'_>,
    kind: Kind,
    outputs: &mut TransformOutputs,
) -> TransformOutcome {
    let Snapshot {
        cluster,
        generated_us,
        count,
    } = match scan(msg.payload, kind) {
        Ok(value) => value,
        Err(e) => {
            return TransformOutcome::DeadLetter {
                reason: "invalid_k8s_snapshot".into(),
                detail: e.msg().to_owned(),
            };
        }
    };
    let direct = msg.ingest_identity.is_empty()
        && msg.ingest_agent_id.is_empty()
        && msg.ingest_partition.is_empty();
    if !direct
        && (kind != Kind::Endpoints
            || msg.ingest_agent_id.trim().is_empty()
            || msg.ingest_partition.trim().is_empty()
            || msg.ingest_identity.strip_prefix("agent:") != Some(msg.ingest_agent_id))
    {
        return TransformOutcome::DeadLetter {
            reason: "invalid_k8s_provenance".into(),
            detail: "expected a direct snapshot or complete endpoint agent headers".into(),
        };
    }
    let (pool, family, slug, empty): (_, _, _, fn() -> state_input::Payload) = match kind {
        Kind::Nodes => (
            &mut outputs.inventory.nodes,
            StateFamily::K8sNodeSnapshot,
            "nodes",
            || state_input::Payload::K8sNodeSnapshotInput(Default::default()),
        ),
        Kind::Endpoints => (
            &mut outputs.inventory.endpoints,
            StateFamily::K8sPublicEndpoints,
            "ep",
            || state_input::Payload::K8sPublicEndpointsInput(Default::default()),
        ),
    };
    let mut input = TransformOutputs::state_envelope(pool, msg, cluster, family, empty);
    write!(input.idempotency_key, "k8s:{slug}:{cluster}:{generated_us}").unwrap();
    let snapshot_at_ns = generated_us * 1000;
    match input.payload.as_mut() {
        Some(state_input::Payload::K8sNodeSnapshotInput(s)) => {
            cluster.clone_into(&mut s.cluster_id);
            s.snapshot_at_ns = snapshot_at_ns;
            s.node_count = count;
            msg.payload.clone_into(&mut s.snapshot_proto);
        }
        Some(state_input::Payload::K8sPublicEndpointsInput(s)) => {
            cluster.clone_into(&mut s.cluster_id);
            let source = if direct {
                "direct"
            } else {
                msg.ingest_identity
            };
            source.clone_into(&mut s.source);
            msg.ingest_partition.clone_into(&mut s.ingest_partition);
            s.snapshot_at_ns = snapshot_at_ns;
            s.endpoint_count = count;
            msg.payload.clone_into(&mut s.snapshot_proto);
        }
        _ => unreachable!("inventory pool payload"),
    }
    outputs.state_inputs.push(input);
    TransformOutcome::Stored
}
