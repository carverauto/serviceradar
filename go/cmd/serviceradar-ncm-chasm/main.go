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
	"crypto/cipher"
	"errors"
	"log"
	"os"
	"sync"
	"sync/atomic"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon/sdk"
)

const (
	addonID         = "ncm"
	addonVersion    = "0.1.0"
	workQueueSize   = 128
	defaultStateDir = "/var/lib/serviceradar/ncm-chasm"
)

// ncmConfig is treated as immutable once published into ncmAddon.cfg so
// hot-path readers take an atomic pointer load with zero map cloning.
type ncmConfig struct {
	KnownHosts             map[string]string `json:"known_hosts"`
	envelopeAEADs          []cipher.AEAD
	retainedEnvelopeKeys   []string
	EnvelopeKeyB64         string `json:"envelope_key_b64"`
	PreviousEnvelopeKeyB64 string `json:"previous_envelope_key_b64"`
	DefaultTimeoutSeconds  int    `json:"default_timeout_seconds"`
	MaxConcurrentSessions  int    `json:"max_concurrent_sessions"`
	ChunkSizeBytes         int    `json:"chunk_size_bytes"`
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

func defaultStateDirPath() string {
	if stateDir := os.Getenv("STATE_DIRECTORY"); stateDir != "" {
		return stateDir
	}
	return defaultStateDir
}

func defaultConfig() ncmConfig {
	return ncmConfig{
		DefaultTimeoutSeconds: 60,
		MaxConcurrentSessions: 4,
		ChunkSizeBytes:        defaultRawChunkBytes,
		KnownHosts:            map[string]string{},
	}
}

type queuedWork struct {
	cfg      *ncmConfig
	journal  *executionJournal
	payload  []byte
	returnID string
}

type ncmAddon struct {
	records    *spool
	executor   *executor
	limiter    *sessionLimiter
	journal    *executionJournal
	journalErr error
	tofuStore  *tofuHostStore
	tofuErr    error
	workQueue  chan queuedWork
	stateDir   string
	cfg        atomic.Pointer[ncmConfig]
	mu         sync.Mutex
	wg         sync.WaitGroup
}

func newNCMAddon(exec *executor) *ncmAddon {
	return newNCMAddonWithStateDir(exec, "")
}

func newNCMAddonWithStateDir(exec *executor, stateDir string) *ncmAddon {
	cfg := defaultConfig()
	if stateDir == "" {
		stateDir = defaultStateDirPath()
	}
	if exec == nil {
		exec = newExecutor(nil)
	}
	a := &ncmAddon{
		executor:  exec,
		limiter:   newSessionLimiter(cfg.MaxConcurrentSessions),
		workQueue: make(chan queuedWork, workQueueSize),
		stateDir:  stateDir,
	}
	a.cfg.Store(&cfg)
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
	j, pendingResults, err := openExecutionJournal(a.stateDir)
	if err != nil {
		a.journalErr = err
		log.Printf("ncm-chasm: durable journal unavailable at %q: %v", a.stateDir, err)
	} else {
		a.journal = j
		a.enqueueRecovered(j, pendingResults, cfg.ChunkSizeBytes)
	}
	ts, tErr := openTofuHostStore(a.stateDir)
	if tErr != nil {
		a.tofuErr = tErr
		log.Printf("ncm-chasm: durable TOFU host store unavailable at %q: %v", a.stateDir, tErr)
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
	payloads, err := prepareChunkPayloads(res, chunkSize)
	if err == nil {
		_, err = a.records.enqueuePrepared(payloads, res.ReturnID, cb)
		if err == nil {
			return false
		}
		if errors.Is(err, errSpoolFull) {
			return true
		}
	}
	code := terminalErrorCode(err)
	log.Printf("ncm-chasm: permanent relay error for %s (%v); emitting terminal failure %s", res.ReturnID, err, code)
	failRes := terminalFailureResult(res, code)
	persistCompletionTo(j, failRes)

	payloads, err = prepareChunkPayloads(failRes, chunkSize)
	if err == nil {
		_, err = a.records.enqueuePrepared(payloads, failRes.ReturnID, cb)
		if err == nil {
			return false
		}
		if errors.Is(err, errSpoolFull) {
			return true
		}
	}
	minRes := executionResult{ReturnID: res.ReturnID, Status: "failed", Error: code}
	payloads, err = prepareChunkPayloads(minRes, chunkSize)
	if err == nil {
		_, err = a.records.enqueuePrepared(payloads, minRes.ReturnID, cb)
		if err == nil {
			return false
		}
		if errors.Is(err, errSpoolFull) {
			return true
		}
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
		payloads, err := prepareChunkPayloads(target, chunkSize)
		if err == nil {
			for {
				waitCh, enqErr := a.records.enqueuePrepared(payloads, target.ReturnID, cb)
				if enqErr == nil {
					return
				}
				if errors.Is(enqErr, errSpoolFull) {
					<-waitCh
					continue
				}
				err = enqErr
				break
			}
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
			// Hold the session slot through enqueue so a full spool bounds
			// parked workers to MaxConcurrentSessions instead of piling up in RAM.
			defer a.limiter.release()

			res := a.executor.runReturn(context.Background(), w.returnID, w.payload, *w.cfg, a.verifyOrPinHostKey)
			persistCompletionTo(w.journal, res)
			a.enqueueResultBlockingFor(w.journal, res, w.cfg.ChunkSizeBytes)
		}(job)
	}
}

func main() {
	sdk.Serve(newNCMAddon(nil))
}
