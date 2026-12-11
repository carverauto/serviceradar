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

// addon_edge_relay.go is the agent side of the acked add-on relays
// (otlp-relay:v1 and record-relay:v1). Each drains frames from the add-on's
// durable spool and appends them to the agent's edge spool as standing-grant
// edge records. The pump flushes on a dedicated <=100ms cadence (not the 30s
// push tick) and sends the cumulative ack watermark back to the add-on only
// after those appends have succeeded. Without the relay's grant or the spool
// the pump stops pulling frames, so they stay in the add-on's durable spool
// until the grant is held. A frame that can still be delivered stays unacked,
// and the add-on's spool retains and re-sends it on reconnect.

package agent

import (
	"context"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

const (
	// edgeRelayWindowMaxFrames/Bytes bound the in-flight window: frames pulled
	// from the add-on but not yet resolved. When either bound is reached the
	// pump stops pulling and flushes; pulling resumes only after the window
	// is appended to the edge spool and the cumulative ack was sent.
	edgeRelayWindowMaxFrames = 64
	edgeRelayWindowMaxBytes  = 8 * 1024 * 1024

	// edgeRelayFlushInterval is the maximum latency between pulling the first
	// pending frame and flushing it; the pump flushes earlier when the window
	// fills.
	edgeRelayFlushInterval = 100 * time.Millisecond

	// edgeRelayRetryBackoff* drive the exponential backoff between failed
	// flushes, and between checks for a relay grant while none is held.
	// Frames stay pending (and unacked) across retries.
	edgeRelayRetryBackoffInitial = time.Second
	edgeRelayRetryBackoffMax     = 30 * time.Second

	// edgeRelayAckSendTimeout bounds the watermark send to the add-on. If the
	// relay stream broke underneath us the adapter stops draining acks; the
	// pump then abandons the stream and reconnects (the add-on simply
	// re-sends the frames whose ack was lost — at-least-once).
	edgeRelayAckSendTimeout = 5 * time.Second

	// edgeRelayReconnectBackoff* drive stream re-open attempts after the
	// relay stream ends or fails to open. The backoff resets once a stream
	// stayed up for edgeRelayReconnectResetAfter.
	edgeRelayReconnectBackoffInitial = time.Second
	edgeRelayReconnectBackoffMax     = time.Minute
	edgeRelayReconnectResetAfter     = time.Minute
)

// edgeRelayTarget returns the edge spool and the relay's signed output grant,
// or nils while either is missing.
type edgeRelayTarget func(now time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1)

// edgeRelayDeps carries a relay's late-bound edge dependencies: the add-on
// manager (and therefore the relay runner hook) is created in NewServer before
// the push loop exists, so NewPushLoop binds the edge target once it is
// available and pumps wait on ready.
type edgeRelayDeps struct {
	mu         sync.Mutex
	edgeTarget edgeRelayTarget
	recordDrop func(reason edgeDropReason, count int, err error)
	recordHold func()
	ready      chan struct{}
}

func newEdgeRelayDeps() *edgeRelayDeps {
	return &edgeRelayDeps{ready: make(chan struct{})}
}

func (d *edgeRelayDeps) bindEdge(
	edgeTarget edgeRelayTarget,
	recordDrop func(reason edgeDropReason, count int, err error),
	recordHold func(),
) {
	if d == nil || edgeTarget == nil {
		return
	}

	d.mu.Lock()
	defer d.mu.Unlock()

	alreadyBound := d.edgeTarget != nil
	d.edgeTarget = edgeTarget
	d.recordDrop = recordDrop
	d.recordHold = recordHold
	if !alreadyBound {
		close(d.ready)
	}
}

// bindAddonRelayEdges binds each add-on relay to the push loop's edge spool and
// its contract's standing grant, counting drops and grant holds against the
// relay's producer.
func bindAddonRelayEdges(server *Server, p *PushLoop) {
	if server == nil || p == nil {
		return
	}

	server.mu.RLock()
	otlp, records := server.addonOtlpRelay, server.addonRecordRelay
	server.mu.RUnlock()

	otlp.bindPushLoop(p, edgerecord.OtlpRelayContractID, edgeProducerOtlpRelay)
	records.bindPushLoop(p, edgerecord.AddonRecordContractID, edgeProducerAddonRecord)
}

func (d *edgeRelayDeps) bindPushLoop(p *PushLoop, contractID string, producer edgeProducer) {
	if d == nil {
		return
	}
	d.bindEdge(
		func(now time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
			if p.edgeMetricsSpool == nil {
				return nil, nil
			}
			capability := p.currentEdgeOutputGrant(contractID, now)
			if capability == nil {
				return nil, nil
			}
			return p.edgeMetricsSpool, capability
		},
		func(reason edgeDropReason, count int, err error) {
			p.dropEdgeMetrics(producer, reason, count, err)
		},
		func() { p.holdForGrant(producer) },
	)
}

func (d *edgeRelayDeps) snapshot() (edgeRelayTarget, func(reason edgeDropReason, count int, err error), func()) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.edgeTarget, d.recordDrop, d.recordHold
}

// edgeRelayStream is one add-on instance's relay: which add-on and relay it
// is, how to open the stream, how to read a frame's cumulative-ack ID, and how
// to build a frame's edge records.
//
// prepare returns the frame's edge records and their size. A frame with no
// records is resolved: it is acked without being spooled. hold reports that
// the current grant cannot carry the frame; the pump then neither spools nor
// acks it, and pulls nothing further until a grant that can carry it is held,
// so the frame stays in the add-on's durable spool. holdRefused extends that
// to admission: a record the spool refuses ends the stream unacked instead of
// being skipped (see edgeRelayPump.holdRefused).
type edgeRelayStream[F comparable] struct {
	addonID     string
	kind        string
	holdRefused bool
	open        func(ctx context.Context) (<-chan F, chan<- uint64, error)
	frameID     func(F) uint64
	prepare     func(p *edgeRelayPump, frame F, capability *edgev1.EdgeSignedCapabilityV1) (parts []edgeMetricsBuilt, edgeBytes int, hold bool)
}

// superviseEdgeRelay owns one add-on instance's relay for as long as ctx
// lives: the manager cancels ctx when the add-on stops, restarts, turns
// unhealthy, or the agent shuts down. The stream is re-opened with exponential
// backoff after transient failures; the add-on resumes from its durable ack
// watermark on every reconnect, so the pump never tracks cross-stream state.
func superviseEdgeRelay[F comparable](
	ctx context.Context,
	deps *edgeRelayDeps,
	log logger.Logger,
	stream edgeRelayStream[F],
) {
	if deps == nil {
		return
	}

	select {
	case <-deps.ready:
	case <-ctx.Done():
		return
	}

	backoff := edgeRelayReconnectBackoffInitial
	for ctx.Err() == nil {
		streamCtx, cancelStream := context.WithCancel(ctx)
		frames, acks, err := stream.open(streamCtx)
		if err != nil {
			log.Warn().Err(err).Str("addon", stream.addonID).Str("relay", stream.kind).
				Msg("Failed to open add-on relay stream")
		} else {
			pump := &edgeRelayPump{addonID: stream.addonID, kind: stream.kind, logger: log}
			pump.edgeTarget, pump.recordDrop, pump.recordHold = deps.snapshot()

			streamStart := time.Now()
			runEdgeRelay(ctx, pump, frames, acks, stream)
			close(acks)

			if time.Since(streamStart) >= edgeRelayReconnectResetAfter {
				backoff = edgeRelayReconnectBackoffInitial
			}
		}
		cancelStream()

		if !edgeRelaySleep(ctx, backoff) {
			return
		}

		backoff = min(backoff*2, edgeRelayReconnectBackoffMax)
	}
}
