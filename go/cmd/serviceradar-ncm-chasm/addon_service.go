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
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"log"
	"net"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
)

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

	var recovered []executionResult
	var recoveredJournal *executionJournal
	a.mu.Lock()
	prevCfg := a.cfg.Load()
	priorEnvelope := prevCfg.EnvelopeKeyB64
	prevRetained := prevCfg.retainedEnvelopeKeys

	if a.journal == nil || a.journalErr != nil {
		j, pendingResults, err := openExecutionJournal(a.stateDir)
		if err != nil {
			a.journalErr = err
			a.mu.Unlock()
			log.Printf("ncm-chasm: configure rejected; durable journal error at %q: %v", a.stateDir, err)
			return addon.ConfigureResult{ConfigHash: hash, Accepted: false, Error: err.Error()}, nil
		}
		a.journal = j
		a.journalErr = nil
		recovered = pendingResults
		recoveredJournal = j
	}

	if a.tofuStore == nil || a.tofuErr != nil {
		ts, err := openTofuHostStore(a.stateDir)
		if err != nil {
			a.tofuErr = err
			a.mu.Unlock()
			log.Printf("ncm-chasm: configure rejected; durable TOFU store error at %q: %v", a.stateDir, err)
			return addon.ConfigureResult{ConfigHash: hash, Accepted: false, Error: err.Error()}, nil
		}
		a.tofuStore = ts
		a.tofuErr = nil
	}

	retained := make([]string, 0, 2)
	if priorEnvelope != "" && priorEnvelope != cfg.EnvelopeKeyB64 && priorEnvelope != cfg.PreviousEnvelopeKeyB64 {
		retained = append(retained, priorEnvelope)
	}
	for _, k := range prevRetained {
		if k != "" && k != cfg.EnvelopeKeyB64 && k != cfg.PreviousEnvelopeKeyB64 && len(retained) < 2 {
			retained = append(retained, k)
		}
	}
	cfg.retainedEnvelopeKeys = retained
	if cfg.EnvelopeKeyB64 != "" {
		if _, err := decodeAEAD(cfg.EnvelopeKeyB64); err != nil {
			a.mu.Unlock()
			return addon.ConfigureResult{ConfigHash: hash, Accepted: false, Error: err.Error()}, nil
		}
	}
	if cfg.PreviousEnvelopeKeyB64 != "" {
		if _, err := decodeAEAD(cfg.PreviousEnvelopeKeyB64); err != nil {
			a.mu.Unlock()
			return addon.ConfigureResult{ConfigHash: hash, Accepted: false, Error: err.Error()}, nil
		}
	}
	if keys := cfg.candidateEnvelopeKeys(); len(keys) > 0 {
		aeads, err := compileEnvelopeKeys(keys)
		if err != nil {
			a.mu.Unlock()
			return addon.ConfigureResult{ConfigHash: hash, Accepted: false, Error: err.Error()}, nil
		}
		cfg.envelopeAEADs = aeads
	}
	published := cfg
	a.cfg.Store(&published)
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

func (a *ncmAddon) snapshotConfig() *ncmConfig {
	return a.cfg.Load()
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

type returnAdmissionMeta struct {
	ReturnID      string `json:"return_id"`
	Operation     string `json:"operation"`
	DeviceUID     string `json:"device_uid"`
	ConfigKind    string `json:"config_kind"`
	VendorSyntax  string `json:"vendor_syntax"`
	ExpiresAtUnix int64  `json:"expires_at_unix,omitempty"`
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

			var meta returnAdmissionMeta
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

			dup, err := j.admit(commandRequest{
				ReturnID:      meta.ReturnID,
				Operation:     meta.Operation,
				DeviceUID:     meta.DeviceUID,
				ConfigKind:    meta.ConfigKind,
				VendorSyntax:  meta.VendorSyntax,
				ExpiresAtUnix: meta.ExpiresAtUnix,
			})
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
