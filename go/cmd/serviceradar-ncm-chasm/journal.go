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
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"time"
)

var (
	errJournalStateDirRequired         = errors.New("journal_state_dir_required")
	errJournalCorruptEmptyFile         = errors.New("journal_corrupt: empty file")
	errJournalCorruptMissingEntriesMap = errors.New("journal_corrupt: missing entries map")
	errTOFUStateDirRequired            = errors.New("tofu_state_dir_required")
	errTOFUStoreCorruptEmptyFile       = errors.New("tofu_store_corrupt: empty file")
	errTOFUStoreCorruptMissingHostsMap = errors.New("tofu_store_corrupt: missing hosts map")
	errTOFUStoreUnavailable            = errors.New("tofu_store_unavailable")
	errStatePathNotConfigured          = errors.New("state_path_not_configured")
	errJournalCorrupt                  = errors.New("journal_corrupt")
)

const (
	journalStateAdmitted  = "admitted"
	journalStateCompleted = "completed"
	journalStateRelayed   = "relayed"
	maxRelayedRetained    = 4096
	minRelayedRetention   = 25 * time.Hour
)

type journalEntry struct {
	ReturnID     string           `json:"return_id"`
	Operation    string           `json:"operation"`
	DeviceUID    string           `json:"device_uid"`
	ConfigKind   string           `json:"config_kind"`
	VendorSyntax string           `json:"vendor_syntax"`
	State        string           `json:"state"`
	UpdatedAt    int64            `json:"updated_at"`
	Result       *executionResult `json:"result,omitempty"`
}

type journalFile struct {
	Entries map[string]*journalEntry `json:"entries"`
}

// executionJournal persists non-secret return admission and unacked completion
// results keyed by return_id so restarts never double-push changes and never
// drop completed results before Core acknowledges them. Collector credentials
// and secret runtime variables are NEVER stored in the journal.
type executionJournal struct {
	mu      sync.Mutex
	path    string
	entries map[string]*journalEntry
}

func openExecutionJournal(stateDir string) (*executionJournal, []executionResult, error) {
	if stateDir == "" {
		return nil, nil, errJournalStateDirRequired
	}
	j := &executionJournal{
		entries: map[string]*journalEntry{},
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return nil, nil, err
	}
	j.path = filepath.Join(stateDir, "returns-journal.json")
	raw, err := os.ReadFile(j.path)
	if err != nil {
		if !os.IsNotExist(err) {
			return nil, nil, err
		}
	} else {
		if len(raw) == 0 {
			return nil, nil, errJournalCorruptEmptyFile
		}
		var jf journalFile
		if err := json.Unmarshal(raw, &jf); err != nil {
			return nil, nil, fmt.Errorf("journal_corrupt: %w", err)
		}
		if jf.Entries == nil {
			return nil, nil, errJournalCorruptMissingEntriesMap
		}
		for id, entry := range jf.Entries {
			if entry == nil {
				return nil, nil, fmt.Errorf("%w: nil entry for %q", errJournalCorrupt, id)
			}
		}
		j.entries = jf.Entries
	}

	var toRelay []executionResult
	dirty := false
	now := time.Now().Unix()

	for _, entry := range j.entries {
		switch entry.State {
		case journalStateAdmitted:
			res := executionResult{
				ReturnID:     entry.ReturnID,
				Operation:    entry.Operation,
				DeviceUID:    entry.DeviceUID,
				ConfigKind:   entry.ConfigKind,
				VendorSyntax: entry.VendorSyntax,
				Status:       "failed",
				Error:        "interrupted_during_execution_ambiguous_outcome",
			}
			entry.State = journalStateCompleted
			entry.UpdatedAt = now
			entry.Result = &res
			toRelay = append(toRelay, res)
			dirty = true
		case journalStateCompleted:
			if entry.Result != nil {
				toRelay = append(toRelay, *entry.Result)
			}
		}
	}

	if dirty {
		if err := j.persistLocked(); err != nil {
			return nil, nil, err
		}
	}

	return j, toRelay, nil
}

func (j *executionJournal) admit(req commandRequest) (duplicate bool, err error) {
	j.mu.Lock()
	defer j.mu.Unlock()

	if _, exists := j.entries[req.ReturnID]; exists {
		return true, nil
	}

	j.entries[req.ReturnID] = &journalEntry{
		ReturnID:     req.ReturnID,
		Operation:    req.Operation,
		DeviceUID:    req.DeviceUID,
		ConfigKind:   req.ConfigKind,
		VendorSyntax: req.VendorSyntax,
		State:        journalStateAdmitted,
		UpdatedAt:    time.Now().Unix(),
	}
	if err := j.persistLocked(); err != nil {
		delete(j.entries, req.ReturnID)
		return false, err
	}
	return false, nil
}

func (j *executionJournal) unadmit(returnID string) error {
	j.mu.Lock()
	defer j.mu.Unlock()
	if entry, ok := j.entries[returnID]; ok && entry.State == journalStateAdmitted {
		delete(j.entries, returnID)
		if err := j.persistLocked(); err != nil {
			j.entries[returnID] = entry
			return err
		}
	}
	return nil
}

func (j *executionJournal) markCompleted(res executionResult) error {
	j.mu.Lock()
	defer j.mu.Unlock()

	copyRes := res
	entry, ok := j.entries[res.ReturnID]
	if !ok {
		entry = &journalEntry{ReturnID: res.ReturnID}
		j.entries[res.ReturnID] = entry
	}
	entry.Operation = res.Operation
	entry.DeviceUID = res.DeviceUID
	entry.ConfigKind = res.ConfigKind
	entry.VendorSyntax = res.VendorSyntax
	entry.State = journalStateCompleted
	entry.UpdatedAt = time.Now().Unix()
	entry.Result = &copyRes
	return j.persistLocked()
}

func (j *executionJournal) markRelayed(returnID string) error {
	if returnID == "" {
		return nil
	}
	j.mu.Lock()
	defer j.mu.Unlock()

	entry, ok := j.entries[returnID]
	if !ok {
		return nil
	}
	entry.State = journalStateRelayed
	entry.UpdatedAt = time.Now().Unix()
	entry.Result = nil

	j.pruneRelayedLocked(time.Now().Unix())
	return j.persistLocked()
}

func (j *executionJournal) pruneRelayedLocked(nowUnix int64) {
	type pair struct {
		id string
		ts int64
	}
	cutoff := nowUnix - int64(minRelayedRetention/time.Second)
	var totalRelayed int
	var expired []pair
	for id, entry := range j.entries {
		if entry.State == journalStateRelayed {
			totalRelayed++
			if entry.UpdatedAt <= cutoff {
				expired = append(expired, pair{id: id, ts: entry.UpdatedAt})
			}
		}
	}
	if totalRelayed <= maxRelayedRetained || len(expired) == 0 {
		return
	}
	sort.Slice(expired, func(i, k int) bool { return expired[i].ts < expired[k].ts })
	drop := totalRelayed - maxRelayedRetained
	if drop > len(expired) {
		drop = len(expired)
	}
	for i := 0; i < drop; i++ {
		delete(j.entries, expired[i].id)
	}
}

func (j *executionJournal) persistLocked() error {
	return atomicWriteJSON(j.path, journalFile{Entries: j.entries})
}

type tofuHostsFile struct {
	Hosts map[string]string `json:"hosts"`
}

type tofuHostStore struct {
	mu    sync.Mutex
	path  string
	hosts map[string]string
}

func openTofuHostStore(stateDir string) (*tofuHostStore, error) {
	if stateDir == "" {
		return nil, errTOFUStateDirRequired
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return nil, err
	}
	s := &tofuHostStore{
		path:  filepath.Join(stateDir, "tofu-hosts.json"),
		hosts: map[string]string{},
	}
	raw, err := os.ReadFile(s.path)
	if err != nil {
		if !os.IsNotExist(err) {
			return nil, err
		}
		return s, nil
	}
	if len(raw) == 0 {
		return nil, errTOFUStoreCorruptEmptyFile
	}
	var tf tofuHostsFile
	if err := json.Unmarshal(raw, &tf); err != nil {
		return nil, fmt.Errorf("tofu_store_corrupt: %w", err)
	}
	if tf.Hosts == nil {
		return nil, errTOFUStoreCorruptMissingHostsMap
	}
	s.hosts = tf.Hosts
	return s, nil
}

func (s *tofuHostStore) verifyOrPin(addr, expected, presented string) error {
	if s == nil {
		return errTOFUStoreUnavailable
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	if existing, ok := s.hosts[addr]; ok {
		if existing != presented {
			return errHostKeyMismatch
		}
		return nil
	}
	if expected != "" && expected != presented {
		return errHostKeyMismatch
	}
	s.hosts[addr] = presented
	if err := atomicWriteJSON(s.path, tofuHostsFile{Hosts: s.hosts}); err != nil {
		delete(s.hosts, addr)
		return err
	}
	return nil
}

func atomicWriteJSON(path string, v any) error {
	if path == "" {
		return errStatePathNotConfigured
	}
	encoded, err := json.Marshal(v)
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(encoded); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, path)
}
