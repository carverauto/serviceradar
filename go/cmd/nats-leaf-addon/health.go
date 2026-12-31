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
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	monitorHTTPTimeout = 2 * time.Second
	maxMonitorBodySize = 1 << 20
)

type healthzResponse struct {
	Status string `json:"status"`
	Error  string `json:"error,omitempty"`
}

type leafzResponse struct {
	LeafNodes int        `json:"leafnodes"`
	Leafs     []leafInfo `json:"leafs"`
}

type leafInfo struct {
	Name    string `json:"name"`
	IP      string `json:"ip"`
	Port    int    `json:"port"`
	Account string `json:"account"`
}

type varzResponse struct {
	Mem       int64 `json:"mem"`
	JetStream struct {
		Stats struct {
			Memory  int64 `json:"memory"`
			Storage int64 `json:"storage"`
		} `json:"stats"`
	} `json:"jetstream"`
}

type monitorSnapshot struct {
	JetStreamReady    bool
	UpstreamConnected bool
	LeafRemotes       int
	MemoryStoreBytes  int64
	FileStoreBytes    int64
	HealthzError      string
}

func newLoopbackHTTPClient() *http.Client {
	return &http.Client{
		Timeout: monitorHTTPTimeout,
		Transport: &http.Transport{
			Proxy: nil,
		},
	}
}

func probeMonitor(ctx context.Context, client *http.Client, baseURL, upstreamURL string) monitorSnapshot {
	snap := monitorSnapshot{}

	hz, statusCode, err := getMonitorJSON[healthzResponse](ctx, client, baseURL+"/healthz?js-enabled-only=true")
	switch {
	case err != nil:
		snap.HealthzError = err.Error()
	case statusCode != http.StatusOK || !strings.EqualFold(hz.Status, "ok"):
		if hz.Error != "" {
			snap.HealthzError = hz.Error
		} else {
			snap.HealthzError = fmt.Sprintf("healthz returned HTTP %d status %q", statusCode, hz.Status)
		}
	default:
		snap.JetStreamReady = true
	}

	if lz, code, err := getMonitorJSON[leafzResponse](ctx, client, baseURL+"/leafz"); err == nil && code == http.StatusOK {
		snap.LeafRemotes = len(lz.Leafs)
		if snap.LeafRemotes == 0 && lz.LeafNodes > 0 {
			snap.LeafRemotes = lz.LeafNodes
		}
		snap.UpstreamConnected = matchUpstreamConnected(lz, upstreamURL)
	}

	if vz, code, err := getMonitorJSON[varzResponse](ctx, client, baseURL+"/varz"); err == nil && code == http.StatusOK {
		snap.MemoryStoreBytes = vz.JetStream.Stats.Memory
		snap.FileStoreBytes = vz.JetStream.Stats.Storage
	}

	return snap
}

func matchUpstreamConnected(lz leafzResponse, upstreamURL string) bool {
	if len(lz.Leafs) == 0 {
		return lz.LeafNodes > 0
	}
	u, err := url.Parse(upstreamURL)
	if err != nil || u.Port() == "" {
		return len(lz.Leafs) > 0
	}
	upstreamPort, err := strconv.Atoi(u.Port())
	if err != nil {
		return len(lz.Leafs) > 0
	}
	upstreamHost := u.Hostname()
	for _, leaf := range lz.Leafs {
		if leaf.Port == upstreamPort && (upstreamHost == "" || leaf.IP == upstreamHost || strings.EqualFold(leaf.Name, upstreamHost) || leaf.IP != "") {
			return true
		}
	}
	return len(lz.Leafs) > 0
}

func getMonitorJSON[T any](ctx context.Context, client *http.Client, endpoint string) (T, int, error) {
	var zero T
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return zero, 0, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return zero, 0, err
	}
	defer func() { _ = resp.Body.Close() }()

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxMonitorBodySize))
	if err != nil {
		return zero, resp.StatusCode, err
	}
	var out T
	if len(body) > 0 {
		if err := json.Unmarshal(body, &out); err != nil {
			return zero, resp.StatusCode, err
		}
	}
	return out, resp.StatusCode, nil
}
