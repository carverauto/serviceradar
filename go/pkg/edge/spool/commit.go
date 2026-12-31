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

package spool

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/carverauto/serviceradar/go/pkg/durablefs"
)

// terminalEvidenceAllowance is the ordinary capacity a commit prepays for the
// terminal acknowledgement evidence that will later resolve it. A full spool must
// still be able to record the acknowledgements that let it reclaim; if that
// evidence were admitted only when it arrived, a spool at its ceiling would refuse
// every acknowledgement and never drain.
//
// The agent bounds an acknowledgement before it is persisted (edgerecord.ValidateAck):
// the envelope (spool id, resolved-through sequence, session nonce) plus the 16
// bytes persistResolution charges is under 100 bytes, and one disposition
// (sequence, event id, kind, and a rejection code of at most
// edgerecord.MaxRejectionCodeLen) is under 100 bytes. Even an acknowledgement for a
// single record therefore fits in 256 bytes, and every additional record adds less
// than its own allowance.
const terminalEvidenceAllowance = 256

// AttributedAppendCharge bounds the ordinary bytes one attributed append of a
// bodyLen-byte record charges the allocator: the record frame, the committed and
// resolved entries in every evidence copy, one attribution sidecar slot, and the
// terminal-evidence allowance.
func AttributedAppendCharge(bodyLen int) uint64 {
	entry := uint64(evidenceBodyLen2 + sha256.Size)
	return uint64(minRecordLen+bodyLen) + evidenceCopies*2*entry + sidecarSlotSize + terminalEvidenceAllowance
}

// chargeLane charges every regular file in the lane directory to the allocator,
// not only the segment: whatever the lane keeps beside it occupies its disk too,
// including both commit evidence copies in their own directories. It also charges
// the terminal evidence allowance of every committed record not yet resolved.
func (s *Spool) chargeLane() error {
	total, err := s.laneBytes()
	if err != nil {
		return err
	}
	s.alloc.ChargeMeasured(s.dir, total+s.unresolvedAllowance())
	return nil
}

// unresolvedAllowance is the terminal evidence allowance still held for committed
// records above the resolved prefix.
func (s *Spool) unresolvedAllowance() uint64 {
	if s.nextSeq <= s.resolved+1 {
		return 0
	}
	return (s.nextSeq - 1 - s.resolved) * terminalEvidenceAllowance
}

// regularFileBytes sums the sizes of the regular files directly in dir.
func regularFileBytes(dir string) (uint64, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0, fmt.Errorf("spool: measure lane: %w", err)
	}
	var total uint64
	for _, entry := range entries {
		if !entry.Type().IsRegular() {
			continue
		}
		info, err := entry.Info()
		if err != nil {
			return 0, fmt.Errorf("spool: measure lane: %w", err)
		}
		total += uint64(info.Size())
	}
	return total, nil
}

// Append persists one frame with no receipt or attribution binding and returns its
// sequence once it is committed. The sequence space starts at 1 and is never reused.
// Admission and fail-stop are as for Commit.
func (s *Spool) Append(eventID, body []byte) (uint64, error) {
	return s.AppendFlow("", eventID, body)
}

// AppendFlow is Append for a record of an admission flow: the producer stream
// WithAdmissionGate shares the spool's room across. A flow's records must be
// appended in order, each retried until it is admitted, for that order to hold
// in the spool.
func (s *Spool) AppendFlow(flow string, eventID, body []byte) (uint64, error) {
	r, err := s.commit(flow, eventID, body, Bindings{}, nil)
	if err != nil {
		return 0, err
	}
	return r.Sequence, nil
}

// Commit persists one frame under redundant commit evidence and returns the producer
// receipt. The receipt is withheld until every barrier below has passed:
//
//  1. each evidence copy's file and directory entry are durable (first commit only);
//  2. a PREPARED entry is durable in each copy -- the sequence is now allocated;
//  3. the record is durable in the segment;
//  4. configured attribution and relocation sidecars are file/directory durable;
//  5. a COMMITTED entry is durable in each copy.
//
// If any barrier fails, no receipt is returned and the spool fail-stops; restart
// resolution decides what the interrupted slot is. The failure is a *FailStopError,
// and every later commit is refused with it without touching the segment. On a
// shared allocator it also stops ordinary admission for every lane, but leaves
// recovery running: recovery is how a failed lane is repaired.
//
// WithAdmissionGate, when set, is consulted after validation and before
// allocator admission. A false answer returns ErrAdmissionPaused, which matches
// ErrAdmissionRefused: nothing is written or charged and no sequence is
// allocated. Terminal evidence and reclaim are not gated.
//
// With an allocator, a commit is then admitted for every byte it adds on disk
// (its record, sidecars, and the growth of both evidence copies) plus one
// terminalEvidenceAllowance for the acknowledgement that will resolve it. A
// refused admission returns an error matching ErrAdmissionRefused, writes
// nothing, and allocates no sequence.
func (s *Spool) Commit(eventID, body []byte, b Bindings) (CommitReceipt, error) {
	return s.commit("", eventID, body, b, nil)
}

// validateCommitInput checks the caller's arguments before any lock is taken.
func validateCommitInput(eventID, body []byte, b Bindings) error {
	if len(eventID) != 16 {
		return fmt.Errorf("%w: got %d", ErrEventIDLength, len(eventID))
	}
	if len(body) > maxBodyLen {
		return fmt.Errorf("%w: %d bytes", ErrBodyTooLarge, len(body))
	}
	for _, d := range [][]byte{b.ReceiptSHA256, b.AttributionSHA256} {
		if d != nil && len(d) != sha256.Size {
			return fmt.Errorf("%w: got %d", ErrBindingDigestLength, len(d))
		}
	}
	return nil
}

func (s *Spool) commit(flow string, eventID, body []byte, b Bindings, attribution *pendingAttribution) (CommitReceipt, error) {
	if err := validateCommitInput(eventID, body, b); err != nil {
		return CommitReceipt{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.seg == nil {
		return CommitReceipt{}, fmt.Errorf("spool: commit: %w", os.ErrClosed)
	}
	if s.failErr != nil {
		return CommitReceipt{}, s.failErr
	}
	if err := s.requireCurrentLayout(); err != nil {
		return CommitReceipt{}, err
	}
	if s.attributionIdentity != nil && attribution == nil {
		return CommitReceipt{}, ErrAttributionRequired
	}
	if attribution != nil {
		if err := s.prepareAttribution(s.nextSeq, eventID, body, attribution); err != nil {
			return CommitReceipt{}, err
		}
		b.AttributionSHA256 = attribution.entry.digest
	}
	sidecarCost, err := s.attributionCost(attribution)
	if err != nil {
		return CommitReceipt{}, err
	}
	// Segment rotation bounds (task 2.24) refuse before anything is written
	// or charged: a refused append allocates no sequence, so the producer can
	// rotate the lane's generation and retry it unchanged.
	accountingKey := b.AttributionSHA256
	if attribution != nil {
		accountingKey = attributionAccountingKey(attribution.entry.attribution)
	}
	if bound := s.segBounds.refusalFor(accountingKey); bound != "" {
		return CommitReceipt{}, rotationRefusal(bound, s.segBounds.stats())
	}
	if err := s.requireRelocatableAppend(len(body)); err != nil {
		return CommitReceipt{}, err
	}
	cost := uint64(minRecordLen+len(body)) + sidecarCost
	if s.alloc != nil {
		n, err := s.commitBytes(len(body))
		if err != nil {
			return CommitReceipt{}, err
		}
		cost = n + sidecarCost + terminalEvidenceAllowance
	}
	recovery := attribution != nil && attribution.grant != nil
	if !recovery && s.admitNew != nil && !s.admitNew(flow, cost) {
		return CommitReceipt{}, ErrAdmissionPaused
	}
	var charged uint64
	var recoveryCharge *recoveryAppendCharge
	if recovery {
		costs, err := s.recoveryAppendCosts(len(body), attribution)
		if err != nil {
			return CommitReceipt{}, err
		}
		recoveryCharge, err = attribution.grant.chargeAppend(s, costs, terminalEvidenceAllowance)
		if err != nil {
			return CommitReceipt{}, err
		}
	} else if s.alloc != nil {
		if err := s.alloc.admit(s.dir, cost); err != nil {
			return CommitReceipt{}, err
		}
		charged = cost
	}
	r, err := s.commitLocked(eventID, body, b, attribution)
	if recoveryCharge != nil {
		if err != nil {
			err = recoveryCharge.fail("relocation commit", err)
		} else {
			err = recoveryCharge.land()
		}
	} else if s.alloc != nil {
		// Admitted bytes stay charged even if the commit fails: a failed write may
		// still have put some of them on disk.
		s.alloc.settle(charged, err)
	}
	if err != nil {
		s.failErr = asFailStop(err)
		return CommitReceipt{}, s.failErr
	}
	return r, nil
}

// commitBytes is what committing the next sequence with a body of bodyLen adds on
// disk: its record, plus however far each evidence copy must grow to hold the
// slot's fixed-position entries.
func (s *Spool) commitBytes(bodyLen int) (uint64, error) {
	n := uint64(minRecordLen + bodyLen)
	end := s.evidencePosition(s.nextSeq, stateCommitted) + s.evidenceEntrySize()
	for c := range evidenceCopies {
		var size int64
		info, err := os.Stat(s.evidencePath(c))
		switch {
		case err == nil:
			size = info.Size()
		case !errors.Is(err, os.ErrNotExist):
			return 0, fmt.Errorf("spool: measure evidence copy %c: %w", copyTag(c), err)
		}
		if size < end {
			n += uint64(end - size)
		}
	}
	return n, nil
}

func (s *Spool) commitLocked(eventID, body []byte, b Bindings, attribution *pendingAttribution) (CommitReceipt, error) {
	if err := s.ensureEvidence(); err != nil {
		return CommitReceipt{}, err
	}

	seq := s.nextSeq
	rec := encodeRecord(seq, eventID, body)
	offset := s.segSize
	entry := evidenceEntry{
		version:      s.evidenceVersion,
		state:        statePrepared,
		sequence:     seq,
		generation:   s.nextGen,
		recordOffset: uint64(offset),
		recordLen:    uint32(len(rec)),
		recordSHA256: sha256.Sum256(body),
	}
	copy(entry.eventID[:], eventID)
	if b.ReceiptSHA256 != nil {
		entry.flags |= flagReceiptBinding
		copy(entry.receiptSHA256[:], b.ReceiptSHA256)
	}
	if b.AttributionSHA256 != nil {
		entry.flags |= flagAttributionBinding
		copy(entry.attributionSHA256[:], b.AttributionSHA256)
	}

	if attribution != nil && attribution.relocationDigest != nil {
		entry.flags |= flagRelocationBinding
		copy(entry.relocationSHA256[:], attribution.relocationDigest)
	}
	// Consume the sequence before any durable write. Once one PREPARED copy lands the
	// sequence is allocated and must never be reused, and a failure below fail-stops
	// the spool with the slot still uncommitted.
	s.nextSeq++
	s.nextGen++
	s.slots = append(s.slots, slotLoc{offset: offset, length: entry.recordLen})

	for _, c := range s.copyOrder {
		if err := s.crossAndWriteEvidence(prepareBarrier(c), c, entry); err != nil {
			return CommitReceipt{}, err
		}
	}

	if err := s.cross(barrierRecord); err != nil {
		return CommitReceipt{}, err
	}
	segPath := s.segmentPath()
	if _, err := s.seg.WriteAt(rec, offset); err != nil {
		return CommitReceipt{}, &FailStopError{Op: "write", Path: segPath, Err: err}
	}
	s.segSize += int64(len(rec))
	if err := s.seg.Sync(); err != nil {
		return CommitReceipt{}, &FailStopError{Op: "fsync", Path: segPath, Err: err}
	}

	if err := s.persistAttribution(seq, attribution); err != nil {
		return CommitReceipt{}, err
	}
	entry.state = stateCommitted
	entry.generation = s.nextGen
	s.nextGen++
	for _, c := range s.copyOrder {
		if err := s.crossAndWriteEvidence(commitBarrier(c), c, entry); err != nil {
			return CommitReceipt{}, err
		}
	}

	s.slots[seq-s.baseSeq-1].committed = true
	accountingKey := b.AttributionSHA256
	if attribution != nil {
		accountingKey = attributionAccountingKey(attribution.entry.attribution)
	}
	s.segBounds.observe(accountingKey)
	return CommitReceipt{
		Sequence:           seq,
		EventID:            append([]byte(nil), eventID...),
		RecordSHA256:       append([]byte(nil), entry.recordSHA256[:]...),
		EvidenceGeneration: entry.generation,
	}, nil
}

func (s *Spool) cross(b barrier) error {
	if s.beforeBarrier == nil {
		return nil
	}
	return s.beforeBarrier(b)
}

func (s *Spool) crossStat(file string) {
	if s.afterStat != nil {
		s.afterStat(file)
	}
}

func (s *Spool) evidencePath(c int) string {
	return filepath.Join(s.dataDir, evidenceDirName(c), evidenceFile)
}

// ensureEvidence makes each evidence copy's file AND the directory entries that make
// it discoverable durable. A copy that restart cannot find is not redundancy, so no
// receipt is issued until this has succeeded for both copies.
func (s *Spool) ensureEvidence() error {
	for _, c := range s.copyOrder {
		if s.evidenceDurable[c] {
			continue
		}
		path := s.evidencePath(c)
		if s.evidence[c] == nil {
			if err := durablefs.MkdirAll(filepath.Dir(path), dirPerm); err != nil {
				return fmt.Errorf("spool: mkdir evidence copy %c: %w", copyTag(c), err)
			}
			f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, filePerm)
			if err != nil {
				return fmt.Errorf("spool: create evidence copy %c: %w", copyTag(c), err)
			}
			s.evidence[c] = f
			if err := f.Sync(); err != nil {
				return fmt.Errorf("spool: fsync evidence copy %c: %w", copyTag(c), err)
			}
		}
		if err := s.cross(dirBarrier(c)); err != nil {
			return err
		}
		if err := fsyncDir(s.dataDir); err != nil {
			return err
		}
		if err := fsyncDir(filepath.Dir(path)); err != nil {
			return err
		}
		s.evidenceDurable[c] = true
	}
	return nil
}

func (s *Spool) crossAndWriteEvidence(b barrier, c int, e evidenceEntry) error {
	if err := s.cross(b); err != nil {
		return err
	}
	e.copyTag = copyTag(c)
	path := s.evidencePath(c)
	if _, err := s.evidence[c].WriteAt(e.encode(), s.evidencePosition(e.sequence, e.state)); err != nil {
		return &FailStopError{Op: "write", Path: path, Err: err}
	}
	if err := s.evidence[c].Sync(); err != nil {
		return &FailStopError{Op: "fsync", Path: path, Err: err}
	}
	return nil
}
