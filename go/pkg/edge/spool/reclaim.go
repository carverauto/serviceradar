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
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/durablefs"
)

var errReclaimState = errors.New("spool: invalid reclaim state")

const dataPrefix = ".spool-data-"
const checkpointSuffix = ".checkpoint"
const checkpointSize = 88

func dataName(base uint64) string { return fmt.Sprintf("%s%020d", dataPrefix, base) }

func dataBase(name string) (uint64, bool) {
	if !strings.HasPrefix(name, dataPrefix) || len(name) != len(dataPrefix)+20 {
		return 0, false
	}
	base, err := strconv.ParseUint(strings.TrimPrefix(name, dataPrefix), 10, 64)
	return base, err == nil && base > 0 && base < math.MaxUint64 && name == dataName(base)
}

func (s *Spool) segmentPath() string { return filepath.Join(s.dataDir, segmentFile) }
func (s *Spool) evidencePosition(seq uint64, state byte) int64 {
	return int64(2*(seq-s.baseSeq-1)+uint64(state-1)) * s.evidenceEntrySize()
}

// lane.seg is either the legacy regular file or a symlink to a data directory.
// The latter deliberately fails when opened by an older binary: it must not
// mistake a reclaimed segment for a new sequence space starting at one.
func (s *Spool) layoutName() (string, error) {
	path := filepath.Join(s.dir, segmentFile)
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	if info.Mode().IsRegular() {
		return "", nil
	}
	if info.Mode()&os.ModeSymlink == 0 {
		return "", fmt.Errorf("%w: invalid segment pointer", errReclaimState)
	}
	name, err := os.Readlink(path)
	if err != nil {
		return "", err
	}
	if _, ok := dataBase(name); !ok {
		return "", fmt.Errorf("%w: invalid segment directory", errReclaimState)
	}
	return name, nil
}

func (s *Spool) loadLayout() error {
	name, err := s.layoutName()
	if err != nil {
		return err
	}
	s.dataDir, s.baseSeq = s.dir, 0
	if name == "" {
		return nil
	}
	base, _ := dataBase(name)
	b, err := os.ReadFile(filepath.Join(s.dir, name+checkpointSuffix))
	if err != nil {
		return fmt.Errorf("spool: read reclaim checkpoint: %w", err)
	}
	if len(b) != checkpointSize || string(b[:8]) != "SRRECL01" {
		return fmt.Errorf("%w: invalid reclaim checkpoint", errReclaimState)
	}
	sum := sha256.Sum256(b[:56])
	if !bytes.Equal(sum[:], b[56:]) || binary.LittleEndian.Uint64(b[8:]) != base || binary.LittleEndian.Uint64(b[16:]) == 0 {
		return fmt.Errorf("%w: corrupt reclaim checkpoint", errReclaimState)
	}
	dataDir := filepath.Join(s.dir, name)
	info, err := os.Lstat(dataDir)
	if err != nil || !info.IsDir() {
		return fmt.Errorf("%w: missing data directory %s", errReclaimState, name)
	}
	info, err = os.Lstat(filepath.Join(dataDir, segmentFile))
	if err != nil || !info.Mode().IsRegular() {
		return fmt.Errorf("%w: missing reclaimed segment", errReclaimState)
	}
	s.dataDir, s.baseSeq, s.nextGen = dataDir, base, binary.LittleEndian.Uint64(b[16:])
	return nil
}

func (s *Spool) requireCurrentLayout() error {
	name, err := s.layoutName()
	if err != nil {
		return err
	}
	current := s.dir
	if name != "" {
		current = filepath.Join(s.dir, name)
	}
	if current != s.dataDir {
		return fmt.Errorf("%w: segment was reclaimed by another handle; reopen before writing", errReclaimState)
	}
	return nil
}

func (s *Spool) refreshLayout() error {
	if err := s.requireCurrentLayout(); err == nil {
		return nil
	}
	if err := s.closeFiles(); err != nil {
		return err
	}
	if err := s.loadLayout(); err != nil {
		return err
	}
	f, err := os.OpenFile(s.segmentPath(), os.O_RDWR, filePerm)
	if err != nil {
		return err
	}
	s.seg = f
	s.evidenceDurable = [evidenceCopies]bool{}
	s.segBounds = segmentBounds{limits: s.segBounds.limits}
	return s.open()
}

// ReclaimResolved retries reclamation after a restart or a busy recovery reserve.
// Only a fully drained segment whose every record has durable terminal evidence,
// accepted or permanently rejected, is eligible. A permanently rejected record
// leaves through local quarantine (see quarantine.go) before the segment goes.
func (s *Spool) ReclaimResolved() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.reclaimLocked(false)
}

func (s *Spool) storageErrLocked() error {
	if s.failErr != nil {
		return s.failErr
	}
	if s.alloc != nil {
		return s.alloc.Err()
	}
	return nil
}

func (s *Spool) needsReclaimLocked() bool {
	return s.baseSeq != s.cleanedBase || (s.resolved > s.baseSeq && s.resolved == s.nextSeq-1)
}

func (s *Spool) needsReclaim() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.storageErrLocked() != nil || s.needsReclaimLocked()
}

// reclaimPreconditionsLocked requires s.mu. Verify storage health even when
// the recovery coordinator owns cleanup and ordinary reclaim must stand down.
func (s *Spool) reclaimPreconditionsLocked() error {
	if s.failErr != nil {
		return s.failErr
	}
	if s.seg == nil {
		return os.ErrClosed
	}
	if err := s.requireCurrentLayout(); err != nil {
		return err
	}
	if s.alloc != nil && s.alloc.Err() != nil {
		return s.alloc.Err()
	}
	return nil
}

func (s *Spool) reclaimLocked(remeasure bool) error {
	if err := s.reclaimPreconditionsLocked(); err != nil {
		return err
	}
	if s.alloc != nil {
		s.alloc.mu.Lock()
		// An operation retains cleanup ownership even after source release
		// transfers destination bytes to ordinary accounting. Otherwise another
		// free recovery slot could invoke the evicting quarantine before archive.
		held := s.alloc.recoveryOwnerLocked(s.dir) != nil || s.alloc.heldInLaneLocked(s.dir) > 0
		s.alloc.mu.Unlock()
		if held {
			return nil
		}
	}
	// The sender retries reclaim before delivery. A recovery destination is
	// readable while its coordinator owns it, but only SealCoverage may lift
	// its resolution hold. All other lanes must pass the durable hold check.
	if err := s.requireNoRecoveryHold(); err != nil {
		return err
	}
	// A previous publication may have completed before its cleanup did.
	if s.cleanedBase != s.baseSeq {
		if err := s.cleanupReclaimed(); err != nil {
			return s.stopReclaim(nil, err)
		}
		remeasure = true
	}
	if remeasure && s.alloc != nil {
		if err := s.chargeLane(); err != nil {
			return err
		}
	}
	s.cleanedBase = s.baseSeq
	if s.resolved <= s.baseSeq || s.resolved != s.nextSeq-1 {
		return nil
	}
	proof, eligible, err := s.terminalProof()
	if err != nil || !eligible {
		return err
	}
	if err := s.removeQuarantineTemps(); err != nil {
		return err
	}
	before, err := s.laneBytes()
	if err != nil {
		return err
	}
	var grant *RecoveryGrant
	if s.alloc != nil {
		grant, err = s.alloc.AcquireRecovery(s.dir)
		if errors.Is(err, ErrRecoveryConcurrencyExhausted) {
			if !proof.acceptedOnly {
				return nil
			}
			return s.reclaimDuringRecovery(proof.digest)
		}
		if errors.Is(err, ErrReserveUnbacked) {
			return nil
		}
		if err != nil {
			return err
		}
	}
	quarantined, err := s.quarantine(grant, proof.permanent)
	if err != nil {
		return s.stopReclaim(grant, err)
	}
	if err := s.publishCheckpoint(grant, proof.digest); err != nil {
		return s.stopReclaim(grant, err)
	}
	if grant != nil {
		if err := s.settleReclaim(grant, before, quarantined); err != nil {
			return err
		}
	}
	s.cleanedBase = s.baseSeq
	return nil
}

// Another generation's recovery can wait for control receipts indefinitely.
// With no quarantine to copy, only a checkpoint and filesystem metadata need
// space. Admit both against ordinary capacity, including the free-space floor,
// without borrowing the active grant. If full, the next idle poll retries.
func (s *Spool) reclaimDuringRecovery(proof [sha256.Size]byte) error {
	charge := uint64(checkpointSize) + s.alloc.budgets[ArtifactFilesystemMetadata]
	if err := s.alloc.admit(s.dir, charge); err != nil {
		if errors.Is(err, ErrAdmissionRefused) {
			return nil
		}
		return err
	}
	defer s.alloc.settle(charge, nil)
	if err := s.publishCheckpoint(nil, proof); err != nil {
		return s.stopReclaim(nil, err)
	}
	// Keep all old bytes charged until the new layout and cleanup are durable.
	if err := s.chargeLane(); err != nil {
		return s.stopReclaim(nil, err)
	}
	s.cleanedBase = s.baseSeq
	return nil
}

func (s *Spool) publishCheckpoint(grant *RecoveryGrant, proof [sha256.Size]byte) error {
	if err := s.cross(barrierQuarantined); err != nil {
		return err
	}
	base := s.resolved
	name := dataName(base)
	checkpoint := make([]byte, checkpointSize)
	copy(checkpoint, "SRRECL01")
	binary.LittleEndian.PutUint64(checkpoint[8:], base)
	binary.LittleEndian.PutUint64(checkpoint[16:], s.nextGen)
	copy(checkpoint[24:], proof[:])
	sum := sha256.Sum256(checkpoint[:56])
	copy(checkpoint[56:], sum[:])
	path := filepath.Join(s.dir, name+checkpointSuffix)
	publish := func() error { return s.publishReclaimed(name) }
	switch {
	case grant != nil:
		if err := grant.WriteBarrier(ArtifactDestinationSegment, path, checkpoint); err != nil {
			return err
		}
		if err := grant.RunDestructive("publish reclaimed segment", publish); err != nil {
			return err
		}
	case s.alloc != nil:
		if err := writeBarrier(s.alloc.fs, path, checkpoint); err != nil {
			return err
		}
		if err := s.alloc.Err(); err != nil {
			return err
		}
		if err := publish(); err != nil {
			return err
		}
	default:
		if err := durablefs.WriteFile(path, checkpoint, filePerm); err != nil {
			return err
		}
		if err := publish(); err != nil {
			return err
		}
	}
	return s.cross(barrierReclaimCleaned)
}

func (s *Spool) publishReclaimed(name string) error {
	newDir := filepath.Join(s.dir, name)
	if err := durablefs.MkdirAll(newDir, dirPerm); err != nil {
		return err
	}
	// An interrupted prepare can leave this empty file behind. Never
	// truncate a nonempty file or follow a substituted symlink.
	newPath := filepath.Join(newDir, segmentFile)
	if info, err := os.Lstat(newPath); err == nil {
		if !info.Mode().IsRegular() || info.Size() != 0 {
			return fmt.Errorf("%w: nonempty reclaim destination", errReclaimState)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err := durablefs.WriteFile(newPath, nil, filePerm); err != nil {
		return err
	}
	if err := s.cross(barrierReclaimPrepared); err != nil {
		return err
	}
	tmp := filepath.Join(s.dir, ".reclaim-pointer")
	if err := os.Remove(tmp); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err := os.Symlink(name, tmp); err != nil {
		return err
	}
	if err := os.Rename(tmp, filepath.Join(s.dir, segmentFile)); err != nil {
		return err
	}
	if err := fsyncDir(s.dir); err != nil {
		return err
	}
	if err := s.cross(barrierReclaimPublished); err != nil {
		return err
	}
	if err := s.refreshLayout(); err != nil {
		return err
	}
	return s.cleanupReclaimed()
}

func (s *Spool) settleReclaim(grant *RecoveryGrant, before, quarantined uint64) error {
	after, err := s.laneBytes()
	if err != nil {
		return s.stopReclaim(grant, err)
	}
	if err := grant.Finish(); err != nil {
		return s.stopReclaim(grant, err)
	}
	// The new checkpoint and the entries this reclaim quarantined are charged to the
	// grant, not to the old lane.
	removed := before - (after - checkpointSize - quarantined)
	if err := grant.ReleaseSource(s.dir, removed); err != nil {
		return s.stopReclaim(grant, err)
	}
	if err := grant.ReleaseArtifacts(); err != nil {
		return s.stopReclaim(grant, err)
	}
	return s.chargeLane()
}

func (s *Spool) stopReclaim(grant *RecoveryGrant, err error) error {
	if grant != nil {
		err = grant.FailStop("reclaim", err)
	} else if s.alloc != nil {
		s.alloc.mu.Lock()
		s.alloc.failStopLocked(err)
		s.alloc.mu.Unlock()
	}
	s.failErr = asFailStop(err)
	return s.failErr
}

// Only directories older than the durable pointer are obsolete. A newer directory
// may belong to an in-progress preparation and is never removed by a reader.
func (s *Spool) cleanupReclaimed() error {
	if s.baseSeq == 0 {
		return nil
	}
	entries, err := os.ReadDir(s.dir)
	if err != nil {
		return err
	}
	for _, e := range entries {
		base, data := dataBase(e.Name())
		cpBase, cp := dataBase(strings.TrimSuffix(e.Name(), checkpointSuffix))
		seq, terminal := terminalSequence(e.Name())
		remove := (data && base < s.baseSeq) || (cp && strings.HasSuffix(e.Name(), checkpointSuffix) && cpBase < s.baseSeq) ||
			(terminal && seq <= s.baseSeq) || e.Name() == evidenceDirName(copyA) || e.Name() == evidenceDirName(copyB) || e.Name() == attributionFile || e.Name() == relocationFile
		if remove {
			if err := os.RemoveAll(filepath.Join(s.dir, e.Name())); err != nil {
				return err
			}
		}
	}
	if err := fsyncDir(s.dir); err != nil {
		return err
	}
	return nil
}

func (s *Spool) laneBytes() (uint64, error) {
	total, err := regularFileBytes(s.dir)
	if err != nil {
		return 0, err
	}
	entries, err := os.ReadDir(s.dir)
	if err != nil {
		return 0, err
	}
	for _, entry := range entries {
		_, data := dataBase(entry.Name())
		if !entry.IsDir() || (!data && entry.Name() != evidenceDirName(copyA) && entry.Name() != evidenceDirName(copyB)) {
			continue
		}
		dir := filepath.Join(s.dir, entry.Name())
		n, err := regularFileBytes(dir)
		if err != nil {
			return 0, err
		}
		total += n
		if data {
			for c := range evidenceCopies {
				n, err := regularFileBytes(filepath.Join(dir, evidenceDirName(c)))
				if err != nil && !errors.Is(err, os.ErrNotExist) {
					return 0, err
				}
				total += n
			}
		}
	}
	return total, nil
}
