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

//! Data capabilities for co-located add-ons: the media digest feed (agent to
//! add-on), the record relay (add-on to agent to core) and record returns
//! (consumer to core to agent to add-on). These mirror `go/pkg/addon/records.go`.

use std::pin::Pin;

use tokio_stream::Stream;

use crate::pb;

/// Capability advertised by add-ons that consume sr-au-v1 digests of relayed
/// camera media (`AddonService.StreamMediaDigests`). The feed carries digests
/// only, never media bytes, and reports dropped entries as `GAP` entries. See
/// `MEDIA_DIGEST_ENTRY_KIND_GAP` in `addon.proto` for the count semantics.
pub const CAPABILITY_MEDIA_DIGEST_FEED_V1: &str = "media-digest-feed:v1";

/// Capability advertised by add-ons that relay opaque records from a durable
/// spool (`AddonService.RelayRecords`). Core publishes each payload unmodified
/// to `addons.records.<addon_id>.v1`.
pub const CAPABILITY_RECORD_RELAY_V1: &str = "record-relay:v1";

/// Capability advertised by add-ons that accept returns published by a
/// downstream consumer on `addons.returns.<addon_id>.v1`
/// (`AddonService.StreamRecordReturns`).
pub const CAPABILITY_RECORD_RETURN_V1: &str = "record-return:v1";

/// Largest record payload the relay carries.
pub const MAX_ADDON_RECORD_PAYLOAD_BYTES: usize = 256 * 1024;

/// Largest return payload core delivers.
pub const MAX_RECORD_RETURN_PAYLOAD_BYTES: usize = 64 * 1024;

/// Length of an sr-au-v1 digest (SHA-256).
pub const MEDIA_DIGEST_BYTES: usize = 32;

/// Inbound digest frames (agent -> add-on) passed to
/// [`Addon::stream_media_digests`](crate::Addon::stream_media_digests).
pub type MediaDigestStream =
    Pin<Box<dyn Stream<Item = Result<pb::MediaDigestFrame, tonic::Status>> + Send + 'static>>;

/// Outbound cumulative ack watermarks (add-on -> agent) for the digest feed.
pub type MediaDigestAckStream =
    Pin<Box<dyn Stream<Item = Result<pb::MediaDigestAck, tonic::Status>> + Send + 'static>>;

/// Outbound record frames (add-on -> agent) returned by
/// [`Addon::relay_records`](crate::Addon::relay_records).
pub type RecordRelayStream =
    Pin<Box<dyn Stream<Item = Result<pb::AddonRecordFrame, tonic::Status>> + Send + 'static>>;

/// Inbound cumulative ack watermarks (agent -> add-on) for the record relay.
pub type RecordRelayAckStream =
    Pin<Box<dyn Stream<Item = Result<pb::RecordRelayAck, tonic::Status>> + Send + 'static>>;

/// Inbound return frames (agent -> add-on) passed to
/// [`Addon::stream_record_returns`](crate::Addon::stream_record_returns).
pub type RecordReturnStream =
    Pin<Box<dyn Stream<Item = Result<pb::RecordReturnFrame, tonic::Status>> + Send + 'static>>;

/// Outbound acks (add-on -> agent), one per accepted `return_id`.
pub type RecordReturnAckStream =
    Pin<Box<dyn Stream<Item = Result<pb::RecordReturnAck, tonic::Status>> + Send + 'static>>;

/// Checks a record frame against the `record-relay:v1` contract: a non-zero
/// `seq` and a non-empty payload of at most [`MAX_ADDON_RECORD_PAYLOAD_BYTES`].
/// The server adapter applies it to every frame before it reaches the agent.
#[allow(clippy::result_large_err)]
pub(crate) fn validate_record_frame(frame: &pb::AddonRecordFrame) -> Result<(), tonic::Status> {
    if frame.seq == 0 {
        return Err(tonic::Status::invalid_argument(
            "record frame seq must be greater than zero",
        ));
    }
    if frame.payload.is_empty() {
        return Err(tonic::Status::invalid_argument(
            "record frame payload is empty",
        ));
    }
    if frame.payload.len() > MAX_ADDON_RECORD_PAYLOAD_BYTES {
        return Err(tonic::Status::invalid_argument(format!(
            "record frame payload {} bytes exceeds {MAX_ADDON_RECORD_PAYLOAD_BYTES}",
            frame.payload.len()
        )));
    }
    Ok(())
}
