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

// Command serviceradar-ncm-chasm is the pure-Go agent-sidecar native add-on
// embedding github.com/google/chasm/go for SSH network configuration backups,
// diagnostics, parameterized CLI Command Scripts (C_SEQUENCE), and literal
// rollbacks with zero Python dependencies.
package main

import (
	"context"
	"errors"
	"log"
	"os"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon/sdk"
)

const (
	addonID         = "ncm"
	addonVersion    = "0.1.0"
	workQueueSize   = 128
	defaultStateDir = "/var/lib/serviceradar/ncm-chasm"
)

type ncmConfig struct {
	DefaultTimeoutSeconds  int               `json:"default_timeout_seconds"`
	MaxConcurrentSessions  int               `json:"max_concurrent_sessions"`
	ChunkSizeBytes         int               `json:"chunk_size_bytes"`
	KnownHosts             map[string]string `json:"known_hosts"`
	EnvelopeKeyB64         string            `json:"envelope_key_b64"`
	PreviousEnvelopeKeyB64 string            `json:"previous_envelope_key_b64"`
	StateDir               string            `json:"state_dir"`

	retainedEnvelopeKeys []string
}

func (c ncmConfig) candidateEnvelopeKeys() []string {
	keys := make([]string, 0, 2+len(c.retainedEnvelopeKeys))
	if c.EnvelopeKeyB64 != "" {
		keys = append(keys, c.EnvelopeKeyB64)
	}
	if c.PreviousEnvelopeKeyB64 != "" {
		keys = append(keys, c.PreviousEnvelopeKeyB64)
	}
	keys = append(keys, c.retainedEnvelopeKeys...)
	return keys
}

func defaultConfig() ncmConfig {
	stateDir := os.Getenv("STATE_DIRECTORY")
	if stateDir == "" {
		stateDir = defaultStateDir
	}
	return ncmConfig{
		DefaultTimeoutSeconds: 60,
		MaxConcurrentSessions: 4,
		ChunkSizeBytes:        defaultRawChunkBytes,
		KnownHosts:            map[string]string{},
		StateDir:              stateDir,
	}
}

type queuedWork struct {
	returnID string
	payload  []byte
	cfg      ncmConfig
	journal  *executionJournal
}

type ncmAddon struct {
	records  *spool
	executor *executor
	limiter  *sessionLimiter

	mu         sync.Mutex
	cfg        ncmConfig
	journal    *executionJournal
	journalErr error
	tofuStore  *tofuHostStore
	tofuErr    error
	workQueue  chan queuedWork
	wg         sync.WaitGroup
}

func newNCMAddon(exec *executor) *ncmAddon {
	return newNCMAddonWithStateDir(exec, "")
}

func newNCMAddonWithStateDir(exec *executor, stateDir string) *ncmAddon {
	cfg := defaultConfig()
	if stateDir != "" {
		cfg.StateDir = stateDir
	}
	if exec == nil {
		exec = newExecutor(nil)
	}
	a := &ncmAddon{
		executor:  exec,
		limiter:   newSessionLimiter(cfg.MaxConcurrentSessions),
		cfg:       cfg,
		workQueue: make(chan queuedWork, workQueueSize),
	}
	a.records = newSpool(uint64(time.Now().UnixMicro()), func(returnID string) {
		a.mu.Lock()
		j := a.journal
		a.mu.Unlock()
		if j != nil {
			if err := j.markRelayed(returnID); err != nil {
				log.Printf("ncm-chasm: failed to persist relayed state for %s: %v", returnID, err)
			}
		}
	})
	j, pendingResults, err := openExecutionJournal(cfg.StateDir)
	if err != nil {
		a.journalErr = err
		log.Printf("ncm-chasm: durable journal unavailable at %q: %v", cfg.StateDir, err)
	} else {
		a.journal = j
		a.enqueueRecovered(j, pendingResults, cfg.ChunkSizeBytes)
	}
	ts, tErr := openTofuHostStore(cfg.StateDir)
	if tErr != nil {
		a.tofuErr = tErr
		log.Printf("ncm-chasm: durable TOFU host store unavailable at %q: %v", cfg.StateDir, tErr)
	} else {
		a.tofuStore = ts
	}
	go a.runWorkerDispatcher()
	return a
}

func journalRelayCallback(j *executionJournal) func(string) {
	return func(returnID string) {
		if j != nil {
			if err := j.markRelayed(returnID); err != nil {
				log.Printf("ncm-chasm: failed to persist relayed state for %s: %v", returnID, err)
			}
		}
	}
}

func (a *ncmAddon) enqueueRecovered(j *executionJournal, pendingResults []executionResult, chunkSize int) {
	if len(pendingResults) == 0 {
		return
	}
	var deferred []executionResult
	for _, res := range pendingResults {
		if a.tryEnqueueOrTerminal(j, res, chunkSize) {
			deferred = append(deferred, res)
		}
	}
	if len(deferred) > 0 {
		go func() {
			for _, res := range deferred {
				a.enqueueResultBlockingFor(j, res, chunkSize)
			}
		}()
	}
}

// tryEnqueueOrTerminal attempts a single enqueue of res (falling back to a
// bounded terminal failure record on permanent encoding/size errors). Returns
// true only when transient spool capacity pressure requires a later retry.
func (a *ncmAddon) tryEnqueueOrTerminal(j *executionJournal, res executionResult, chunkSize int) bool {
	cb := journalRelayCallback(j)
	err := a.records.enqueueChunkedWithCallback(res, chunkSize, cb)
	if err == nil {
		return false
	}
	if errors.Is(err, errSpoolFull) {
		return true
	}
	code := terminalErrorCode(err)
	log.Printf("ncm-chasm: permanent relay error for %s (%v); emitting terminal failure %s", res.ReturnID, err, code)
	failRes := terminalFailureResult(res, code)
	persistCompletionTo(j, failRes)

	err = a.records.enqueueChunkedWithCallback(failRes, chunkSize, cb)
	if err == nil {
		return false
	}
	if errors.Is(err, errSpoolFull) {
		return true
	}
	minRes := executionResult{ReturnID: res.ReturnID, Status: "failed", Error: code}
	err = a.records.enqueueChunkedWithCallback(minRes, chunkSize, cb)
	if err == nil {
		return false
	}
	if errors.Is(err, errSpoolFull) {
		return true
	}
	if err != nil {
		log.Printf("ncm-chasm: unable to enqueue minimal terminal failure for %s: %v", res.ReturnID, err)
	}
	return false
}

func (a *ncmAddon) enqueueResultBlocking(res executionResult, chunkSize int) {
	a.mu.Lock()
	j := a.journal
	a.mu.Unlock()
	a.enqueueResultBlockingFor(j, res, chunkSize)
}

func (a *ncmAddon) enqueueResultBlockingFor(j *executionJournal, res executionResult, chunkSize int) {
	cb := journalRelayCallback(j)
	target := res
	for {
		err := a.records.enqueueChunkedWithCallback(target, chunkSize, cb)
		if err == nil {
			return
		}
		if errors.Is(err, errSpoolFull) {
			time.Sleep(50 * time.Millisecond)
			continue
		}
		code := terminalErrorCode(err)
		log.Printf("ncm-chasm: permanent relay error for %s (%v); emitting terminal failure %s", target.ReturnID, err, code)

		if target.Body != "" || target.TraceRedacted != "" || target.Status != "failed" {
			target = terminalFailureResult(target, code)
			persistCompletionTo(j, target)
			continue
		}
		if target.DeviceUID != "" || target.Operation != "" || target.HostKeySHA256 != "" {
			target = executionResult{ReturnID: target.ReturnID, Status: "failed", Error: code}
			continue
		}
		log.Printf("ncm-chasm: unable to enqueue minimal terminal failure for %s: %v", target.ReturnID, err)
		return
	}
}

func terminalErrorCode(err error) string {
	if errors.Is(err, errResultTooLarge) {
		return "result_too_large"
	}
	return "encoding_failed"
}

func persistCompletionTo(j *executionJournal, res executionResult) {
	if j != nil {
		if err := j.markCompleted(res); err != nil {
			log.Printf("ncm-chasm: failed to persist completion for %s: %v", res.ReturnID, err)
		}
	}
}

func (a *ncmAddon) runWorkerDispatcher() {
	for job := range a.workQueue {
		a.limiter.acquire()
		go func(w queuedWork) {
			defer a.wg.Done()

			res := a.executor.runReturn(context.Background(), w.returnID, w.payload, w.cfg, a.verifyOrPinHostKey)
			a.limiter.release()

			persistCompletionTo(w.journal, res)
			a.enqueueResultBlockingFor(w.journal, res, w.cfg.ChunkSizeBytes)
		}(job)
	}
}

func main() {
	sdk.Serve(newNCMAddon(nil))
}
