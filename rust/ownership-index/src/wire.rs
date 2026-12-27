// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Compact binary framing (`SRO1`) for batched ownership lease events.
//!
//! Each batch deduplicates owner records in a batch-local dictionary, replacing
//! repeated JSON objects with owner indices. Owner strings have a u16 length
//! prefix. The key family and remote flag determine the event layout.

use crate::types::{
    AddrKey, EndpointKey, ExactPeerKey, KeyFamily, LeaseOp, OwnedExecOwnership, OwnedOwner,
    OwnerExecOwnership, OwnerInput, RelaxedPeerKey, RemoteEndpoint,
};

pub const MAGIC: &[u8; 4] = b"SRO1";
pub const HEADER_LEN: usize = 17;
pub const MAX_CMDLINE_BYTES: usize = 256;

pub const BATCH_FLAG_SNAPSHOT_COMPLETE: u8 = 1 << 0;
pub const EVENT_FLAG_CLOSED: u8 = 1 << 0;
pub const EVENT_FLAG_CONNECTED: u8 = 1 << 1;
pub const EVENT_FLAG_HAS_REMOTE: u8 = 1 << 2;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WireError {
    Truncated,
    TrailingBytes,
    BadMagic,
    InvalidOp(u8),
    InvalidFamily(u8),
    InvalidOwnerIndex { index: u16, count: u16 },
    CmdlineTooLong(usize),
    TooManyOwners(usize),
    TooManyEvents(usize),
    StringTooLong(usize),
    OpFamilyMismatch { op: u8, family: u8 },
    CloseWithoutClosedFlag,
    UnspecifiedExecState,
}

impl std::fmt::Display for WireError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Truncated => write!(f, "truncated SRO1 batch"),
            Self::TrailingBytes => write!(f, "trailing bytes after SRO1 batch"),
            Self::BadMagic => write!(f, "invalid SRO1 magic"),
            Self::InvalidOp(op) => write!(f, "invalid lease op {op}"),
            Self::InvalidFamily(fam) => write!(f, "invalid key family {fam}"),
            Self::InvalidOwnerIndex { index, count } => {
                write!(f, "owner index {index} out of range for count {count}")
            }
            Self::CmdlineTooLong(len) => write!(f, "cmdline length {len} exceeds 256 bytes"),
            Self::TooManyOwners(n) => write!(f, "too many owners in batch: {n}"),
            Self::TooManyEvents(n) => write!(f, "too many events in batch: {n}"),
            Self::StringTooLong(n) => write!(f, "string length {n} exceeds u16"),
            Self::OpFamilyMismatch { op, family } => {
                write!(f, "lease op {op} is not valid for key family {family}")
            }
            Self::CloseWithoutClosedFlag => write!(f, "close event requires the closed flag"),
            Self::UnspecifiedExecState => {
                write!(f, "executable ownership requires a non-zero state")
            }
        }
    }
}

impl std::error::Error for WireError {}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BatchHeader {
    pub batch_seq: u64,
    pub flags: u8,
    pub owner_count: u16,
    pub event_count: u16,
}

impl BatchHeader {
    #[inline]
    pub fn snapshot_complete(&self) -> bool {
        (self.flags & BATCH_FLAG_SNAPSHOT_COMPLETE) != 0
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum EventKey {
    Endpoint(EndpointKey),
    ExactPeer(ExactPeerKey),
    RelaxedPeer(RelaxedPeerKey),
    Address(AddrKey),
}

impl EventKey {
    pub fn family(&self) -> KeyFamily {
        match self {
            Self::Endpoint(_) => KeyFamily::Endpoint,
            Self::ExactPeer(_) => KeyFamily::ExactPeer,
            Self::RelaxedPeer(_) => KeyFamily::RelaxedPeer,
            Self::Address(_) => KeyFamily::Address,
        }
    }
}

/// Decoded or encodable ownership event referencing a batch-local owner index.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WireEvent {
    pub op: LeaseOp,
    pub closed: bool,
    pub connected: bool,
    pub key: EventKey,
    pub owner_idx: u16,
    pub lease_id: u64,
    pub first_seen: i64,
    pub last_seen: i64,
    pub ttl_seconds: u32,
    pub remote: Option<RemoteEndpoint>,
}

impl WireEvent {
    /// Check that the operation, key family and closed flag agree.
    ///
    /// Socket lifecycle ops (`Open`, `Renew`, `Close`) require a socket key,
    /// address ops (`AddrOpen`, `AddrClose`) require an address key, `Snapshot`
    /// reports either kind, and `Close` must carry the closed flag.
    pub fn validate(&self) -> Result<(), WireError> {
        let address = matches!(self.key, EventKey::Address(_));
        let family_ok = match self.op {
            LeaseOp::Open | LeaseOp::Renew | LeaseOp::Close => !address,
            LeaseOp::AddrOpen | LeaseOp::AddrClose => address,
            LeaseOp::Snapshot => true,
        };
        if !family_ok {
            return Err(WireError::OpFamilyMismatch {
                op: self.op as u8,
                family: self.key.family() as u8,
            });
        }
        if self.op == LeaseOp::Close && !self.closed {
            return Err(WireError::CloseWithoutClosedFlag);
        }
        Ok(())
    }
}

/// Zero-copy binary reader over an `SRO1` slice.
pub struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    pub fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    #[inline]
    pub fn remaining(&self) -> usize {
        self.buf.len() - self.pos
    }

    #[inline]
    fn take(&mut self, len: usize) -> Result<&'a [u8], WireError> {
        let end = self.pos.checked_add(len).ok_or(WireError::Truncated)?;
        if end > self.buf.len() {
            return Err(WireError::Truncated);
        }
        let slice = &self.buf[self.pos..end];
        self.pos = end;
        Ok(slice)
    }

    #[inline]
    fn read_u8(&mut self) -> Result<u8, WireError> {
        Ok(self.take(1)?[0])
    }

    #[inline]
    fn read_u16(&mut self) -> Result<u16, WireError> {
        let bytes = self.take(2)?;
        Ok(u16::from_le_bytes([bytes[0], bytes[1]]))
    }

    #[inline]
    fn read_u32(&mut self) -> Result<u32, WireError> {
        let bytes = self.take(4)?;
        Ok(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    #[inline]
    fn read_u64(&mut self) -> Result<u64, WireError> {
        let bytes = self.take(8)?;
        Ok(u64::from_le_bytes(bytes.try_into().unwrap()))
    }

    #[inline]
    fn read_i64(&mut self) -> Result<i64, WireError> {
        let bytes = self.take(8)?;
        Ok(i64::from_le_bytes(bytes.try_into().unwrap()))
    }

    #[inline]
    fn read_ip(&mut self) -> Result<[u8; 16], WireError> {
        let bytes = self.take(16)?;
        Ok(bytes.try_into().unwrap())
    }

    #[inline]
    fn read_bytes(&mut self) -> Result<&'a [u8], WireError> {
        let len = self.read_u16()? as usize;
        self.take(len)
    }

    pub fn read_header(&mut self) -> Result<BatchHeader, WireError> {
        let magic = self.take(4)?;
        if magic != MAGIC {
            return Err(WireError::BadMagic);
        }
        let batch_seq = self.read_u64()?;
        let flags = self.read_u8()?;
        let owner_count = self.read_u16()?;
        let event_count = self.read_u16()?;
        Ok(BatchHeader {
            batch_seq,
            flags,
            owner_count,
            event_count,
        })
    }

    pub fn read_owner(&mut self) -> Result<OwnerInput<'a>, WireError> {
        let agent_id = self.read_bytes()?;
        let pid = self.read_u64()?;
        let uid = self.read_u32()?;
        let comm = self.read_bytes()?;
        let cmdline = self.read_bytes()?;
        if cmdline.len() > MAX_CMDLINE_BYTES {
            return Err(WireError::CmdlineTooLong(cmdline.len()));
        }
        let container_id = self.read_bytes()?;
        let workload_identity = self.read_bytes()?;
        let exec_state = self.read_u8()?;
        let exec_ownership = if exec_state == 0 {
            None
        } else {
            let package_name = self.read_bytes()?;
            let installed_version = self.read_bytes()?;
            let executable_path = self.read_bytes()?;
            Some(OwnerExecOwnership {
                state: exec_state,
                package_name,
                installed_version,
                executable_path,
            })
        };
        Ok(OwnerInput {
            agent_id,
            pid,
            uid,
            comm,
            cmdline,
            container_id,
            workload_identity,
            exec_ownership,
        })
    }

    pub fn read_event(&mut self, owner_count: u16) -> Result<WireEvent, WireError> {
        let raw_op = self.read_u8()?;
        let op = LeaseOp::from_u8(raw_op).ok_or(WireError::InvalidOp(raw_op))?;
        let flags = self.read_u8()?;
        let raw_fam = self.read_u8()?;
        let fam = KeyFamily::from_u8(raw_fam).ok_or(WireError::InvalidFamily(raw_fam))?;

        let key = match fam {
            KeyFamily::Endpoint => {
                let partition = self.read_u32()?;
                let proto = self.read_u8()?;
                let ip = self.read_ip()?;
                let port = self.read_u16()?;
                EventKey::Endpoint(EndpointKey::new(partition, proto, ip, port))
            }
            KeyFamily::ExactPeer => {
                let partition = self.read_u32()?;
                let proto = self.read_u8()?;
                let ip = self.read_ip()?;
                let port = self.read_u16()?;
                let remote_ip = self.read_ip()?;
                let remote_port = self.read_u16()?;
                EventKey::ExactPeer(ExactPeerKey::new(
                    partition,
                    proto,
                    ip,
                    port,
                    remote_ip,
                    remote_port,
                ))
            }
            KeyFamily::RelaxedPeer => {
                let partition = self.read_u32()?;
                let proto = self.read_u8()?;
                let ip = self.read_ip()?;
                let remote_ip = self.read_ip()?;
                let remote_port = self.read_u16()?;
                EventKey::RelaxedPeer(RelaxedPeerKey::new(
                    partition,
                    proto,
                    ip,
                    remote_ip,
                    remote_port,
                ))
            }
            KeyFamily::Address => {
                let partition = self.read_u32()?;
                let ip = self.read_ip()?;
                EventKey::Address(AddrKey::new(partition, ip))
            }
        };

        let owner_idx = self.read_u16()?;
        if owner_idx >= owner_count {
            return Err(WireError::InvalidOwnerIndex {
                index: owner_idx,
                count: owner_count,
            });
        }

        let lease_id = self.read_u64()?;
        let first_seen = self.read_i64()?;
        let last_seen = self.read_i64()?;
        let ttl_seconds = self.read_u32()?;
        let remote = if (flags & EVENT_FLAG_HAS_REMOTE) != 0 {
            let ip = self.read_ip()?;
            let port = self.read_u16()?;
            Some(RemoteEndpoint { ip, port })
        } else {
            None
        };

        let event = WireEvent {
            op,
            closed: (flags & EVENT_FLAG_CLOSED) != 0,
            connected: (flags & EVENT_FLAG_CONNECTED) != 0,
            key,
            owner_idx,
            lease_id,
            first_seen,
            last_seen,
            ttl_seconds,
            remote,
        };
        event.validate()?;
        Ok(event)
    }
}

pub fn decode_header(buf: &[u8]) -> Result<BatchHeader, WireError> {
    Reader::new(buf).read_header()
}

/// Validate a complete `SRO1` frame without applying it, returning the header
/// and the minimum/maximum event `last_seen` (both `0` for an empty batch).
pub fn validate_batch(buf: &[u8]) -> Result<(BatchHeader, i64, i64), WireError> {
    let mut reader = Reader::new(buf);
    let header = reader.read_header()?;
    for _ in 0..header.owner_count {
        reader.read_owner()?;
    }
    let mut min_seen = i64::MAX;
    let mut max_seen = i64::MIN;
    for _ in 0..header.event_count {
        let ev = reader.read_event(header.owner_count)?;
        min_seen = min_seen.min(ev.last_seen);
        max_seen = max_seen.max(ev.last_seen);
    }
    if reader.remaining() != 0 {
        return Err(WireError::TrailingBytes);
    }
    if header.event_count == 0 {
        min_seen = 0;
        max_seen = 0;
    }
    Ok((header, min_seen, max_seen))
}

/// Exact length of the canonical owner encoding written by `write_owner_canonical`.
pub(crate) fn canonical_owner_len(owner: &OwnerInput<'_>) -> usize {
    let field = |bytes: &[u8]| 2 + bytes.len();
    field(owner.agent_id)
        + 8
        + 4
        + field(owner.comm)
        + field(owner.cmdline)
        + field(owner.container_id)
        + field(owner.workload_identity)
        + 1
        + owner.exec_ownership.map_or(0, |exec| {
            field(exec.package_name) + field(exec.installed_version) + field(exec.executable_path)
        })
}

/// Encode a canonical owner record into `out` (reused for interning and lookup materialization).
pub(crate) fn write_owner_canonical(
    out: &mut Vec<u8>,
    owner: &OwnerInput<'_>,
) -> Result<(), WireError> {
    if owner.cmdline.len() > MAX_CMDLINE_BYTES {
        return Err(WireError::CmdlineTooLong(owner.cmdline.len()));
    }
    if owner.exec_ownership.is_some_and(|exec| exec.state == 0) {
        return Err(WireError::UnspecifiedExecState);
    }
    write_bytes(out, owner.agent_id)?;
    out.extend_from_slice(&owner.pid.to_le_bytes());
    out.extend_from_slice(&owner.uid.to_le_bytes());
    write_bytes(out, owner.comm)?;
    write_bytes(out, owner.cmdline)?;
    write_bytes(out, owner.container_id)?;
    write_bytes(out, owner.workload_identity)?;
    match owner.exec_ownership {
        None => out.push(0),
        Some(exec) => {
            out.push(exec.state);
            write_bytes(out, exec.package_name)?;
            write_bytes(out, exec.installed_version)?;
            write_bytes(out, exec.executable_path)?;
        }
    }
    Ok(())
}

pub(crate) fn decode_owner_canonical(bytes: &[u8]) -> Result<OwnedOwner, WireError> {
    let mut reader = Reader::new(bytes);
    let o = reader.read_owner()?;
    if reader.remaining() != 0 {
        return Err(WireError::TrailingBytes);
    }
    Ok(OwnedOwner {
        agent_id: o.agent_id.to_vec(),
        pid: o.pid,
        uid: o.uid,
        comm: o.comm.to_vec(),
        cmdline: o.cmdline.to_vec(),
        container_id: o.container_id.to_vec(),
        workload_identity: o.workload_identity.to_vec(),
        exec_ownership: o.exec_ownership.map(|e| OwnedExecOwnership {
            state: e.state,
            package_name: e.package_name.to_vec(),
            installed_version: e.installed_version.to_vec(),
            executable_path: e.executable_path.to_vec(),
        }),
    })
}

fn write_bytes(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), WireError> {
    let len = u16::try_from(bytes.len()).map_err(|_| WireError::StringTooLong(bytes.len()))?;
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(bytes);
    Ok(())
}

/// Encode an `SRO1` batch into `out` (appends after clearing `out`).
pub fn encode_batch(
    out: &mut Vec<u8>,
    batch_seq: u64,
    snapshot_complete: bool,
    owners: &[OwnerInput<'_>],
    events: &[WireEvent],
) -> Result<(), WireError> {
    let owner_count =
        u16::try_from(owners.len()).map_err(|_| WireError::TooManyOwners(owners.len()))?;
    let event_count =
        u16::try_from(events.len()).map_err(|_| WireError::TooManyEvents(events.len()))?;
    out.clear();
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&batch_seq.to_le_bytes());
    out.push(if snapshot_complete {
        BATCH_FLAG_SNAPSHOT_COMPLETE
    } else {
        0
    });
    out.extend_from_slice(&owner_count.to_le_bytes());
    out.extend_from_slice(&event_count.to_le_bytes());

    for owner in owners {
        write_owner_canonical(out, owner)?;
    }

    for ev in events {
        if ev.owner_idx >= owner_count {
            return Err(WireError::InvalidOwnerIndex {
                index: ev.owner_idx,
                count: owner_count,
            });
        }
        ev.validate()?;
        out.push(ev.op as u8);
        let mut flags = 0u8;
        if ev.closed {
            flags |= EVENT_FLAG_CLOSED;
        }
        if ev.connected {
            flags |= EVENT_FLAG_CONNECTED;
        }
        if ev.remote.is_some() {
            flags |= EVENT_FLAG_HAS_REMOTE;
        }
        out.push(flags);

        match ev.key {
            EventKey::Endpoint(k) => {
                out.push(KeyFamily::Endpoint as u8);
                out.extend_from_slice(&k.partition.to_le_bytes());
                out.push(k.proto);
                out.extend_from_slice(&k.ip);
                out.extend_from_slice(&k.port.to_le_bytes());
            }
            EventKey::ExactPeer(k) => {
                out.push(KeyFamily::ExactPeer as u8);
                out.extend_from_slice(&k.partition.to_le_bytes());
                out.push(k.proto);
                out.extend_from_slice(&k.ip);
                out.extend_from_slice(&k.port.to_le_bytes());
                out.extend_from_slice(&k.remote_ip);
                out.extend_from_slice(&k.remote_port.to_le_bytes());
            }
            EventKey::RelaxedPeer(k) => {
                out.push(KeyFamily::RelaxedPeer as u8);
                out.extend_from_slice(&k.partition.to_le_bytes());
                out.push(k.proto);
                out.extend_from_slice(&k.ip);
                out.extend_from_slice(&k.remote_ip);
                out.extend_from_slice(&k.remote_port.to_le_bytes());
            }
            EventKey::Address(k) => {
                out.push(KeyFamily::Address as u8);
                out.extend_from_slice(&k.partition.to_le_bytes());
                out.extend_from_slice(&k.ip);
            }
        }
        out.extend_from_slice(&ev.owner_idx.to_le_bytes());
        out.extend_from_slice(&ev.lease_id.to_le_bytes());
        out.extend_from_slice(&ev.first_seen.to_le_bytes());
        out.extend_from_slice(&ev.last_seen.to_le_bytes());
        out.extend_from_slice(&ev.ttl_seconds.to_le_bytes());
        if let Some(remote) = ev.remote {
            out.extend_from_slice(&remote.ip);
            out.extend_from_slice(&remote.port.to_le_bytes());
        }
    }
    Ok(())
}
