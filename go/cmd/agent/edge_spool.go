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

package main

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent"
	"github.com/carverauto/serviceradar/go/pkg/edge/admission"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
	"github.com/shirou/gopsutil/v3/disk"
)

// Producer admission to the spool pauses once its ordinary bytes reach
// edgeSpoolHighWaterPercent of the allocator's ordinary ceiling and resumes once
// reclaim brings them down to edgeSpoolLowWaterPercent (M3.2). The gap above the
// high water keeps room below the hard ceiling for records already in flight.
const (
	edgeSpoolHighWaterPercent = 80
	edgeSpoolLowWaterPercent  = 50
)

// The spool budget the agent runs with until core delivers one in its config
// (AgentConfigResponse.edge_spool_max_bytes), equal to core's code default.
const defaultEdgeSpoolMaxBytes = 1 << 30

// logLegacyEdgeStorage is the audit line for flat storage left by an agent before
// the lane format: what was retired as drained, or why bytes remain retained.
func logLegacyEdgeStorage(sp *agent.RecordSpool, log logger.Logger) {
	inv, err := sp.LegacyRetirement()
	if err == nil && inv.Present() {
		log.Info().Strs("entries", inv.Entries).Uint64("bytes", inv.Bytes).
			Msg("Retired drained legacy edge storage: no record remained above the resolved prefix")
	}
	if sp.RetainedLegacyBytes() == 0 {
		return
	}
	event := log.Warn().Uint64("retained_legacy_bytes", sp.RetainedLegacyBytes()).Strs("unrecognized", inv.Unrecognized)
	if err != nil {
		event = event.Err(err)
	}
	event.Msg("Legacy edge storage holds undelivered records; handing them off to late admission")
}

// pollLegacyHandoff hands records an older storage layout left behind to late
// admission until that layout is gone (design Decision 8).
func pollLegacyHandoff(ctx context.Context, sp *agent.RecordSpool, interval time.Duration, log logger.Logger) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		report, err := sp.HandOffLegacy()
		switch {
		case err == nil && len(report.Retired.Entries) > 0:
			log.Info().Int("handed_off", report.HandedOff).Int("rejected", report.Rejected).
				Strs("entries", report.Retired.Entries).Uint64("bytes", report.Retired.Bytes).
				Msg("Handed off legacy edge storage to late admission and retired it")
			return
		case err == nil:
			return
		case errors.Is(err, agent.ErrLegacyHandoffInsufficientCapacity):
			log.Warn().Uint64("pending", report.Pending).Uint64("capacity_needed_bytes", report.CapacityNeeded).
				Str("reason", report.Reason).Msg("Legacy edge storage handoff waits for spool capacity; will retry")
		case report.Reason == "unsupported_legacy_storage":
			log.Warn().Uint64("retained_legacy_bytes", sp.RetainedLegacyBytes()).
				Msg("Unsupported legacy edge storage retained; it holds entries no known layout accounts for")
			return
		default:
			log.Warn().Err(err).Int("handed_off", report.HandedOff).Uint64("pending", report.Pending).
				Str("reason", report.Reason).Msg("Legacy edge storage handoff pending; will retry")
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// attachEdgeSpoolMetrics publishes unresolved spool bytes, oldest record age,
// the quarantine of permanently rejected records and whether producer admission
// is paused through the agent's Prometheus exporter. The sampler only reads
// record headers and quarantine entry sizes, so a scrape of a large backlog never
// loads a body.
func attachEdgeSpoolMetrics(server *agent.Server, sp *agent.RecordSpool, gate *admission.Gate) {
	if server == nil || sp == nil {
		return
	}
	server.SetEdgeSpoolSampler(func(now time.Time) (agent.EdgeSpoolHealth, bool) {
		health, q, _, err := sampleRecordSpool(sp, now)
		if err != nil {
			return agent.EdgeSpoolHealth{}, false
		}
		return agent.EdgeSpoolHealth{
			UnresolvedBytes:     health.UnresolvedBytes,
			OldestUnresolvedAge: health.OldestUnresolvedAge,
			ReportAge:           health.ReportAge,
			QuarantinedRecords:  q.Records,
			QuarantinedBytes:    q.Bytes,
			PermanentRejections: q.Quarantined + q.Dropped,
			QuarantineEvicted:   q.Evicted,
			QuarantineDropped:   q.Dropped,
			AdmissionPaused:     gate.BulkPaused(),
		}, true
	})
}

// openEdgeRecordSpool is called once for the process; producer and sender share
// bounded lane owner, byte allocator and admission gate. Every ordinary
// producer emits bulk records, so the gate's bulk
// hysteresis governs sweeps and metrics alike, and between the marks the gate
// shares the room byte-fairly across the producers' admission flows: a refused
// append is a retryable admission refusal, which each producer defers.
//
// The spool lives in cfg.EdgeRecordSpoolDir() and starts on the default byte
// budget; the returned budget applies the one core delivers.
func openEdgeRecordSpool(cfg *agent.ServerConfig) (*agent.RecordSpool, *admission.Gate, *edgeSpoolBudget, error) {
	dir := cfg.EdgeRecordSpoolDir()
	footprint := spool.DefaultRecoveryFootprint()
	if err := footprint.ValidateCoordinator(); err != nil {
		return nil, nil, nil, err
	}
	allocator, err := spool.NewAllocator(spool.AllocatorConfig{
		Capacity: defaultEdgeSpoolMaxBytes, MinFree: 1 << 20, MaxConcurrentRecoveries: 1,
		Recovery: footprint,
		FreeBytes: func() (uint64, error) {
			usage, err := disk.Usage(dir)
			if err != nil {
				return 0, err
			}
			return usage.Free, nil
		},
	})
	if err != nil {
		return nil, nil, nil, fmt.Errorf("edge spool capacity: %w", err)
	}
	high, low := edgeSpoolWatermarks(allocator)
	gate, err := admission.NewGate(high, low, func() uint64 { return allocator.Usage().OrdinaryUsed })
	if err != nil {
		return nil, nil, nil, fmt.Errorf("edge spool admission gate: %w", err)
	}
	sp, err := agent.OpenRecordSpool(dir, allocator,
		spool.WithAdmissionGate(func(flow string, cost uint64) bool {
			return gate.AdmitFlow(flow, cost, time.Now()) == admission.Admit
		}))
	if err != nil {
		return nil, nil, nil, err
	}
	return sp, gate, &edgeSpoolBudget{allocator: allocator, gate: gate}, nil
}

// edgeSpoolWatermarks are the admission gate's pause and resume marks for the
// allocator's current ordinary ceiling.
func edgeSpoolWatermarks(allocator *spool.Allocator) (high, low uint64) {
	ceiling := allocator.Usage().OrdinaryCeiling
	return ceiling / 100 * edgeSpoolHighWaterPercent, ceiling / 100 * edgeSpoolLowWaterPercent
}

// edgeSpoolBudget applies core's spool byte budget at admission: the
// allocator's hard ceiling and the gate's marks move together. A budget below
// current usage only refuses new appends until reclaim drains the spool under
// it; nothing already spooled is dropped. A refused configuration keeps producer
// admission paused until a valid budget is applied; delivery and recovery continue.
type edgeSpoolBudget struct {
	allocator *spool.Allocator
	gate      *admission.Gate
}

func (b *edgeSpoolBudget) Apply(maxBytes uint64) error {
	b.gate.SetBudgetBlocked(true)
	if err := b.allocator.SetCapacity(maxBytes); err != nil {
		return err
	}
	high, low := edgeSpoolWatermarks(b.allocator)
	if err := b.gate.SetWatermarks(high, low); err != nil {
		return err
	}
	b.gate.SetBudgetBlocked(false)
	return nil
}

// Log a bounded sample and an explicit remainder; no coverage slot vanishes
// silently from diagnostics when an outage creates many gaps.
func logEdgeSpoolRestart(resolution spool.Resolution, identity spool.GenerationIdentity, log logger.Logger) {
	count := 0
	for _, slot := range resolution.Slots {
		if !slot.EntersCoverage() {
			continue
		}
		count++
		if count <= spool.MaxHealthGapSequences {
			log.Error().Hex("spool_generation_id", identity.SpoolID).
				Str("route_profile", identity.Lane.RouteProfile.String()).Str("traffic_class", identity.Lane.TrafficClass.String()).
				Uint64("sequence", slot.Sequence).Str("outcome", slot.Outcome.String()).
				Bool("attributed", slot.Coverage.Attributed).Str("coverage_reason", slot.Coverage.Reason.String()).
				Msg("Edge spool restart slot requires recovery coverage")
		}
	}
	if count > 0 {
		log.Error().Int("coverage_slots", count).Int("reported_slots", min(count, spool.MaxHealthGapSequences)).
			Int("additional_slots", max(count-spool.MaxHealthGapSequences, 0)).
			Msg("Edge spool restart found coverage gaps; lane delivery cannot resolve past them")
	}
}

func edgeSpoolStatusSampler(sp *agent.RecordSpool, budget *edgeSpoolBudget) func() *proto.EdgeRecordSpoolStatus {
	return func() *proto.EdgeRecordSpoolStatus {
		usage := budget.allocator.Usage()
		available, detail := sp.RecoveryStatus()
		status := &proto.EdgeRecordSpoolStatus{Available: available, Error: detail,
			BytesUsed: usage.OrdinaryUsed + usage.RecoveryUsed, BudgetBytes: usage.Capacity,
			AdmissionPaused: budget.gate.BulkPaused(), RetainedLegacyBytes: sp.RetainedLegacyBytes()}
		applyLateSpoolStatus(status, sp)
		health, _, gaps, err := sampleRecordSpool(sp, time.Now())
		if err != nil {
			status.HealthError = err.Error()
			return status
		}
		status.HealthAvailable = true
		status.UnresolvedCount = health.UnresolvedCount
		status.UnresolvedBytes = health.UnresolvedBytes
		status.OldestUnresolvedAgeSeconds = uint64(health.OldestUnresolvedAge / time.Second)
		status.OldestUnresolvedAgeKnown = health.ReportAge
		status.GapCount = health.GapCount
		status.GenerationGaps = gaps
		status.Wedged = health.GapCount > 0
		return status
	}
}

// Counts and byte totals compose across namespaces; sequence values never do.
func sampleRecordSpool(store *agent.RecordSpool, now time.Time) (spool.Health, spool.QuarantineHealth, []*proto.EdgeRecordSpoolGap, error) {
	health := spool.Health{ReportAge: true}
	var quarantine spool.QuarantineHealth
	var gaps []*proto.EdgeRecordSpoolGap
	var cursor agent.RecordSpoolCursor
	for source, ok := store.NextSource(&cursor); ok; source, ok = store.NextSource(&cursor) {
		h, err := source.Source.Health(now)
		if err != nil {
			return spool.Health{}, quarantine, nil, err
		}
		q, err := source.Source.QuarantineHealth()
		if err != nil {
			return spool.Health{}, quarantine, nil, err
		}
		health.UnresolvedCount += h.UnresolvedCount
		health.UnresolvedBytes += h.UnresolvedBytes
		health.OldestUnresolvedAge = max(health.OldestUnresolvedAge, h.OldestUnresolvedAge)
		health.ReportAge = health.ReportAge && h.ReportAge
		health.GapCount += h.GapCount
		for _, sequence := range h.GapSequences {
			if len(gaps) == spool.MaxHealthGapSequences {
				break
			}
			gaps = append(gaps, &proto.EdgeRecordSpoolGap{SpoolGenerationId: source.Identity.SpoolID,
				RouteProfile: source.Identity.Lane.RouteProfile, TrafficClass: source.Identity.Lane.TrafficClass, Sequence: sequence})
		}
		quarantine.Records += q.Records
		quarantine.Bytes += q.Bytes
		quarantine.Quarantined += q.Quarantined
		quarantine.Dropped += q.Dropped
		quarantine.Evicted += q.Evicted
	}
	return health, quarantine, gaps, nil
}

// applyLateSpoolStatus reports what late admission still holds: the legacy handoff
// backlog and the late generations not yet delivered, each with its reason.
func applyLateSpoolStatus(status *proto.EdgeRecordSpoolStatus, sp *agent.RecordSpool) {
	if handoff, ok := sp.LegacyHandoffStatus(); ok && handoff.Pending > 0 {
		status.LegacyHandoffPendingRecords = handoff.Pending
		status.LegacyHandoffReason = handoff.Reason
	}
	if pending := sp.LatePending(); pending > 0 {
		status.LatePendingRecords = pending
		if sp.LatePeerVersion() < edgerecord.LateAdmissionProtocolVersion {
			status.LatePendingReason = "late_pending_gateway_support"
		}
	}
}
