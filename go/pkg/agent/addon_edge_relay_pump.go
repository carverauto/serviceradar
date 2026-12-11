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

// addon_edge_relay_pump.go drains one open add-on relay stream into the edge
// spool: the in-flight window, the flush cadence, the retrying append, and the
// cumulative ack watermark sent back to the add-on only after the append.

package agent

import (
	"context"
	"errors"
	"fmt"
	"sync/atomic"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	gproto "google.golang.org/protobuf/proto"
)

// edgeRelayPending is one frame pulled from the add-on and built into durable
// edge records, awaiting their append.
type edgeRelayPending struct {
	edgeSpool edgeMetricsAppender
	edgeParts []edgeMetricsBuilt
}

// edgeRelayPump drains one open relay stream into the edge spool.
// Zero-valued tuning fields fall back to the package defaults (test seams).
type edgeRelayPump struct {
	addonID    string
	kind       string
	edgeTarget edgeRelayTarget
	recordDrop func(reason edgeDropReason, count int, err error)
	recordHold func()
	logger     logger.Logger
	// holdRefused makes a record the spool refuses, or one whose authority was
	// superseded before it was appended, end the stream unacked instead of being
	// skipped, so the add-on re-delivers it and it is rebuilt under the
	// current grant. It also appends the frames already accepted when the
	// stream ends.
	holdRefused bool

	windowMaxFrames     int
	windowMaxBytes      int
	maxFrameBytes       int
	flushInterval       time.Duration
	retryBackoffInitial time.Duration
	retryBackoffMax     time.Duration
	ackSendTimeout      time.Duration

	stats edgeRelayPumpStats
}

// edgeRelayPumpStats counts frames through one relay pump.
type edgeRelayPumpStats struct {
	// forwarded counts frames whose records were appended to the edge spool.
	forwarded atomic.Uint64
	// acked counts frames resolved by a cumulative ack watermark sent to the
	// add-on: delivered frames plus skipped undeliverable frames.
	acked atomic.Uint64
	// retried counts frame deliveries retried after a failed flush.
	retried atomic.Uint64
	// skippedOversize counts relay records skipped (and acked) because no edge
	// record can hold them.
	skippedOversize atomic.Uint64
}

func (p *edgeRelayPump) normalize() {
	if p.windowMaxFrames <= 0 {
		p.windowMaxFrames = edgeRelayWindowMaxFrames
	}
	if p.windowMaxBytes <= 0 {
		p.windowMaxBytes = edgeRelayWindowMaxBytes
	}
	if p.flushInterval <= 0 {
		p.flushInterval = edgeRelayFlushInterval
	}
	if p.retryBackoffInitial <= 0 {
		p.retryBackoffInitial = edgeRelayRetryBackoffInitial
	}
	if p.retryBackoffMax <= 0 {
		p.retryBackoffMax = edgeRelayRetryBackoffMax
	}
	if p.ackSendTimeout <= 0 {
		p.ackSendTimeout = edgeRelayAckSendTimeout
	}
	if p.logger == nil {
		p.logger = logger.NewTestLogger()
	}
}

// runEdgeRelay pumps relay frames to the edge spool until ctx is cancelled or
// the frames channel closes (stream end). On return any still-pending frames
// are simply abandoned unacked — the add-on's durable spool re-sends them with
// the same IDs on the next stream.
func runEdgeRelay[F comparable](
	ctx context.Context,
	p *edgeRelayPump,
	frames <-chan F,
	acks chan<- uint64,
	stream edgeRelayStream[F],
) {
	p.normalize()
	p.holdRefused = stream.holdRefused
	r := &edgeRelayRun[F]{pump: p, acks: acks, stream: stream}
	defer r.stopTimer()

	for {
		select {
		case <-ctx.Done():
			return
		case <-r.flushC():
			if !r.flush(ctx) {
				return
			}
		case frame, ok := <-frames:
			// A closed channel is the stream's end; the caller reconnects and
			// the add-on re-sends the frames still pending here. A holdRefused
			// pump first appends the frames it already accepted, so a stream
			// that always ends after them cannot strand them.
			if !ok {
				if p.holdRefused {
					r.flush(ctx)
				}
				return
			}
			if !r.accept(ctx, frame) {
				return
			}
		}
	}
}

// edgeRelayRun is the state of one runEdgeRelay call: the in-flight window
// and the cumulative ack watermark.
type edgeRelayRun[F comparable] struct {
	pump   *edgeRelayPump
	acks   chan<- uint64
	stream edgeRelayStream[F]

	pending          []edgeRelayPending
	pendingBytes     int
	lastPulled       uint64
	havePulled       bool
	resolvedSinceAck uint64
	flushTimer       *time.Timer
}

func (r *edgeRelayRun[F]) flushC() <-chan time.Time {
	if r.flushTimer == nil {
		return nil
	}
	return r.flushTimer.C
}

func (r *edgeRelayRun[F]) stopTimer() {
	if r.flushTimer != nil {
		r.flushTimer.Stop()
		r.flushTimer = nil
	}
}

// accept takes one pulled frame into the window and flushes when the window
// is full. It returns false when the pump must stop.
func (r *edgeRelayRun[F]) accept(ctx context.Context, frame F) bool {
	var zero F
	if frame == zero {
		return true
	}

	spoolApp, parts, edgeBytes, ok := r.prepare(ctx, frame)
	if !ok {
		return false
	}
	r.lastPulled = r.stream.frameID(frame)
	r.havePulled = true

	if len(parts) == 0 {
		r.resolvedSinceAck++
	} else {
		r.pending = append(r.pending, edgeRelayPending{edgeSpool: spoolApp, edgeParts: parts})
		r.pendingBytes += edgeBytes
	}

	switch {
	case len(r.pending) >= r.pump.windowMaxFrames || r.pendingBytes >= r.pump.windowMaxBytes:
		// Window full: stop pulling and flush now.
		return r.flush(ctx)
	case len(r.pending) == 0 && r.resolvedSinceAck > 0:
		// Only resolved frames outstanding — nothing to deliver, so the
		// watermark can advance immediately.
		return r.flush(ctx)
	case len(r.pending) > 0 && r.flushTimer == nil:
		r.flushTimer = time.NewTimer(r.pump.flushInterval)
	}
	return true
}

// prepare builds a frame's edge records against the current grant. Without a
// grant or spool, or with a grant that cannot carry the frame, it resolves
// what is already pending, then holds the frame (pulling nothing further) and
// checks again with exponential backoff until a grant that can carry it is
// held. The add-on's durable spool keeps the rest. It returns false when ctx
// ends or the ack channel broke first.
func (r *edgeRelayRun[F]) prepare(ctx context.Context, frame F) (edgeMetricsAppender, []edgeMetricsBuilt, int, bool) {
	p := r.pump
	backoff := p.retryBackoffInitial
	for {
		spoolApp, capability := p.currentEdgeTarget(time.Now())
		if spoolApp != nil && capability != nil {
			parts, edgeBytes, hold := r.stream.prepare(p, frame, capability)
			if !hold {
				return spoolApp, parts, edgeBytes, true
			}
		}

		if !r.flush(ctx) {
			return nil, nil, 0, false
		}
		if p.recordHold != nil {
			p.recordHold()
		}
		if !edgeRelaySleep(ctx, backoff) {
			return nil, nil, 0, false
		}
		backoff = min(backoff*2, p.retryBackoffMax)
	}
}

// flush appends pending edge records (retrying until they are admitted),
// then advances the cumulative ack watermark: at this point every frame
// pulled so far is resolved (spooled or skipped), so the watermark is the
// highest pulled frame ID. It returns false when the pump must stop (ctx done
// or broken ack channel).
func (r *edgeRelayRun[F]) flush(ctx context.Context) bool {
	r.stopTimer()
	p := r.pump

	if len(r.pending) > 0 {
		if !p.flushWithRetry(ctx, r.pending) {
			return false
		}

		p.stats.forwarded.Add(uint64(len(r.pending)))
		r.resolvedSinceAck += uint64(len(r.pending))
		r.pending = nil
		r.pendingBytes = 0
	}

	if r.resolvedSinceAck > 0 && r.havePulled {
		if !p.sendAck(ctx, r.acks, r.lastPulled) {
			return false
		}
		p.stats.acked.Add(r.resolvedSinceAck)
		r.resolvedSinceAck = 0
	}

	return true
}

func (p *edgeRelayPump) currentEdgeTarget(now time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
	if p == nil || p.edgeTarget == nil {
		return nil, nil
	}
	return p.edgeTarget(now)
}

func (p *edgeRelayPump) recordEdgeDrop(reason edgeDropReason, count int, err error) {
	if p == nil || p.recordDrop == nil || count <= 0 {
		return
	}
	p.recordDrop(reason, count, err)
}

// errEdgeRelayRebuild marks a refusal that retrying the same edge record
// cannot fix; a holdRefused pump abandons the stream unacked instead.
var errEdgeRelayRebuild = errors.New("add-on relay record must be rebuilt")

var errEdgeRelayAuthoritySuperseded = fmt.Errorf("%w: the grant or trust it was sealed under is no longer held", errEdgeRelayRebuild)

// edgeTrustedAppender is a spool that reports the trust snapshot it seals
// records under. A holdRefused pump appends a sealed record only while that
// snapshot and the record's grant are still the ones held.
type edgeTrustedAppender interface {
	edgeMetricsAppender
	TrustSnapshot() *edgerecord.TrustSnapshot
}

// flushWithRetry appends pending edge records, retrying with exponential
// backoff until they are admitted or ctx ends. Frames are never dropped here:
// on persistent refusal they stay pending and unacked, so the add-on's durable
// spool retains them. A holdRefused pump stops on a refusal that needs the
// record rebuilt, so the caller reconnects and the add-on re-delivers it.
func (p *edgeRelayPump) flushWithRetry(ctx context.Context, pending []edgeRelayPending) bool {
	backoff := p.retryBackoffInitial
	for {
		err := p.flushOnce(ctx, pending)
		if err == nil {
			return true
		}
		if ctx.Err() != nil {
			return false
		}
		if errors.Is(err, errEdgeRelayRebuild) {
			p.logger.Warn().Err(err).
				Str("addon", p.addonID).
				Str("relay", p.kind).
				Msg("Edge spool refused an add-on relay record; reconnecting to rebuild it unacked")
			return false
		}

		p.stats.retried.Add(uint64(len(pending)))
		p.logger.Warn().Err(err).
			Str("addon", p.addonID).
			Str("relay", p.kind).
			Int("frame_count", len(pending)).
			Dur("backoff", backoff).
			Msg("Edge spool refused add-on relay records; retrying")

		if !edgeRelaySleep(ctx, backoff) {
			return false
		}
		backoff = min(backoff*2, p.retryBackoffMax)
	}
}

func (p *edgeRelayPump) flushOnce(ctx context.Context, pending []edgeRelayPending) error {
	for i := range pending {
		if len(pending[i].edgeParts) == 0 {
			continue
		}
		rest, err := p.appendEdgeRelayParts(ctx, pending[i].edgeSpool, pending[i].edgeParts)
		pending[i].edgeParts = rest
		if err != nil {
			return err
		}
	}
	return nil
}

func (p *edgeRelayPump) appendEdgeRelayParts(
	ctx context.Context,
	spoolApp edgeMetricsAppender,
	parts []edgeMetricsBuilt,
) ([]edgeMetricsBuilt, error) {
	var trusted edgeTrustedAppender
	if p.holdRefused {
		var ok bool
		if trusted, ok = spoolApp.(edgeTrustedAppender); !ok {
			return parts, edgerecord.ErrTrustMissing
		}
		if p.grantSuperseded(&parts[0]) {
			return parts, errEdgeRelayAuthoritySuperseded
		}
		for i := range parts {
			if parts[i].prepared.value == nil {
				parts[i].prepared.trust = trusted.TrustSnapshot()
			}
		}
	}
	if err := prepareMetricParts(spoolApp, parts); err != nil {
		return parts, p.holdRefusal(err)
	}
	for i, part := range parts {
		if p.holdRefused && ctx.Err() != nil {
			return parts[i:], ctx.Err()
		}
		if p.holdRefused && (p.grantSuperseded(&parts[i]) || trusted.TrustSnapshot() != parts[i].prepared.trust) {
			return parts[i:], errEdgeRelayAuthoritySuperseded
		}
		rows := int(part.record.GetProjectedRowCount())
		if err := parts[i].prepared.append(spoolApp, part.record, nil); err != nil {
			if err = p.holdRefusal(err); errors.Is(err, errEdgeRelayRebuild) {
				return parts[i:], err
			}
			if permanentSpoolRefusal(err) || errors.Is(err, spool.ErrEventIDLength) {
				p.recordEdgeDrop(sweepPermanentDropReason(err), rows, err)
				continue
			}
			return parts[i:], err
		}
	}
	return nil, nil
}

// holdRefusal marks, for a holdRefused pump, a permanent refusal: no retry of
// the same record can fix it.
func (p *edgeRelayPump) holdRefusal(err error) error {
	if !p.holdRefused {
		return err
	}
	if permanentSpoolRefusal(err) || errors.Is(err, spool.ErrEventIDLength) {
		return errors.Join(errEdgeRelayRebuild, err)
	}
	return err
}

// grantSuperseded reports whether part was built under a grant other than the
// one currently held (or none is held). A holdRefused pump checks it before
// sealing a record, and checks it with the seal's trust snapshot immediately
// before every append attempt, so a record is never admitted, spooled or acked
// under authority the agent had already stopped holding when that check ran.
func (p *edgeRelayPump) grantSuperseded(part *edgeMetricsBuilt) bool {
	_, current := p.currentEdgeTarget(time.Now())
	return !gproto.Equal(current, part.record.GetProductionCapability())
}

// sendAck sends the cumulative watermark to the add-on. A stalled ack channel
// (broken stream adapter) is bounded by ackSendTimeout: the pump abandons the
// stream and the caller reconnects — the frames whose ack was lost are simply
// re-sent by the add-on (at-least-once).
func (p *edgeRelayPump) sendAck(ctx context.Context, acks chan<- uint64, watermark uint64) bool {
	timer := time.NewTimer(p.ackSendTimeout)
	defer timer.Stop()

	select {
	case acks <- watermark:
		return true
	case <-ctx.Done():
		return false
	case <-timer.C:
		p.logger.Warn().
			Str("addon", p.addonID).
			Str("relay", p.kind).
			Uint64("watermark", watermark).
			Msg("Timed out sending add-on relay ack watermark; reconnecting stream")
		return false
	}
}

// edgeRelaySleep waits d, returning false if ctx ended first.
func edgeRelaySleep(ctx context.Context, d time.Duration) bool {
	timer := time.NewTimer(d)
	defer timer.Stop()

	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}
