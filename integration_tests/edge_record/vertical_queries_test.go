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
	"encoding/hex"
	"fmt"
	"strconv"
	"strings"
	"testing"

	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

// ---------------------------------------------------------------------------
// Shared CNPG query helpers (via the CORE release's OWN already-configured
// Ecto.Repo, over `bin/serviceradar_core_elx rpc` -- see releases.go's
// ReleaseProcess.RPC doc comment for why this, and not a bespoke Go CNPG
// client, is the harness's query path).
// ---------------------------------------------------------------------------

// uuidLiteral renders b (a 16-byte UUID) as a Postgres UUID literal.
func uuidLiteral(b []byte) string {
	h := hex.EncodeToString(b)
	return fmt.Sprintf("'%s-%s-%s-%s-%s'::uuid", h[0:8], h[8:12], h[12:16], h[16:20], h[20:32])
}

// byteaLiteral renders b as a Postgres ”::bytea literal.
func byteaLiteral(b []byte) string {
	return fmt.Sprintf("'\\x%s'::bytea", hex.EncodeToString(b))
}

// rpcQueryCount runs one Elixir expression over the core release's Repo and
// returns the resulting integer, for existence/row-count checks. sql MUST be
// a single SELECT whose first column is an integer.
func (h *harness) rpcQueryCount(t *testing.T, sql string) int {
	t.Helper()
	expr := fmt.Sprintf(
		`%%Postgrex.Result{rows: [[n]]} = ServiceRadar.Repo.query!(%q, []); IO.puts(n)`,
		sql,
	)
	out, err := h.coreProc.RPC(t.Context(), expr, rpcTimeout)
	if err != nil {
		t.Fatalf("rpc query count failed: %v\nsql: %s", err, sql)
	}
	var n int
	if _, err := fmt.Sscanf(strings.TrimSpace(out), "%d", &n); err != nil {
		t.Fatalf("rpc query count: unparsable output %q for sql %s: %v", out, sql, err)
	}
	return n
}

// rpcQueryRow runs sql (expected to return exactly zero or one row) and
// returns its columns rendered as Elixir `inspect/1` text via RPC, or "" if
// no row matched. Used for field-by-field assertions where a plain count
// isn't enough.
func (h *harness) rpcQueryRow(t *testing.T, sql string) string {
	t.Helper()
	expr := fmt.Sprintf(
		`case ServiceRadar.Repo.query!(%q, []) do %%Postgrex.Result{rows: [row]} -> IO.puts(inspect(row)); %%Postgrex.Result{rows: []} -> IO.puts("NONE") end`,
		sql,
	)
	out, err := h.coreProc.RPC(t.Context(), expr, rpcTimeout)
	if err != nil {
		t.Fatalf("rpc query row failed: %v\nsql: %s", err, sql)
	}
	return strings.TrimSpace(out)
}

func eventLedgerExistsSQL(networkScopeID, eventID []byte) string {
	return fmt.Sprintf(
		"SELECT count(*) FROM platform.event_ledger WHERE network_scope_id = %s AND event_id = %s",
		uuidLiteral(networkScopeID), uuidLiteral(eventID),
	)
}

func deliverySlotSQL(networkScopeID, authenticatedAgentID, spoolID []byte, sequence uint64) string {
	return fmt.Sprintf(
		"SELECT record_sha256, event_id FROM platform.edge_delivery_slots WHERE network_scope_id = %s AND authenticated_agent_id = %s AND spool_id = %s AND sequence = %d",
		uuidLiteral(networkScopeID), byteaLiteral(authenticatedAgentID), uuidLiteral(spoolID), sequence,
	)
}

// fixtureRowSnapshot counts ledger and sweep rows owned by a fixture's immutable IDs.
type fixtureRowSnapshot struct {
	Ledger, Slots, Batch, Executions, Hosts int
}

// snapshotFixtureRows takes ledger and domain counts in one rpc call, so a probe that
// holds a delivery inside its CNPG transaction can snapshot while it holds.
func (h *harness) snapshotFixtureRows(t *testing.T, fx *FixtureRecord, spoolID []byte) fixtureRowSnapshot {
	t.Helper()
	return h.snapshotFixtureRowsThen(t, fx, spoolID, "")
}

func (h *harness) snapshotFixtureRowsThen(t *testing.T, fx *FixtureRecord, spoolID []byte, afterSnapshot string) fixtureRowSnapshot {
	t.Helper()
	expr := fmt.Sprintf(
		`[%q, %q, %q, %q, %q] |> Enum.map(fn sql -> %%Postgrex.Result{rows: [[n]]} = ServiceRadar.Repo.query!(sql, []); n end) |> Enum.join(",") |> IO.puts()`,
		eventLedgerExistsSQL(fx.NetworkScopeID, fx.EventID),
		fmt.Sprintf(
			"SELECT count(*) FROM platform.edge_delivery_slots WHERE network_scope_id = %s AND spool_id = %s",
			uuidLiteral(fx.NetworkScopeID), uuidLiteral(spoolID),
		),
		fmt.Sprintf(
			"SELECT count(*) FROM platform.edge_sweep_batch_slots WHERE network_scope_id = %s AND execution_id = %s",
			uuidLiteral(fx.NetworkScopeID), uuidLiteral(fx.ExecutionID),
		),
		fmt.Sprintf("SELECT count(*) FROM platform.sweep_group_executions WHERE id = %s", uuidLiteral(fx.ExecutionID)),
		fmt.Sprintf("SELECT count(*) FROM platform.sweep_host_results WHERE execution_id = %s", uuidLiteral(fx.ExecutionID)),
	)
	out, err := h.coreProc.RPC(t.Context(), expr+"\n"+afterSnapshot, rpcTimeout)
	if err != nil {
		t.Fatalf("rpc fixture row snapshot: %v", err)
	}

	fields := strings.Split(strings.TrimSpace(out), ",")
	if len(fields) != 5 {
		t.Fatalf("rpc fixture row snapshot: unparsable output %q", out)
	}
	counts := make([]int, len(fields))
	for i, field := range fields {
		n, err := strconv.Atoi(field)
		if err != nil {
			t.Fatalf("rpc fixture row snapshot: unparsable output %q: %v", out, err)
		}
		counts[i] = n
	}
	return fixtureRowSnapshot{Ledger: counts[0], Slots: counts[1], Batch: counts[2], Executions: counts[3], Hosts: counts[4]}
}

// hostResultVersions renders the tuple version (ctid and xmin) of every sweep_host_results
// row of fx's execution. The domain writes upsert, so a re-applied projection leaves the row
// counts unchanged; it cannot leave the tuple versions unchanged.
func (h *harness) hostResultVersions(t *testing.T, fx *FixtureRecord) string {
	t.Helper()
	return h.rpcQueryRow(t, fmt.Sprintf(
		"SELECT string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ip) FROM platform.sweep_host_results WHERE execution_id = %s",
		uuidLiteral(fx.ExecutionID),
	))
}

// requireAcceptedAck fails t unless msg is an EdgeDeliveryAckV1 resolving
// sequence on spoolID as ACCEPTED_AUTHORITATIVE, the disposition the gateway
// writes only after a durable JetStream PubAck.
func requireAcceptedAck(t *testing.T, msg *edgev1.EdgeRecordServerMessage, spoolID []byte, sequence uint64) {
	t.Helper()
	requireSingleDisposition(t, msg, spoolID, sequence,
		edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE)
}

// requireSingleDisposition fails t unless msg is an EdgeDeliveryAckV1
// resolving exactly sequence on spoolID as kind, and returns that
// disposition.
func requireSingleDisposition(
	t *testing.T, msg *edgev1.EdgeRecordServerMessage, spoolID []byte, sequence uint64,
	kind edgev1.EdgeRecordDispositionKind,
) *edgev1.EdgeRecordDisposition {
	t.Helper()
	ack := msg.GetAck()
	if ack == nil {
		t.Fatalf("expected an EdgeDeliveryAckV1, got %T", msg.GetPayload())
	}
	if !bytes.Equal(ack.GetSpoolId(), spoolID) || ack.GetResolvedThroughSequence() != sequence {
		t.Fatalf("ack spool_id/resolved_through_sequence = %x/%d, want %x/%d",
			ack.GetSpoolId(), ack.GetResolvedThroughSequence(), spoolID, sequence)
	}
	disps := ack.GetDispositions()
	if len(disps) != 1 || disps[0].GetSequence() != sequence || disps[0].GetKind() != kind {
		t.Fatalf("ack dispositions = %v, want one %s for sequence %d", disps, kind, sequence)
	}
	return disps[0]
}
