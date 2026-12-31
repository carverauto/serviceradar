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
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/carverauto/serviceradar/go/pkg/addon/sdk"
)

const (
	addonID       = "ncm"
	addonVersion  = "0.1.0"
	workQueueSize = 128
)

type ncmConfig struct {
	DefaultTimeoutSeconds int               `json:"default_timeout_seconds"`
	MaxConcurrentSessions int               `json:"max_concurrent_sessions"`
	ChunkSizeBytes        int               `json:"chunk_size_bytes"`
	KnownHosts            map[string]string `json:"known_hosts"`
	EnvelopeKeyB64        string            `json:"envelope_key_b64"`
	StateDir              string            `json:"state_dir"`
}

func defaultConfig() ncmConfig {
	stateDir := os.Getenv("STATE_DIRECTORY")
	if stateDir == "" {
		stateDir = filepath.Join(os.TempDir(), "serviceradar-ncm-chasm")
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
}

type ncmAddon struct {
	records  *spool
	executor *executor

	mu        sync.Mutex
	cfg       ncmConfig
	journal   *executionJournal
	seenMutex sync.Mutex
	seenHosts map[string]string
	sem       chan struct{}
	workQueue chan queuedWork
	wg        sync.WaitGroup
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
		cfg:       cfg,
		seenHosts: map[string]string{},
		sem:       make(chan struct{}, cfg.MaxConcurrentSessions),
		workQueue: make(chan queuedWork, workQueueSize),
	}
	a.records = newSpool(uint64(time.Now().UnixMicro()), func(returnID string) {
		a.mu.Lock()
		j := a.journal
		a.mu.Unlock()
		if j != nil {
			j.markRelayed(returnID)
		}
	})
	a.initJournalLocked(cfg.StateDir, cfg.ChunkSizeBytes)
	go a.runWorkerDispatcher()
	return a
}

func (a *ncmAddon) initJournalLocked(stateDir string, chunkSize int) {
	j, pendingResults, err := openExecutionJournal(stateDir)
	if err != nil {
		j, _, _ = openExecutionJournal("")
	}
	a.journal = j
	for _, res := range pendingResults {
		_ = a.records.enqueueChunked(res, chunkSize)
	}
}

func (a *ncmAddon) runWorkerDispatcher() {
	for job := range a.workQueue {
		_, sem := a.snapshotConfig()
		sem <- struct{}{}
		go func(w queuedWork, s chan struct{}) {
			defer a.wg.Done()
			defer func() { <-s }()

			res := a.executor.runReturn(context.Background(), w.returnID, w.payload, w.cfg, a.verifyOrPinHostKey)

			a.mu.Lock()
			j := a.journal
			a.mu.Unlock()
			if j != nil {
				_ = j.markCompleted(res)
			}

			// Retry enqueueing into the spool if momentarily full so completed
			// results are never silently dropped after admission ack.
			for !a.records.enqueueChunked(res, w.cfg.ChunkSizeBytes) {
				time.Sleep(50 * time.Millisecond)
			}
		}(job, sem)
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

	a.mu.Lock()
	prevDir := a.cfg.StateDir
	a.cfg = cfg
	a.sem = make(chan struct{}, cfg.MaxConcurrentSessions)
	if cfg.StateDir != prevDir || a.journal == nil {
		a.initJournalLocked(cfg.StateDir, cfg.ChunkSizeBytes)
	}
	a.mu.Unlock()

	return addon.ConfigureResult{ConfigHash: hash, Accepted: true}, nil
}

func (a *ncmAddon) Health(context.Context) (addon.Health, error) {
	return addon.Health{
		Status:  addon.HealthHealthy,
		Version: addonVersion,
	}, nil
}

func (a *ncmAddon) snapshotConfig() (ncmConfig, chan struct{}) {
	a.mu.Lock()
	defer a.mu.Unlock()
	copiedHosts := make(map[string]string, len(a.cfg.KnownHosts))
	for k, v := range a.cfg.KnownHosts {
		copiedHosts[k] = v
	}
	c := a.cfg
	c.KnownHosts = copiedHosts
	return c, a.sem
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
			cfg, _ := a.snapshotConfig()
			pin = cfg.KnownHosts[addr]
		}
		if pin == "" || pin != presented {
			return errHostKeyMismatch
		}
		return nil
	case hostKeyPolicyTOFU:
		a.seenMutex.Lock()
		defer a.seenMutex.Unlock()
		if existing, ok := a.seenHosts[addr]; ok {
			if existing != presented {
				return errHostKeyMismatch
			}
			return nil
		}
		if expected != "" && expected != presented {
			return errHostKeyMismatch
		}
		a.seenHosts[addr] = presented
		return nil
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

			var meta commandRequest
			_ = json.Unmarshal(frame.GetPayload(), &meta)
			meta.ReturnID = returnID

			a.mu.Lock()
			j := a.journal
			a.mu.Unlock()

			if j != nil {
				dup, err := j.admit(meta)
				if err != nil {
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
			}

			cfg, _ := a.snapshotConfig()
			payloadCopy := make([]byte, len(frame.GetPayload()))
			copy(payloadCopy, frame.GetPayload())

			a.wg.Add(1)
			select {
			case a.workQueue <- queuedWork{returnID: returnID, payload: payloadCopy, cfg: cfg}:
			default:
				a.wg.Done()
				if j != nil {
					j.unadmit(returnID)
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
