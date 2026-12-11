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

// addon_record_relay.go runs the record-relay:v1 relay: it drains the opaque
// records an add-on relays from its durable spool into the edge spool as
// serviceradar.addon.record records through the shared relay pump
// (addon_edge_relay.go). Core publishes each payload unmodified to
// addons.records.<addon_id>.v1. The agent stamps every record with the add-on
// instance it runs; the add-on supplies only the seq and the payload.

package agent

import (
	"context"
	"fmt"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	gproto "google.golang.org/protobuf/proto"
)

// runAddonRecordRelay is the add-on manager's RecordRelayRunner hook. It owns
// the relay for one add-on instance for as long as ctx lives.
func (s *Server) runAddonRecordRelay(ctx context.Context, origin agentaddon.RecordRelayOrigin, client coreaddon.RecordRelayClient) {
	if s == nil || client == nil {
		return
	}

	s.mu.RLock()
	deps := s.addonRecordRelay
	log := s.logger
	s.mu.RUnlock()

	superviseEdgeRelay(ctx, deps, log, recordRelayStream(origin, client.RelayRecords))
}

// recordRelayStream describes one add-on instance's record relay for the
// shared relay pump.
func recordRelayStream(
	origin agentaddon.RecordRelayOrigin,
	open func(ctx context.Context) (<-chan *addonpb.AddonRecordFrame, chan<- uint64, error),
) edgeRelayStream[*addonpb.AddonRecordFrame] {
	return edgeRelayStream[*addonpb.AddonRecordFrame]{
		addonID:     origin.AddonID,
		kind:        "record",
		holdRefused: true,
		open:        open,
		frameID:     (*addonpb.AddonRecordFrame).GetSeq,
		prepare: func(p *edgeRelayPump, frame *addonpb.AddonRecordFrame, capability *edgev1.EdgeSignedCapabilityV1) ([]edgeMetricsBuilt, int, bool) {
			return p.prepareAddonRecordFrame(origin, frame, capability)
		},
	}
}

// prepareAddonRecordFrame builds the one edge record that carries a relayed
// record. A record the current grant cannot carry is held, never dropped: it
// stays unacked in the add-on's durable spool until a grant that can carry it
// is held. The SDK adapters refuse malformed frames, and the add-on manager
// starts the relay only for an identity a record can carry, so a hold means the
// grant's write bound is below the record's size.
func (p *edgeRelayPump) prepareAddonRecordFrame(
	origin agentaddon.RecordRelayOrigin,
	frame *addonpb.AddonRecordFrame,
	capability *edgev1.EdgeSignedCapabilityV1,
) ([]edgeMetricsBuilt, int, bool) {
	built, err := buildAddonRecordEdgeRecord(capability, &edgev1.AddonRecordV1{
		AddonId:      origin.AddonID,
		AddonVersion: origin.Version,
		Instance:     origin.Instance,
		Seq:          frame.GetSeq(),
		Payload:      frame.GetPayload(),
	})
	if err != nil {
		p.logger.Warn().Err(err).
			Str("addon", origin.AddonID).
			Uint64("seq", frame.GetSeq()).
			Int("payload_bytes", len(frame.GetPayload())).
			Msg("Holding add-on record the current grant cannot carry")
		return nil, 0, true
	}
	return []edgeMetricsBuilt{built}, len(built.payload), false
}

func buildAddonRecordEdgeRecord(capability *edgev1.EdgeSignedCapabilityV1, rec *edgev1.AddonRecordV1) (edgeMetricsBuilt, error) {
	if err := edgerecord.ValidateAddonRecord(rec); err != nil {
		return edgeMetricsBuilt{}, err
	}
	payload, err := gproto.MarshalOptions{Deterministic: true}.Marshal(rec)
	if err != nil {
		return edgeMetricsBuilt{}, err
	}
	if limit := capability.GetProduction().GetMaxProjectedWriteBytes(); limit > 0 && uint64(len(payload)) > limit {
		return edgeMetricsBuilt{}, fmt.Errorf("%w: add-on record %d bytes exceeds the grant's %d",
			errEdgeMetricsRecordTooLarge, len(payload), limit)
	}
	record, err := newEdgeRecord(capability, nil, payload, 1, uint64(len(payload)))
	if err != nil {
		return edgeMetricsBuilt{}, err
	}
	if err := edgerecord.ValidateAddonRecordRecord(record); err != nil {
		return edgeMetricsBuilt{}, err
	}
	return edgeMetricsBuilt{record: record, payload: payload}, nil
}
