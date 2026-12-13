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

// addon_otlp_relay.go runs the otlp-relay:v1 relay: it drains OtlpRelayFrame
// messages from the add-on's durable spool into the edge spool as
// serviceradar.otlp.relay records through the shared relay pump
// (addon_edge_relay.go). Unlike the lossy native-telemetry:v1 path
// (addon_telemetry.go), a frame that can still be delivered stays unacked, and
// the add-on's spool retains and re-sends it on reconnect.

package agent

import (
	"context"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

// otlpRelayMaxFrameMessageBytes enforces the edge pre-chunking invariant: the
// add-on chunks OTLP payloads to <=900 KiB per frame before spooling, so a
// compliant marshaled TelemetryBatch stays within 900 KiB plus a small
// envelope allowance. It caps one relay record's payload.
const otlpRelayMaxFrameMessageBytes = 900*1024 + 64*1024

// runAddonOtlpRelay is the add-on manager's OtlpRelayRunner hook. It owns the
// relay for one add-on instance for as long as ctx lives.
func (s *Server) runAddonOtlpRelay(ctx context.Context, addonID string, client coreaddon.OtlpRelayClient) {
	if s == nil || client == nil {
		return
	}

	s.mu.RLock()
	deps := s.addonOtlpRelay
	log := s.logger
	s.mu.RUnlock()

	superviseEdgeRelay(ctx, deps, log, otlpRelayStream(addonID, client.RelayOtlp))
}

// otlpRelayStream describes one add-on instance's OTLP relay for the shared
// relay pump.
func otlpRelayStream(
	addonID string,
	open func(ctx context.Context) (<-chan *addonpb.OtlpRelayFrame, chan<- uint64, error),
) edgeRelayStream[*addonpb.OtlpRelayFrame] {
	return edgeRelayStream[*addonpb.OtlpRelayFrame]{
		addonID: addonID,
		kind:    "otlp",
		open:    open,
		frameID: (*addonpb.OtlpRelayFrame).GetRelayId,
		prepare: func(p *edgeRelayPump, frame *addonpb.OtlpRelayFrame, capability *edgev1.EdgeSignedCapabilityV1) ([]edgeMetricsBuilt, int, bool) {
			// An OTLP frame no edge record can carry is skipped, never held:
			// prepareOtlpRelayFrame counts it and resolves it.
			parts, edgeBytes := p.prepareOtlpRelayFrame(frame, capability)
			return parts, edgeBytes, false
		},
	}
}
