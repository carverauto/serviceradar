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
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	"google.golang.org/protobuf/proto"
)

// Offline fixture access shares the production facade, but never a live writer.
// Start after Close, including on the first write before any agent has run.
func (h *harness) withAgentStorage(tb testing.TB, visit func(*agent.RecordSpool)) {
	tb.Helper()
	initial := !h.agent.started
	h.agent.Stop()

	// Never send Hello if the first fixture aborts. Restore an existing
	// sender even if an offline assertion aborts a later visit.
	visited := false
	defer func() {
		if initial && !visited {
			return
		}
		if err := h.agent.Start(); err != nil {
			if initial {
				tb.Fatalf("start agent: %v", err)
			}
			tb.Errorf("restart agent after offline storage access: %v", err)
		}
	}()

	storage, err := openFixtureStorage(h.agent.SpoolDir)
	if err != nil {
		tb.Fatalf("open agent storage: %v", err)
	}
	defer func() {
		if err := storage.Close(); err != nil {
			tb.Errorf("close agent storage: %v", err)
		}
	}()
	visit(storage)
	visited = true
}

func openFixtureStorage(dir string) (*agent.RecordSpool, error) {
	allocator, err := spool.NewAllocator(spool.AllocatorConfig{Capacity: 1 << 30, MinFree: 1 << 20, MaxConcurrentRecoveries: 1, Recovery: spool.DefaultRecoveryFootprint()})
	if err != nil {
		return nil, err
	}
	return agent.OpenRecordSpool(dir, allocator)
}

func appendFixtureStorage(storage *agent.RecordSpool, body []byte, trust *edgerecord.TrustSnapshot) (spool.Receipt, error) {
	storage.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })
	prepared, err := storage.PrepareRecord(body)
	if err != nil {
		return spool.Receipt{}, err
	}
	return storage.AppendPrepared("vertical-slice-fixture", prepared)
}

func (h *harness) appendAgentSpool(t *testing.T, fixture *FixtureRecord) spool.Receipt {
	t.Helper()
	// Fetch the actual persisted authority/fences from the isolated core release.
	// The fixture's partition UUID is also its network scope UUID; the agent
	// snapshot is keyed by that partition's slug, as the config generator keys it.
	expr := fmt.Sprintf(`
 scope = Base.decode64!(%q) |> Ecto.UUID.load!()
 partition = ServiceRadar.Repo.get!(ServiceRadar.Infrastructure.Partition, scope)
 {:ok, trust} = ServiceRadar.Edge.RecordTrust.agent_snapshot(%q, partition.slug)
 IO.puts("FIXTURE_TRUST:" <> Base.encode64(Jason.encode!(trust)))
 `, base64.StdEncoding.EncodeToString(fixture.NetworkScopeID), h.certSet.AgentComponentID)
	out, err := h.coreProc.RPC(t.Context(), expr, rpcTimeout)
	if err != nil {
		t.Fatalf("read core fixture trust: %v", err)
	}
	var raw []byte
	for _, line := range strings.Split(out, "\n") {
		if strings.HasPrefix(line, "FIXTURE_TRUST:") {
			raw, err = base64.StdEncoding.DecodeString(strings.TrimPrefix(line, "FIXTURE_TRUST:"))
			break
		}
	}
	if err != nil || len(raw) == 0 {
		t.Fatalf("core returned no valid fixture trust: %v", err)
	}
	trust, err := edgerecord.ParseTrustDocument(raw, []byte(h.certSet.AgentComponentID), 1)
	if err != nil {
		t.Fatalf("parse core fixture trust: %v", err)
	}
	var receipt spool.Receipt
	h.withAgentStorage(t, func(storage *agent.RecordSpool) {
		receipt, err = appendFixtureStorage(storage, fixture.RecordBytes, trust)
		if err != nil {
			t.Fatalf("typed fixture append: %v", err)
		}
	})
	return receipt
}

type acceptedFixture struct {
	receipt spool.Receipt
	fixture *FixtureRecord
}

func fixtureSource(t *testing.T, storage *agent.RecordSpool, receipt spool.Receipt) agent.RecordSource {
	t.Helper()
	var cursor agent.RecordSpoolCursor
	for {
		source, ok := storage.NextSource(&cursor)
		if !ok {
			break
		}
		if bytes.Equal(source.Identity.SpoolID, receipt.Generation.SpoolID) {
			if !reflect.DeepEqual(source.Identity, receipt.Generation) {
				t.Fatalf("frozen generation identity changed: got %+v, want %+v", source.Identity, receipt.Generation)
			}
			return source.Source
		}
	}
	t.Fatalf("generation %x missing from production inventory", receipt.Generation.SpoolID)
	return nil
}

func (h *harness) requireSpoolEntryUnreclaimed(t *testing.T, receipt spool.Receipt, fixture *FixtureRecord) {
	t.Helper()
	h.withAgentStorage(t, func(storage *agent.RecordSpool) {
		source := fixtureSource(t, storage, receipt)
		if resolved := source.Resolved(); resolved >= receipt.Sequence {
			t.Errorf("generation %x resolved %d covers withheld sequence %d", receipt.Generation.SpoolID, resolved, receipt.Sequence)
		}
		found := false
		if err := source.ScanFrom(0, func(record spool.Record) bool {
			if record.Sequence == receipt.Sequence {
				found = true
				if !bytes.Equal(record.EventID, fixture.EventID) || !bytes.Equal(record.Body, fixture.RecordBytes) {
					t.Error("withheld slot does not contain the exact fixture bytes")
				}
			}
			return true
		}); err != nil {
			t.Fatalf("scan withheld generation: %v", err)
		}
		if !found {
			t.Errorf("withheld generation %x sequence %d is absent from sender read path", receipt.Generation.SpoolID, receipt.Sequence)
		}
	})
}

func requireAcceptedGenerations(t *testing.T, storage *agent.RecordSpool, accepted []acceptedFixture) {
	t.Helper()
	type slot struct {
		generation string
		sequence   uint64
	}
	known := make(map[slot]bool, len(accepted))
	for _, fixture := range accepted {
		known[slot{string(fixture.receipt.Generation.SpoolID), fixture.receipt.Sequence}] = true
		source := fixtureSource(t, storage, fixture.receipt)
		if source.Resolved() < fixture.receipt.Sequence {
			t.Errorf("generation %x sequence %d has no durable terminal resolution", fixture.receipt.Generation.SpoolID, fixture.receipt.Sequence)
		}
	}
	var cursor agent.RecordSpoolCursor
	for {
		generation, ok := storage.NextSource(&cursor)
		if !ok {
			break
		}
		highest := generation.Source.RestartResolution().HighWater
		for sequence := uint64(1); sequence <= highest; sequence++ {
			if !known[slot{string(generation.Identity.SpoolID), sequence}] {
				t.Fatalf("generation %x allocated unknown fixture sequence %d", generation.Identity.SpoolID, sequence)
			}
		}
		if err := generation.Source.ScanFrom(0, func(record spool.Record) bool {
			t.Errorf("accepted generation %x sequence %d remains on the sender read path", generation.Identity.SpoolID, record.Sequence)
			return true
		}); err != nil {
			t.Fatalf("scan accepted generation: %v", err)
		}
	}
}

// This owns harness fixture placement, not the spool's binding grammar: a fresh
// production facade must discover exactly what the offline helper appended.
func TestOfflineFixtureAppearsInAgentGenerationInventory(t *testing.T) {
	const principal = "vslice-offline-agent"
	fixture, err := BuildSweepFixture([]byte(principal))
	if err != nil {
		t.Fatal(err)
	}
	var record edgev1.EdgeRecordV1
	if err := proto.Unmarshal(fixture.RecordBytes, &record); err != nil {
		t.Fatal(err)
	}
	producer := record.GetProducerContext()
	raw, err := json.Marshal(map[string]any{
		"keys":   []any{map[string]any{"issuer_id": []byte(fixtureIssuerID), "issuer_key_id": fixtureIssuerKeyID(), "public_key": []byte(FixtureIssuerPublicKey()), "purposes": []string{"production", "source", "delivery"}, "status": "valid"}},
		"fences": []any{map[string]any{"network_scope_id": fixture.NetworkScopeID, "producer_assignment_id": producer.GetProducerAssignmentId(), "run_shard": producer.GetRunShard(), "authority_epoch": producer.GetAuthorityEpoch()}},
		"scopes": []any{map[string]any{"agent_id": principal, "network_scope_ids": [][]byte{fixture.NetworkScopeID}}},
	})
	if err != nil {
		t.Fatal(err)
	}
	trust, err := edgerecord.ParseTrustDocument(raw, []byte(principal), 1)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	storage, err := openFixtureStorage(dir)
	if err != nil {
		t.Fatal(err)
	}
	var cursor agent.RecordSpoolCursor
	if _, exists := storage.NextSource(&cursor); exists {
		t.Fatal("fresh agent storage already contains a generation")
	}
	receipt, appendErr := appendFixtureStorage(storage, fixture.RecordBytes, trust)
	closeErr := storage.Close()
	if appendErr != nil {
		t.Fatal(appendErr)
	}
	if closeErr != nil {
		t.Fatal(closeErr)
	}
	fresh, err := openFixtureStorage(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer fresh.Close()
	source := fixtureSource(t, fresh, receipt)
	var records []spool.Record
	if err := source.ScanFrom(0, func(record spool.Record) bool { records = append(records, record); return true }); err != nil {
		t.Fatal(err)
	}
	if len(records) != 1 || records[0].Sequence != receipt.Sequence || !bytes.Equal(records[0].EventID, fixture.EventID) || !bytes.Equal(records[0].Body, fixture.RecordBytes) {
		t.Fatalf("offline fixture absent or changed on sender path: %v", records)
	}
	if fresh.RetainedLegacyBytes() != 0 {
		t.Fatal("offline append wrote unsupported flat storage")
	}
}

// The fixture writer depends on Stop reaping the former process and Start
// preserving log offsets. A small process exercises those OS boundaries without
// pretending to exercise the real agent/gateway protocol.
func TestAgentRestartReapsProcessAndPreservesLogs(t *testing.T) {
	dir := t.TempDir()
	binary := filepath.Join(dir, "agent-lifecycle")
	if err := os.WriteFile(binary, []byte("#!/bin/sh\necho started\nexec sleep 60\n"), 0700); err != nil {
		t.Fatal(err)
	}
	process, err := PrepareAgent(binary, dir, "127.0.0.1:12345", "gateway.example.test",
		"fixture-agent", "ca.pem", "agent.pem", "agent-key.pem", agentPollInterval)
	if err != nil {
		t.Fatal(err)
	}
	defer process.Stop()
	if process.cmd != nil {
		t.Fatal("agent can send Hello before the fixture registers its identity")
	}
	h := &harness{agent: process}
	for starts := 1; starts <= 2; starts++ {
		h.withAgentStorage(t, func(*agent.RecordSpool) {
			if process.cmd != nil {
				t.Fatal("agent running during offline fixture access")
			}
		})
		if process.cmd == nil {
			t.Fatal("agent did not start after the spool closed")
		}
		deadline := time.Now().Add(5 * time.Second)
		for {
			log, err := os.ReadFile(process.stdoutPath)
			if err != nil {
				t.Fatal(err)
			}
			if strings.Count(string(log), "started\n") == starts {
				break
			}
			if time.Now().After(deadline) {
				t.Fatalf("restart lost earlier output or process did not start: %q", log)
			}
			time.Sleep(10 * time.Millisecond)
		}
		command := process.cmd
		process.Stop()
		if command.ProcessState == nil {
			t.Fatal("Stop returned before reaping the agent")
		}
	}

	if err := os.Remove(binary); err != nil {
		t.Fatal(err)
	}
	restartTB, restartReturned := runWithAgentStorage(t, h, func(testing.TB, *agent.RecordSpool) {})
	if !restartReturned {
		t.Fatal("later restart failure unexpectedly aborted the test")
	}
	if len(restartTB.fatals) != 0 || len(restartTB.errors) != 1 || !strings.Contains(restartTB.errors[0], "restart agent after offline storage access:") {
		t.Fatalf("later restart failure got fatals=%v errors=%v, want one restart error", restartTB.fatals, restartTB.errors)
	}
	if process.cmd != nil {
		t.Fatal("failed restart left a running command")
	}
}

type storageTestTB struct {
	testing.TB
	fatals []string
	errors []string
}

func (*storageTestTB) Helper() {}

func (tb *storageTestTB) Fatalf(format string, args ...any) {
	tb.fatals = append(tb.fatals, fmt.Sprintf(format, args...))
	runtime.Goexit()
}

func (tb *storageTestTB) Errorf(format string, args ...any) {
	tb.errors = append(tb.errors, fmt.Sprintf(format, args...))
}

func runWithAgentStorage(t *testing.T, h *harness, visit func(testing.TB, *agent.RecordSpool)) (*storageTestTB, bool) {
	t.Helper()
	tb := &storageTestTB{TB: t}
	returned := false
	done := make(chan struct{})
	go func() {
		defer close(done)
		h.withAgentStorage(tb, func(storage *agent.RecordSpool) {
			visit(tb, storage)
		})
		returned = true
	}()
	<-done
	return tb, returned
}

func TestInitialAgentLaunchFailureIsFatal(t *testing.T) {
	dir := t.TempDir()
	missing, err := PrepareAgent(filepath.Join(dir, "missing-agent"), dir, "127.0.0.1:12345",
		"gateway.example.test", "fixture-agent", "ca.pem", "agent.pem", "agent-key.pem", agentPollInterval)
	if err != nil {
		t.Fatal(err)
	}
	defer missing.Stop()

	tb, returned := runWithAgentStorage(t, &harness{agent: missing}, func(testing.TB, *agent.RecordSpool) {})
	if returned {
		t.Fatal("initial launch failure returned instead of aborting fatally")
	}
	if len(tb.fatals) != 1 || !strings.Contains(tb.fatals[0], "start agent:") || len(tb.errors) != 0 {
		t.Fatalf("initial launch failure got fatals=%v errors=%v, want one start fatal", tb.fatals, tb.errors)
	}
	if missing.cmd != nil || missing.started {
		t.Fatalf("failed initial launch mutated state: cmd=%v started=%v", missing.cmd, missing.started)
	}

	validDir := t.TempDir()
	binary := filepath.Join(validDir, "agent-lifecycle")
	if err := os.WriteFile(binary, []byte("#!/bin/sh\nexec sleep 60\n"), 0700); err != nil {
		t.Fatal(err)
	}
	prepared, err := PrepareAgent(binary, validDir, "127.0.0.1:12345", "gateway.example.test",
		"fixture-agent", "ca.pem", "agent.pem", "agent-key.pem", agentPollInterval)
	if err != nil {
		t.Fatal(err)
	}
	defer prepared.Stop()

	abortTB, abortReturned := runWithAgentStorage(t, &harness{agent: prepared}, func(tb testing.TB, _ *agent.RecordSpool) {
		tb.Helper()
		tb.Fatalf("visit failed")
	})
	if abortReturned {
		t.Fatal("aborted initial visit returned")
	}
	if len(abortTB.fatals) != 1 || abortTB.fatals[0] != "visit failed" || len(abortTB.errors) != 0 {
		t.Fatalf("aborted initial visit got fatals=%v errors=%v", abortTB.fatals, abortTB.errors)
	}
	if prepared.cmd != nil || prepared.started {
		t.Fatalf("aborted initial visit started agent: cmd=%v started=%v", prepared.cmd, prepared.started)
	}

	h := &harness{agent: prepared}
	h.withAgentStorage(t, func(*agent.RecordSpool) {})
	if prepared.cmd == nil || !prepared.started {
		t.Fatalf("initial start failed: cmd=%v started=%v", prepared.cmd, prepared.started)
	}
	restartAbortTB, restartAbortReturned := runWithAgentStorage(t, h, func(tb testing.TB, _ *agent.RecordSpool) {
		tb.Helper()
		tb.Fatalf("later visit failed")
	})
	if restartAbortReturned {
		t.Fatal("aborted later visit returned")
	}
	if len(restartAbortTB.fatals) != 1 || restartAbortTB.fatals[0] != "later visit failed" || len(restartAbortTB.errors) != 0 {
		t.Fatalf("aborted later visit got fatals=%v errors=%v", restartAbortTB.fatals, restartAbortTB.errors)
	}
	if prepared.cmd == nil {
		t.Fatal("aborted later visit left previously running agent stopped")
	}
}
