// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent"
	"github.com/carverauto/serviceradar/go/pkg/edge/admission"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/models"
)

// laneWorker returns the agent's own delivery worker for lane.
func laneWorker(ctx context.Context, t *testing.T, address string, store *agent.RecordSpool, lane spool.LaneKey) *edgeLaneSender {
	t.Helper()
	workers, _, closeWorkers, err := newEdgeRecordSenders(ctx, address, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(closeWorkers)
	for _, worker := range workers {
		if worker.lane == lane {
			return worker
		}
	}
	t.Fatalf("no delivery worker for lane %s", lane)
	return nil
}

// A lane can deliver its last record while a recovery holds the only slot
// reclaim can use. Once the slot is free, by release or by an agent restart, the
// agent's own passes must return those bytes. Producers paused on them cannot
// append the record that would otherwise cause another delivery.
func TestIdleLaneReclaimsAndResumesAdmissionOnceTheRecoverySlotIsFree(t *testing.T) {
	const records = 32
	for name, restart := range map[string]bool{"slot_released": false, "agent_restarted": true} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			pending := make([]spooledRecord, 0, records)
			for range records {
				pending = append(pending, spooledEdgeRecord(t, time.Now().Add(time.Hour)))
			}
			commitSpool(t, dir, pending)
			cfg := &agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}}
			store, gate, budget, err := openEdgeRecordSpool(cfg)
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = store.Close() }()

			// The backlog fills the configured budget, so producers are paused.
			full := budget.allocator.Usage()
			capacity := full.Floor + full.OrdinaryUsed
			if err := budget.Apply(capacity); err != nil {
				t.Fatal(err)
			}
			if !gate.BulkPaused() {
				t.Fatal("a full spool did not pause producer admission")
			}

			// A recovery holds the slot while the whole backlog is delivered.
			slotDir := t.TempDir()
			slot, err := budget.allocator.AcquireRecovery(slotDir)
			if err != nil {
				t.Fatal(err)
			}
			_, address := listenGrantGateway(t, false)
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			lane := store.Lanes().Lanes()[0]
			worker := laneWorker(ctx, t, address, store, lane)
			if _, err := worker.RunOnce(ctx); err != nil {
				t.Fatal(err)
			}
			if resolved := store.Lanes().Generations(lane)[0].Resolved(); resolved != records {
				t.Fatalf("delivered through %d, want %d", resolved, records)
			}

			if !gate.BulkPaused() {
				t.Fatal("the full spool released its charge while the recovery slot was busy")
			}

			if restart {
				if err := store.Close(); err != nil {
					t.Fatal(err)
				}
				store, gate, budget, err = openEdgeRecordSpool(cfg)
				if err != nil {
					t.Fatal(err)
				}
				if err := budget.Apply(capacity); err != nil {
					t.Fatal(err)
				}
				worker = laneWorker(ctx, t, address, store, lane)
			} else {
				if err := slot.Finish(); err != nil {
					t.Fatal(err)
				}
				if err := slot.ReleaseSource(slotDir, 0); err != nil {
					t.Fatal(err)
				}
				if err := slot.ReleaseArtifacts(); err != nil {
					t.Fatal(err)
				}
			}
			if active := budget.allocator.Usage().ActiveRecoveries; active != 0 {
				t.Fatalf("active recoveries = %d, want a free slot", active)
			}

			// What the agent runs with no new record: the coordinator's scan of
			// the only source and its wrap, then the lane's next poll.
			for range 2 {
				if phase, err := worker.coordinator.Step(ctx); err != nil {
					t.Fatalf("recovery %s: %v", phase, err)
				}
			}
			drainEdgeRecordSender(ctx, worker, logger.NewTestLogger())

			charged := budget.allocator.Usage().OrdinaryUsed
			_, resume := edgeSpoolWatermarks(budget.allocator)
			if charged > resume || gate.AdmitFlow("synthetic-flow", 1, time.Now()) != admission.Admit {
				t.Fatalf("idle poll did not restore admission with the recovery slot free (%d bytes charged, resume threshold %d)", charged, resume)
			}
		})
	}
}
