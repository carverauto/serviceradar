// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package spool

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"testing"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	"google.golang.org/protobuf/proto"
)

// A recovery can wait a long time for its control records to be accepted. The
// other sources sharing its allocator keep delivering meanwhile, and the bytes
// of what they delivered must not stay charged until that recovery ends.
func TestPendingRecoveryDoesNotRetainDeliveredBytesOfAnotherSource(t *testing.T) {
	const delivered = 8
	f := newRecoveryFixture(t, 1)
	if _, err := f.operation.Copy(1); err != nil {
		t.Fatal(err)
	}
	prepareRecoveryPublications(t, f)

	pending := f.allocator.Usage()
	others := pending.OrdinaryUsed
	lane := f.source.Identity().Lane
	for range delivered {
		if _, err := f.lanes.AppendAttributed(lane, f.identity, f.input); err != nil {
			t.Fatal(err)
		}
	}
	source, ok := f.lanes.OpenGeneration(lane)
	if !ok {
		t.Fatal("the append opened no successor generation")
	}
	before := f.allocator.Usage().OrdinaryUsed - others

	_, terminal := recoveryAuthoritativeAck(t, source, bytesRepeatedAppend(f.input, delivered), edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE)
	if err := source.ResolveWithEvidence(delivered, terminal); err != nil {
		t.Fatal(err)
	}
	if source.Resolved() != delivered {
		t.Fatalf("resolved through %d, want %d", source.Resolved(), delivered)
	}
	usage := f.allocator.Usage()
	if usage.ActiveRecoveries != 1 || usage.RecoveryUsed != pending.RecoveryUsed {
		t.Fatalf("ordinary cleanup changed the active recovery grant: before %+v, after %+v", pending, usage)
	}

	// Resolving alone returns each record's prepaid evidence allowance, so a
	// smaller charge proves nothing. Without the segment, the lane holds less
	// than the record bodies it delivered.
	after := f.allocator.Usage().OrdinaryUsed - others
	if bodies := uint64(delivered * len(f.input.Body)); after >= bodies {
		t.Fatalf("delivered segment stayed charged while a recovery of another source is pending: %d bytes before the acknowledgement, %d after, want less than its %d record bytes",
			before, after, bodies)
	}
}

func ordinarySpoolDuringRecovery(t *testing.T, free *uint64) (*Spool, *RecoveryGrant) {
	t.Helper()
	cfg := AllocatorConfig{Capacity: 128 << 20, Recovery: DefaultRecoveryFootprint(), MaxConcurrentRecoveries: 1, MinFree: 1 << 20}
	if free != nil {
		cfg.FreeBytes = func() (uint64, error) { return *free, nil }
	}
	a, err := NewAllocator(cfg)
	if err != nil {
		t.Fatal(err)
	}
	g, err := a.AcquireRecovery(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	s, err := Open(t.TempDir(), WithAllocator(a))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	mustAppend(t, s, 1, syntheticBody)
	return s, g
}

func assertRetainedSegment(t *testing.T, s *Spool) {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(s.dir, segmentFile))
	if err != nil || !bytes.Contains(data, []byte(syntheticBody)) {
		t.Fatalf("original segment unavailable before safe reclaim (%v)", err)
	}
}

func TestPendingRecoveryReclaimWaitsForBackedOrdinarySpace(t *testing.T) {
	free := uint64(128 << 20)
	s, _ := ordinarySpoolDuringRecovery(t, &free)
	// There is room for a checkpoint but no room for its filesystem metadata.
	free = s.alloc.Usage().Floor + checkpointSize
	ack := terminalAck(t, 1, edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE, 1)
	if err := s.ResolveWithEvidence(1, ack); err != nil {
		t.Fatal(err)
	}
	assertRetainedSegment(t, s)
	if s.Resolved() != 1 || s.alloc.Usage().OrdinaryUsed != diskBytes(t, s.dir) {
		t.Fatal("temporary pressure must preserve the acknowledgement and charge the retained segment")
	}
	free = 128 << 20
	if err := s.ReclaimResolved(); err != nil {
		t.Fatal(err)
	}
	usage := s.alloc.Usage()
	if usage.ActiveRecoveries != 1 || usage.RecoveryUsed != 0 || usage.OrdinaryUsed != diskBytes(t, s.dir) {
		t.Fatalf("unexpected allocator charge after retry: %+v", usage)
	}
	if ptr, err := os.Readlink(filepath.Join(s.dir, segmentFile)); err != nil || ptr != dataName(1) {
		t.Fatalf("retry did not publish the drained layout: %q, %v", ptr, err)
	}
	if seq := mustAppend(t, s, 2, syntheticBody); seq != 2 {
		t.Fatalf("sequence after retry = %d, want 2", seq)
	}
}

func TestPendingRecoveryDefersPermanentRejectionsUntilQuarantineCanRun(t *testing.T) {
	s, g := ordinarySpoolDuringRecovery(t, nil)
	if err := s.ResolveWithEvidence(1, mixedAck(t, []uint64{1}, 1)); err != nil {
		t.Fatal(err)
	}
	assertRetainedSegment(t, s)
	if err := g.Finish(); err != nil {
		t.Fatal(err)
	}
	if err := g.ReleaseSource(g.lane, 0); err != nil {
		t.Fatal(err)
	}
	if err := g.ReleaseArtifacts(); err != nil {
		t.Fatal(err)
	}
	if err := s.ReclaimResolved(); err != nil {
		t.Fatal(err)
	}
	entries := quarantinedFiles(t, s.dir)
	if len(entries) != 1 {
		t.Fatalf("got %d quarantine entries after retry, want one", len(entries))
	}
	for _, raw := range entries {
		if !bytes.Contains(raw, []byte(syntheticBody)) {
			t.Fatal("quarantine lost the rejected body")
		}
	}
	if usage := s.alloc.Usage(); usage.ActiveRecoveries != 0 || usage.OrdinaryUsed != diskBytes(t, s.dir) {
		t.Fatalf("unsettled quarantine charge: %+v", usage)
	}
}

func TestPendingRecoveryCheckpointFailureKeepsSourceAndStopsDestruction(t *testing.T) {
	s, g := ordinarySpoolDuringRecovery(t, nil)
	s.alloc.fs = &faultFS{inner: osFS{}, failOp: "fsync", errno: syscall.EIO}
	ack := terminalAck(t, 1, edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE, 1)
	if err := s.ResolveWithEvidence(1, ack); !errors.Is(err, syscall.EIO) {
		t.Fatalf("checkpoint failure = %v, want EIO", err)
	}
	assertRetainedSegment(t, s)
	if err := g.RunDestructive("after failed checkpoint", func() error {
		t.Fatal("an active grant continued after a failed barrier")
		return nil
	}); err == nil {
		t.Fatal("storage failure left recovery enabled")
	}
}

func TestPendingRecoveryDefersLateAdmissionRequiredUntilRecoverySlotIsFree(t *testing.T) {
	s, g := ordinarySpoolDuringRecovery(t, nil)
	ack, err := proto.Marshal(&edgev1.EdgeDeliveryAckV1{
		SpoolId:                 evid(88),
		SessionNonce:            evid(89),
		ResolvedThroughSequence: 1,
		Dispositions: []*edgev1.EdgeRecordDisposition{{
			Sequence:      1,
			EventId:       evid(1),
			Kind:          edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_REJECTED_PERMANENT,
			RejectionCode: edgerecord.RejectionLateAdmissionRequired,
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := s.ResolveWithEvidence(1, ack); err != nil {
		t.Fatal(err)
	}
	assertRetainedSegment(t, s)
	if err := g.Finish(); err != nil {
		t.Fatal(err)
	}
	if err := g.ReleaseSource(g.lane, 0); err != nil {
		t.Fatal(err)
	}
	if err := g.ReleaseArtifacts(); err != nil {
		t.Fatal(err)
	}
	if err := s.ReclaimResolved(); err != nil {
		t.Fatal(err)
	}
	if ptr, err := os.Readlink(filepath.Join(s.dir, segmentFile)); err != nil || ptr != dataName(1) {
		t.Fatalf("retry did not publish reclaimed layout: %q, %v", ptr, err)
	}
	if entries := quarantinedFiles(t, s.dir); len(entries) != 0 {
		t.Fatalf("late relocation produced %d quarantine entries, want 0", len(entries))
	}
	if usage := s.alloc.Usage(); usage.ActiveRecoveries != 0 || usage.OrdinaryUsed != diskBytes(t, s.dir) {
		t.Fatalf("unexpected allocator charge after retry: %+v", usage)
	}
}

func TestReclaimSkipsCompletedCleanupOnSubsequentPollsAfterRestart(t *testing.T) {
	root := t.TempDir()
	input, key, identity := attributionAppend(t, fixtureKindMetrics)
	newAlloc := func() *Allocator {
		a, err := NewAllocator(AllocatorConfig{Capacity: 128 << 20, Recovery: DefaultRecoveryFootprint(), MaxConcurrentRecoveries: 1, MinFree: 1 << 20})
		if err != nil {
			t.Fatal(err)
		}
		return a
	}

	allocator := newAlloc()
	ls := openAttributedLanes(t, root, identity, allocator, nil)
	source := closedRecoverySource(t, ls, key, identity, input)
	source.spool.beforeBarrier = func(b barrier) error {
		if b == barrierReclaimPublished {
			return syscall.EIO
		}
		return nil
	}
	_, terminal := recoveryAuthoritativeAck(t, source, []AttributedAppend{input}, edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE)
	if err := source.ResolveWithEvidence(1, terminal); !errors.Is(err, syscall.EIO) {
		t.Fatalf("interrupted publish = %v, want EIO", err)
	}
	if err := ls.Close(); err != nil {
		t.Fatal(err)
	}

	allocator = newAlloc()
	ls = openAttributedLanes(t, root, identity, allocator, nil)
	defer func() { _ = ls.Close() }()
	source = ls.Generations(key)[0]
	beforeCleanup := allocator.Usage().OrdinaryUsed
	obsoleteEvidence := filepath.Join(source.Directory(), evidenceDirName(copyA))
	if _, err := os.Stat(obsoleteEvidence); err != nil {
		t.Fatalf("expected leftover evidence before first post-restart cleanup: %v", err)
	}

	if err := source.ReclaimResolved(); err != nil {
		t.Fatalf("first post-restart reclaim: %v", err)
	}
	if _, err := os.Stat(obsoleteEvidence); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("first post-restart reclaim did not remove obsolete evidence: %v", err)
	}
	if afterCleanup := allocator.Usage().OrdinaryUsed; afterCleanup >= beforeCleanup {
		t.Fatalf("first post-restart reclaim did not reduce charge: before=%d after=%d", beforeCleanup, afterCleanup)
	}

	moved := source.Directory() + ".absent"
	if err := os.Rename(source.Directory(), moved); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.Rename(moved, source.Directory()) }()
	if err := source.ReclaimResolved(); err != nil {
		t.Fatalf("subsequent idle reclaim touched filesystem for completed generation: %v", err)
	}
}
