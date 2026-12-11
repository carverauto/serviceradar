/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package addon

import (
	"context"
	"errors"
	"fmt"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

// Data capabilities for co-located add-ons: the media digest feed (agent to
// add-on), the record relay (add-on to agent to core) and record returns
// (consumer to core to agent to add-on). The agent never opens one of these
// streams for an add-on that does not advertise the matching capability.
const (
	// CapabilityMediaDigestFeedV1 marks add-ons that consume sr-au-v1 digests of
	// the camera media the agent relays, over AddonService.StreamMediaDigests.
	// The feed carries digests only, never media bytes, and is lossy by contract:
	// entries an add-on cannot keep up with are dropped and reported as GAP
	// entries.
	CapabilityMediaDigestFeedV1 = "media-digest-feed:v1"

	// CapabilityRecordRelayV1 marks add-ons that serve opaque records from a
	// durable spool over AddonService.RelayRecords. The agent appends them to its
	// edge spool and acks cumulatively; core publishes each payload unmodified to
	// addons.records.<addon_id>.v1.
	CapabilityRecordRelayV1 = "record-relay:v1"

	// CapabilityRecordReturnV1 marks add-ons that accept returns, the messages a
	// downstream consumer publishes on addons.returns.<addon_id>.v1 addressed to
	// one instance, over AddonService.StreamRecordReturns.
	CapabilityRecordReturnV1 = "record-return:v1"

	// MaxAddonRecordPayloadBytes is the largest record payload the relay
	// carries: the serviceradar.addon.record edge contract's limit.
	MaxAddonRecordPayloadBytes = edgerecord.MaxAddonRecordPayloadBytes

	// MaxRecordReturnPayloadBytes is the largest return payload core delivers.
	MaxRecordReturnPayloadBytes = 64 * 1024

	// MediaDigestBytes is the length of an sr-au-v1 digest (SHA-256).
	MediaDigestBytes = 32

	StreamNameMediaDigests     = "media_digests"
	StreamNameMediaDigestAcks  = "media_digest_ack"
	StreamNameRecordRelay      = "record_relay"
	StreamNameRecordReturns    = "record_returns"
	StreamNameRecordReturnAcks = "record_return_ack"
)

// errAddonRecordFrame reports a record relay frame that violates the contract.
var errAddonRecordFrame = errors.New("invalid add-on record frame")

type MediaDigestEntry = addonpb.MediaDigestEntry
type MediaDigestFrame = addonpb.MediaDigestFrame
type AddonRecordFrame = addonpb.AddonRecordFrame
type RecordReturnFrame = addonpb.RecordReturnFrame

// MediaDigestSink is implemented by add-ons that consume the media digest feed.
// The add-on reads frames and returns cumulative ack watermarks: a watermark n
// confirms every frame with frame_id <= n. It should stop when ctx is done or
// frames is closed.
type MediaDigestSink interface {
	StreamMediaDigests(ctx context.Context, frames <-chan *addonpb.MediaDigestFrame) (<-chan uint64, error)
}

// MediaDigestClient is implemented by client-side adapters that drive a remote
// add-on's digest feed. The caller (the agent) sends frames and reads cumulative
// ack watermarks. It closes frames to half-close the send direction; acks is
// closed when the stream ends. The caller owns the feed bound and must never
// block relaying on a send.
type MediaDigestClient interface {
	StreamMediaDigests(ctx context.Context) (frames chan<- *addonpb.MediaDigestFrame, acks <-chan uint64, err error)
}

// RecordRelaySource is implemented by add-ons that relay records. The add-on
// emits frames from its durable spool with persistent monotonic seq values and
// reads cumulative ack watermarks from acks: a watermark n confirms every frame
// with seq <= n was appended to the agent's edge spool and may be released. On a
// later call it re-sends every unacked frame with its original seq.
type RecordRelaySource interface {
	RelayRecords(ctx context.Context, acks <-chan uint64) (<-chan *addonpb.AddonRecordFrame, error)
}

// RecordRelayClient is implemented by client-side adapters that drive a remote
// add-on's record relay. The caller acks a watermark only after every record up
// to it is in the edge spool, and closes acks when it stops acking. After a
// transport send failure, the adapter discards local watermarks while the caller
// finishes consuming frames.
type RecordRelayClient interface {
	RelayRecords(ctx context.Context) (frames <-chan *addonpb.AddonRecordFrame, acks chan<- uint64, err error)
}

// RecordReturnSink is implemented by add-ons that accept returns. The add-on
// reads return frames and emits the return_id of each return it has durably
// accepted. Delivery is at least once: the same return_id can arrive again, for
// example after an agent restart, and the add-on must tolerate it.
type RecordReturnSink interface {
	StreamRecordReturns(ctx context.Context, frames <-chan *addonpb.RecordReturnFrame) (<-chan string, error)
}

// RecordReturnClient is implemented by client-side adapters that deliver returns
// to a remote add-on. The caller sends frames and reads the acked return_ids; it
// confirms a return upstream only after its return_id is acked.
// Ack channel closure signals the end of delivery. The adapter can still consume
// and discard frames after disconnect until the caller closes frames or cancels
// ctx.
type RecordReturnClient interface {
	StreamRecordReturns(ctx context.Context) (frames chan<- *addonpb.RecordReturnFrame, acks <-chan string, err error)
}

// validateAddonRecordFrame checks a relay frame against the record-relay:v1
// contract: a non-zero seq and a non-empty payload of at most
// MaxAddonRecordPayloadBytes.
func validateAddonRecordFrame(frame *addonpb.AddonRecordFrame) error {
	if frame == nil {
		return fmt.Errorf("%w: nil frame", errAddonRecordFrame)
	}
	if frame.GetSeq() == 0 {
		return fmt.Errorf("%w: seq must be greater than zero", errAddonRecordFrame)
	}
	size := len(frame.GetPayload())
	if size == 0 {
		return fmt.Errorf("%w: empty payload", errAddonRecordFrame)
	}
	if size > MaxAddonRecordPayloadBytes {
		return fmt.Errorf("%w: payload %d bytes exceeds %d", errAddonRecordFrame, size, MaxAddonRecordPayloadBytes)
	}
	return nil
}
