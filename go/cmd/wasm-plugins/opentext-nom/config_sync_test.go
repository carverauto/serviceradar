//go:build !tinygo

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func TestConfigSyncIncrementalWatermarkSkipAndChunkedStaging(t *testing.T) {
	largeConfig := "hostname core01.example.net\n" + strings.Repeat("interface GigabitEthernet0/1\n description synthetic link 192.0.2.1\n!\n", 36000)
	if len(largeConfig) <= 2*1024*1024 {
		t.Fatalf("expected synthetic config > 2 MiB, got %d", len(largeConfig))
	}

	config := []byte(`{
		"instance_id":"nom-lab",
		"api_url":"https://na.example.net/nom/api/automation/v1/wrapper",
		"max_retries":0,
		"action_invocation":{
			"action_id":"opentext-nom.config.sync",
			"input_values":{
				"config_kinds":["running","startup"],
				"mask_secrets":false
			},
			"target_items":{
				"entity":"devices",
				"total":5,
				"truncated":true,
				"items":[
					{
						"uid":"sr:00000000-0000-4000-8000-000000000001",
						"fields":{
							"metadata.integration_id":"opentext-nom:v1:nom-lab:device:1001",
							"metadata.source_metadata":{"instance_id":"nom-lab","driver_name":"Cisco IOS-XE"},
							"metadata.external_revision_ids":{
								"running":{"external_revision_id":"2001","secrets_masked":false},
								"startup":{"external_revision_id":"3001","secrets_masked":false}
							}
						}
					},
					{
						"uid":"sr:00000000-0000-4000-8000-000000000002",
						"vendor":"Arista",
						"model":"DCS-7050SX3",
						"fields":{
							"metadata.integration_id":"opentext-nom:v1:nom-lab:device:1002",
							"metadata.os_name":"Arista EOS",
							"metadata.source_metadata":{"instance_id":"nom-lab","driver_name":"Arista EOS"},
							"metadata.external_revision_ids":{
								"running":{"external_revision_id":"2002","secrets_masked":false}
							}
						}
					},
					{
						"uid":"sr:00000000-0000-4000-8000-000000000003",
						"fields":{"metadata.integration_id":"opentext-nom:v1:nom-lab:device:1003"}
					}
				]
			}
		}
	}`)

	showCalls := 0
	listCalls := 0
	artifactDir := t.TempDir()
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  config,
		ArtifactDir: artifactDir,
		HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			var cmd struct {
				Command    string         `json:"command"`
				Parameters map[string]any `json:"parameters"`
			}
			if err := json.Unmarshal(req.Body, &cmd); err != nil {
				t.Fatal(err)
			}
			switch cmd.Command {
			case listConfigCommand:
				listCalls++
				switch cmd.Parameters["deviceid"] {
				case "1001":
					return &sdk.HTTPResponse{Status: 200, Body: []byte(`[
						{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"},
						{"deviceDataID":3001,"blockType":"startup configuration","createDate":"2026-01-01T00:01:00Z"}
					]`)}, nil
				case "1002":
					return &sdk.HTTPResponse{Status: 200, Body: []byte(`[
						{"deviceDataID":2099,"blockType":"configuration","createDate":"2026-02-01T00:00:00Z"},
						{"deviceDataID":3099,"blockType":"startup","createDate":"2026-02-01T00:02:00Z"}
					]`)}, nil
				case "1003":
					return &sdk.HTTPResponse{Status: 400}, nil
				}
			case showConfigCommand:
				showCalls++
				if _, hasMask := cmd.Parameters["mask"]; hasMask {
					t.Fatal("unmasked sync must omit mask parameter")
				}
				switch cmd.Parameters["id"] {
				case "2099":
					return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"result":` + jsonString(largeConfig) + `}`)}, nil
				case "3099":
					return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"result":` + jsonString(syntheticIOS) + `}`)}, nil
				}
			}
			t.Fatalf("unexpected request: %+v", cmd)
			return nil, nil
		},
	}, runPlugin)
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}
	if listCalls != 3 || showCalls != 2 {
		t.Fatalf("listCalls=%d showCalls=%d, want 3 and 2 (device 1001 skipped via watermark)", listCalls, showCalls)
	}
	if len(capture.Artifacts) != 2 {
		t.Fatalf("artifacts = %d, want 2 (running + startup for device 1002)", len(capture.Artifacts))
	}

	var result sdk.Result
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatal(err)
	}
	if result.Status != sdk.StatusOK {
		t.Fatalf("status = %q, summary = %q", result.Status, result.Summary)
	}
	if strings.Contains(result.Details, "core01.example.net") || strings.Contains(result.Details, "GigabitEthernet0/1") {
		t.Fatal("raw config body leaked into status details")
	}

	var batch sdk.NcmConfigBatch
	if err := json.Unmarshal([]byte(result.Details), &batch); err != nil {
		t.Fatal(err)
	}
	if !batch.Complete || len(batch.Entries) != 2 {
		t.Fatalf("batch = %#v", batch)
	}
	if batch.Entries[0].ConfigKind != sdk.NcmConfigKindRunning || batch.Entries[0].VendorSyntax != "arista_eos" || batch.Entries[0].SecretsMasked || batch.Entries[0].ExternalRevisionID != "2099" || batch.Entries[0].Artifact.SizeBytes != int64(len(largeConfig)) {
		t.Fatalf("running entry = %#v", batch.Entries[0])
	}
	if batch.Entries[1].ConfigKind != sdk.NcmConfigKindStartup || batch.Entries[1].ExternalRevisionID != "3099" || batch.Entries[1].SecretsMasked {
		t.Fatalf("startup entry = %#v", batch.Entries[1])
	}
	wantCov := sdk.NcmConfigCoverage{
		TargetsDelivered: 3,
		TargetsSynced:    1,
		TargetsUnchanged: 1,
		TargetsFailed:    1,
		TargetsTruncated: 2,
	}
	if batch.Coverage == nil || *batch.Coverage != wantCov {
		t.Fatalf("coverage = %#v, want %#v", batch.Coverage, wantCov)
	}
	stagedBytes, err := os.ReadFile(capture.Artifacts[0].Path)
	if err != nil {
		t.Fatal(err)
	}
	if string(stagedBytes) != largeConfig {
		t.Fatalf("staged large config length = %d, want %d", len(stagedBytes), len(largeConfig))
	}
}

func TestConfigSyncWatermarkMaskingCompatibilityAndStrictKeys(t *testing.T) {
	// Masked capture of rev 2001/3001 must NOT be skipped when mask_secrets=false;
	// unmasked capture of rev 2001/3001 satisfies mask_secrets=true.
	// Unqualified external_revision_ids and case/whitespace kind keys must be ignored.
	for _, tc := range []struct {
		name           string
		maskSecrets    bool
		watermarkField string
		wantShowCalls  int
		wantSynced     int
		wantUnchanged  int
	}{
		{
			name:        "masked watermark refetched for unmasked sync",
			maskSecrets: false,
			watermarkField: `"metadata.external_revision_ids":{
				"running":{"external_revision_id":"2001","secrets_masked":true},
				"startup":{"external_revision_id":"3001","secrets_masked":true}
			}`,
			wantShowCalls: 2,
			wantSynced:    1,
		},
		{
			name:        "unmasked watermark skipped for masked sync",
			maskSecrets: true,
			watermarkField: `"metadata.external_revision_ids":{
				"running":{"external_revision_id":"2001","secrets_masked":false},
				"startup":{"external_revision_id":"3001","secrets_masked":false}
			}`,
			wantShowCalls: 0,
			wantUnchanged: 1,
		},
		{
			name:        "unqualified external_revision_ids alias ignored",
			maskSecrets: true,
			watermarkField: `"external_revision_ids":{
				"running":{"external_revision_id":"2001","secrets_masked":true},
				"startup":{"external_revision_id":"3001","secrets_masked":true}
			}`,
			wantShowCalls: 2,
			wantSynced:    1,
		},
		{
			name:        "case-folded and whitespace-padded watermark keys ignored",
			maskSecrets: true,
			watermarkField: `"metadata.external_revision_ids":{
				"RUNNING":{"external_revision_id":"2001","secrets_masked":true},
				" startup ":{"external_revision_id":"3001","secrets_masked":true}
			}`,
			wantShowCalls: 2,
			wantSynced:    1,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			config := []byte(fmt.Sprintf(`{
				"instance_id":"nom-lab",
				"api_url":"https://na.example.net/nom/api/automation/v1/wrapper",
				"max_retries":0,
				"action_invocation":{
					"action_id":"opentext-nom.config.sync",
					"input_values":{"config_kinds":["running","startup"],"mask_secrets":%t},
					"target_items":{
						"entity":"devices",
						"total":1,
						"items":[{
							"uid":"sr:00000000-0000-4000-8000-000000000001",
							"fields":{
								"metadata.integration_id":"opentext-nom:v1:nom-lab:device:1001",
								%s
							}
						}]
					}
				}
			}`, tc.maskSecrets, tc.watermarkField))

			showCalls := 0
			capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON:  config,
				ArtifactDir: t.TempDir(),
				HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
					var cmd struct {
						Command string `json:"command"`
					}
					_ = json.Unmarshal(req.Body, &cmd)
					if cmd.Command == listConfigCommand {
						return &sdk.HTTPResponse{Status: 200, Body: []byte(`[
							{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"},
							{"deviceDataID":3001,"blockType":"startup","createDate":"2026-01-01T00:01:00Z"}
						]`)}, nil
					}
					showCalls++
					return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"result":` + jsonString(syntheticIOS) + `}`)}, nil
				},
			}, runPlugin)
			if err != nil {
				t.Fatalf("RunLocalHost: %v", err)
			}
			if showCalls != tc.wantShowCalls {
				t.Fatalf("showCalls = %d, want %d", showCalls, tc.wantShowCalls)
			}
			var result sdk.Result
			if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
				t.Fatal(err)
			}
			var batch sdk.NcmConfigBatch
			if err := json.Unmarshal([]byte(result.Details), &batch); err != nil {
				t.Fatal(err)
			}
			wantCov := sdk.NcmConfigCoverage{
				TargetsDelivered: 1,
				TargetsSynced:    tc.wantSynced,
				TargetsUnchanged: tc.wantUnchanged,
			}
			if batch.Coverage == nil || *batch.Coverage != wantCov {
				t.Fatalf("coverage = %#v, want %#v", batch.Coverage, wantCov)
			}
		})
	}
}

func TestConfigSyncConsumesPaginatedTargetPagesOver2MiB(t *testing.T) {
	const totalTargets = 1000
	pad := strings.Repeat("p", 2200)
	items := make([]map[string]any, totalTargets)
	for i := range items {
		items[i] = map[string]any{
			"uid": fmt.Sprintf("sr:00000000-0000-4000-8000-%012d", i+1),
			"fields": map[string]any{
				"metadata.integration_id": fmt.Sprintf("opentext-nom:v1:nom-lab:device:%d", i+1),
				"metadata.external_revision_ids": map[string]any{
					"running": map[string]any{
						"external_revision_id": "2001",
						"secrets_masked":       true,
					},
				},
				"metadata.source_metadata": map[string]any{
					"instance_id": "nom-lab",
					"padding":     pad,
				},
			},
		}
	}

	pageCalls := 0
	cleanup := setNativeTargetPageHandler(func(request, response []byte) int32 {
		pageCalls++
		var req targetPageRequest
		if err := json.Unmarshal(request, &req); err != nil {
			return -1
		}
		if req.InputName != targetPageInputName {
			return -1
		}
		offset := 0
		if req.Cursor != "" {
			parsed, err := strconv.Atoi(req.Cursor)
			if err != nil {
				return -1
			}
			offset = parsed
		}
		limit := req.Limit
		if limit <= 0 || limit > 100 {
			limit = 100
		}
		end := offset + limit
		if end > len(items) {
			end = len(items)
		}
		hasMore := end < len(items)
		nextCursor := ""
		if hasMore {
			nextCursor = strconv.Itoa(end)
		}
		encoded, err := json.Marshal(targetPageResponse{
			Cursor:     strconv.Itoa(offset),
			Limit:      limit,
			Items:      items[offset:end],
			NextCursor: nextCursor,
			Total:      len(items),
			HasMore:    hasMore,
		})
		if err != nil {
			return -5
		}
		if len(encoded) > len(response) {
			return targetPageErrTooLarge
		}
		copy(response, encoded)
		return int32(len(encoded))
	})
	defer cleanup()

	config := []byte(`{
		"instance_id":"nom-lab",
		"api_url":"https://na.example.net/nom/api/automation/v1/wrapper",
		"max_retries":0,
		"action_invocation":{
			"action_id":"opentext-nom.config.sync",
			"input_values":{"max_targets":1000},
			"target_items":{
				"entity":"devices",
				"total":1050,
				"truncated":true,
				"delivery":"paginated",
				"item_count":1000,
				"items":[]
			}
		}
	}`)

	listCalls := 0
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  config,
		ArtifactDir: t.TempDir(),
		HTTPHandler: func(_ context.Context, _ sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			listCalls++
			return &sdk.HTTPResponse{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)}, nil
		},
	}, runPlugin)
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}
	if listCalls != totalTargets {
		t.Fatalf("listCalls = %d, want %d", listCalls, totalTargets)
	}
	if pageCalls < 10 {
		t.Fatalf("pageCalls = %d, want >= 10 paginated fetches", pageCalls)
	}

	var result sdk.Result
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatal(err)
	}
	var batch sdk.NcmConfigBatch
	if err := json.Unmarshal([]byte(result.Details), &batch); err != nil {
		t.Fatal(err)
	}
	wantCov := sdk.NcmConfigCoverage{
		TargetsDelivered: totalTargets,
		TargetsUnchanged: totalTargets,
		TargetsTruncated: 50,
	}
	if result.Status != sdk.StatusOK || !batch.Complete || batch.Coverage == nil || *batch.Coverage != wantCov {
		t.Fatalf("paginated sync result: status=%q batch=%#v coverage=%#v", result.Status, batch, batch.Coverage)
	}
}

func TestConfigSyncPreservesCommittedRefsAndCoverageOnPartialFailure(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "ncm-config"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "ncm-config/startup"), []byte("blocked"), 0o600); err != nil {
		t.Fatal(err)
	}

	config := []byte(`{
		"instance_id":"nom-lab",
		"api_url":"https://na.example.net/nom/api/automation/v1/wrapper",
		"max_retries":0,
		"action_invocation":{
			"action_id":"opentext-nom.config.sync",
			"input_values":{"config_kinds":["running","startup"]},
			"target_items":{
				"entity":"devices",
				"total":2,
				"items":[
					{"uid":"sr:00000000-0000-4000-8000-000000000001","fields":{"metadata.integration_id":"opentext-nom:v1:nom-lab:device:1001"}},
					{"uid":"sr:00000000-0000-4000-8000-000000000002","fields":{"metadata.integration_id":"opentext-nom:v1:nom-lab:device:1002"}}
				]
			}
		}
	}`)
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  config,
		ArtifactDir: dir,
		HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			var cmd struct {
				Command string `json:"command"`
			}
			_ = json.Unmarshal(req.Body, &cmd)
			if cmd.Command == listConfigCommand {
				return &sdk.HTTPResponse{Status: 200, Body: []byte(`[
					{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"},
					{"deviceDataID":3001,"blockType":"startup","createDate":"2026-01-01T00:01:00Z"}
				]`)}, nil
			}
			return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"result":` + jsonString(syntheticIOS) + `}`)}, nil
		},
	}, runPlugin)
	if err != nil {
		t.Fatal(err)
	}
	if len(capture.Artifacts) != 1 {
		t.Fatalf("committed artifacts = %d, want 1", len(capture.Artifacts))
	}
	var result sdk.Result
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatal(err)
	}
	if result.Status != sdk.StatusCritical {
		t.Fatalf("status = %q, want CRITICAL", result.Status)
	}
	var batch sdk.NcmConfigBatch
	if err := json.Unmarshal([]byte(result.Details), &batch); err != nil {
		t.Fatal(err)
	}
	if batch.Complete || len(batch.Entries) != 1 || batch.Entries[0].Artifact.ObjectKey != capture.Artifacts[0].ObjectKey {
		t.Fatalf("batch = %#v, want incomplete with 1 committed entry for cleanup", batch)
	}
	wantCov := sdk.NcmConfigCoverage{TargetsDelivered: 2, TargetsFailed: 1, TargetsSkipped: 1}
	if batch.Coverage == nil || *batch.Coverage != wantCov {
		t.Fatalf("coverage = %#v, want %#v", batch.Coverage, wantCov)
	}
}
