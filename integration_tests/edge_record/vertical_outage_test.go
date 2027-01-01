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

package verticalslice

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
)

// ---------------------------------------------------------------------------
// Group D: failure and watermark order.
//
// Every entry this group appends to the agent's spool is built in Group A's
// network scope: one spool carries exactly one scope, and the gateway ends a
// stream whose records name a second one.
//
//  1. NATSCutAfterSpoolCommit disables JetStream on the embedded broker,
//     commits a fresh entry to the agent's spool, and reads the real agent's
//     own sender log. The broker and every client connection stay up, so the
//     gateway keeps opening lanes and what fails is the JetStream publish
//     itself. At least one failed sender run must have sent the entry, and no
//     sender run in the outage may report a remote resolved prefix covering
//     it, which means the gateway withheld its durability ack. The entry
//     stays above the local reclaim watermark, readable on the spool, and
//     absent from CNPG until JetStream is re-enabled. Then it lands.
//  2. RedeliveryAfterLedgerRollback publishes a fresh fixture. The ingest
//     probe raises inside its FIRST CNPG transaction, after every write
//     succeeded, so the transaction really rolls back. Core must not
//     ACK it: the probe sees a second delivery of the SAME stored message and
//     holds it inside its transaction. The hold keeps a pooled connection
//     checked out, and DBConnection disconnects a checkout older than the
//     repo timeout, so only broker reads and one snapshot rpc run while it is
//     held: no committed rows, and the durable's ack floor still below the
//     message. Once released, the probe must have recorded exactly two
//     deliveries reaching commit and one transaction result, :inserted, so
//     the released delivery is the one that committed. The ack floor then
//     passes the message.
//  3. RedeliveryAfterCoreKill sends one fresh fixture on a raw stream, holds
//     its first delivery inside its CNPG transaction with the ingest probe,
//     SIGKILLs the core release while it is held, restarts core, and waits for
//     the fixture to land. The hold means the killed delivery cannot have
//     committed or been acknowledged, and the fixture must still be the same
//     stored message afterwards, so the landing can only come from a
//     redelivery to the restarted core; the ack floor then passes it. It is the
//     only coverage here of core crashing before it acknowledges and then
//     consuming again after a restart. The replacement core gets the ingest
//     probe reinstalled.
//  4. PositiveAckResolvesAndReclaimsSpool reads the gateway's
//     EdgeDeliveryAckV1s on a real session and checks their
//     spool-ID/session-nonce binding and cumulative resolved_through_sequence
//     with the agent's own edgerecord.ValidateAck. Every agent spool entry
//     must have a committed delivery slot binding its sequence to the bytes
//     appended there, and NATSCutAfterSpoolCommit must have seen its withheld
//     entry stay unreclaimed (the negative control). The real agent must have
//     logged a successful sender run whose remote resolved prefix covers every
//     spool entry. The agent persists that positive ack as terminal evidence:
//     a freshly opened spool's local watermark covers every entry, and none is
//     left on the spool's public read path.
//
// ---------------------------------------------------------------------------
func (h *harness) testGroupD(t *testing.T) {
	if h.groupAFixture == nil {
		t.Skip("Group A fixture unavailable")
	}

	t.Run("NATSCutAfterSpoolCommit", h.testNATSCutAfterSpoolCommit)

	t.Run("RedeliveryAfterLedgerRollback", h.testRedeliveryAfterLedgerRollback)

	t.Run("RedeliveryAfterCoreKill", h.testRedeliveryAfterCoreKill)

	t.Run("PositiveAckResolvesAndReclaimsSpool", h.testPositiveAckResolvesAndReclaimsSpool)
}

func (h *harness) testNATSCutAfterSpoolCommit(t *testing.T) {
	// Core needs JetStream to sync the writer snapshots during fixture preparation.
	fx2, err := BuildSweepFixtureInScope(h.groupAFixture.NetworkScopeID, []byte(h.certSet.AgentComponentID))
	if err != nil {
		t.Fatalf("build fixture: %v", err)
	}
	h.prepareFixture(t, fx2)

	// Disable JetStream, then commit a fresh entry, so every sender
	// run that can carry the entry runs into the outage.
	if err := h.nats.DisableJetStream(); err != nil {
		t.Fatalf("disable jetstream: %v", err)
	}
	// A failure before the explicit re-enable below must not leave the
	// broker without JetStream for every later group.
	defer func() {
		if !h.nats.Server.JetStreamEnabled() {
			if err := h.nats.EnableJetStream(); err != nil {
				t.Errorf("re-enable jetstream after failed cut probe: %v", err)
			}
		}
	}()
	cutAt := h.agent.logOffset(t)

	receipt := h.appendAgentSpool(t, fx2)
	seq := receipt.Sequence

	h.waitAgentSenderRuns(t, cutAt, natsCutTimeout,
		fmt.Sprintf("a failed sender run that sent sequence %d during the JetStream outage", seq),
		func(runs []agentSenderRun) bool {
			for _, run := range runs {
				if run.Failed && run.HighestSent >= seq {
					return true
				}
			}
			return false
		})

	// Every run that ended during the outage, re-read just before
	// JetStream returns so no run in the window goes unchecked.
	for _, run := range h.agentSenderRuns(t, cutAt) {
		if run.RemoteResolvedThrough >= seq {
			t.Errorf("agent reported remote_resolved_through=%d covering withheld sequence %d during the JetStream outage (%+v); the gateway acknowledged an entry it could not have made durable",
				run.RemoteResolvedThrough, seq, run)
		}
	}
	h.requireSpoolEntryUnreclaimed(t, receipt, fx2)
	if n := h.rpcQueryCount(t, eventLedgerExistsSQL(fx2.NetworkScopeID, fx2.EventID)); n != 0 {
		t.Errorf("event_ledger row appeared for an entry that should have been withheld by a JetStream outage")
	}
	if !t.Failed() {
		h.withheldFixture = fx2
		h.withheldReceipt = receipt
	}

	if err := h.nats.EnableJetStream(); err != nil {
		t.Fatalf("re-enable jetstream after cut probe: %v", err)
	}

	deadline := time.Now().Add(natsCutTimeout)
	var landed int
	for time.Now().Before(deadline) {
		landed = h.rpcQueryCount(t, eventLedgerExistsSQL(fx2.NetworkScopeID, fx2.EventID))
		if landed == 1 {
			break
		}
		time.Sleep(pollInterval)
	}
	if landed != 1 {
		t.Fatalf("withheld entry never landed in event_ledger within %s after JetStream was re-enabled (count=%d); the gateway or core did not recover, so the rest of Group D, E and F cannot run against a live pipeline -- see %s, %s and %s in this test's undeclared outputs",
			natsCutTimeout, landed,
			h.preservedLogName(h.agent.stdoutPath), h.preservedLogName(h.gwProc.stderrPath), h.preservedLogName(h.coreProc.stderrPath))
	}
}

func (h *harness) testRedeliveryAfterLedgerRollback(t *testing.T) {
	h.requireJetStream(t)

	fx3, err := BuildSweepFixture([]byte(h.certSet.AgentComponentID))
	if err != nil {
		t.Fatalf("build fixture: %v", err)
	}
	h.prepareFixture(t, fx3)
	spoolID, err := edgerecord.NewUUIDv7()
	if err != nil {
		t.Fatalf("spool id: %v", err)
	}
	tlsCfg, err := h.certSet.AgentTLSConfig(h.gatewayServerName)
	if err != nil {
		t.Fatalf("agent tls config: %v", err)
	}

	h.armIngestProbe(t, fx3.EventID, probeBeforeCommit, 1, probeRaise)
	h.armIngestProbe(t, fx3.EventID, probeBeforeCommit, 2, probeHold)

	ack, err := h.sendOneRawFrame(context.Background(), t, tlsCfg, spoolID, 1, fx3.RecordBytes, fx3.RecordSHA256, 20*time.Second)
	if err != nil {
		t.Fatalf("send fixture: %v", err)
	}
	requireAcceptedAck(t, ack, spoolID, 1)

	h.waitIngestObservation(t, fx3.EventID, probeBeforeCommit, 2)

	storedSeq := h.requireOneStoredStateEdgePayload(t, fx3.RecordBytes)
	heldFloor := h.edgeRecordAckFloor(t)
	// Release in the same RPC so the open transaction need not survive
	// another release CLI startup after we have observed the rows.
	held := h.snapshotFixtureRowsThen(t, fx3, spoolID, releaseProbeExpr(fx3.EventID, probeBeforeCommit, 2))

	if heldFloor >= storedSeq {
		t.Errorf("durable ack floor %d reached stream sequence %d before any delivery committed; Core's StateConsumer acknowledged a rolled-back message", heldFloor, storedSeq)
	}
	if held != (fixtureRowSnapshot{}) {
		t.Errorf("committed rows while the redelivery is held = %+v, want none: the first transaction must have rolled back", held)
	}

	h.waitIngestObservation(t, fx3.EventID, probeTransactionResult, 1)
	wantObservations := []ingestObservation{
		{Point: probeBeforeCommit, N: 1, Tag: "ok:inserted"},
		{Point: probeBeforeCommit, N: 2, Tag: "ok:inserted"},
		{Point: probeTransactionResult, N: 1, Tag: "ok:inserted"},
	}
	if got := h.ingestObservations(t, fx3.EventID); !slices.Equal(got, wantObservations) {
		t.Fatalf("ingest probe recorded %+v, want %+v: only the first delivery may abort inside its transaction, and the released redelivery must be the one that commits", got, wantObservations)
	}
	want := fixtureRowSnapshot{Ledger: 1, Slots: 1, Batch: 1, Executions: 1, Hosts: len(fx3.Batch.Hosts)}
	if got := h.snapshotFixtureRows(t, fx3, spoolID); got != want {
		t.Errorf("snapshot after the redelivery committed = %+v, want %+v", got, want)
	}
	h.assertCommittedFixtureValues(t, fx3, spoolID, 1)

	deadline := time.Now().Add(pollTimeout)
	floor := h.edgeRecordAckFloor(t)
	for floor < storedSeq && time.Now().Before(deadline) {
		time.Sleep(pollInterval)
		floor = h.edgeRecordAckFloor(t)
	}
	if floor < storedSeq {
		t.Errorf("durable ack floor %d never reached stream sequence %d within %s after the redelivery committed", floor, storedSeq, pollTimeout)
	}
}

func (h *harness) testRedeliveryAfterCoreKill(t *testing.T) {
	h.requireJetStream(t)

	fx4, err := BuildSweepFixtureInScope(h.groupAFixture.NetworkScopeID, []byte(h.certSet.AgentComponentID))
	if err != nil {
		t.Fatalf("build fixture: %v", err)
	}
	h.prepareFixture(t, fx4)
	spoolID, err := edgerecord.NewUUIDv7()
	if err != nil {
		t.Fatalf("spool id: %v", err)
	}
	tlsCfg, err := h.certSet.AgentTLSConfig(h.gatewayServerName)
	if err != nil {
		t.Fatalf("agent tls config: %v", err)
	}
	h.armIngestProbe(t, fx4.EventID, probeBeforeCommit, 1, probeHold)

	ack, err := h.sendOneRawFrame(context.Background(), t, tlsCfg, spoolID, 1, fx4.RecordBytes, fx4.RecordSHA256, 20*time.Second)
	if err != nil {
		t.Fatalf("send fixture: %v", err)
	}
	requireAcceptedAck(t, ack, spoolID, 1)

	// Wait until that publish reaches Core and the probe holds its
	// first delivery before its commit, then SIGKILL core.
	// This is deliberately NOT ReleaseProcess.Stop: Stop runs the
	// release's graceful `stop` first, which allows a graceful drain, so
	// the redelivery path would never execute. Wait for the old process to exit
	// before reusing its health port and extracted release.
	h.waitIngestObservation(t, fx4.EventID, probeBeforeCommit, 1)
	storedSeq := h.requireOneStoredStateEdgePayload(t, fx4.RecordBytes)
	before := h.edgeRecordConsumerInfo(t)
	if floor := before.AckFloor.Stream; floor >= storedSeq {
		t.Fatalf("durable ack floor %d reached stream sequence %d while its only delivery is held before commit", floor, storedSeq)
	}
	deliveredAt, retryAt, err := firstRetryEligibility(before, storedSeq)
	if err != nil {
		t.Fatalf("first retry eligibility for sequence %d: %v", storedSeq, err)
	}
	core := h.coreProc
	if core == nil || core.cmd == nil || core.cmd.Process == nil {
		t.Fatal("core release has no OS process to SIGKILL")
	}
	logDir := filepath.Join(h.dir, "core-restart")
	if err := os.MkdirAll(logDir, 0o700); err != nil {
		t.Fatalf("create restart log directory: %v", err)
	}
	// Register before the kill so a failed exit, boot or later assertion
	// still identifies how much of the restart and observation ran.
	var obs ledgerPoll
	var readyAt time.Time
	killedAt := time.Now()
	defer func() {
		if !t.Failed() {
			return
		}
		end := readyAt
		if end.IsZero() {
			end = time.Now()
		}
		t.Logf("sequence %d: ready=%t, queries=%d, held=%s, restart=%s, observation=%s, ack wait=%s",
			storedSeq, !readyAt.IsZero(), obs.attempts, killedAt.Sub(deliveredAt), end.Sub(killedAt), obs.elapsed, retryAt.Sub(deliveredAt))
	}()
	if err := core.cmd.Process.Kill(); err != nil {
		t.Fatalf("SIGKILL core release: %v", err)
	}
	select {
	case <-core.exited:
	case <-time.After(releaseStopTimeout):
		t.Fatal("killed core did not exit")
	case <-t.Context().Done():
		t.Fatal(t.Context().Err())
	}

	restarted, err := StartExtractedRelease(
		t.Context(), core.RootDir, core.Name, logDir, h.coreEnv, core.HealthURL, 90*time.Second,
	)
	if err != nil {
		t.Fatalf("restart core release: %v", err)
	}
	// Registered on the HARNESS test, not this subtest: a subtest-scoped
	// Cleanup would stop the replacement core the moment this subtest
	// returns, and every later query (PositiveAckResolvesAndReclaimsSpool,
	// Groups E and F) would then hit a node that no longer exists.
	h.t.Cleanup(restarted.Stop)
	h.coreProc = restarted
	readyAt = time.Now()
	sql := eventLedgerExistsSQL(fx4.NetworkScopeID, fx4.EventID)
	// Later groups use the gateway and probe. This redelivery already lives in
	// STATE_V1 and needs neither, so observe it before doing either setup RPC.
	defer h.installIngestProbe(t)
	defer h.connectTrustCore(t)
	defer func() {
		if obs.count != 1 {
			t.Errorf("sequence %d after Core restart: ledger rows=%d\n%s", storedSeq, obs.count, h.pipelineDiagnostics(t))
		}
	}()
	pollLedgerRow(retryAt, &obs, func() int {
		return h.rpcQueryCount(t, sql)
	})
	if obs.count != 1 {
		return
	}
	h.assertSweepDomain(t, fx4)
	h.requireConsumedWithoutRepublish(t, storedSeq)
}

func (h *harness) testPositiveAckResolvesAndReclaimsSpool(t *testing.T) {
	h.assertCumulativeDeliveryAck(t)

	// The agent's runs that carried these entries ended in the earlier
	// groups, and a drained spool logs no further runs, so read the whole
	// log.
	highest := max(h.groupAReceipt.Sequence, h.withheldReceipt.Sequence)

	// Negative control: NATSCutAfterSpoolCommit must have seen its entry
	// stay on the read path while its ack was withheld. Without that, a
	// sender that reclaims on send rather than on a terminal disposition
	// would pass every check below.
	if h.withheldFixture == nil {
		t.Fatal("NATSCutAfterSpoolCommit did not confirm a withheld entry stays unreclaimed; reclaim-only-after-terminal-disposition is unproven")
	}

	// Every agent-spool entry has a terminal ACCEPTED disposition: the
	// committed delivery slot binds (spool, sequence) to exactly the bytes
	// appended at that sequence. Only Group A and NATSCutAfterSpoolCommit
	// append to the agent's spool.
	accepted := []acceptedFixture{
		{receipt: h.groupAReceipt, fixture: h.groupAFixture},
		{receipt: h.withheldReceipt, fixture: h.withheldFixture},
	}
	for _, accepted := range accepted {
		fxN, receipt := accepted.fixture, accepted.receipt
		slotRow := h.rpcQueryRow(t, deliverySlotSQL(fxN.NetworkScopeID, []byte(h.certSet.AgentComponentID), receipt.Generation.SpoolID, receipt.Sequence))
		if !strings.Contains(slotRow, hexInspect(fxN.RecordSHA256)) {
			t.Errorf("agent spool %x sequence %d has no committed delivery slot for its record (row=%s, want digest=%x)", receipt.Generation.SpoolID, receipt.Sequence, slotRow, fxN.RecordSHA256)
		}
	}

	h.waitAgentSenderRuns(t, 0, pollTimeout,
		fmt.Sprintf("a successful sender run with remote_resolved_through >= %d", highest),
		func(runs []agentSenderRun) bool {
			for _, run := range runs {
				if !run.Failed && run.RemoteResolvedThrough >= highest {
					return true
				}
			}
			return false
		})

	// The positive ack is persisted as terminal evidence before the run
	// ends, so a fresh handle sees every accepted entry resolved and off
	// the public read path.
	h.withAgentStorage(t, func(storage *agent.RecordSpool) {
		requireAcceptedGenerations(t, storage, accepted)
	})

	if n := h.rpcQueryCount(t, eventLedgerExistsSQL(h.groupAFixture.NetworkScopeID, h.groupAFixture.EventID)); n != 1 {
		t.Errorf("expected Group A's fixture to still be committed (remote progress), got count=%d", n)
	}
}
