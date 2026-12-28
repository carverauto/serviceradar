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
	"bytes"
	"context"
	"encoding/hex"
	"fmt"
	"strings"
	"testing"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/status"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

const missingLedgerRow = "NONE"

// ---------------------------------------------------------------------------
// Group A: production composition and trust.
//
// Proves: the positive fixture reaches the Rust telemetry writer through
// the real mTLS gRPC service, the real gateway publish pipeline, and the
// real JetStream route; its ledger/slot and sweep-domain rows are absent before the send and
// exactly present (matching independently-computed expected values)
// afterward; and a client authenticated with the WRONG SPIFFE component
// type is refused at the mTLS/identity gate before any frame is even sent,
// with no side effect on the ledger.
// ---------------------------------------------------------------------------
func (h *harness) testGroupA(t *testing.T) {
	fx, err := BuildSweepFixture([]byte(h.certSet.AgentComponentID))
	if err != nil {
		t.Fatalf("build fixture: %v", err)
	}
	h.prepareFixture(t, fx)
	h.groupAFixture = fx

	// Absent before.
	if n := h.rpcQueryCount(t, eventLedgerExistsSQL(fx.NetworkScopeID, fx.EventID)); n != 0 {
		t.Fatalf("event_ledger row already present before send (count=%d) -- fixture ids not fresh", n)
	}

	// Hold the delivery after its transaction commits and before the writer
	// acknowledges it, so Group B can compare the stored body: the WorkQueue
	// source stream removes the message once acknowledged.
	h.armIngestProbe(t, fx.EventID, probeTransactionResult, 1, probeHold)

	receipt := h.appendAgentSpool(t, fx)
	seq := receipt.Sequence
	h.groupAReceipt = receipt
	h.spoolID = bytes.Clone(receipt.Generation.SpoolID)
	if seq != 1 {
		t.Fatalf("expected first spool append to get sequence 1, got %d", seq)
	}

	// A gateway PubAck alone cannot establish that Core committed the row.
	deadline := time.Now().Add(pollTimeout)
	var lastCount int
	for time.Now().Before(deadline) {
		lastCount = h.rpcQueryCount(t, eventLedgerExistsSQL(fx.NetworkScopeID, fx.EventID))
		if lastCount == 1 {
			break
		}
		time.Sleep(pollInterval)
	}
	if lastCount != 1 {
		t.Fatalf("event_ledger row for fixture never appeared within %s (last count=%d); see %s, %s, %s and %s in this test's undeclared outputs (outputs.zip)",
			pollTimeout, lastCount,
			h.preservedLogName(h.agent.stderrPath), h.preservedLogName(h.gwProc.stderrPath),
			h.preservedLogName(h.twProc.stderrPath), h.preservedLogName(h.coreProc.stderrPath))
	}

	h.waitIngestObservation(t, fx.EventID, probeTransactionResult, 1)
	h.groupAStoredBytes = h.onlyStoredStateEdgePayload(t)
	h.releaseIngestProbe(t, fx.EventID, probeTransactionResult, 1)

	h.assertCommittedFixtureValues(t, fx, h.spoolID, seq)

	h.testMismatchedIdentityControl(t, fx)
}

// assertCommittedFixtureValues matches every committed row fx's keys touch
// against independently computed expected values: the event_ledger digests,
// the delivery-slot binding at (spoolID, sequence), the sweep-batch-slot row
// counts, and the sweep domain rows. Groups A, C and D share it so
// "the same exact expected values" means the same checks in each.
func (h *harness) assertCommittedFixtureValues(t *testing.T, fx *FixtureRecord, spoolID []byte, sequence uint64) {
	t.Helper()

	ledgerSQL := fmt.Sprintf(
		"SELECT semantic_envelope_sha256, record_sha256 FROM platform.event_ledger WHERE network_scope_id = %s AND event_id = %s",
		uuidLiteral(fx.NetworkScopeID), uuidLiteral(fx.EventID),
	)
	slotSQL := deliverySlotSQL(fx.NetworkScopeID, []byte(h.certSet.AgentComponentID), spoolID, sequence)
	batchSQL := fmt.Sprintf(
		"SELECT format('%%s/%%s', projected_row_count, committed_row_count) FROM platform.edge_sweep_batch_slots WHERE network_scope_id = %s AND execution_id = %s AND execution_shard = %d AND assignment_epoch = %d AND batch_sequence = %d",
		uuidLiteral(fx.NetworkScopeID), uuidLiteral(fx.ExecutionID), fx.ExecutionShard, fx.AssignmentEpoch, fx.BatchSequence,
	)

	// Run all three row lookups in a single release RPC to avoid booting three
	// separate ephemeral BEAM nodes on every committed-fixture check.
	expr := fmt.Sprintf(
		`[%q, %q, %q] |> Enum.map(fn sql -> case ServiceRadar.Repo.query!(sql, []) do %%Postgrex.Result{rows: [row]} -> inspect(row, limit: :infinity); %%Postgrex.Result{rows: []} -> "NONE" end end) |> Enum.join("\n---ROW---\n") |> IO.puts()`,
		ledgerSQL, slotSQL, batchSQL,
	)
	out, err := h.coreProc.RPC(t.Context(), expr, rpcTimeout)
	if err != nil {
		t.Fatalf("rpc committed fixture values failed: %v", err)
	}
	rows := strings.Split(out, "\n---ROW---\n")
	if len(rows) != 3 {
		t.Fatalf("rpc committed fixture values: expected 3 rows, got %d (%q)", len(rows), out)
	}
	row, slotRow, batchRow := strings.TrimSpace(rows[0]), strings.TrimSpace(rows[1]), strings.TrimSpace(rows[2])

	if !strings.Contains(row, hexInspect(fx.SemanticEnvelopeSHA256)) {
		t.Errorf("event_ledger.semantic_envelope_sha256 mismatch: row=%s want digest=%x", row, fx.SemanticEnvelopeSHA256)
	}
	if !strings.Contains(row, hexInspect(fx.RecordSHA256)) {
		t.Errorf("event_ledger.record_sha256 mismatch: row=%s want digest=%x", row, fx.RecordSHA256)
	}

	if !strings.Contains(slotRow, hexInspect(fx.RecordSHA256)) {
		t.Errorf("edge_delivery_slots.record_sha256 mismatch: row=%s want digest=%x", slotRow, fx.RecordSHA256)
	}

	if batchRow == missingLedgerRow {
		t.Fatalf("edge_sweep_batch_slots row missing for fixture's batch coordinate")
	}
	wantCounts := fmt.Sprintf("[\"%d/%d\"]", fx.ProjectedRowCount, fx.ProjectedRowCount)
	if batchRow != wantCounts {
		t.Errorf("edge_sweep_batch_slots projected/committed row count mismatch: row=%s want both=%d", batchRow, fx.ProjectedRowCount)
	}

	h.assertSweepDomain(t, fx)
}

// hexInspect renders b the way Elixir's inspect/1 shows a binary column
// value fetched via Postgrex when it happens to print as a plain string --
// Postgrex actually returns raw binaries, which `inspect/1` renders as
// `<<1, 2, 3>>`; matching on the hex digest as a raw substring is fragile
// across encodings, so this helper renders the byte-list form Postgrex/
// Elixir's inspect emits for a `:binary` column instead.
func hexInspect(b []byte) string {
	parts := make([]string, len(b))
	for i, v := range b {
		parts[i] = fmt.Sprintf("%d", v)
	}
	return strings.Join(parts, ", ")
}

// testMismatchedIdentityControl sends the SAME fixture record over a
// SEPARATE raw gRPC session authenticated with the mismatched-identity
// client certificate (SPIFFE component_type=desktop). This is expected to
// be refused with permission_denied at lane_open, BEFORE any delivery_frame
// is even accepted: edge_record_ingest_server.ex resolves the certificate on
// the stream's very first message, and
// ComponentIdentityResolver.resolve_edge_identity/3 refuses a SPIFFE id
// naming a role other than agent as an identity conflict.
func (h *harness) testMismatchedIdentityControl(t *testing.T, fx *FixtureRecord) {
	t.Helper()

	tlsCfg, err := h.certSet.MismatchTLSConfig(h.gatewayServerName)
	if err != nil {
		t.Fatalf("mismatch tls config: %v", err)
	}

	conn, err := grpc.NewClient(h.gatewayAddr, grpc.WithTransportCredentials(credentials.NewTLS(tlsCfg)))
	if err != nil {
		t.Fatalf("dial gateway with mismatched identity: %v", err)
	}
	defer func() { _ = conn.Close() }()

	client := edgev1.NewEdgeRecordIngestServiceClient(conn)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	stream, err := client.Stream(ctx)
	if err != nil {
		t.Fatalf("open mismatched-identity stream: %v", err)
	}

	spoolID, err := edgerecord.NewUUIDv7()
	if err != nil {
		t.Fatalf("mismatch probe spool id: %v", err)
	}
	nonce := make([]byte, 32)
	open := &edgev1.EdgeRecordLaneOpen{
		RouteProfile:            edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
		TrafficClass:            edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
		SpoolId:                 spoolID,
		SequenceBase:            1,
		FirstUnresolvedSequence: 1,
		SessionNonce:            nonce,
		RequestedByteCredits:    1 << 20,
		RequestedFrameCredits:   8,
	}
	if err := stream.Send(&edgev1.EdgeRecordClientMessage{Payload: &edgev1.EdgeRecordClientMessage_LaneOpen{LaneOpen: open}}); err != nil {
		t.Fatalf("send lane_open with mismatched identity: %v", err)
	}

	_, recvErr := stream.Recv()
	if recvErr == nil {
		t.Fatalf("expected mismatched-identity lane_open to be refused, got a successful reply")
	}
	st, ok := status.FromError(recvErr)
	if !ok || st.Code() != codes.PermissionDenied {
		t.Fatalf("expected PermissionDenied for mismatched identity, got: %v", recvErr)
	}

	// No side effect: no new ledger row for this fixture's identity beyond
	// what Group A's own (valid) send already created.
	if n := h.rpcQueryCount(t, eventLedgerExistsSQL(fx.NetworkScopeID, fx.EventID)); n != 1 {
		t.Errorf("mismatched-identity control had a side effect on event_ledger row count: got %d, want 1 (Group A's own row, unchanged)", n)
	}
}

// ---------------------------------------------------------------------------
// Group B: exact bytes.
//
// Proves: the exact bytes Group A handed to RecordSpool.AppendPrepared equal the exact
// bytes JetStream stored for the SAME committed record, read independently
// over a fresh NATS connection while the probe held that delivery
// committed but unacknowledged (see testGroupA). The agent's sender read the record back through the
// spool's public read path to send it, and the sender reclaims a record
// once its acceptance is persisted, so the JetStream copy is what that read
// returned: a verbatim match proves the spool stored and read it unchanged.
// ---------------------------------------------------------------------------
func (h *harness) testGroupB(t *testing.T) {
	fx := h.groupAFixture
	if fx == nil {
		t.Skip("Group A fixture unavailable")
	}

	if h.groupAStoredBytes == nil {
		t.Fatal("Group A did not read its stored JetStream message")
	}
	if !bytes.Equal(fx.RecordBytes, h.groupAStoredBytes) {
		t.Errorf("appended bytes and JetStream-read bytes differ: appended=%d bytes, jetstream=%d bytes", len(fx.RecordBytes), len(h.groupAStoredBytes))
	}
}

// ---------------------------------------------------------------------------
// Group C: idempotent CNPG transaction.
//
// Both sub-probes go through the production JetStream consumer, and neither
// calls a processor function directly:
//
//  1. Redelivery. A fresh fixture is published once over a real gRPC session.
//     The ingest probe (installIngestProbe) holds its FIRST delivery inside
//     the ledger batch after the CNPG transaction committed and before
//     the pipeline acknowledged the message, and the first-commit snapshot is
//     taken there. Once released, the probe raises, so the batch fails, the
//     production pipeline NAKs the message, and JetStream redelivers the SAME
//     stored message to the SAME durable consumer. That second entry into the
//     ledger path must report :replay and leave the snapshot unchanged. The
//     stream holds exactly one message carrying the fixture's bytes while
//     the first delivery is held, and after the replay is acknowledged the
//     WorkQueue stream has removed it with no later sequence stored, so the
//     second entry is a consumer redelivery, not a publish-time duplicate.
//  2. Conflict. A second valid frame reusing the agent's (spool_id, sequence)
//     delivery slot with different record content is sent over a new real
//     gRPC session. The gateway accepts it: its PubAck is durable, and
//     Nats-Msg-Id binds record_sha256, so JetStream does not deduplicate it.
//     The ledger transaction must end with
//     {:delivery_slot_conflict, existing} naming the first binding's
//     record_sha256, before any later write. The first binding stays
//     unchanged and no row appears for the conflicting content.
//
// ---------------------------------------------------------------------------
func (h *harness) testGroupC(t *testing.T) {
	fx := h.groupAFixture
	if fx == nil {
		t.Skip("Group A fixture unavailable")
	}

	tlsCfg, err := h.certSet.AgentTLSConfig(h.gatewayServerName)
	if err != nil {
		t.Fatalf("agent tls config: %v", err)
	}

	t.Run("Redelivery", func(t *testing.T) {
		fxC, err := BuildSweepFixture([]byte(h.certSet.AgentComponentID))
		if err != nil {
			t.Fatalf("build fixture: %v", err)
		}
		h.prepareFixture(t, fxC)
		spoolID, err := edgerecord.NewUUIDv7()
		if err != nil {
			t.Fatalf("spool id: %v", err)
		}

		h.armIngestProbe(t, fxC.EventID, probeTransactionResult, 1, probeHoldThenRaise)

		before := h.snapshotFixtureRows(t, fxC, spoolID)
		if before != (fixtureRowSnapshot{}) {
			t.Fatalf("before snapshot = %+v, want no rows for a fresh fixture", before)
		}

		ack, err := h.sendOneRawFrame(context.Background(), t, tlsCfg, spoolID, 1, fxC.RecordBytes, fxC.RecordSHA256, 20*time.Second)
		if err != nil {
			t.Fatalf("send fixture: %v", err)
		}
		requireAcceptedAck(t, ack, spoolID, 1)

		first := h.waitIngestObservation(t, fxC.EventID, probeTransactionResult, 1)
		if first.Tag != "ok:inserted" {
			t.Fatalf("first delivery ended with %q, want ok:inserted", first.Tag)
		}

		want := fixtureRowSnapshot{Ledger: 1, Slots: 1, Batch: 1, Executions: 1, Hosts: len(fxC.Batch.Hosts)}
		firstCommit := h.snapshotFixtureRows(t, fxC, spoolID)
		if firstCommit != want {
			t.Fatalf("first-commit snapshot = %+v, want %+v", firstCommit, want)
		}
		h.assertCommittedFixtureValues(t, fxC, spoolID, 1)
		firstVersions := h.hostResultVersions(t, fxC)
		if firstVersions == "[nil]" {
			t.Fatalf("first commit wrote no sweep_host_results rows")
		}
		storedSeq := h.requireOneStoredStateEdgePayload(t, fxC.RecordBytes)

		h.releaseIngestProbe(t, fxC.EventID, probeTransactionResult, 1)

		second := h.waitIngestObservation(t, fxC.EventID, probeTransactionResult, 2)
		if second.Tag != "ok:replay" {
			t.Fatalf("redelivery ended with %q, want ok:replay", second.Tag)
		}

		secondDelivery := h.snapshotFixtureRows(t, fxC, spoolID)
		if secondDelivery != firstCommit {
			t.Errorf("second-delivery snapshot = %+v, want the first-commit snapshot %+v", secondDelivery, firstCommit)
		}
		if got := h.hostResultVersions(t, fxC); got != firstVersions {
			t.Errorf("redelivery rewrote sweep_host_results: versions %s, want the first commit's %s", got, firstVersions)
		}
		h.assertCommittedFixtureValues(t, fxC, spoolID, 1)
		h.requireConsumedWithoutRepublish(t, storedSeq)
	})

	t.Run("Conflict", func(t *testing.T) {
		conflictFx, err := BuildConflictingSweepFixture(fx.NetworkScopeID, []byte(h.certSet.AgentComponentID))
		if err != nil {
			t.Fatalf("build conflicting fixture: %v", err)
		}
		h.prepareFixture(t, conflictFx)

		agentID := []byte(h.certSet.AgentComponentID)
		beforeSlot := h.rpcQueryRow(t, deliverySlotSQL(fx.NetworkScopeID, agentID, h.spoolID, h.groupAReceipt.Sequence))
		if beforeSlot == missingLedgerRow {
			t.Fatalf("Group A's delivery-slot binding is missing before the conflict probe")
		}

		ack, err := h.sendOneRawFrame(
			context.Background(), t, tlsCfg, h.spoolID, h.groupAReceipt.Sequence, conflictFx.RecordBytes, conflictFx.RecordSHA256, 20*time.Second,
		)
		for deadline := time.Now().Add(inFlightTimeout); status.Code(err) == codes.AlreadyExists && time.Now().Before(deadline); {
			time.Sleep(pollInterval)
			ack, err = h.sendOneRawFrame(
				context.Background(), t, tlsCfg, h.spoolID, h.groupAReceipt.Sequence, conflictFx.RecordBytes, conflictFx.RecordSHA256, 20*time.Second,
			)
		}
		if err != nil {
			t.Fatalf("conflicting frame was refused before JetStream publication: %v", err)
		}
		requireAcceptedAck(t, ack, h.spoolID, h.groupAReceipt.Sequence)

		outcome := h.waitIngestObservation(t, conflictFx.EventID, probeTransactionResult, 1)
		if want := "error:delivery_slot_conflict:" + hex.EncodeToString(fx.RecordSHA256); outcome.Tag != want {
			t.Fatalf("conflicting frame ended with %q, want %q", outcome.Tag, want)
		}
		for _, o := range h.ingestObservations(t, conflictFx.EventID) {
			if o.Point == probeBeforeCommit {
				t.Errorf("conflicting frame completed its writes (%+v); the slot conflict must stop it first", o)
			}
		}

		if n := h.rpcQueryCount(t, eventLedgerExistsSQL(fx.NetworkScopeID, conflictFx.EventID)); n != 0 {
			t.Errorf("conflicting fixture's event_id leaked an event_ledger row (count=%d); conflict should roll back the whole transaction", n)
		}
		if n := h.rpcQueryCount(t, fmt.Sprintf(
			"SELECT count(*) FROM platform.edge_sweep_batch_slots WHERE network_scope_id = %s AND execution_id = %s",
			uuidLiteral(conflictFx.NetworkScopeID), uuidLiteral(conflictFx.ExecutionID),
		)); n != 0 {
			t.Errorf("conflicting fixture leaked an edge_sweep_batch_slots row (count=%d)", n)
		}

		conflictRows := h.snapshotFixtureRows(t, conflictFx, h.spoolID)
		if conflictRows.Executions != 0 || conflictRows.Hosts != 0 {
			t.Errorf("conflicting fixture leaked sweep domain state: %+v", conflictRows)
		}

		afterSlot := h.rpcQueryRow(t, deliverySlotSQL(fx.NetworkScopeID, agentID, h.spoolID, h.groupAReceipt.Sequence))
		if afterSlot != beforeSlot {
			t.Errorf("edge_delivery_slots binding changed after conflicting frame: before=%s after=%s (first binding must stay immutable)", beforeSlot, afterSlot)
		}
	})
}
