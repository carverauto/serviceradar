//go:build !tinygo

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func TestMapVendorSyntax(t *testing.T) {
	cases := []struct {
		name string
		meta naDeviceMeta
		want string
	}{
		{name: "ios xe driver", meta: naDeviceMeta{Driver: "Cisco IOS-XE", Vendor: "Cisco"}, want: "cisco_iosxe"},
		{name: "ios xr driver before ios", meta: naDeviceMeta{Driver: "Cisco IOS XR"}, want: "cisco_iosxr"},
		{name: "nxos driver", meta: naDeviceMeta{Driver: "Cisco NX-OS"}, want: "cisco_nxos"},
		{name: "ios from vendor+model", meta: naDeviceMeta{Vendor: "Cisco", Model: "C9300-48P"}, want: "cisco_ios"},
		{name: "arista eos", meta: naDeviceMeta{Driver: "Arista EOS"}, want: "arista_eos"},
		{name: "juniper junos", meta: naDeviceMeta{Vendor: "Juniper", OS: "Junos OS 23.4R1"}, want: "juniper_junos"},
		{name: "paloalto panos", meta: naDeviceMeta{Driver: "Palo Alto PAN-OS"}, want: "paloalto_panos"},
		{name: "fortinet fortios", meta: naDeviceMeta{Vendor: "Fortinet", Model: "FortiGate-100F"}, want: "fortinet_fortios"},
		{name: "mikrotik routeros", meta: naDeviceMeta{Vendor: "MikroTik", OS: "RouterOS 7.15"}, want: "mikrotik_routeros"},
		{name: "aruba aos-cx before procurve", meta: naDeviceMeta{Driver: "Aruba AOS-CX"}, want: "aruba_aos_cx"},
		{name: "hp procurve", meta: naDeviceMeta{Driver: "HP ProCurve"}, want: "hp_procurve"},
		{name: "nokia sros", meta: naDeviceMeta{Driver: "Nokia SR OS"}, want: "nokia_sros"},
		{name: "f5 bigip", meta: naDeviceMeta{Driver: "F5 BIG-IP TMOS"}, want: "f5_bigip"},
		{name: "unknown omitted", meta: naDeviceMeta{Vendor: "AcmeNet", Model: "Mystery-1000"}, want: ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := mapVendorSyntax(tc.meta); got != tc.want {
				t.Fatalf("mapVendorSyntax(%+v) = %q, want %q", tc.meta, got, tc.want)
			}
		})
	}
}

func TestConfigSyncIncrementalWatermarkSkipAndChunkedStaging(t *testing.T) {
	// 2.5 MiB synthetic config forces multi-chunk streaming (<= 1 MiB per chunk).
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
						"device_id":"1001",
						"driver_name":"Cisco IOS-XE",
						"external_revision_ids":{"running":"2001","startup":"3001"}
					},
					{
						"uid":"sr:00000000-0000-4000-8000-000000000002",
						"metadata":{
							"integration_id":"opentext-nom:v1:nom-lab:device:1002",
							"vendor":"Arista",
							"os_name":"Arista EOS",
							"external_revision_ids":{"running":"2002"}
						}
					},
					{
						"uid":"sr:00000000-0000-4000-8000-000000000003",
						"device_id":"1003"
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

func TestConfigSyncPreservesCommittedRefsOnPartialStagingFailure(t *testing.T) {
	dir := t.TempDir()
	// Allow running artifact to commit, block startup artifact staging.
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
				"total":1,
				"items":[{"uid":"sr:00000000-0000-4000-8000-000000000001","device_id":"1001"}]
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
}

func TestConfigSyncBoundsTargetsAndBudget(t *testing.T) {
	clock := time.Unix(1_790_000_000, 0)
	httpClient := &fakeHTTPDoer{
		responses: []HTTPResponse{
			{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)},
		},
	}
	collector := &Collector{
		HTTP:  &advancingDoer{inner: httpClient, clock: &clock, step: 70 * time.Second},
		Now:   func() time.Time { return clock },
		Sleep: sleepWithContext,
	}
	run := configSyncRun{
		options:          defaultConfigRetrieveOptions(),
		maxTargets:       2,
		runBudgetSeconds: 60,
		items: []map[string]any{
			{"uid": "sr:1", "device_id": "1001"},
			{"uid": "sr:2", "device_id": "1002"},
			{"uid": "sr:3", "device_id": "1003"},
		},
		total: 3,
	}
	cfg := mustValidConfig(t)
	cfg.MaxRetries = 0
	// First device fails show config (only 1 response queued), consuming 70s > 60s budget.
	// Devices 2 and 3 must be skipped without contacting NA.
	result, err := collector.runConfigSync(context.Background(), cfg, run)
	if err != nil {
		t.Fatal(err)
	}
	var batch sdk.NcmConfigBatch
	if err := json.Unmarshal([]byte(result.Details), &batch); err != nil {
		t.Fatal(err)
	}
	if len(httpClient.requests) != 2 {
		t.Fatalf("requests = %d, want 2 (list + failed show on device 1 only)", len(httpClient.requests))
	}
	wantCov := sdk.NcmConfigCoverage{TargetsDelivered: 3, TargetsFailed: 1, TargetsSkipped: 2}
	if batch.Coverage == nil || *batch.Coverage != wantCov {
		t.Fatalf("coverage = %#v, want %#v", batch.Coverage, wantCov)
	}
}

func TestConfigSyncAbortsOnAuthFailure(t *testing.T) {
	httpClient := &fakeHTTPDoer{responses: []HTTPResponse{{Status: 401}}}
	collector := &Collector{HTTP: httpClient, Now: time.Now, Sleep: sleepWithContext}
	run := configSyncRun{
		options:          defaultConfigRetrieveOptions(),
		maxTargets:       10,
		runBudgetSeconds: 60,
		items:            []map[string]any{{"uid": "sr:1", "device_id": "1001"}},
		total:            1,
	}
	if _, err := collector.runConfigSync(context.Background(), mustValidConfig(t), run); err == nil || !strings.Contains(err.Error(), "opentext_nom_auth_failed") {
		t.Fatalf("err = %v, want opentext_nom_auth_failed", err)
	}
}

func TestParseConfigSyncRunRejectsInvalidBounds(t *testing.T) {
	base := func(extra string) map[string]json.RawMessage {
		return rawConfig(t, fmt.Sprintf(`{"action_invocation":{"action_id":"opentext-nom.config.sync","input_values":{%s},"target_items":{"entity":"devices","items":[]}}}`, extra))
	}
	for name, extra := range map[string]string{
		"max_targets too high": `"max_targets":1001`,
		"budget too low":       `"run_budget_seconds":10`,
		"budget too high":      `"run_budget_seconds":4000`,
		"bad config kind":      `"config_kinds":["bogus"]`,
		"bad mask type":        `"mask_secrets":123`,
	} {
		if _, err := parseConfigSyncRun(base(extra)); err == nil {
			t.Errorf("%s: expected error", name)
		}
	}
}
