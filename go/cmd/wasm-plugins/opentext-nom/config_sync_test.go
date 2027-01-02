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
		{name: "ios xe os overrides c9300 model", meta: naDeviceMeta{Vendor: "Cisco", Model: "C9300-48P", OS: "IOS-XE 17.9.4"}, want: "cisco_iosxe"},
		{name: "cisco crs model scoped to cisco", meta: naDeviceMeta{Vendor: "Cisco", Model: "CRS-X"}, want: "cisco_iosxr"},
		{name: "mikrotik crs326 with routeros", meta: naDeviceMeta{Vendor: "MikroTik", OS: "RouterOS 7.15", Model: "CRS326-24G-2S+"}, want: "mikrotik_routeros"},
		{name: "mikrotik crs326 driver", meta: naDeviceMeta{Driver: "MikroTik CRS326 RouterOS"}, want: "mikrotik_routeros"},
		{name: "bare crs326 without vendor", meta: naDeviceMeta{Model: "CRS326-24G-2S+"}, want: ""},
		{name: "arista eos", meta: naDeviceMeta{Driver: "Arista EOS"}, want: "arista_eos"},
		{name: "juniper junos", meta: naDeviceMeta{Vendor: "Juniper", OS: "Junos OS 23.4R1"}, want: "juniper_junos"},
		{name: "paloalto panos", meta: naDeviceMeta{Driver: "Palo Alto PAN-OS"}, want: "paloalto_panos"},
		{name: "fortinet fortios", meta: naDeviceMeta{Vendor: "Fortinet", Model: "FortiGate-100F"}, want: "fortinet_fortios"},
		{name: "aruba aos-cx before procurve", meta: naDeviceMeta{Driver: "Aruba AOS-CX"}, want: "aruba_aos_cx"},
		{name: "hp procurve", meta: naDeviceMeta{Driver: "HP ProCurve"}, want: "hp_procurve"},
		{name: "nokia sros", meta: naDeviceMeta{Driver: "Nokia SR OS"}, want: "nokia_sros"},
		{name: "f5 bigip", meta: naDeviceMeta{Driver: "F5 BIG-IP TMOS"}, want: "f5_bigip"},
		{name: "unknown omitted", meta: naDeviceMeta{Vendor: "AcmeNet", Model: "F500-CRS"}, want: ""},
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
							"metadata.external_revision_ids":{"running":"2001","startup":"3001"}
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
							"metadata.external_revision_ids":{"running":"2002"}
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

func TestConfigSyncBoundsTargetsAndBudgetAtEveryRequestBoundary(t *testing.T) {
	clock := time.Unix(1_790_000_000, 0)
	httpClient := &fakeHTTPDoer{
		responses: []HTTPResponse{
			{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)},
		},
	}
	collector := &Collector{
		HTTP:  &advancingDoer{inner: httpClient, clock: &clock, step: 55 * time.Second},
		Now:   func() time.Time { return clock },
		Sleep: sleepWithContext,
	}
	run := configSyncRun{
		options:          defaultConfigRetrieveOptions(),
		maxTargets:       3,
		runBudgetSeconds: 60,
		items: []map[string]any{
			{"uid": "sr:1", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1001"}},
			{"uid": "sr:2", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1002"}},
			{"uid": "sr:3", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1003"}},
		},
		total: 3,
	}
	cfg := mustValidConfig(t)
	cfg.RequestTimeoutSeconds = 120
	cfg.MaxRetries = 2
	result, err := collector.runConfigSync(context.Background(), cfg, run)
	if err != nil {
		t.Fatal(err)
	}
	var batch sdk.NcmConfigBatch
	if err := json.Unmarshal([]byte(result.Details), &batch); err != nil {
		t.Fatal(err)
	}
	if len(httpClient.requests) != 1 {
		t.Fatalf("requests = %d, want 1 (list consumed budget; show must not start)", len(httpClient.requests))
	}
	if httpClient.requests[0].TimeoutMS != 50000 {
		t.Fatalf("request timeout = %d ms, want 50000 ms (60s budget minus 10s reserve)", httpClient.requests[0].TimeoutMS)
	}
	wantCov := sdk.NcmConfigCoverage{TargetsDelivered: 3, TargetsSkipped: 3}
	if batch.Coverage == nil || *batch.Coverage != wantCov {
		t.Fatalf("coverage = %#v, want %#v", batch.Coverage, wantCov)
	}

	// Retry must not sleep or fire a second attempt after budget is spent.
	retryClock := time.Unix(1_790_000_000, 0)
	retryHTTP := &fakeHTTPDoer{responses: []HTTPResponse{{Status: 503}, {Status: 200}}}
	retryCollector := &Collector{
		HTTP:  &advancingDoer{inner: retryHTTP, clock: &retryClock, step: 50 * time.Second},
		Now:   func() time.Time { return retryClock },
		Sleep: func(context.Context, time.Duration) error { t.Fatal("retry slept past budget"); return nil },
	}
	if _, err := retryCollector.runConfigSync(context.Background(), cfg, run); err != nil {
		t.Fatal(err)
	}
	if len(retryHTTP.requests) != 1 {
		t.Fatalf("retry requests = %d, want 1", len(retryHTTP.requests))
	}
}

func TestConfigSyncPartialDeviceInterruptedByBudgetCountsAsSkipped(t *testing.T) {
	clock := time.Unix(1_790_000_000, 0)
	httpClient := &fakeHTTPDoer{
		responses: []HTTPResponse{
			{Status: 200, Body: []byte(`[
				{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"},
				{"deviceDataID":3001,"blockType":"startup","createDate":"2026-01-01T00:01:00Z"}
			]`)},
		},
	}
	collector := &Collector{
		HTTP:  &advancingDoer{inner: httpClient, clock: &clock, step: 55 * time.Second},
		Now:   func() time.Time { return clock },
		Sleep: sleepWithContext,
	}
	run := configSyncRun{
		options: configRetrieveOptions{
			ConfigKinds: []sdk.NcmConfigKind{sdk.NcmConfigKindRunning, sdk.NcmConfigKindStartup},
			MaskSecrets: true,
		},
		maxTargets:       2,
		runBudgetSeconds: 60,
		items: []map[string]any{
			{
				"uid": "sr:1",
				"fields": map[string]any{
					"metadata.integration_id":        "opentext-nom:v1:na-lab:device:1001",
					"metadata.external_revision_ids": map[string]any{"running": "2001"},
				},
			},
			{
				"uid": "sr:2",
				"fields": map[string]any{
					"metadata.integration_id": "opentext-nom:v1:na-lab:device:1002",
				},
			},
		},
		total: 2,
	}
	cfg := mustValidConfig(t)
	cfg.MaxRetries = 0
	result, err := collector.runConfigSync(context.Background(), cfg, run)
	if err != nil {
		t.Fatal(err)
	}
	var batch sdk.NcmConfigBatch
	if err := json.Unmarshal([]byte(result.Details), &batch); err != nil {
		t.Fatal(err)
	}
	wantCov := sdk.NcmConfigCoverage{TargetsDelivered: 2, TargetsSkipped: 2}
	if batch.Coverage == nil || *batch.Coverage != wantCov {
		t.Fatalf("coverage = %#v, want %#v (interrupted device must be skipped, not unchanged)", batch.Coverage, wantCov)
	}
}

func TestConfigSyncInstanceScopingAndExplicitWatermarks(t *testing.T) {
	for name, item := range map[string]map[string]any{
		"unscoped device_id without integration_id": {
			"uid": "sr:1", "device_id": "42",
		},
		"unscoped metadata external_device_id without integration_id": {
			"uid": "sr:1", "fields": map[string]any{"metadata.external_device_id": "42"},
		},
		"wrong instance integration_id": {
			"uid": "sr:1", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:instance-b:device:42"},
		},
		"wrong source_metadata instance_id": {
			"uid": "sr:1",
			"fields": map[string]any{
				"metadata.integration_id":  "opentext-nom:v1:instance-a:device:42",
				"metadata.source_metadata": map[string]any{"instance_id": "instance-b"},
			},
		},
	} {
		if _, err := syncTargetFromItem(item, "instance-a"); err == nil {
			t.Errorf("%s: expected rejection", name)
		}
	}

	target, err := syncTargetFromItem(map[string]any{
		"uid":                  "sr:1",
		"external_revision_id": "2001",
		"fields": map[string]any{
			"metadata.integration_id":           "opentext-nom:v1:instance-a:device:42",
			"metadata.external_revision_id":     "2001",
			"metadata.ncm_external_revision_id": "2001",
		},
	}, "instance-a")
	if err != nil {
		t.Fatalf("valid instance target: %v", err)
	}
	if target.DeviceID != "42" || len(target.Watermarks) != 0 {
		t.Fatalf("target = %#v, want DeviceID=42 and no inferred scalar watermarks", target)
	}
}

func TestConfigSyncAuthAbortAccountingAndHighTargetCount(t *testing.T) {
	// First-device 401 with zero committed entries still returns incomplete batch + coverage.
	httpClient := &fakeHTTPDoer{responses: []HTTPResponse{{Status: 401}}}
	collector := &Collector{HTTP: httpClient, Now: time.Now, Sleep: sleepWithContext}
	run := configSyncRun{
		options:          defaultConfigRetrieveOptions(),
		maxTargets:       10,
		runBudgetSeconds: 60,
		items: []map[string]any{
			{"uid": "sr:1", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1001"}},
			{"uid": "sr:2", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1002"}},
		},
		total: 2,
	}
	firstAuthRes, err := collector.runConfigSync(context.Background(), mustValidConfig(t), run)
	if err != nil {
		t.Fatalf("first-device auth abort returned error instead of incomplete batch: %v", err)
	}
	var firstBatch sdk.NcmConfigBatch
	if err := json.Unmarshal([]byte(firstAuthRes.Details), &firstBatch); err != nil {
		t.Fatal(err)
	}
	wantFirstCov := sdk.NcmConfigCoverage{TargetsDelivered: 2, TargetsFailed: 1, TargetsSkipped: 1}
	if firstAuthRes.Status != sdk.StatusCritical || firstBatch.Complete || len(firstBatch.Entries) != 0 || firstBatch.Coverage == nil || *firstBatch.Coverage != wantFirstCov {
		t.Fatalf("first-device auth abort: status=%q batch=%#v coverage=%#v", firstAuthRes.Status, firstBatch, firstBatch.Coverage)
	}

	// Post-unchanged 401 with zero committed entries preserves unchanged + failed + skipped coverage.
	unchangedThenAuth := &Collector{
		HTTP: &fakeHTTPDoer{responses: []HTTPResponse{
			{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)},
			{Status: 401},
		}},
		Now:   time.Now,
		Sleep: sleepWithContext,
	}
	postUnchangedRes, err := unchangedThenAuth.runConfigSync(context.Background(), mustValidConfig(t), configSyncRun{
		options:          defaultConfigRetrieveOptions(),
		maxTargets:       10,
		runBudgetSeconds: 60,
		items: []map[string]any{
			{"uid": "sr:1", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1001", "metadata.external_revision_ids": map[string]any{"running": "2001"}}},
			{"uid": "sr:2", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1002"}},
			{"uid": "sr:3", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1003"}},
		},
		total: 3,
	})
	if err != nil {
		t.Fatalf("post-unchanged auth abort returned error: %v", err)
	}
	var postUnchangedBatch sdk.NcmConfigBatch
	if err := json.Unmarshal([]byte(postUnchangedRes.Details), &postUnchangedBatch); err != nil {
		t.Fatal(err)
	}
	wantPostUnchangedCov := sdk.NcmConfigCoverage{TargetsDelivered: 3, TargetsUnchanged: 1, TargetsFailed: 1, TargetsSkipped: 1}
	if postUnchangedRes.Status != sdk.StatusCritical || postUnchangedBatch.Complete || len(postUnchangedBatch.Entries) != 0 || postUnchangedBatch.Coverage == nil || *postUnchangedBatch.Coverage != wantPostUnchangedCov {
		t.Fatalf("post-unchanged auth abort: status=%q batch=%#v coverage=%#v", postUnchangedRes.Status, postUnchangedBatch, postUnchangedBatch.Coverage)
	}

	// Mid-run 401 after 1 committed device preserves ref and accounts for failed + skipped targets.
	dir := t.TempDir()
	authCfg := []byte(`{
		"instance_id":"nom-lab",
		"api_url":"https://na.example.net/nom/api/automation/v1/wrapper",
		"max_retries":0,
		"action_invocation":{
			"action_id":"opentext-nom.config.sync",
			"target_items":{
				"entity":"devices",
				"total":3,
				"items":[
					{"uid":"sr:1","fields":{"metadata.integration_id":"opentext-nom:v1:nom-lab:device:1001"}},
					{"uid":"sr:2","fields":{"metadata.integration_id":"opentext-nom:v1:nom-lab:device:1002"}},
					{"uid":"sr:3","fields":{"metadata.integration_id":"opentext-nom:v1:nom-lab:device:1003"}}
				]
			}
		}
	}`)
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  authCfg,
		ArtifactDir: dir,
		HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			var cmd struct {
				Command    string         `json:"command"`
				Parameters map[string]any `json:"parameters"`
			}
			_ = json.Unmarshal(req.Body, &cmd)
			if cmd.Command == listConfigCommand && cmd.Parameters["deviceid"] == "1002" {
				return &sdk.HTTPResponse{Status: 401}, nil
			}
			if cmd.Command == listConfigCommand {
				return &sdk.HTTPResponse{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)}, nil
			}
			return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"result":` + jsonString(syntheticIOS) + `}`)}, nil
		},
	}, runPlugin)
	if err != nil {
		t.Fatal(err)
	}
	var result sdk.Result
	_ = json.Unmarshal(capture.ResultJSON, &result)
	var batch sdk.NcmConfigBatch
	_ = json.Unmarshal([]byte(result.Details), &batch)
	wantCov := sdk.NcmConfigCoverage{TargetsDelivered: 3, TargetsSynced: 1, TargetsFailed: 1, TargetsSkipped: 1}
	if result.Status != sdk.StatusCritical || batch.Complete || len(batch.Entries) != 1 || batch.Coverage == nil || *batch.Coverage != wantCov {
		t.Fatalf("mid-run auth abort: status=%q batch=%#v coverage=%#v", result.Status, batch, batch.Coverage)
	}

	// Runtime allows >200 targets up to 1000 when configured.
	items := make([]map[string]any, 205)
	for i := range items {
		items[i] = map[string]any{
			"uid": fmt.Sprintf("sr:%d", i+1),
			"fields": map[string]any{
				"metadata.integration_id":        fmt.Sprintf("opentext-nom:v1:na-lab:device:%d", i+1),
				"metadata.external_revision_ids": map[string]any{"running": "2001"},
			},
		}
	}
	allUnchanged := &Collector{
		HTTP: &funcHTTPDoer{fn: func(HTTPRequest) (HTTPResponse, error) {
			return HTTPResponse{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)}, nil
		}},
		Now:   time.Now,
		Sleep: sleepWithContext,
	}
	res205, err := allUnchanged.runConfigSync(context.Background(), mustValidConfig(t), configSyncRun{
		options:          defaultConfigRetrieveOptions(),
		maxTargets:       205,
		runBudgetSeconds: 600,
		items:            items,
		total:            205,
	})
	if err != nil {
		t.Fatal(err)
	}
	var batch205 sdk.NcmConfigBatch
	_ = json.Unmarshal([]byte(res205.Details), &batch205)
	if batch205.Coverage == nil || batch205.Coverage.TargetsUnchanged != 205 {
		t.Fatalf("205-target coverage = %#v, want 205 unchanged", batch205.Coverage)
	}
}

type funcHTTPDoer struct {
	fn func(HTTPRequest) (HTTPResponse, error)
}

func (f *funcHTTPDoer) Do(_ context.Context, req HTTPRequest) (HTTPResponse, error) {
	return f.fn(req)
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
		"duplicate kind":       `"config_kinds":["running","running"]`,
		"bad mask type":        `"mask_secrets":123`,
	} {
		if _, err := parseConfigSyncRun(base(extra)); err == nil {
			t.Errorf("%s: expected error", name)
		}
	}
}
