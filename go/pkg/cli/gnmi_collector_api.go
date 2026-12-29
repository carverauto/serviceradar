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

package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/edgeonboarding"
)

type edgeSiteAPIItem struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Slug        string `json:"slug"`
	NatsLeafURL string `json:"nats_leaf_url"`
	LeafServer  *struct {
		ClientURL string `json:"client_url"`
	} `json:"leaf_server,omitempty"`
}

type edgeSiteListAPIResponse struct {
	Data []edgeSiteAPIItem `json:"data"`
}

type collectorCreateAPIResponse struct {
	ID              string `json:"id"`
	EnrollmentToken string `json:"enrollment_token"`
}

func lookupEdgeSite(cfg *CmdConfig, coreURL, query string) (*edgeSiteAPIItem, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	endpoint := strings.TrimRight(coreURL, "/") + "/api/admin/edge-sites"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, fmt.Errorf("create edge-sites request: %w", err)
	}
	req.Header.Set("Accept", "application/json")
	applyAuthHeaders(req, cfg)

	client, err := collectorAPIClient(cfg)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("request edge-sites: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		msg := readErrorBody(resp.Body)
		if msg == "" {
			msg = resp.Status
		}
		return nil, fmt.Errorf("%w: %s", errCoreAPIError, msg)
	}

	var list edgeSiteListAPIResponse
	if err := json.NewDecoder(resp.Body).Decode(&list); err != nil {
		return nil, fmt.Errorf("decode edge-sites response: %w", err)
	}

	for i := range list.Data {
		item := &list.Data[i]
		if item.ID == query || item.Slug == query || item.Name == query {
			return item, nil
		}
	}

	return nil, fmt.Errorf("%w: %q", errGNMIEdgeSiteNotFound, query)
}

func createGNMICollectorPackage(cfg *CmdConfig, coreURL string, rep *GNMIReplicaConfig) (*collectorCreateAPIResponse, error) {
	overrides := map[string]interface{}{
		"pool_id":        rep.PoolID,
		"replica_id":     rep.ReplicaID,
		"target_nats":    rep.TargetNATS,
		"desired_bucket": rep.DesiredBucket,
		"lease_bucket":   rep.LeaseBucket,
		"lease_blocks":   rep.LeaseBlocks,
		"ha_pair":        rep.HAPair,
		"replicas":       rep.Replicas,
		"partition":      rep.Partition,
	}
	if rep.EdgeSite != "" {
		overrides["edge_site"] = rep.EdgeSite
	}
	if rep.NATSDomain != "" {
		overrides["nats_domain"] = rep.NATSDomain
	}

	payload := map[string]interface{}{
		"collector_type":   collectorTypeGNMI,
		"site":             rep.Partition,
		"hostname":         rep.ReplicaID,
		"config_overrides": overrides,
	}
	if rep.EdgeSiteID != "" {
		payload["edge_site_id"] = rep.EdgeSiteID
	}

	body, err := json.Marshal(payload)
	if err != nil {
		return nil, fmt.Errorf("encode collector create request: %w", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	endpoint := strings.TrimRight(coreURL, "/") + "/api/admin/collectors"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return nil, fmt.Errorf("create collector package request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	applyAuthHeaders(req, cfg)

	client, err := collectorAPIClient(cfg)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("request collector create: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusCreated && resp.StatusCode != http.StatusOK {
		msg := readErrorBody(resp.Body)
		if msg == "" {
			msg = resp.Status
		}
		return nil, fmt.Errorf("%w: %s", errCoreAPIError, msg)
	}

	var result collectorCreateAPIResponse
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return nil, fmt.Errorf("decode collector create response: %w", err)
	}
	return &result, nil
}

func collectorAPIClient(cfg *CmdConfig) (*http.Client, error) {
	if strings.TrimSpace(cfg.EnrollCAFile) != "" {
		return edgeonboarding.BuildHTTPClient(cfg.EnrollCAFile)
	}
	return newHTTPClient(), nil
}

func mergeGNMIEdgePackageMetadata(existing interface{}, bundle *GNMIPoolBundle) (string, error) {
	meta := make(map[string]interface{})
	if raw, ok := existing.(string); ok && strings.TrimSpace(raw) != "" {
		if err := json.Unmarshal([]byte(raw), &meta); err != nil {
			return "", fmt.Errorf("parse metadata_json: %w", err)
		}
	}

	setIfMissing(meta, "collector_type", collectorTypeGNMICollector)
	setIfMissing(meta, "pool_id", bundle.PoolID)
	setIfMissing(meta, "target_nats", bundle.TargetNATS)
	setIfMissing(meta, "nats_url", bundle.NATSURL)
	setIfMissing(meta, "desired_bucket", bundle.DesiredBucket)
	setIfMissing(meta, "lease_bucket", bundle.LeaseBucket)
	setIfMissing(meta, "lease_blocks", bundle.LeaseBlocks)
	setIfMissing(meta, "ha_pair", bundle.HAPair)
	setIfMissing(meta, "replicas", bundle.ReplicaCount)
	if bundle.EdgeSite != "" {
		setIfMissing(meta, "edge_site", bundle.EdgeSite)
	}
	if bundle.NATSDomain != "" {
		setIfMissing(meta, "nats_domain", bundle.NATSDomain)
	}

	encoded, err := json.Marshal(meta)
	if err != nil {
		return "", fmt.Errorf("encode metadata_json: %w", err)
	}
	return string(encoded), nil
}

func setIfMissing(m map[string]interface{}, key string, value interface{}) {
	if _, exists := m[key]; !exists {
		m[key] = value
	}
}
