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

// Command serviceradar-sample-addon is a reference native agent add-on that
// exercises the issue-3425 add-on contract end to end. It implements the
// addon.Addon interface and is served via the first-party SDK so the agent's
// add-on manager can launch, configure, health-check, and supervise it as a
// go-plugin gRPC subprocess.
//
// It is also the reference for the data capabilities (records.go): it relays
// records (record-relay:v1), summarises the media digest feed in a record per
// frame (media-digest-feed:v1), and answers each record return with a record
// naming it (record-return:v1).
package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/carverauto/serviceradar/go/pkg/addon/sdk"
)

const (
	addonID      = "sample"
	addonVersion = "0.2.0"
)

// sampleAddon reports healthy, echoes a hash of its configuration, and relays
// the records described in records.go.
type sampleAddon struct {
	records *spool

	mu             sync.Mutex
	message        string
	recordInterval time.Duration
}

type sampleConfig struct {
	Message               string `json:"message"`
	RecordIntervalSeconds int    `json:"record_interval_seconds"`
}

func newSampleAddon() *sampleAddon {
	return &sampleAddon{records: newSpool(uint64(time.Now().UnixMicro()))}
}

func (a *sampleAddon) Info(context.Context) (addon.Info, error) {
	return addon.Info{
		ID:      addonID,
		Version: addonVersion,
		Capabilities: []string{
			"sample",
			addon.CapabilityRecordRelayV1,
			addon.CapabilityMediaDigestFeedV1,
			addon.CapabilityRecordReturnV1,
		},
	}, nil
}

func (a *sampleAddon) Configure(_ context.Context, configJSON []byte) (addon.ConfigureResult, error) {
	sum := sha256.Sum256(configJSON)
	hash := hex.EncodeToString(sum[:])

	var cfg sampleConfig
	if len(configJSON) > 0 {
		if err := json.Unmarshal(configJSON, &cfg); err != nil {
			return addon.ConfigureResult{ConfigHash: hash, Accepted: false, Error: err.Error()}, nil
		}
	}

	a.mu.Lock()
	a.message = cfg.Message
	a.recordInterval = time.Duration(cfg.RecordIntervalSeconds) * time.Second
	a.mu.Unlock()

	return addon.ConfigureResult{ConfigHash: hash, Accepted: true}, nil
}

// heartbeat relays a record carrying the configured message every
// record_interval_seconds, when that is set.
func (a *sampleAddon) heartbeat(ctx context.Context) {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	var last time.Time
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-ticker.C:
			a.mu.Lock()
			interval, message := a.recordInterval, a.message
			a.mu.Unlock()
			if interval > 0 && now.Sub(last) >= interval {
				last = now
				a.records.append(map[string]any{"kind": "heartbeat", "message": message})
			}
		}
	}
}

func (a *sampleAddon) Health(context.Context) (addon.Health, error) {
	return addon.Health{
		Status:  addon.HealthHealthy,
		Version: addonVersion,
	}, nil
}

func (a *sampleAddon) RunCommand(_ context.Context, request addon.CommandRequest) (addon.CommandResult, error) {
	payload, err := json.Marshal(map[string]any{
		"schema":     "serviceradar.sample_addon_command_result.v1",
		"status":     "succeeded",
		"action_id":  request.ActionID,
		"command_id": request.CommandID,
	})
	if err != nil {
		return addon.CommandResult{}, err
	}

	return addon.CommandResult{
		Success:     true,
		Message:     "sample command completed",
		PayloadJSON: payload,
	}, nil
}

func main() {
	sample := newSampleAddon()
	go sample.heartbeat(context.Background())
	sdk.Serve(sample)
}
