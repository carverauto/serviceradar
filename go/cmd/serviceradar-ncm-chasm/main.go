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
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log"
	"net"
	"os"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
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

// sessionLimiter provides a single shared concurrency accounting mechanism
// across dynamic Configure updates so already-active sessions count toward
// a lowered MaxConcurrentSessions limit.
type sessionLimiter struct {
	mu     sync.Mutex
	cond   *sync.Cond
	active int
	limit  int
}

func newSessionLimiter(limit int) *sessionLimiter {
	if limit <= 0 {
		limit = 1
	}
	l := &sessionLimiter{limit: limit}
	l.cond = sync.NewCond(&l.mu)
	return l
}

func (l *sessionLimiter) setLimit(limit int) {
	if limit <= 0 {
		limit = 1
	}
	l.mu.Lock()
	l.limit = limit
	l.cond.Broadcast()
	l.mu.Unlock()
}

func (l *sessionLimiter) acquire() {
	l.mu.Lock()
	for l.active >= l.limit {
		l.cond.Wait()
	}
	l.active++
	l.mu.Unlock()
}

func (l *sessionLimiter) release() {
	l.mu.Lock()
	if l.active > 0 {
		l.active--
	}
	l.cond.Broadcast()
	l.mu.Unlock()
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

func (a *ncmAddon) Info(context.Context) (addon.Info, error) {
	return addon.Info{
		ID:      addonID,
		Version: addonVersion,
		Capabilities: []string{
			addonID,
			addon.CapabilityRecordRelayV1,
			addon.CapabilityRecordReturnV1,
		},
	}, nil
}

func (a *ncmAddon) Configure(_ context.Context, configJSON []byte) (addon.ConfigureResult, error) {
	sum := sha256.Sum256(configJSON)
	hash := hex.EncodeToString(sum[:])

	cfg := defaultConfig()
	if len(configJSON) > 0 {
		if err := json.Unmarshal(configJSON, &cfg); err != nil {
			return addon.ConfigureResult{ConfigHash: hash, Accepted: false, Error: err.Error()}, nil
		}
	}
	if cfg.DefaultTimeoutSeconds <= 0 {
		cfg.DefaultTimeoutSeconds = 60
	}
	if cfg.MaxConcurrentSessions <= 0 {
		cfg.MaxConcurrentSessions = 4
	}
	if cfg.MaxConcurrentSessions > 64 {
		cfg.MaxConcurrentSessions = 64
	}
	if cfg.ChunkSizeBytes <= 0 || cfg.ChunkSizeBytes > maxRawChunkBytes {
		cfg.ChunkSizeBytes = defaultRawChunkBytes
	}
	if cfg.KnownHosts == nil {
		cfg.KnownHosts = map[string]string{}
	}
	if cfg.StateDir == "" {
		cfg.StateDir = defaultConfig().StateDir
	}

	var recovered []executionResult
	var recoveredJournal *executionJournal
	a.mu.Lock()
	prevDir := a.cfg.StateDir
	prevKey := a.cfg.EnvelopeKeyB64
	prevRetained := a.cfg.retainedEnvelopeKeys

	if a.journal != nil && cfg.StateDir != prevDir {
		a.mu.Unlock()
		return addon.ConfigureResult{
			ConfigHash: hash,
			Accepted:   false,
			Error:      "state_dir_immutable_after_journal_open",
		}, nil
	}

	if a.journal == nil || a.journalErr != nil {
		j, pendingResults, err := openExecutionJournal(cfg.StateDir)
		if err != nil {
			a.journalErr = err
			a.mu.Unlock()
			log.Printf("ncm-chasm: configure rejected; durable journal error at %q: %v", cfg.StateDir, err)
			return addon.ConfigureResult{ConfigHash: hash, Accepted: false, Error: err.Error()}, nil
		}
		a.journal = j
		a.journalErr = nil
		recovered = pendingResults
		recoveredJournal = j
	}

	if a.tofuStore == nil || a.tofuErr != nil {
		ts, err := openTofuHostStore(cfg.StateDir)
		if err != nil {
			a.tofuErr = err
			a.mu.Unlock()
			log.Printf("ncm-chasm: configure rejected; durable TOFU store error at %q: %v", cfg.StateDir, err)
			return addon.ConfigureResult{ConfigHash: hash, Accepted: false, Error: err.Error()}, nil
		}
		a.tofuStore = ts
		a.tofuErr = nil
	}

	retained := make([]string, 0, 2)
	if prevKey != "" && prevKey != cfg.EnvelopeKeyB64 && prevKey != cfg.PreviousEnvelopeKeyB64 {
		retained = append(retained, prevKey)
	}
	for _, k := range prevRetained {
		if k != "" && k != cfg.EnvelopeKeyB64 && k != cfg.PreviousEnvelopeKeyB64 && len(retained) < 2 {
			retained = append(retained, k)
		}
	}
	cfg.retainedEnvelopeKeys = retained
	a.cfg = cfg
	a.mu.Unlock()

	a.limiter.setLimit(cfg.MaxConcurrentSessions)
	if len(recovered) > 0 {
		a.enqueueRecovered(recoveredJournal, recovered, cfg.ChunkSizeBytes)
	}

	return addon.ConfigureResult{ConfigHash: hash, Accepted: true}, nil
}

func (a *ncmAddon) Health(context.Context) (addon.Health, error) {
	a.mu.Lock()
	j := a.journal
	jErr := a.journalErr
	ts := a.tofuStore
	tErr := a.tofuErr
	a.mu.Unlock()
	if j == nil || jErr != nil {
		reason := "durable_journal_unavailable"
		if jErr != nil {
			reason = jErr.Error()
		}
		return addon.Health{
			Status:            addon.HealthUnhealthy,
			Version:           addonVersion,
			DegradationReason: reason,
		}, nil
	}
	if ts == nil || tErr != nil {
		reason := "durable_tofu_store_unavailable"
		if tErr != nil {
			reason = tErr.Error()
		}
		return addon.Health{
			Status:            addon.HealthUnhealthy,
			Version:           addonVersion,
			DegradationReason: reason,
		}, nil
	}
	return addon.Health{
		Status:  addon.HealthHealthy,
		Version: addonVersion,
	}, nil
}

func (a *ncmAddon) snapshotConfig() ncmConfig {
	a.mu.Lock()
	defer a.mu.Unlock()
	copiedHosts := make(map[string]string, len(a.cfg.KnownHosts))
	for k, v := range a.cfg.KnownHosts {
		copiedHosts[k] = v
	}
	copiedRetained := append([]string(nil), a.cfg.retainedEnvelopeKeys...)
	c := a.cfg
	c.KnownHosts = copiedHosts
	c.retainedEnvelopeKeys = copiedRetained
	return c
}

func lookupKnownHostPin(knownHosts map[string]string, addr string) string {
	if pin := knownHosts[addr]; pin != "" {
		return pin
	}
	if host, _, err := net.SplitHostPort(addr); err == nil {
		if pin := knownHosts[host]; pin != "" {
			return pin
		}
	}
	return ""
}

func (a *ncmAddon) verifyOrPinHostKey(policy, addr, expected, presented string) error {
	if policy == "" {
		policy = hostKeyPolicyKnownHosts
	}
	switch policy {
	case hostKeyPolicySkipVerify:
		return nil
	case hostKeyPolicyKnownHosts:
		pin := expected
		if pin == "" {
			cfg := a.snapshotConfig()
			pin = lookupKnownHostPin(cfg.KnownHosts, addr)
		}
		if pin == "" || pin != presented {
			return errHostKeyMismatch
		}
		return nil
	case hostKeyPolicyTOFU:
		a.mu.Lock()
		store := a.tofuStore
		a.mu.Unlock()
		if expected == "" {
			cfg := a.snapshotConfig()
			expected = lookupKnownHostPin(cfg.KnownHosts, addr)
		}
		return store.verifyOrPin(addr, expected, presented)
	default:
		return errHostKeyMismatch
	}
}

var (
	_ addon.RecordRelaySource = (*ncmAddon)(nil)
	_ addon.RecordReturnSink  = (*ncmAddon)(nil)
)

func (a *ncmAddon) RelayRecords(ctx context.Context, acks <-chan uint64) (<-chan *addon.AddonRecordFrame, error) {
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case watermark, ok := <-acks:
				if !ok {
					return
				}
				a.records.ack(watermark)
			}
		}
	}()

	out := make(chan *addon.AddonRecordFrame)
	go func() {
		defer close(out)
		var sent uint64
		for {
			frames, wake := a.records.after(sent)
			for _, frame := range frames {
				select {
				case out <- frame:
					sent = frame.GetSeq()
				case <-ctx.Done():
					return
				}
			}
			select {
			case <-wake:
			case <-ctx.Done():
				return
			}
		}
	}()
	return out, nil
}

func (a *ncmAddon) StreamRecordReturns(ctx context.Context, frames <-chan *addon.RecordReturnFrame) (<-chan string, error) {
	acks := make(chan string)
	go func() {
		defer close(acks)
		for {
			var frame *addon.RecordReturnFrame
			select {
			case <-ctx.Done():
				return
			case f, ok := <-frames:
				if !ok {
					return
				}
				frame = f
			}

			if len(frame.GetPayload()) > addon.MaxRecordReturnPayloadBytes {
				continue
			}

			returnID := frame.GetReturnId()
			if returnID == "" {
				continue
			}

			a.mu.Lock()
			j := a.journal
			jErr := a.journalErr
			a.mu.Unlock()
			if j == nil || jErr != nil {
				log.Printf("ncm-chasm: rejecting return %s; durable journal unavailable", returnID)
				continue
			}

			var meta commandRequest
			if err := json.Unmarshal(frame.GetPayload(), &meta); err != nil {
				log.Printf("ncm-chasm: malformed return payload metadata for %s: %v", returnID, err)
			}
			meta.ReturnID = returnID

			if meta.ExpiresAtUnix > 0 && time.Now().Unix() > meta.ExpiresAtUnix {
				log.Printf("ncm-chasm: dropping expired return %s (expired at %d)", returnID, meta.ExpiresAtUnix)
				select {
				case acks <- returnID:
				case <-ctx.Done():
					return
				}
				continue
			}

			dup, err := j.admit(meta)
			if err != nil {
				log.Printf("ncm-chasm: failed to persist admission for %s: %v", returnID, err)
				continue
			}
			if dup {
				select {
				case acks <- returnID:
				case <-ctx.Done():
					return
				}
				continue
			}

			cfg := a.snapshotConfig()
			payloadCopy := make([]byte, len(frame.GetPayload()))
			copy(payloadCopy, frame.GetPayload())

			a.wg.Add(1)
			select {
			case a.workQueue <- queuedWork{returnID: returnID, payload: payloadCopy, cfg: cfg, journal: j}:
			default:
				a.wg.Done()
				if err := j.unadmit(returnID); err != nil {
					log.Printf("ncm-chasm: failed to roll back admission for %s: %v", returnID, err)
				}
				continue
			}

			select {
			case acks <- returnID:
			case <-ctx.Done():
				return
			}
		}
	}()
	return acks, nil
}

func main() {
	sdk.Serve(newNCMAddon(nil))
}
