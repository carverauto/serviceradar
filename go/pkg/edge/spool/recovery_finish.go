// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package spool

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	"google.golang.org/protobuf/proto"
)

// SignedResolution returns detached original bytes for the current trust owner.
func (c *RecoveryCompletion) SignedResolution() (*edgev1.RecoveryResolvedV1, *edgev1.EdgeSignedCapabilityV1, error) {
	resolved := new(edgev1.RecoveryResolvedV1)
	capability := new(edgev1.EdgeSignedCapabilityV1)
	if err := proto.Unmarshal(c.record.Resolution.Resolved, resolved); err != nil {
		return nil, nil, err
	}
	if err := proto.Unmarshal(c.record.Resolution.Capability, capability); err != nil {
		return nil, nil, err
	}
	return resolved, capability, nil
}

// Generations identifies immutable retained handles required to resume cleanup.
func (c *RecoveryCompletion) Generations() (GenerationIdentity, GenerationIdentity, []GenerationIdentity) {
	controls := make([]GenerationIdentity, 0, len(c.record.Targets)-1)
	for _, target := range c.record.Targets[1:] {
		controls = append(controls, target.Identity.clone())
	}
	return c.record.Source.clone(), c.record.Targets[0].Identity.clone(), controls
}

func (c *RecoveryCompletion) validateReceipt(validated *edgerecord.ValidatedRecoveryResolution) error {
	resolved, capability, err := validated.Snapshot()
	if err != nil {
		return err
	}
	stored, claims, err := c.SignedResolution()
	if err != nil {
		return err
	}
	if !proto.Equal(resolved, stored) || !proto.Equal(capability, claims) {
		return edgerecord.ErrRecoveryResolution
	}
	if !bytes.Equal(claims.GetSource().GetNetworkScopeId(), c.record.Source.Identity.NetworkScopeID) || !bytes.Equal(claims.GetSource().GetOriginPrincipalId(), c.record.Source.Identity.AgentID) {
		return edgerecord.ErrRecoveryResolution
	}
	return nil
}

// verifySourceReclaimed checks that the source generation still matches its
// durable reclaim checkpoint and that the source terminal archive is intact.
func (c *RecoveryCompletion) verifySourceReclaimed(source *Generation) error {
	var sourceIntent recoveryDeleteIntent
	if err := decodeRecoveryJSON(c.record.SourceCheckpoint, &sourceIntent); err != nil {
		return err
	}
	sourceProof, err := os.ReadFile(filepath.Join(source.dir, dataName(sourceIntent.HighWater)+checkpointSuffix))
	if err != nil {
		return err
	}
	if !bytes.Equal(sourceProof, recoveryCheckpoint(sourceIntent, c.record.SourceCheckpoint)) {
		return ErrRecoveryCoverage
	}
	if err = source.withOpen(func(s *Spool) error {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.baseSeq != sourceIntent.HighWater || s.nextSeq-1 != sourceIntent.HighWater {
			return ErrRecoveryCoverage
		}
		return s.requireCurrentLayout()
	}); err != nil {
		return err
	}
	return verifyRecoveryArchive(filepath.Join(c.dir, recoveryArchiveFile), c.record.SourceArchive, c.frozen)
}

// Finish revalidates all compact commitments before retrying cleanup. The carrier
// must come from the caller's current retained trust policy, never cached trust
// at the time RecordResolution originally persisted the receipt.
func (c *RecoveryCompletion) Finish(grant *RecoveryGrant, handles RecoveryCompletionGenerations, validated *edgerecord.ValidatedRecoveryResolution) error {
	reopened, err := OpenRecoveryCompletion(c.dir)
	if err != nil {
		return err
	}
	if !bytes.Equal(reopened.raw, c.raw) {
		return ErrRecoveryJournalConflict
	}
	if err := c.validateReceipt(validated); err != nil {
		return err
	}
	controls := append([]*Generation(nil), handles.Controls...)
	for _, g := range controls {
		if g == nil {
			return ErrRecoveryPlan
		}
	}
	sort.Slice(controls, func(i, j int) bool { return controls[i].RecoveryAttempt() < controls[j].RecoveryAttempt() })
	generations := append([]*Generation{handles.Destination}, controls...)
	if handles.Source == nil || !bytes.Equal(encodeIdentity(handles.Source.id), encodeIdentity(c.record.Source)) || len(generations) != len(c.record.Targets) {
		return ErrRecoveryPlan
	}
	if grant == nil || handles.Destination == nil || handles.Destination.dir != grant.lane {
		return ErrOutsideLane
	}
	if err = c.verifySourceReclaimed(handles.Source); err != nil {
		return err
	}
	for i, target := range c.record.Targets {
		g := generations[i]
		if g == nil || g.spool.alloc != grant.alloc || !g.Closed() || !bytes.Equal(encodeIdentity(g.id), encodeIdentity(target.Identity)) {
			return ErrRecoveryPlan
		}
		if target.Archive != destinationArchiveFile && target.Archive != fmt.Sprintf("control-%03d.archive", g.RecoveryAttempt()) {
			return ErrRecoveryPlan
		}
		if err = verifyRecoveryArchive(filepath.Join(c.dir, target.Archive), target.Descriptor, c.frozen); err != nil {
			return err
		}
	}
	completed, err := c.Completed()
	if err != nil {
		return err
	}
	if completed {
		return grant.completeCleanup(c.dir, append([]*Generation{handles.Source}, generations...))
	}
	for i, target := range c.record.Targets {
		if err = c.reclaimTarget(grant, generations[i], target); err != nil {
			return err
		}
	}
	if err = c.collectTransient(grant); err != nil {
		return err
	}
	digest := sha256.Sum256(c.raw)
	if err = writeCompletionPair(c.dir, recoveryPhaseCompleted, c.frozen, digest[:], grant); err != nil {
		return err
	}
	if _, err = readCompletionPair(c.dir, recoveryPhaseCompleted, c.frozen); err != nil {
		return err
	}
	return grant.completeCleanup(c.dir, append([]*Generation{handles.Source}, generations...))
}

// Completed reports paired completion of physical cleanup and transient GC.
// It is inventory state only; Finish still requires current receipt validation.
func (c *RecoveryCompletion) Completed() (bool, error) {
	raw, err := readCompletionPair(c.dir, recoveryPhaseCompleted, c.frozen)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	digest := sha256.Sum256(c.raw)
	if !bytes.Equal(raw, digest[:]) {
		return false, ErrRecoveryJournalConflict
	}
	return true, nil
}

func (c *RecoveryCompletion) reclaimTarget(grant *RecoveryGrant, g *Generation, target recoveryCleanupTarget) error {
	raw, err := json.Marshal(target)
	if err != nil {
		return err
	}
	intent := recoveryDeleteIntent{ReclaimThrough: target.Base, HighWater: target.HighWater, NextGeneration: target.NextGeneration, CoverageSHA256: target.TerminalSHA256, ArchiveSHA256: target.Descriptor.SHA256}
	checkpoint := recoveryCheckpoint(intent, append(bytes.Clone(c.raw), raw...))
	return g.withOpen(func(s *Spool) error {
		err := func() error {
			s.mu.Lock()
			defer s.mu.Unlock()
			if target.HighWater == target.Base {
				return nil
			}
			if s.baseSeq == target.HighWater {
				stored, err := os.ReadFile(filepath.Join(g.dir, dataName(target.HighWater)+checkpointSuffix))
				if err != nil {
					return err
				}
				if !bytes.Equal(stored, checkpoint) {
					return ErrRecoveryCoverage
				}
				return grant.RunDestructive("finish completed recovery target cleanup", s.cleanupReclaimed)
			}
			if s.baseSeq != target.Base || s.nextSeq-1 != target.HighWater {
				return ErrRecoveryCoverage
			}
			hold, err := readRecoveryHold(s.recoveryHoldPath())
			if err != nil {
				return err
			}
			if !bytes.Equal(hold, recoveryHoldRecord(g.id, c.frozen)) {
				return ErrRecoveryHeld
			}
			const metadata = 2*4096 + checkpointSize + 8
			if err := grant.Charge(ArtifactFilesystemMetadata, metadata); err != nil {
				return err
			}
			if err := s.writeResolved(target.HighWater); err != nil {
				return grant.FailStop("checkpoint archived recovery target", err)
			}
			s.resolved = target.HighWater
			if err := grant.WriteBarrier(ArtifactFilesystemMetadata, filepath.Join(g.dir, dataName(target.HighWater)+checkpointSuffix), checkpoint); err != nil {
				return err
			}
			if err := grant.RunDestructive("reclaim completed recovery target", func() error { return s.publishReclaimed(dataName(target.HighWater)) }); err != nil {
				return err
			}
			return grant.Landed(ArtifactFilesystemMetadata, g.dir, metadata)
		}()
		if err != nil {
			return err
		}
		return s.releaseRecoveryHold(c.frozen, grant)
	})
}

func (c *RecoveryCompletion) collectTransient(grant *RecoveryGrant) error {
	entries, err := recoveryPhaseEntries(c.dir)
	if err != nil {
		return err
	}
	var remove []string
	for _, entry := range entries {
		name := entry.Name()
		phase := false
		if strings.HasPrefix(name, "phase-") {
			key := strings.TrimPrefix(strings.TrimSuffix(name, ".tmp"), "phase-")
			if !strings.HasSuffix(key, "-a") && !strings.HasSuffix(key, "-b") {
				return ErrRecoveryJournalCorrupt
			}
			key = key[:len(key)-2]
			if !validRecoveryPhaseKey(key) {
				return ErrRecoveryJournalCorrupt
			}
			phase = true
		}
		if name == recoveryCopyA || name == recoveryCopyB || name == recoveryCopyA+".tmp" || name == recoveryCopyB+".tmp" || phase {
			if entry.IsDir() {
				return ErrRecoveryJournalCorrupt
			}
			remove = append(remove, filepath.Join(c.dir, name))
		}
	}
	return grant.RunDestructive("collect resolved recovery proofs", func() error {
		for _, path := range remove {
			if err := grant.alloc.fs.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
				return err
			}
		}
		return grant.alloc.fs.SyncDir(c.dir)
	})
}

func (g *RecoveryGrant) completeCleanup(dir string, generations []*Generation) error {
	charges := make(map[string]uint64, len(generations)+1)
	for _, generation := range generations {
		n, err := generation.spool.laneBytes()
		if err != nil {
			return err
		}
		charges[generation.dir] = n
	}
	n, err := regularFileBytes(dir)
	if err != nil {
		return err
	}
	charges[dir] = n
	g.step.Lock()
	defer g.step.Unlock()
	g.alloc.mu.Lock()
	defer g.alloc.mu.Unlock()
	if g.doneLocked() {
		return nil
	}
	if err = g.healthyLocked(); err != nil {
		return err
	}
	for owner, used := range charges {
		g.alloc.ordinary[owner] = used
	}
	g.finished = true
	g.sourceReleased = true
	g.artifactsReleased = true
	g.releaseStageLocked()
	return nil
}
