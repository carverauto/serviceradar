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

// Package spool is the crash-safe, fsynced agent result spool. A Spool holds one
// lane's records; LaneSet (lanes.go) binds each generation, one Spool, to a lane
// and freezes that generation's identity. Each appended frame is persisted as a
// length-prefixed, CRC-checked record, and its commit is recorded in REDUNDANT
// COMMIT EVIDENCE stored independently of the record segment (see evidence.go). A
// producer receipt is returned only after the record, BOTH evidence copies, and
// the directory metadata that makes those copies discoverable are durable.
//
// On open the spool resolves every allocated slot to exactly one outcome over the
// evidence copies, the sequence high-water, the receipt and attribution bindings,
// and the record bytes (see resolve.go). Only COMMITTED slots are exposed to the
// sender; every other allocated sequence is reported for rollover coverage and is
// never reused.
//
// See Spool.ReclaimResolved for drained segment eligibility. Retryable and
// unspecified dispositions keep the segment.
// Partial-tail compaction, corrupt-segment quarantine, and loss-manifest/recovery
// generation rollover remain follow-on slices within task 2.4. Per-segment bounds on distinct
// attribution keys, same-key runs, and projected manifest size live in
// segments.go (task 2.24): they refuse with ROTATION_REQUIRED on whichever
// binds first, and the rotation they demand is task 2.4's.
//
// Capacity (task 2.26) lives in reserve.go: an Allocator shared by every lane
// keeps the aggregate recovery reserve and a minimum-free floor out of producer
// admission, and a failed storage barrier fail-stops durable work (barrier.go).
package spool

import (
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"math"
	"os"
	"sync"

	"github.com/carverauto/serviceradar/go/pkg/durablefs"
)

const (
	segmentFile  = "lane.seg"
	resolvedFile = "resolved"

	recordMagic   = 0x53525350 // "SRSP"
	recordVersion = 1

	// headerLen is magic(4)+version(1)+flags(1)+seq(8)+eventID(16)+bodyLen(4).
	headerLen    = 34
	headerCRC    = 4
	bodyCRCLen   = 4
	minRecordLen = headerLen + headerCRC + bodyCRCLen
	maxBodyLen   = math.MaxUint32 - minRecordLen

	// resyncWindow is how much of the segment is searched per read when looking for
	// the next record header after an unreadable one.
	resyncWindow = 64 << 10

	dirPerm  = 0o700
	filePerm = 0o600
)

// A precomputed CRC table. crc32.MakeTable returns an immutable value derived
// only from the polynomial, and the record format names Castagnoli, so there is
// exactly one correct table for the life of the process.
//
//nolint:gochecknoglobals // immutable, derived from a format constant
var crcTable = crc32.MakeTable(crc32.Castagnoli)

// ErrCorruptHeader is returned when a committed slot's record is read back and its
// header checksum or magic is invalid, or it names a sequence other than the slot's.
// Open does not return it: restart resolution classifies damaged and torn bytes
// instead (see RestartResolution).
var ErrCorruptHeader = errors.New("spool: corrupt record header")

// ErrResolveBeyondHighWater is returned when Resolve is asked to advance the
// watermark past the highest durably appended sequence. A stale/forged gateway
// ACK that did this would permanently hide never-appended frames, so it is
// rejected rather than persisted.
var ErrResolveBeyondHighWater = errors.New("spool: resolve beyond durable high-water")

// ErrTerminalEvidenceRequired is returned when ResolveWithEvidence is given no evidence.
var ErrTerminalEvidenceRequired = errors.New("spool: terminal evidence required")

// ErrEventIDLength is returned when Append is given an event id that is not the
// fixed 16 bytes the record header reserves for it. The header is fixed-width,
// so a short or long id would silently shift every field after it.
var ErrEventIDLength = errors.New("spool: event id must be 16 bytes")

// ErrBindingDigestLength is returned when a commit names a binding digest that is
// not a 32-byte SHA-256.
var ErrBindingDigestLength = errors.New("spool: binding digest must be 32 bytes")

// ErrBodyTooLarge is returned when a frame cannot be length-prefixed by the record
// header.
var ErrBodyTooLarge = errors.New("spool: record body too large")

// CorruptBodyError reports a record whose header is valid and whose body and
// CRC were fully present but did not match: genuine committed-record corruption,
// distinct from a cleanly torn (short) trailing record.
type CorruptBodyError struct{ Sequence uint64 }

func (e *CorruptBodyError) Error() string {
	return fmt.Sprintf("spool: corrupt record body at sequence %d", e.Sequence)
}

// Record is one persisted frame in the spool.
type Record struct {
	Sequence uint64
	EventID  []byte // 16-byte UUID
	Body     []byte // opaque encoded EdgeRecordV1 bytes
}

// Bindings names the digests of the producer idempotency/receipt binding and the
// attribution binding that a commit carries. A nil digest declares that the append
// carries no such binding. A declared binding is part of the commit: on restart it
// must verify, and match the digest named here, or the slot is not COMMITTED.
type Bindings struct {
	ReceiptSHA256     []byte
	AttributionSHA256 []byte
}

// CommitReceipt is the producer receipt. It exists only once the record, both commit
// evidence copies, and their directory metadata are durable.
type CommitReceipt struct {
	Sequence           uint64
	EventID            []byte
	RecordSHA256       []byte
	EvidenceGeneration uint64
}

// barrier names one durability barrier of a commit, in protocol order.
type barrier uint8

const (
	barrierEvidenceDirA barrier = iota
	barrierEvidenceDirB
	barrierPrepareA
	barrierPrepareB
	barrierRecord
	barrierCommitA
	barrierCommitB
	barrierReclaimPrepared
	barrierReclaimPublished
	barrierReclaimCleaned
	// barrierQuarantined is crossed once every permanently rejected record a
	// reclaim drops is durable in local quarantine, before the reclaim checkpoint.
	barrierQuarantined
	barrierAttribution
	barrierAttributionDir
	barrierRelocation
	barrierRelocationDir
)

func dirBarrier(c int) barrier     { return barrierEvidenceDirA + barrier(c) }
func prepareBarrier(c int) barrier { return barrierPrepareA + barrier(c) }
func commitBarrier(c int) barrier  { return barrierCommitA + barrier(c) }

// slotLoc locates one allocated slot's record. committed is set only for a slot the
// sender may expose.
type slotLoc struct {
	offset    int64
	length    uint32
	committed bool
}

// segmentHandle is the part of *os.File a lane's segment needs. Tests wrap it to
// inject storage failures into record writes.
type segmentHandle interface {
	io.ReaderAt
	io.WriterAt
	Sync() error
	Close() error
	Stat() (os.FileInfo, error)
}

// Spool is a single-lane append-only spool. It is safe for concurrent use.
type Spool struct {
	dir                 string
	dataDir             string
	baseSeq             uint64
	bindings            BindingInspector
	attributionIdentity *GenerationIdentity
	evidenceVersion     byte
	alloc               *Allocator
	admitNew            func(flow string, cost uint64) bool

	mu      sync.Mutex
	seg     segmentHandle
	segSize int64
	// segBounds is the segment's rotation accounting (task 2.24): distinct
	// attribution keys, same-key runs, and projected worst-case manifest
	// size. It is rebuilt from the commit evidence on every open, so a
	// restart never resets it.
	segBounds       segmentBounds
	evidence        [evidenceCopies]*os.File
	evidenceDurable [evidenceCopies]bool
	nextSeq         uint64
	nextGen         uint64
	resolved        uint64
	cleanedBase     uint64
	slots           []slotLoc // index seq-baseSeq-1, for every allocated sequence
	restart         Resolution
	// failErr is set by the first failed barrier, and every later commit is refused
	// with it: the interrupted slot's durable state is unknown until restart
	// resolution classifies it, so the spool does not append past it.
	failErr error
	// quarantined, quarantineEvicted and quarantineDropped count what this handle's
	// reclaims did with permanently rejected records (see QuarantineHealth).
	quarantined       uint64
	quarantineEvicted uint64
	quarantineDropped uint64

	// copyOrder is the order evidence copies are written in, and beforeBarrier is
	// crossed immediately before each durability barrier. Both exist so tests can
	// inject a crash at every barrier position in both copy orderings. afterStat is
	// crossed right after a file size, or an evidence copy's absence, is captured, so
	// tests can move another handle's writer on between the captures a scan is bounded by.
	copyOrder     [evidenceCopies]int
	beforeBarrier func(barrier) error
	afterStat     func(file string)
}

// Option configures Open.
type Option func(*Spool)

// WithBindings supplies the receipt and attribution binding verdicts restart
// resolution uses. Without it no binding exists for any slot.
func WithBindings(b BindingInspector) Option {
	return func(s *Spool) { s.bindings = b }
}

// WithAllocator makes every commit pass through a's ordinary producer admission,
// charged to the lane directory: dir itself, which for a LaneSet is a generation
// directory, the one Allocator.AcquireRecovery names for a recovery writing into
// it, not the route profile/traffic class directory above. Open charges every
// file in that directory and in its commit evidence directories to it with
// Allocator.ChargeMeasured, replacing any earlier charge, so reopening a lane
// never counts it twice; a lane Open then fails on stays charged at its size on
// disk. Each committed record not yet resolved also holds its terminal evidence
// allowance (terminalEvidenceAllowance) until it resolves. Close keeps the
// charge, because the files are still on disk; release it, allowance included,
// with Allocator.ReleaseOrdinary once they are physically deleted. Share one
// allocator across every lane on the same filesystem.
func WithAllocator(a *Allocator) Option {
	return func(s *Spool) { s.alloc = a }
}

// WithAdmissionGate makes every commit ask admit first, after the commit is
// validated and before allocator admission. admit is given the commit's
// admission flow (AppendFlow; empty for Append and Commit) and the bytes the
// commit would charge, so it can share the room fairly across producers
// (go/pkg/edge/admission Gate.AdmitFlow). A false answer refuses the commit
// with an error matching ErrAdmissionPaused, and so ErrAdmissionRefused: nothing
// is written or charged and no sequence is allocated, so the producer defers the
// record unchanged. The gate does not apply to terminal evidence or reclaim, so a
// paused spool still drains. The agent passes the bulk high/low-water hysteresis
// of go/pkg/edge/admission here.
func WithAdmissionGate(admit func(flow string, cost uint64) bool) Option {
	return func(s *Spool) { s.admitNew = admit }
}

// Open opens (creating if needed) the spool at dir and resolves durable state.
// Resolution reads the segment twice -- once walking record headers and body
// checksums, once judging each slot's bytes against its commit evidence -- and keeps an
// in-memory index entry for every allocated sequence for the life of the handle. Both
// the time to open and the memory held grow with every record the segment has ever
// held; reclaim and segment rotation (tasks 2.4, 2.24, and 2.28) are what bound them.
func Open(dir string, opts ...Option) (*Spool, error) {
	if err := durablefs.MkdirAll(dir, dirPerm); err != nil {
		return nil, fmt.Errorf("spool: mkdir: %w", err)
	}
	s := &Spool{dir: dir, dataDir: dir, copyOrder: [evidenceCopies]int{copyA, copyB}, segBounds: segmentBounds{limits: defaultSegmentLimits()}}
	for _, opt := range opts {
		opt(s)
	}
	if s.alloc != nil {
		if err := s.chargeLane(); err != nil {
			return nil, err
		}
	}
	if err := s.loadLayout(); err != nil {
		return nil, err
	}
	if err := s.initAttribution(); err != nil {
		return nil, err
	}
	flags := os.O_RDWR
	if s.baseSeq == 0 {
		flags |= os.O_CREATE
	}
	f, err := os.OpenFile(s.segmentPath(), flags, filePerm)
	if err != nil {
		return nil, fmt.Errorf("spool: open segment: %w", err)
	}
	s.seg = f
	if err := s.open(); err != nil {
		_ = s.closeFiles()
		return nil, err
	}
	if s.alloc != nil {
		// The first charge ran before the retained sequences were known; charge
		// again now that every unresolved record's terminal allowance is countable.
		if err := s.chargeLane(); err != nil {
			_ = s.closeFiles()
			return nil, err
		}
	}
	return s, nil
}

func (s *Spool) open() error {
	if err := fsyncDir(s.dir); err != nil {
		return err
	}
	info, err := s.seg.Stat()
	if err != nil {
		return fmt.Errorf("spool: stat segment: %w", err)
	}
	s.segSize = info.Size()
	if err := s.recover(); err != nil {
		return err
	}
	resolved, err := s.readResolved()
	if err != nil {
		return err
	}
	if resolved < s.baseSeq || resolved >= s.nextSeq {
		return fmt.Errorf("%w: resolved watermark outside retained sequence range", errReclaimState)
	}
	s.resolved = resolved
	return nil
}
