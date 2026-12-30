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
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent"
	"github.com/carverauto/serviceradar/go/pkg/edge/admission"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/edge/fairsched"
	"github.com/carverauto/serviceradar/go/pkg/edge/sender"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/models"
	srproto "github.com/carverauto/serviceradar/proto"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	"github.com/rs/zerolog"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"
	"google.golang.org/grpc/test/bufconn"
	"google.golang.org/protobuf/proto"
)

// runEdgeRecordSender must return promptly (not block on a ticker or dial)
// whenever it is unconfigured or missing required fields, since it runs as a
// best-effort background goroutine alongside the push loop.
func mustReturnPromptly(t *testing.T, fn func()) {
	t.Helper()

	done := make(chan struct{})
	go func() {
		fn()
		close(done)
	}()

	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("did not return promptly")
	}
}

func TestRunEdgeRecordSenderNoopWhenNil(t *testing.T) {
	t.Parallel()
	cfg := &agent.ServerConfig{}
	mustReturnPromptly(t, func() {
		runEdgeRecordSender(context.Background(), cfg, nil, logger.NewTestLogger())
	})
}

type senderGuardLogger struct {
	logger.Logger
	output zerolog.Logger
}

func (l *senderGuardLogger) Error() *zerolog.Event { return l.output.Error() }

func TestRunEdgeRecordSenderConfigurationGuards(t *testing.T) {
	sp, _, _, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: t.TempDir()}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = sp.Close() }()
	// A sender with no gateway address anywhere stops and says why.
	dir := filepath.Join(t.TempDir(), "spool")
	cfg := &agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{
		SpoolDir: dir, Security: &models.SecurityConfig{Mode: models.SecurityModeNone},
	}}
	var output bytes.Buffer
	log := &senderGuardLogger{Logger: logger.NewTestLogger(), output: zerolog.New(&output)}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	mustReturnPromptly(t, func() { runEdgeRecordSender(ctx, cfg, sp, log) })
	var event struct {
		Message string `json:"message"`
	}
	if err := json.Unmarshal(output.Bytes(), &event); err != nil {
		t.Fatal(err)
	}
	if want := "Edge record sender has no gateway address"; event.Message != want {
		t.Fatalf("message = %q, want %q", event.Message, want)
	}
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Fatalf("guard created spool: %v", err)
	}
}

// A spool that cannot be opened is reported, not fatal: the caller records it
// as spool_unavailable and runs on without one.
func TestOpenEdgeRecordSpoolReportsADirectoryItCannotCreate(t *testing.T) {
	blocker := filepath.Join(t.TempDir(), "not-a-directory")
	if err := os.WriteFile(blocker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	cfg := &agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: filepath.Join(blocker, "spool")}}
	if sp, _, _, err := openEdgeRecordSpool(cfg); err == nil || sp != nil {
		t.Fatalf("openEdgeRecordSpool under a file = (%v, %v), want an error and no spool", sp, err)
	}
}

// Core's budget applies at admission in both directions. A budget below what
// the spool holds refuses new appends without dropping anything, and raising it
// admits again.
func TestEdgeSpoolBudgetFromConfigAppliesAtAdmission(t *testing.T) {
	sp, gate, budget := openTestEdgeSpool(t, 2<<20)
	defer func() { _ = sp.Close() }()

	if _, err := sp.Append(make([]byte, 16), make([]byte, 1<<20)); err != nil {
		t.Fatal(err)
	}
	if _, err := sp.Append(append(make([]byte, 15), 1), make([]byte, 1<<20)); !errors.Is(err, spool.ErrAdmissionRefused) {
		t.Fatalf("append past the ordinary byte budget = %v, want byte-budget refusal", err)
	}
	records, err := sp.Unresolved()
	if err != nil {
		t.Fatal(err)
	}
	if len(records) != 1 {
		t.Fatalf("refused append changed spool: %d records", len(records))
	}
	if err := budget.Apply(defaultEdgeSpoolMaxBytes); err != nil {
		t.Fatal(err)
	}
	if _, err := sp.Append(append(make([]byte, 15), 1), make([]byte, 1<<20)); err != nil {
		t.Fatalf("append after the budget was raised = %v, want admitted", err)
	}
	// A configured budget below recovery's floor must stop new producer work,
	// rather than keep admitting against the previous larger capacity.
	if err := budget.Apply(16 << 20); !errors.Is(err, spool.ErrInvalidAllocatorConfig) {
		t.Fatalf("undersized budget = %v, want configuration refusal", err)
	}
	if _, err := sp.Append(append(make([]byte, 15), 2), []byte("synthetic pending record")); !errors.Is(err, spool.ErrAdmissionPaused) {
		t.Fatalf("append after refused budget = %v, want admission paused", err)
	}
	if !gate.BulkPaused() {
		t.Fatal("refused configured budget was not visible as paused")
	}
	if got, err := sp.Unresolved(); err != nil || len(got) != 2 {
		t.Fatalf("refused budget changed retained records: %d, %v", len(got), err)
	}
	if err := budget.Apply(defaultEdgeSpoolMaxBytes); err != nil {
		t.Fatal(err)
	}
	if _, err := sp.Append(append(make([]byte, 15), 2), []byte("synthetic pending record")); err != nil {
		t.Fatalf("append after valid budget restored = %v", err)
	}
}

// openTestEdgeSpool opens the agent spool in a temporary directory and applies
// a config-delivered budget of maxBytes.
func openTestEdgeSpool(t *testing.T, maxBytes uint64) (*spool.Spool, *admission.Gate, *edgeSpoolBudget) {
	t.Helper()
	cfg := &agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: t.TempDir()}}
	sp, gate, budget, err := openEdgeRecordSpool(cfg)
	if err != nil {
		t.Fatal(err)
	}
	reserve, err := spool.DefaultRecoveryFootprint().PerRecovery()
	if err != nil {
		t.Fatal(err)
	}
	if err := budget.Apply(reserve + (1 << 20) + maxBytes); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = sp.Close() })
	raw, err := spool.Open(t.TempDir(), spool.WithAllocator(budget.allocator), spool.WithAdmissionGate(func(flow string, cost uint64) bool { return gate.AdmitFlow(flow, cost, time.Now()) == admission.Admit }))
	if err != nil {
		t.Fatal(err)
	}
	return raw, gate, budget
}

// Recovery admission must inspect the spool's actual filesystem on each call.
// A missing directory is a deterministic probe failure without filling a disk.
func TestEdgeSpoolRecoveryFailsClosedWhenFilesystemCannotBeProbed(t *testing.T) {
	dir := t.TempDir()
	cfg := &agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}}
	sp, _, budget, err := openEdgeRecordSpool(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if err := sp.Close(); err != nil {
		t.Fatal(err)
	}
	if err := os.RemoveAll(dir); err != nil {
		t.Fatal(err)
	}
	if _, err := budget.allocator.AcquireRecovery(dir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("recovery on missing filesystem path = %v, want probe failure", err)
	}
}

// Producer admission pauses at the spool's high water, before the allocator's
// hard ceiling refuses anything. A record refused while paused is not written,
// however often it is retried, so its producer keeps it and retries it unchanged.
// Once the sender's acknowledgement lets the spool reclaim, which brings its
// bytes to the low water, the same record is admitted.
func TestEdgeSpoolAdmissionPausesAtHighWaterAndResumesAfterReclaim(t *testing.T) {
	sp, gate, _ := openTestEdgeSpool(t, 4<<20)
	defer func() { _ = sp.Close() }()
	var err error
	eventID := func(i int) []byte {
		id := make([]byte, 16)
		binary.BigEndian.PutUint64(id[8:], uint64(i))
		return id
	}
	body := make([]byte, 64<<10)

	var admitted [][]byte
	var refused error
	for i := 1; refused == nil; i++ {
		if i > 100 {
			t.Fatal("the spool admitted 100 records without pausing")
		}
		if _, refused = sp.Append(eventID(i), body); refused == nil {
			admitted = append(admitted, eventID(i))
		}
	}
	if !errors.Is(refused, spool.ErrAdmissionPaused) {
		t.Fatalf("first refusal after %d records = %v, want the high-water pause before the hard ceiling", len(admitted), refused)
	}
	if !gate.BulkPaused() {
		t.Fatal("the gate does not report the pause")
	}

	held := eventID(len(admitted) + 1)
	for range 3 {
		if _, err = sp.Append(held, body); !errors.Is(err, spool.ErrAdmissionPaused) {
			t.Fatalf("retry while paused = %v, want ErrAdmissionPaused", err)
		}
	}
	records, err := sp.Unresolved()
	if err != nil {
		t.Fatal(err)
	}
	if len(records) != len(admitted) {
		t.Fatalf("refused retries changed the spool: %d records, want %d", len(records), len(admitted))
	}

	through := uint64(len(admitted))
	ack := &edgev1.EdgeDeliveryAckV1{ResolvedThroughSequence: through}
	for i, id := range admitted {
		ack.Dispositions = append(ack.Dispositions, &edgev1.EdgeRecordDisposition{
			Sequence: uint64(i + 1), EventId: id, Kind: edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE,
		})
	}
	evidence, err := proto.Marshal(ack)
	if err != nil {
		t.Fatal(err)
	}
	if err = sp.ResolveWithEvidence(through, evidence); err != nil {
		t.Fatal(err)
	}
	if gate.BulkPaused() {
		t.Fatal("admission stayed paused after reclaim emptied the spool")
	}
	if _, err = sp.Append(held, body); err != nil {
		t.Fatalf("the held record after reclaim = %v, want admitted", err)
	}
}

// Between the watermarks the agent spool shares its room across producer
// flows. A burst that has used its share is deferred before the high-water
// pause, while a steady flow that has used less keeps entering; the burst's
// deferred record is admitted once the steady flow has caught up.
func TestEdgeSpoolBurstDefersToASteadyFlowBetweenWatermarks(t *testing.T) {
	sp, gate, _ := openTestEdgeSpool(t, 8<<20)
	defer func() { _ = sp.Close() }()
	var err error
	issued := 0
	eventID := func() []byte {
		issued++
		id := make([]byte, 16)
		binary.BigEndian.PutUint64(id[8:], uint64(issued))
		return id
	}
	body := make([]byte, 64<<10)
	if _, err = sp.AppendFlow("steady", eventID(), body); err != nil {
		t.Fatalf("first steady record = %v", err)
	}

	burstHead := eventID()
	for burst := 0; ; burst++ {
		if burst > 1000 {
			t.Fatal("the burst was never deferred")
		}
		if _, err = sp.AppendFlow("burst", burstHead, body); err != nil {
			break
		}
		burstHead = eventID()
	}
	if !errors.Is(err, spool.ErrAdmissionPaused) {
		t.Fatalf("burst refusal = %v, want a retryable admission refusal", err)
	}
	if gate.BulkPaused() {
		t.Fatal("the burst reached the high-water pause; it should defer at its share")
	}

	steady := 0
	for {
		if _, err = sp.AppendFlow("steady", eventID(), body); err != nil {
			t.Fatalf("steady record while the burst waits = %v, want admitted", err)
		}
		steady++
		if _, err = sp.AppendFlow("burst", burstHead, body); err == nil {
			break
		}
		if steady > 1000 {
			t.Fatal("the burst's deferred record was never admitted")
		}
	}
	if steady < 2 {
		t.Fatalf("the burst was readmitted after %d steady record, want it to wait for the steady flow to catch up", steady)
	}
}

func TestSenderPreservesGenerationNamespacesAndContinuesPastACoverageGap(t *testing.T) {
	dir := t.TempDir()
	lanes, identity, key := testTransportLanes(t, dir)
	firstRecord := spooledEdgeRecord(t, time.Now().Add(-time.Hour))
	firstReceipt, err := lanes.Append(key, identity, firstRecord.eventID, firstRecord.body)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := lanes.Rotate(key); err != nil {
		t.Fatal(err)
	}
	gapRecord := spooledEdgeRecord(t, time.Now().Add(-time.Hour))
	first, err := lanes.Append(key, identity, gapRecord.eventID, gapRecord.body)
	if err != nil {
		t.Fatal(err)
	}
	closed := lanes.Generations(key)[1]
	if _, err := lanes.Rotate(key); err != nil {
		t.Fatal(err)
	}
	lastRecord := spooledEdgeRecord(t, time.Now().Add(-time.Hour))
	last, err := lanes.Append(key, identity, lastRecord.eventID, lastRecord.body)
	if err != nil {
		t.Fatal(err)
	}
	if err := lanes.Close(); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(filepath.Join(closed.Directory(), "lane.seg"), 0); err != nil {
		t.Fatal(err)
	}
	store, _, budget, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	health := edgeSpoolStatusSampler(store, budget)()
	if !health.HealthAvailable || health.UnresolvedCount != 3 || health.GapCount != 1 || len(health.GapSequences) != 0 || len(health.GenerationGaps) != 1 {
		t.Fatalf("aggregate health = %v", health)
	}
	gap := health.GenerationGaps[0]
	if !bytes.Equal(gap.SpoolGenerationId, first.Generation.SpoolID) || gap.Sequence != 1 || gap.RouteProfile != key.RouteProfile || gap.TrafficClass != key.TrafficClass {
		t.Fatalf("qualified gap = %v", gap)
	}
	gateway, address := listenGrantGateway(t, false)
	runners, _, closeSender, err := newEdgeRecordSenders(context.Background(), address, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	defer closeSender()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var runner *edgeLaneSender
	for _, candidate := range runners {
		if candidate.lane == key {
			runner = candidate
		}
	}
	if runner == nil {
		t.Fatal("missing bulk lane worker")
	}
	for i := 0; i < 2; i++ {
		if _, err := runner.RunOnce(ctx); err != nil {
			t.Fatal(err)
		}
	}
	requests, frames := gateway.snapshot()
	if len(frames) != 2 || len(requests) != 2 {
		t.Fatalf("requests=%d frames=%d", len(requests), len(frames))
	}
	if !bytes.Equal(requests[0].spoolID, firstReceipt.Generation.SpoolID) || !bytes.Equal(requests[1].spoolID, last.Generation.SpoolID) {
		t.Fatal("delivery rebound a generation identity")
	}
	if !bytes.Equal(frames[0].RecordBytes, firstRecord.body) || !bytes.Equal(frames[1].RecordBytes, lastRecord.body) {
		t.Fatal("delivery rewrote retained bytes")
	}
}

func TestRecoveryLaneDeliveryProgressesWhileBulkSessionStalls(t *testing.T) {
	dir := t.TempDir()
	lanes, identity, bulk := testTransportLanes(t, dir)
	recovery := spool.LaneKey{RouteProfile: edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_RECOVERY_CONTROL_V1, TrafficClass: edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK}
	bulkRecord := spooledEdgeRecord(t, time.Now().Add(time.Hour))
	controlRecord := spooledEdgeRecord(t, time.Now().Add(time.Hour))
	for _, item := range []struct {
		lane   spool.LaneKey
		record spooledRecord
	}{{bulk, bulkRecord}, {recovery, controlRecord}} {
		if _, err := lanes.Append(item.lane, identity, item.record.eventID, item.record.body); err != nil {
			t.Fatal(err)
		}
	}
	if err := lanes.Close(); err != nil {
		t.Fatal(err)
	}
	gateway, address := listenGrantGateway(t, false)
	gateway.mu.Lock()
	gateway.blockedBulk = make(chan struct{})
	blocked := gateway.blockedBulk
	gateway.mu.Unlock()
	cfg := &agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir, GatewayAddr: address, Security: &models.SecurityConfig{Mode: models.SecurityModeNone}, PollInterval: agent.Duration(10 * time.Millisecond)}}
	store, _, _, err := openEdgeRecordSpool(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = store.Close() }()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	done := make(chan struct{})
	go func() { defer close(done); runEdgeRecordSender(ctx, cfg, store, logger.NewTestLogger()) }()
	defer func() { cancel(); <-done }()
	select {
	case <-blocked:
	case <-ctx.Done():
		t.Fatal("bulk session never opened")
	}
	control := store.Lanes().Generations(recovery)[0]
	for control.Resolved() != 1 {
		select {
		case <-ctx.Done():
			t.Fatal("stalled bulk prevented recovery lane resolution")
		case <-time.After(10 * time.Millisecond):
		}
	}
	_, frames := gateway.snapshot()
	if len(frames) != 1 || !bytes.Equal(frames[0].RecordBytes, controlRecord.body) {
		t.Fatalf("delivered frames = %v, want only exact recovery bytes", frames)
	}
	if store.Lanes().Generations(bulk)[0].Resolved() != 0 {
		t.Fatal("stalled bulk unexpectedly resolved")
	}
}

// A lane whose only generation still holds unresolved records is sent on the
// next poll: after a poll leaves the cursor on that generation without
// resolving it, the following poll wraps back to it rather than ending at the
// cursor. A drained lane still ends the poll with nothing unresolved.
func TestLaneSenderRevisitsItsOnlyGenerationOnConsecutivePolls(t *testing.T) {
	dir := t.TempDir()
	lanes, identity, bulk := testTransportLanes(t, dir)
	record := spooledEdgeRecord(t, time.Now().Add(time.Hour))
	if _, err := lanes.Append(bulk, identity, record.eventID, record.body); err != nil {
		t.Fatal(err)
	}
	if err := lanes.Close(); err != nil {
		t.Fatal(err)
	}
	gateway, address := listenGrantGateway(t, false)
	cfg := &agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}}
	store, _, _, err := openEdgeRecordSpool(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = store.Close() }()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	senders, _, closeAll, err := newEdgeRecordSenders(ctx, address, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	defer closeAll()
	var laneSender *edgeLaneSender
	for _, candidate := range senders {
		if candidate.lane == bulk {
			laneSender = candidate
		}
	}
	if laneSender == nil {
		t.Fatal("no sender for the bulk lane")
	}

	interrupted, interrupt := context.WithCancel(ctx)
	interrupt()
	if _, err := laneSender.RunOnce(interrupted); err == nil || errors.Is(err, sender.ErrNoUnresolvedRecords) {
		t.Fatalf("interrupted poll = %v, want a delivery error that leaves the record unresolved", err)
	}
	if _, frames := gateway.snapshot(); len(frames) != 0 {
		t.Fatalf("interrupted poll delivered %d frames", len(frames))
	}

	if _, err := laneSender.RunOnce(ctx); err != nil {
		t.Fatalf("next poll: %v", err)
	}
	if _, frames := gateway.snapshot(); len(frames) != 1 || !bytes.Equal(frames[0].RecordBytes, record.body) {
		t.Fatalf("next poll delivered %d frames, want the unresolved record", len(frames))
	}
	if _, err := laneSender.RunOnce(ctx); !errors.Is(err, sender.ErrNoUnresolvedRecords) {
		t.Fatalf("drained poll = %v, want no unresolved records", err)
	}
}

func TestUnsupportedLegacyStorageIsRetainedAccountedAndNeverDelivered(t *testing.T) {
	dir := t.TempDir()
	old := []byte("synthetic unsupported legacy bytes")
	path := filepath.Join(dir, "lane.seg")
	if err := os.WriteFile(path, old, 0o600); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(t.TempDir(), "outside")
	if err := os.WriteFile(outside, bytes.Repeat([]byte("x"), 4096), 0o600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "legacy-link")
	if err := os.Symlink(outside, link); err != nil {
		t.Fatal(err)
	}
	store, _, budget, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = store.Close() }()
	linkInfo, err := os.Lstat(link)
	if err != nil {
		t.Fatal(err)
	}
	want := uint64(len(old)) + uint64(linkInfo.Size())
	status := edgeSpoolStatusSampler(store, budget)()
	if !status.HealthAvailable || status.RetainedLegacyBytes != want || status.BytesUsed != want || status.UnresolvedCount != 0 {
		t.Fatalf("retained status = %v", status)
	}
	gateway, address := listenGrantGateway(t, false)
	runners, _, closeSender, err := newEdgeRecordSenders(context.Background(), address, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	defer closeSender()
	for _, runner := range runners {
		if _, err := runner.RunOnce(context.Background()); !errors.Is(err, sender.ErrNoUnresolvedRecords) {
			t.Fatalf("legacy delivery: %v", err)
		}
	}
	requests, frames := gateway.snapshot()
	if len(requests) != 0 || len(frames) != 0 {
		t.Fatal("legacy bytes entered delivery")
	}
	if data, err := os.ReadFile(path); err != nil || !bytes.Equal(data, old) {
		t.Fatalf("legacy bytes changed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "spool_id")); !os.IsNotExist(err) {
		t.Fatalf("created legacy identity: %v", err)
	}
}

// lineLogger is the agent logger interface pointed at a buffer, so a test can
// read the lines runEdgeRecordSenderOnce actually emitted.
type lineLogger struct{ z zerolog.Logger }

func newLineLogger(w io.Writer) *lineLogger {
	return &lineLogger{z: zerolog.New(w)}
}

func (l *lineLogger) Trace() *zerolog.Event { return l.z.Trace() }
func (l *lineLogger) Debug() *zerolog.Event { return l.z.Debug() }
func (l *lineLogger) Info() *zerolog.Event  { return l.z.Info() }
func (l *lineLogger) Warn() *zerolog.Event  { return l.z.Warn() }
func (l *lineLogger) Error() *zerolog.Event { return l.z.Error() }
func (l *lineLogger) Fatal() *zerolog.Event { return l.z.Fatal() }
func (l *lineLogger) Panic() *zerolog.Event { return l.z.Panic() }
func (l *lineLogger) With() zerolog.Context { return l.z.With() }
func (l *lineLogger) WithComponent(component string) zerolog.Logger {
	return l.z.With().Str("component", component).Logger()
}
func (l *lineLogger) WithFields(fields map[string]interface{}) zerolog.Logger {
	return l.z.With().Fields(fields).Logger()
}
func (l *lineLogger) SetLevel(level zerolog.Level) { l.z = l.z.Level(level) }
func (*lineLogger) SetDebug(bool)                  {}

// permanentPrefixThenFail acks the first two frames as REJECTED_PERMANENT and
// then fails the stream, so the sender has persisted a prefix and still returns
// an error. The third frame stays unresolved.
type permanentPrefixThenFail struct {
	edgev1.UnimplementedEdgeRecordIngestServiceServer
}

func (permanentPrefixThenFail) Stream(stream grpc.BidiStreamingServer[edgev1.EdgeRecordClientMessage, edgev1.EdgeRecordServerMessage]) error {
	first, err := stream.Recv()
	if err != nil {
		return err
	}
	open := first.GetLaneOpen()
	if open == nil {
		return status.Error(codes.InvalidArgument, "expected lane_open")
	}
	if err := stream.Send(&edgev1.EdgeRecordServerMessage{
		Payload: &edgev1.EdgeRecordServerMessage_LaneOpenAck{LaneOpenAck: &edgev1.EdgeRecordLaneOpenAck{
			SpoolId:             open.GetSpoolId(),
			SessionNonce:        open.GetSessionNonce(),
			GrantedByteCredits:  open.GetRequestedByteCredits(),
			GrantedFrameCredits: open.GetRequestedFrameCredits(),
			RouteProfile:        open.GetRouteProfile(),
			TrafficClass:        open.GetTrafficClass(),
		}},
	}); err != nil {
		return err
	}
	var frames []*edgev1.EdgeDeliveryFrameV1
	for {
		msg, err := stream.Recv()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
		frame := msg.GetDeliveryFrame()
		if frame == nil {
			return status.Error(codes.InvalidArgument, "expected delivery_frame")
		}
		frames = append(frames, frame)
	}
	if len(frames) != 3 {
		return status.Error(codes.FailedPrecondition, "expected three frames")
	}
	ack := &edgev1.EdgeDeliveryAckV1{
		SpoolId:                 open.GetSpoolId(),
		SessionNonce:            open.GetSessionNonce(),
		ResolvedThroughSequence: frames[1].GetSequence(),
	}
	for _, frame := range frames[:2] {
		ack.Dispositions = append(ack.Dispositions, &edgev1.EdgeRecordDisposition{
			Sequence:      frame.GetSequence(),
			EventId:       frame.GetRecordBytes(),
			Kind:          edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_REJECTED_PERMANENT,
			RejectionCode: "FENCE_STALE",
		})
	}
	if err := stream.Send(&edgev1.EdgeRecordServerMessage{
		Payload: &edgev1.EdgeRecordServerMessage_Ack{Ack: ack},
	}); err != nil {
		return err
	}
	return status.Error(codes.Unavailable, "synthetic failure after the permanent prefix")
}

func dialPermanentPrefix(t *testing.T) edgev1.EdgeRecordIngestServiceClient {
	t.Helper()
	listener := bufconn.Listen(1 << 20)
	server := grpc.NewServer()
	edgev1.RegisterEdgeRecordIngestServiceServer(server, permanentPrefixThenFail{})
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(server.Stop)
	conn, err := grpc.NewClient("passthrough:///bufnet",
		grpc.WithContextDialer(func(context.Context, string) (net.Conn, error) {
			return listener.Dial()
		}),
		grpc.WithTransportCredentials(insecure.NewCredentials()),
	)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	return edgev1.NewEdgeRecordIngestServiceClient(conn)
}

// A run that has already persisted a permanent prefix, then fails, is the only
// pass that sees those rejection codes. The log has to name the code once.
func TestFailedSenderRunLogsThePermanentPrefix(t *testing.T) {
	sp, err := spool.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = sp.Close() })
	for range 3 {
		id, err := edgerecord.NewUUIDv7()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := sp.Append(id, id); err != nil {
			t.Fatal(err)
		}
	}
	spoolID, err := edgerecord.NewUUIDv7()
	if err != nil {
		t.Fatal(err)
	}
	s, err := sender.New(sp, dialPermanentPrefix(t), sender.Config{
		SpoolID:                 spoolID,
		RouteProfile:            edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
		TrafficClass:            edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
		RequestedByteCredits:    1 << 20,
		RequestedFrameCredits:   10,
		PersistAcknowledgements: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	var buf bytes.Buffer
	runEdgeRecordSenderOnce(context.Background(), s, newLineLogger(&buf))
	logText := buf.String()
	t.Logf("sender log:\n%s", logText)
	const permanent = "Edge record gateway rejected records permanently; they move to local spool quarantine"
	if got := strings.Count(logText, permanent); got != 1 {
		t.Fatalf("permanent rejection lines = %d, want 1\n%s", got, logText)
	}
	if !strings.Contains(logText, `"rejection_code":"FENCE_STALE"`) || !strings.Contains(logText, `"records":2`) {
		t.Fatalf("log did not name FENCE_STALE once for both persisted records\n%s", logText)
	}
	if !strings.Contains(logText, "Edge record sender run failed") {
		t.Fatalf("failed run was not logged\n%s", logText)
	}
}

func TestSenderStartupReportsAmbiguousSlot(t *testing.T) {
	dir := t.TempDir()
	lanes, identity, key := testTransportLanes(t, dir)
	if _, err := lanes.Append(key, identity, make([]byte, 16), []byte("synthetic")); err != nil {
		t.Fatal(err)
	}
	generation := lanes.Generations(key)[0]
	if err := lanes.Close(); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(filepath.Join(generation.Directory(), "lane.seg"), 0); err != nil {
		t.Fatal(err)
	}
	store, _, budget, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = store.Close() }()
	var output bytes.Buffer
	log := &senderGuardLogger{Logger: logger.NewTestLogger(), output: zerolog.New(&output)}
	runEdgeRecordSender(context.Background(), &agent.ServerConfig{}, store, log)
	var found bool
	dec := json.NewDecoder(&output)
	for dec.More() {
		var event map[string]any
		if err := dec.Decode(&event); err != nil {
			t.Fatal(err)
		}
		if event["sequence"] == float64(1) && event["outcome"] == "AMBIGUOUS_ALLOCATED_SLOT" {
			found = true
		}
	}
	if !found {
		t.Fatal("startup did not report the ambiguous allocated slot")
	}
	// The same reopened spool reports the wedge through the runtime status path.
	status := edgeSpoolStatusSampler(store, budget)()
	if !status.GetWedged() || status.GetGapCount() != 1 || status.GetUnresolvedCount() != 1 ||
		len(status.GetGenerationGaps()) != 1 || status.GetGenerationGaps()[0].Sequence != 1 || status.GetOldestUnresolvedAgeKnown() {
		t.Fatalf("reopened spool status = %v", status)
	}
}

func TestSpoolRestartLogsBoundedSampleAndRemainder(t *testing.T) {
	resolution := spool.Resolution{}
	for seq := uint64(1); seq <= 35; seq++ {
		resolution.Slots = append(resolution.Slots, spool.SlotResolution{Sequence: seq, Outcome: spool.OutcomeAmbiguousAllocated})
	}
	var output bytes.Buffer
	log := &senderGuardLogger{Logger: logger.NewTestLogger(), output: zerolog.New(&output)}
	logEdgeSpoolRestart(resolution, spool.GenerationIdentity{}, log)
	dec := json.NewDecoder(&output)
	slots, total, extra := 0, 0, 0
	for dec.More() {
		var event map[string]any
		if err := dec.Decode(&event); err != nil {
			t.Fatal(err)
		}
		if _, ok := event["sequence"]; ok {
			slots++
		}
		if v, ok := event["coverage_slots"].(float64); ok {
			total = int(v)
		}
		if v, ok := event["additional_slots"].(float64); ok {
			extra = int(v)
		}
	}
	if slots != 32 || total != 35 || extra != 3 {
		t.Fatalf("slots=%d total=%d extra=%d", slots, total, extra)
	}
}

func TestSpoolStatusSamplesLiveUsageAndBudget(t *testing.T) {
	dir := t.TempDir()
	commitSpool(t, dir, []spooledRecord{{eventID: make([]byte, 16), body: []byte("synthetic")}})
	store, _, budget, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = store.Close() }()
	sample := edgeSpoolStatusSampler(store, budget)
	before := sample()
	if err := budget.Apply(defaultEdgeSpoolMaxBytes / 2); err != nil {
		t.Fatal(err)
	}
	after := sample()
	if !after.HealthAvailable || after.UnresolvedCount != 1 || after.UnresolvedBytes != uint64(len("synthetic")) || after.BytesUsed != before.BytesUsed || after.BudgetBytes != defaultEdgeSpoolMaxBytes/2 {
		t.Fatalf("before=%v after=%v", before, after)
	}
}

func TestRecoverySuspendsAndJoinsAnInflightSourceSession(t *testing.T) {
	dir := t.TempDir()
	lanes, identity, key := testTransportLanes(t, dir)
	record := spooledEdgeRecord(t, time.Now().Add(time.Hour))
	if _, err := lanes.Append(key, identity, record.eventID, record.body); err != nil {
		t.Fatal(err)
	}
	if err := lanes.Close(); err != nil {
		t.Fatal(err)
	}
	gateway, address := listenGrantGateway(t, false)
	gateway.mu.Lock()
	gateway.blockedBulk = make(chan struct{})
	opened := gateway.blockedBulk
	gateway.mu.Unlock()
	store, _, _, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = store.Close() }()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	workers, _, closeWorkers, err := newEdgeRecordSenders(ctx, address, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	defer closeWorkers()
	var worker *edgeLaneSender
	for _, candidate := range workers {
		if candidate.lane == key {
			worker = candidate
		}
	}
	if worker == nil {
		t.Fatal("bulk worker absent")
	}
	done := make(chan struct{})
	go func() { defer close(done); _, _ = worker.RunOnce(ctx) }()
	select {
	case <-opened:
	case <-ctx.Done():
		t.Fatal("source stream never became in flight")
	}
	generation := store.Lanes().Generations(key)[0]
	stopCtx, stopCancel := context.WithTimeout(ctx, time.Second)
	defer stopCancel()
	resume, err := worker.sessions.suspend(stopCtx, generation)
	if err != nil {
		t.Fatal("source did not cancel and join", err)
	}
	defer resume()
	select {
	case <-done:
	case <-ctx.Done():
		t.Fatal("canceled source worker did not finish")
	}
	if _, err = worker.runSource(ctx, agent.RecordSpoolSource{Identity: generation.Identity(), Source: generation}); !errors.Is(err, agent.ErrRecoveryPending) {
		t.Fatal("new source session entered while frozen", err)
	}
	if generation.Resolved() != 0 {
		t.Fatal("canceled stream resolved the frozen source")
	}
}

const creditCappedGatewayFrames uint32 = 64

type creditCappedGateway struct {
	edgev1.UnimplementedEdgeRecordIngestServiceServer
	onSessionAck func(sessionIndex int, open *edgev1.EdgeRecordLaneOpen)

	mu            sync.Mutex
	sessionCounts []int
	frames        []*edgev1.EdgeDeliveryFrameV1
}

func (g *creditCappedGateway) Stream(stream grpc.BidiStreamingServer[edgev1.EdgeRecordClientMessage, edgev1.EdgeRecordServerMessage]) error {
	first, err := stream.Recv()
	if err != nil {
		return err
	}
	open := first.GetLaneOpen()
	if open == nil {
		return status.Error(codes.InvalidArgument, "expected lane_open")
	}
	grantedFrames := min(open.GetRequestedFrameCredits(), creditCappedGatewayFrames)
	if err := stream.Send(&edgev1.EdgeRecordServerMessage{
		Payload: &edgev1.EdgeRecordServerMessage_LaneOpenAck{LaneOpenAck: &edgev1.EdgeRecordLaneOpenAck{
			SpoolId:             open.GetSpoolId(),
			SessionNonce:        open.GetSessionNonce(),
			GrantedByteCredits:  open.GetRequestedByteCredits(),
			GrantedFrameCredits: grantedFrames,
			RouteProfile:        open.GetRouteProfile(),
			TrafficClass:        open.GetTrafficClass(),
		}},
	}); err != nil {
		return err
	}
	resolvedThrough := open.GetFirstUnresolvedSequence() - 1
	var (
		sessionFrames int
		disps         []*edgev1.EdgeRecordDisposition
	)
	for {
		msg, err := stream.Recv()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
		frame := msg.GetDeliveryFrame()
		if frame == nil {
			return status.Error(codes.InvalidArgument, "expected delivery_frame")
		}
		sessionFrames++
		record, err := edgerecord.DecodeRecord(frame.GetRecordBytes())
		if err != nil {
			return status.Errorf(codes.InvalidArgument, "decode record: %v", err)
		}
		disps = append(disps, &edgev1.EdgeRecordDisposition{
			Sequence: frame.GetSequence(),
			EventId:  record.GetEventId(),
			Kind:     edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE,
		})
		resolvedThrough = frame.GetSequence()
		g.mu.Lock()
		g.frames = append(g.frames, proto.Clone(frame).(*edgev1.EdgeDeliveryFrameV1))
		g.mu.Unlock()
	}
	g.mu.Lock()
	sessionIndex := len(g.sessionCounts)
	g.sessionCounts = append(g.sessionCounts, sessionFrames)
	g.mu.Unlock()
	if g.onSessionAck != nil {
		g.onSessionAck(sessionIndex, open)
	}
	return stream.Send(&edgev1.EdgeRecordServerMessage{
		Payload: &edgev1.EdgeRecordServerMessage_Ack{Ack: &edgev1.EdgeDeliveryAckV1{
			SpoolId:                 open.GetSpoolId(),
			SessionNonce:            open.GetSessionNonce(),
			ResolvedThroughSequence: resolvedThrough,
			Dispositions:            disps,
		}},
	})
}

func (g *creditCappedGateway) snapshot() (sessionCounts []int, frames []*edgev1.EdgeDeliveryFrameV1) {
	g.mu.Lock()
	defer g.mu.Unlock()
	return append([]int(nil), g.sessionCounts...), append([]*edgev1.EdgeDeliveryFrameV1(nil), g.frames...)
}

func listenCreditCappedGateway(t *testing.T, gw *creditCappedGateway) string {
	t.Helper()
	lis, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	server := grpc.NewServer()
	edgev1.RegisterEdgeRecordIngestServiceServer(server, gw)
	go func() { _ = server.Serve(lis) }()
	t.Cleanup(func() {
		server.Stop()
		_ = lis.Close()
	})
	return lis.Addr().String()
}

func TestPollEdgeRecordSenderDrainsMultiGenerationBacklogUnderCreditCap(t *testing.T) {
	const (
		gen1Count = 75
		gen2Count = 90
		total     = gen1Count + gen2Count
	)
	dir := t.TempDir()
	lanes, identity, bulk := testTransportLanes(t, dir)
	expires := time.Now().Add(time.Hour)
	wantBodies := make([][]byte, 0, total)
	for i := 0; i < gen1Count; i++ {
		rec := spooledEdgeRecord(t, expires)
		if _, err := lanes.Append(bulk, identity, rec.eventID, rec.body); err != nil {
			t.Fatal(err)
		}
		wantBodies = append(wantBodies, rec.body)
	}
	if _, err := lanes.Rotate(bulk); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < gen2Count; i++ {
		rec := spooledEdgeRecord(t, expires)
		if _, err := lanes.Append(bulk, identity, rec.eventID, rec.body); err != nil {
			t.Fatal(err)
		}
		wantBodies = append(wantBodies, rec.body)
	}
	if err := lanes.Close(); err != nil {
		t.Fatal(err)
	}

	store, _, _, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = store.Close() }()

	gw := &creditCappedGateway{}
	address := listenCreditCappedGateway(t, gw)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	senders, _, closeAll, err := newEdgeRecordSenders(ctx, address, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	defer closeAll()
	var laneSender *edgeLaneSender
	for _, candidate := range senders {
		if candidate.lane == bulk {
			laneSender = candidate
		}
	}
	if laneSender == nil {
		t.Fatal("no sender for bulk lane")
	}

	// Use an hour-long poll interval so only the single requested wakeup runs.
	requested := make(chan struct{}, 1)
	pollDone := make(chan struct{})
	go func() {
		defer close(pollDone)
		pollEdgeRecordSender(ctx, laneSender, edgeRecordPoll{
			interval:  time.Hour,
			requested: requested,
			spacing:   time.Second,
		}, logger.NewTestLogger())
	}()
	requested <- struct{}{}

	for {
		health, _, _, err := sampleRecordSpool(store, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		if health.UnresolvedCount == 0 {
			break
		}
		select {
		case <-ctx.Done():
			counts, frames := gw.snapshot()
			t.Fatalf("timed out draining backlog: unresolved=%d got %d/%d frames across sessions %v", health.UnresolvedCount, len(frames), total, counts)
		case <-time.After(10 * time.Millisecond):
		}
	}
	cancel()
	<-pollDone

	counts, frames := gw.snapshot()
	requireRecordsDeliveredOnce(t, frames, wantBodies)
	// edgeLaneSender visits generations round-robin per session: gen1 (64), gen2 (64), gen1 (11), gen2 (26).
	if wantSessions := []int{64, 64, 11, 26}; len(counts) != len(wantSessions) {
		t.Fatalf("sessions = %v, want %v", counts, wantSessions)
	} else {
		for i, want := range wantSessions {
			if counts[i] != want {
				t.Fatalf("session %d frames = %d, want %d (all=%v)", i, counts[i], want, counts)
			}
		}
	}
	if _, err := laneSender.RunOnce(context.Background()); !errors.Is(err, sender.ErrNoUnresolvedRecords) {
		t.Fatalf("post-drain RunOnce = %v, want ErrNoUnresolvedRecords", err)
	}
}

func requireRecordsDeliveredOnce(t *testing.T, frames []*edgev1.EdgeDeliveryFrameV1, wantBodies [][]byte) {
	t.Helper()
	total := len(wantBodies)
	if len(frames) != total {
		t.Fatalf("delivered %d frames, want %d", len(frames), total)
	}
	gotCounts := make(map[string]int, total)
	for _, frame := range frames {
		gotCounts[string(frame.GetRecordBytes())]++
	}
	for i, body := range wantBodies {
		if gotCounts[string(body)] != 1 {
			t.Fatalf("record %d delivered %d times, want 1", i, gotCounts[string(body)])
		}
	}
	if len(gotCounts) != total {
		t.Fatalf("unique delivered records = %d, want %d", len(gotCounts), total)
	}
}

func TestPollEdgeRecordSenderDrainsActiveGenerationBehindResolvedGenerations(t *testing.T) {
	const (
		resolvedGenerations = 70
		activeCount         = 165
	)
	dir := t.TempDir()
	lanes, identity, bulk := testTransportLanes(t, dir)
	expires := time.Now().Add(time.Hour)
	for i := 0; i < resolvedGenerations; i++ {
		rec := spooledEdgeRecord(t, expires)
		if _, err := lanes.Append(bulk, identity, rec.eventID, rec.body); err != nil {
			t.Fatal(err)
		}
		if _, err := lanes.Rotate(bulk); err != nil {
			t.Fatal(err)
		}
	}
	var ordinal uint64
	for resolved := 0; resolved < resolvedGenerations; {
		page := lanes.GenerationsPage(bulk, ordinal, spool.MaxGenerationPage)
		if len(page) == 0 {
			t.Fatalf("resolved %d generations, want %d", resolved, resolvedGenerations)
		}
		for _, generation := range page {
			if resolved == resolvedGenerations {
				break
			}
			if err := generation.Resolve(1); err != nil {
				t.Fatal(err)
			}
			ordinal = generation.Identity().Ordinal
			resolved++
		}
	}
	wantBodies := make([][]byte, 0, activeCount)
	for i := 0; i < activeCount; i++ {
		rec := spooledEdgeRecord(t, expires)
		if _, err := lanes.Append(bulk, identity, rec.eventID, rec.body); err != nil {
			t.Fatal(err)
		}
		wantBodies = append(wantBodies, rec.body)
	}
	if err := lanes.Close(); err != nil {
		t.Fatal(err)
	}

	store, _, _, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = store.Close() }()
	var retained uint64
	for cursor := uint64(0); ; retained++ {
		if _, ok := store.NextLaneSource(bulk, &cursor); !ok {
			break
		}
	}
	if retained != resolvedGenerations+1 {
		t.Fatalf("retained generations = %d, want %d", retained, resolvedGenerations+1)
	}

	gw := &creditCappedGateway{}
	address := listenCreditCappedGateway(t, gw)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	senders, _, closeAll, err := newEdgeRecordSenders(ctx, address, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	defer closeAll()
	var laneSender *edgeLaneSender
	for _, candidate := range senders {
		if candidate.lane == bulk {
			laneSender = candidate
		}
	}
	if laneSender == nil {
		t.Fatal("no sender for bulk lane")
	}

	requested := make(chan struct{}, 1)
	pollDone := make(chan struct{})
	go func() {
		defer close(pollDone)
		pollEdgeRecordSender(ctx, laneSender, edgeRecordPoll{
			interval:  time.Hour,
			requested: requested,
			spacing:   time.Second,
		}, logger.NewTestLogger())
	}()
	requested <- struct{}{}

	for {
		health, _, _, err := sampleRecordSpool(store, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		if health.UnresolvedCount == 0 {
			break
		}
		select {
		case <-ctx.Done():
			counts, frames := gw.snapshot()
			t.Fatalf("timed out draining active generation: unresolved=%d got %d/%d frames across sessions %v", health.UnresolvedCount, len(frames), activeCount, counts)
		case <-time.After(10 * time.Millisecond):
		}
	}
	cancel()
	<-pollDone

	counts, frames := gw.snapshot()
	requireRecordsDeliveredOnce(t, frames, wantBodies)
	if wantSessions := []int{64, 64, 37}; !slices.Equal(counts, wantSessions) {
		t.Fatalf("sessions = %v, want %v", counts, wantSessions)
	}
	if _, err := laneSender.RunOnce(context.Background()); !errors.Is(err, sender.ErrNoUnresolvedRecords) {
		t.Fatalf("post-drain RunOnce = %v, want ErrNoUnresolvedRecords", err)
	}
}

func TestEdgeLateSenderPreservesProgressWhenLaterSourceIsEmpty(t *testing.T) {
	dir := t.TempDir()
	scopeID, err := edgerecord.NewUUIDv7()
	if err != nil {
		t.Fatal(err)
	}
	identity := spool.Identity{NetworkScopeID: scopeID, AgentID: []byte("predecessor-agent")}
	bulk := spool.LaneKey{
		RouteProfile: edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
		TrafficClass: edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
	}
	control := spool.LaneKey{
		RouteProfile: edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_RECOVERY_CONTROL_V1,
		TrafficClass: edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
	}
	taxonomy, err := fairsched.NewLaneTaxonomy([]fairsched.LanePolicy{{Key: bulk, WeightBytes: 1}, {Key: control, WeightBytes: 1}}, control)
	if err != nil {
		t.Fatal(err)
	}
	holdDir := filepath.Join(dir, spool.LateRootEntry, "hold", hex.EncodeToString([]byte("predecessor-agent")))
	lanes, err := spool.OpenLanes(holdDir, identity, taxonomy)
	if err != nil {
		t.Fatal(err)
	}
	expires := time.Now().Add(time.Hour)
	firstRec := spooledEdgeRecord(t, expires)
	if _, err := lanes.Append(bulk, identity, firstRec.eventID, firstRec.body); err != nil {
		t.Fatal(err)
	}
	if _, err := lanes.Rotate(bulk); err != nil {
		t.Fatal(err)
	}
	secondRec := spooledEdgeRecord(t, expires)
	if _, err := lanes.Append(bulk, identity, secondRec.eventID, secondRec.body); err != nil {
		t.Fatal(err)
	}
	if err := lanes.Close(); err != nil {
		t.Fatal(err)
	}

	store, _, _, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = store.Close() }()
	store.SetLatePeerProvider(func() uint32 { return edgerecord.LateAdmissionProtocolVersion })

	sources := store.LateSources()
	if len(sources) != 2 {
		t.Fatalf("late sources = %d, want 2", len(sources))
	}
	secondGen := sources[1].Source.(*spool.Generation)

	// Resolve the second generation before the first session finishes so the
	// second source returns ErrNoUnresolvedRecords within the same RunOnce pass.
	secondAck, err := proto.Marshal(&edgev1.EdgeDeliveryAckV1{
		SpoolId:                 sources[1].Identity.SpoolID,
		ResolvedThroughSequence: 1,
		Dispositions: []*edgev1.EdgeRecordDisposition{{
			Sequence: 1,
			EventId:  secondRec.eventID,
			Kind:     edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE,
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	gw := &creditCappedGateway{
		onSessionAck: func(sessionIndex int, _ *edgev1.EdgeRecordLaneOpen) {
			if sessionIndex == 0 {
				if err := secondGen.ResolveWithEvidence(1, secondAck); err != nil {
					t.Errorf("resolve second late generation: %v", err)
				}
			}
		},
	}
	address := listenCreditCappedGateway(t, gw)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, late, closeAll, err := newEdgeRecordSenders(ctx, address, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	defer closeAll()

	result, err := late.RunOnce(ctx)
	if err != nil {
		t.Fatalf("late.RunOnce = %v, want nil with progress from first source", err)
	}
	if !madeEdgeRecordProgress(result) || len(result.Sent) != 1 || result.RemoteResolvedThrough != 1 {
		t.Fatalf("late.RunOnce result = %+v, want 1 sent and resolved through 1", result)
	}
}

const (
	senderLateTestIssuer    = "late-sender-test-issuer"
	senderLateTestIssuerKey = "late-sender-test-key-1"
	senderLateTestAgentID   = "agent-late-sender-01"
	senderLateTestForeignID = "agent-late-predecessor-01"
)

func senderLateTestKey() ed25519.PrivateKey {
	return ed25519.NewKeyFromSeed(bytes.Repeat([]byte{0x42}, ed25519.SeedSize))
}

func senderLateTestScope() []byte {
	return []byte{0x5c, 0x0f, 0xe0, 0xaa, 0xbb, 0xcc, 0x7d, 0xee, 0x81, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88}
}

func senderLateTestAssignment() []byte {
	return []byte{0x01, 0x95, 0x00, 0x00, 0x00, 0x00, 0x70, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xaa}
}

func senderLateTestTrust(t *testing.T, agentID string, fenceEpoch uint64) *edgerecord.TrustSnapshot {
	t.Helper()
	raw, err := json.Marshal(map[string]any{
		"keys": []any{map[string]any{
			"issuer_id": []byte(senderLateTestIssuer), "issuer_key_id": []byte(senderLateTestIssuerKey),
			"public_key": []byte(senderLateTestKey().Public().(ed25519.PublicKey)),
			"purposes":   []string{"production", "source", "delivery"}, "status": "valid",
		}},
		"fences": []any{map[string]any{
			"network_scope_id": senderLateTestScope(), "producer_assignment_id": senderLateTestAssignment(),
			"run_shard": 0, "authority_epoch": fenceEpoch,
		}},
		"scopes": []any{map[string]any{"agent_id": agentID, "network_scope_ids": [][]byte{senderLateTestScope()}}},
	})
	if err != nil {
		t.Fatal(err)
	}
	snapshot, err := edgerecord.ParseTrustDocument(raw, []byte(agentID), 1)
	if err != nil {
		t.Fatal(err)
	}
	return snapshot
}

func senderLateSignedRecord(t *testing.T, producedAt time.Time, origin string) ([]byte, []byte) {
	t.Helper()
	digest := sha256.Sum256([]byte("synthetic-late-sender-contract"))
	capability := &edgev1.EdgeSignedCapabilityV1{
		CapabilityVersion: 1, IssuerId: []byte(senderLateTestIssuer), IssuerKeyId: []byte(senderLateTestIssuerKey), Algorithm: "ed25519",
		NotBeforeUnixNano: producedAt.Add(-time.Hour).UnixNano(), ExpiresAtUnixNano: producedAt.Add(time.Hour).UnixNano(),
		Claims: &edgev1.EdgeSignedCapabilityV1_Production{Production: &edgev1.EdgeProductionClaimsV1{
			ContractId: edgerecord.OtlpRelayContractID, ContractVersion: edgerecord.OtlpRelayContractVersion,
			ContractBundleSha256: digest[:], RegistryEpoch: 1, RegistrySnapshotSha256: digest[:], EffectiveGrantSha256: digest[:],
			NetworkScopeId: senderLateTestScope(), ProducerAssignmentId: senderLateTestAssignment(), RunId: senderLateTestAssignment(),
			AuthorityEpoch: 1, ScopeId: senderLateTestAssignment(), ScopeSha256: digest[:],
			OriginKind: edgev1.EdgeOriginKind_EDGE_ORIGIN_KIND_AGENT, OriginPrincipalId: []byte(origin),
			ProducerInstanceId: []byte(origin),
			RouteProfile:       edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
			TrafficClass:       edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
			PackageId:          "serviceradar.agent.otlp_relay", PackageSha256: digest[:], CostModelVersion: 1,
			MaxProjectedRowCount: 1024, MaxProjectedWriteBytes: uint64(edgerecord.MaxRecordBytes),
		}},
	}
	edgerecord.SignCapability(capability, senderLateTestKey())
	frame := &addonpb.OtlpRelayFrame{RelayId: 7, Batch: &addonpb.TelemetryBatch{
		Counters: &addonpb.TelemetryCounters{Received: 1, Emitted: 1},
		Records: []*addonpb.TelemetryRecord{{
			EventId:     "01950000-0000-7000-8000-000000000007",
			PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OTLP_TRACES,
			Payload:     []byte{0x0a, 0x04, 's', 'p', 'a', 'n'},
		}},
	}}
	payload, err := proto.MarshalOptions{Deterministic: true}.Marshal(frame)
	if err != nil {
		t.Fatal(err)
	}
	compression, encoded, err := edgerecord.EncodeRecordPayload(payload)
	if err != nil {
		t.Fatal(err)
	}
	eventID := make([]byte, 16)
	binary.BigEndian.PutUint64(eventID[:8], uint64(producedAt.UnixMilli())<<16)
	eventID[6], eventID[7], eventID[8] = 0x70, 0x01, 0x80
	c := capability.GetProduction()
	payloadSum := sha256.Sum256(encoded)
	record := &edgev1.EdgeRecordV1{
		EventId: eventID, PayloadFamily: edgev1.EdgeRecordPayloadFamily_EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
		Compression: compression, EncodedSize: uint32(len(encoded)), UncompressedSize: uint32(len(payload)),
		PayloadSha256: payloadSum[:], Payload: encoded,
		OutputContract: &edgev1.EdgeOutputContractRef{
			ContractId: c.GetContractId(), ContractVersion: c.GetContractVersion(),
			ContractBundleSha256: c.GetContractBundleSha256(), RegistryEpoch: c.GetRegistryEpoch(),
			RegistrySnapshotSha256: c.GetRegistrySnapshotSha256(), EffectiveGrantSha256: c.GetEffectiveGrantSha256(),
		},
		ProducerContext: &edgev1.EdgeProducerContext{
			OriginKind: c.GetOriginKind(), OriginPrincipalId: c.GetOriginPrincipalId(),
			ProducerInstanceId: c.GetProducerInstanceId(), ProducerAssignmentId: c.GetProducerAssignmentId(),
			RunId: c.GetRunId(), RunShard: c.GetRunShard(), AuthorityEpoch: proto.Uint64(c.GetAuthorityEpoch()),
			ScopeId: c.GetScopeId(), ScopeSha256: c.GetScopeSha256(),
			PackageId: c.GetPackageId(), PackageSha256: c.GetPackageSha256(),
		},
		RouteProfile: c.GetRouteProfile(), TrafficClass: c.GetTrafficClass(), NetworkScopeId: c.GetNetworkScopeId(),
		ProductionCapability: capability, ProjectedRowCount: 1, ProjectedWriteBytes: uint64(len(payload)),
		CostModelVersion: c.GetCostModelVersion(),
	}
	record.SemanticEnvelopeSha256 = edgerecord.SemanticEnvelopeDigest(record)
	raw, err := edgerecord.CanonicalRecordBytes(record)
	if err != nil {
		t.Fatal(err)
	}
	return eventID, raw
}

type lateAdmissionTestGateway struct {
	*startupProbeGateway
	edgev1.UnimplementedEdgeRecordIngestServiceServer

	mu            sync.Mutex
	opens         []*edgev1.EdgeRecordLaneOpen
	frames        []*edgev1.EdgeDeliveryFrameV1
	grantRequests [][]byte
	rejectCode    string
	forbidEventID []byte
}

func (g *lateAdmissionTestGateway) IssueEdgeLateAdmissionGrants(_ context.Context, req *srproto.EdgeDeliveryGrantRequest) (*srproto.EdgeDeliveryGrantResponse, error) {
	now := time.Now()
	results := make([]*srproto.EdgeDeliveryGrantResult, 0, len(req.GetRecords()))
	for _, rec := range req.GetRecords() {
		record, err := edgerecord.DecodeRecord(rec.GetRecordBytes())
		if err != nil {
			return nil, status.Errorf(codes.InvalidArgument, "decode record: %v", err)
		}
		g.mu.Lock()
		g.grantRequests = append(g.grantRequests, append([]byte(nil), record.GetEventId()...))
		forbidden := len(g.forbidEventID) > 0 && bytes.Equal(record.GetEventId(), g.forbidEventID)
		g.mu.Unlock()
		if forbidden {
			return nil, status.Error(codes.PermissionDenied, "hold records must not request late grants")
		}
		producedAt, err := edgerecord.ProducedAtUnixNano(record)
		if err != nil {
			return nil, status.Errorf(codes.InvalidArgument, "produced_at: %v", err)
		}
		sum := sha256.Sum256(rec.GetRecordBytes())
		grant := &edgev1.EdgeSignedCapabilityV1{
			CapabilityVersion: 1, IssuerId: []byte(senderLateTestIssuer), IssuerKeyId: []byte(senderLateTestIssuerKey), Algorithm: "ed25519",
			NotBeforeUnixNano: now.Add(-time.Minute).UnixNano(), ExpiresAtUnixNano: now.Add(15 * time.Minute).UnixNano(),
			Claims: &edgev1.EdgeSignedCapabilityV1_Delivery{Delivery: &edgev1.EdgeDeliveryClaimsV1{
				EventId: record.GetEventId(), RecordSha256: sum[:], SpoolId: req.GetSpoolId(), Sequence: rec.GetSequence(),
				Transition: &edgev1.EdgeDeliveryClaimsV1_LateAdmission{LateAdmission: &edgev1.EdgeDeliveryLateAdmissionV1{
					ProducedAtUnixNano: producedAt, AuthorityEpoch: record.GetProducerContext().GetAuthorityEpoch(),
					Publication: edgev1.EdgeLatePublication_EDGE_LATE_PUBLICATION_PRIMARY,
					Reason:      edgev1.EdgeLateDecisionReason_EDGE_LATE_DECISION_REASON_ADMITTED,
				}},
			}},
		}
		edgerecord.SignCapability(grant, senderLateTestKey())
		results = append(results, &srproto.EdgeDeliveryGrantResult{Sequence: rec.GetSequence(), DeliveryCapability: grant})
	}
	return &srproto.EdgeDeliveryGrantResponse{Results: results}, nil
}

func (g *lateAdmissionTestGateway) Stream(stream grpc.BidiStreamingServer[edgev1.EdgeRecordClientMessage, edgev1.EdgeRecordServerMessage]) error {
	first, err := stream.Recv()
	if err != nil {
		return err
	}
	open := first.GetLaneOpen()
	if open == nil {
		return status.Error(codes.InvalidArgument, "expected lane_open")
	}
	g.mu.Lock()
	g.opens = append(g.opens, proto.Clone(open).(*edgev1.EdgeRecordLaneOpen))
	rejectCode := g.rejectCode
	g.mu.Unlock()
	if err := stream.Send(&edgev1.EdgeRecordServerMessage{
		Payload: &edgev1.EdgeRecordServerMessage_LaneOpenAck{LaneOpenAck: &edgev1.EdgeRecordLaneOpenAck{
			SpoolId: open.GetSpoolId(), SessionNonce: open.GetSessionNonce(),
			GrantedByteCredits: open.GetRequestedByteCredits(), GrantedFrameCredits: open.GetRequestedFrameCredits(),
			RouteProfile: open.GetRouteProfile(), TrafficClass: open.GetTrafficClass(),
		}},
	}); err != nil {
		return err
	}
	resolvedThrough := open.GetFirstUnresolvedSequence() - 1
	var disps []*edgev1.EdgeRecordDisposition
	for {
		msg, err := stream.Recv()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
		frame := msg.GetDeliveryFrame()
		if frame == nil {
			return status.Error(codes.InvalidArgument, "expected delivery_frame")
		}
		g.mu.Lock()
		g.frames = append(g.frames, proto.Clone(frame).(*edgev1.EdgeDeliveryFrameV1))
		g.mu.Unlock()
		record, err := edgerecord.DecodeRecord(frame.GetRecordBytes())
		if err != nil {
			return status.Errorf(codes.InvalidArgument, "decode record: %v", err)
		}
		kind := edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE
		if rejectCode != "" {
			kind = edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_REJECTED_PERMANENT
		}
		disps = append(disps, &edgev1.EdgeRecordDisposition{
			Sequence: frame.GetSequence(), EventId: record.GetEventId(), Kind: kind, RejectionCode: rejectCode,
		})
		resolvedThrough = frame.GetSequence()
	}
	return stream.Send(&edgev1.EdgeRecordServerMessage{
		Payload: &edgev1.EdgeRecordServerMessage_Ack{Ack: &edgev1.EdgeDeliveryAckV1{
			SpoolId: open.GetSpoolId(), SessionNonce: open.GetSessionNonce(),
			ResolvedThroughSequence: resolvedThrough, Dispositions: disps,
		}},
	})
}

func listenLateAdmissionTestGateway(t *testing.T, gw *lateAdmissionTestGateway) string {
	t.Helper()
	lis, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	server := grpc.NewServer()
	srproto.RegisterAgentGatewayServiceServer(server, gw)
	edgev1.RegisterEdgeRecordIngestServiceServer(server, gw)
	go func() { _ = server.Serve(lis) }()
	t.Cleanup(func() {
		server.Stop()
		_ = lis.Close()
	})
	return lis.Addr().String()
}

// A foreign-origin hold frame is sent without requesting a late grant and does not
// stall the agent's own late records, which request and carry their late grants.
func TestEdgeLateSenderSendsHoldWithoutGrantAndDoesNotStallOwnRecords(t *testing.T) {
	store, _, _, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: t.TempDir()}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = store.Close() }()
	store.SetTrustProvider(func() *edgerecord.TrustSnapshot { return senderLateTestTrust(t, senderLateTestAgentID, 2) })
	store.SetLatePeerProvider(func() uint32 { return edgerecord.LateAdmissionProtocolVersion })

	base := time.Now().Add(-6 * 24 * time.Hour)
	ownID, ownRaw := senderLateSignedRecord(t, base, senderLateTestAgentID)
	holdID, holdRaw := senderLateSignedRecord(t, base.Add(time.Minute), senderLateTestForeignID)
	ownReceipt, err := store.AdmitLate(ownRaw)
	if err != nil || ownReceipt.Destination != agent.LateDestinationOwn {
		t.Fatalf("admit own = (%+v, %v), want LateDestinationOwn", ownReceipt, err)
	}
	holdReceipt, err := store.AdmitLate(holdRaw)
	if err != nil || holdReceipt.Destination != agent.LateDestinationHold {
		t.Fatalf("admit hold = (%+v, %v), want LateDestinationHold", holdReceipt, err)
	}

	gw := &lateAdmissionTestGateway{startupProbeGateway: &startupProbeGateway{}, forbidEventID: holdID}
	addr := listenLateAdmissionTestGateway(t, gw)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, late, closeAll, err := newEdgeRecordSenders(ctx, addr, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	defer closeAll()

	result, err := late.RunOnce(ctx)
	if err != nil || !madeEdgeRecordProgress(result) {
		t.Fatalf("late.RunOnce = (%+v, %v), want progress without error", result, err)
	}
	if store.LatePending() != 0 {
		t.Fatalf("late pending = %d, want 0", store.LatePending())
	}

	gw.mu.Lock()
	defer gw.mu.Unlock()
	if len(gw.opens) != 2 {
		t.Fatalf("late sessions opened = %d, want 2", len(gw.opens))
	}
	for _, open := range gw.opens {
		if !open.GetLateAdmission() || open.GetLateAdmissionProtocolVersion() != edgerecord.LateAdmissionProtocolVersion {
			t.Fatalf("late lane open = (%v, %d), want (true, %d)", open.GetLateAdmission(), open.GetLateAdmissionProtocolVersion(), edgerecord.LateAdmissionProtocolVersion)
		}
	}
	if len(gw.grantRequests) != 1 || !bytes.Equal(gw.grantRequests[0], ownID) {
		t.Fatalf("late grant requests = %x, want only own event %x", gw.grantRequests, ownID)
	}
	if len(gw.frames) != 2 {
		t.Fatalf("delivered frames = %d, want 2", len(gw.frames))
	}
	var sawOwn, sawHold bool
	for _, frame := range gw.frames {
		switch {
		case bytes.Equal(frame.GetRecordBytes(), ownRaw):
			if frame.GetDeliveryCapability().GetDelivery().GetLateAdmission() == nil {
				t.Fatal("own late frame missing late-admission grant")
			}
			sawOwn = true
		case bytes.Equal(frame.GetRecordBytes(), holdRaw):
			if frame.GetDeliveryCapability() != nil {
				t.Fatal("hold frame must be sent without a delivery grant")
			}
			sawHold = true
		}
	}
	if !sawOwn || !sawHold {
		t.Fatalf("sawOwn=%v sawHold=%v, want both delivered", sawOwn, sawHold)
	}
}

// Live-session late-admission version gating: when Hello advertises version >= 1,
// live lane opens carry late_admission_protocol_version = 1 and
// LATE_ADMISSION_REQUIRED relocates the exact bytes durably to late storage
// without copying them to the evicting local quarantine. When Hello advertises 0,
// neither late-admission field is sent on lane open, and an unexpected
// LATE_ADMISSION_REQUIRED is refused without resolving the slot.
func TestEdgeLaneSenderLateAdmissionRequiredVersionGating(t *testing.T) {
	bulk := spool.LaneKey{
		RouteProfile: edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
		TrafficClass: edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
	}
	newLiveStore := func(t *testing.T, peerVersion uint32) (*agent.RecordSpool, []byte, *spool.Generation) {
		t.Helper()
		dir := t.TempDir()
		store, _, _, err := openEdgeRecordSpool(&agent.ServerConfig{EdgeRecordSender: &agent.EdgeRecordSenderConfig{SpoolDir: dir}})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = store.Close() })
		store.SetTrustProvider(func() *edgerecord.TrustSnapshot { return senderLateTestTrust(t, senderLateTestAgentID, 1) })
		store.SetLatePeerProvider(func() uint32 { return peerVersion })
		_, raw := senderLateSignedRecord(t, time.Now(), senderLateTestAgentID)
		prepared, err := store.PrepareRecord(raw)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := store.AppendPrepared("synthetic", prepared); err != nil {
			t.Fatal(err)
		}
		gens := store.Lanes().Generations(bulk)
		if len(gens) != 1 {
			t.Fatalf("live generations = %d, want 1", len(gens))
		}
		return store, raw, gens[0]
	}

	t.Run("peer version 1 relocates without quarantine", func(t *testing.T) {
		store, raw, gen := newLiveStore(t, edgerecord.LateAdmissionProtocolVersion)
		gw := &lateAdmissionTestGateway{startupProbeGateway: &startupProbeGateway{}, rejectCode: edgerecord.RejectionLateAdmissionRequired}
		addr := listenLateAdmissionTestGateway(t, gw)
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		senders, _, closeAll, err := newEdgeRecordSenders(ctx, addr, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
		if err != nil {
			t.Fatal(err)
		}
		defer closeAll()
		var laneSender *edgeLaneSender
		for _, candidate := range senders {
			if candidate.lane == bulk {
				laneSender = candidate
			}
		}
		if laneSender == nil {
			t.Fatal("missing bulk lane sender")
		}
		if _, err := laneSender.RunOnce(ctx); err != nil {
			t.Fatalf("laneSender.RunOnce: %v", err)
		}
		gw.mu.Lock()
		opens := gw.opens
		gw.mu.Unlock()
		if len(opens) != 1 || opens[0].GetLateAdmission() || opens[0].GetLateAdmissionProtocolVersion() != edgerecord.LateAdmissionProtocolVersion {
			t.Fatalf("live lane opens = %+v, want late_admission=false version=1", opens)
		}
		if gen.Resolved() != 1 {
			t.Fatalf("live resolved = %d, want 1", gen.Resolved())
		}
		if q, err := gen.QuarantineHealth(); err != nil || q.Records != 0 {
			t.Fatalf("quarantine health = (%+v, %v), want 0 records", q, err)
		}
		if store.LatePending() != 1 {
			t.Fatalf("late pending = %d, want 1", store.LatePending())
		}
		sources := store.LateSources()
		if len(sources) != 1 {
			t.Fatalf("late sources = %d, want 1", len(sources))
		}
		var relocated []byte
		if err := sources[0].Source.ScanFrom(0, func(rec spool.Record) bool {
			relocated = append([]byte(nil), rec.Body...)
			return false
		}); err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(relocated, raw) {
			t.Fatal("relocated late record bytes differ from the live record")
		}
	})

	t.Run("peer version 0 omits late-admission fields and refuses relocation", func(t *testing.T) {
		store, _, gen := newLiveStore(t, 0)
		gw := &lateAdmissionTestGateway{startupProbeGateway: &startupProbeGateway{}, rejectCode: edgerecord.RejectionLateAdmissionRequired}
		addr := listenLateAdmissionTestGateway(t, gw)
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		senders, _, closeAll, err := newEdgeRecordSenders(ctx, addr, &models.SecurityConfig{Mode: models.SecurityModeNone}, store, logger.NewTestLogger())
		if err != nil {
			t.Fatal(err)
		}
		defer closeAll()
		var laneSender *edgeLaneSender
		for _, candidate := range senders {
			if candidate.lane == bulk {
				laneSender = candidate
			}
		}
		if laneSender == nil {
			t.Fatal("missing bulk lane sender")
		}
		if _, err := laneSender.RunOnce(ctx); !errors.Is(err, sender.ErrUnexpectedPayload) {
			t.Fatalf("laneSender.RunOnce = %v, want ErrUnexpectedPayload", err)
		}
		gw.mu.Lock()
		opens := gw.opens
		gw.mu.Unlock()
		if len(opens) != 1 || opens[0].GetLateAdmission() || opens[0].GetLateAdmissionProtocolVersion() != 0 {
			t.Fatalf("live lane opens = %+v, want late_admission=false version=0", opens)
		}
		if gen.Resolved() != 0 || store.LatePending() != 0 {
			t.Fatalf("resolved=%d latePending=%d, want 0 and 0", gen.Resolved(), store.LatePending())
		}
	})
}
