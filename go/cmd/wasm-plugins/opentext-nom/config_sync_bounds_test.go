//go:build !tinygo

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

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
		targets: targetItemsPayload{
			Entity: "devices",
			Total:  3,
			Items: []map[string]any{
				{"uid": "sr:1", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1001"}},
				{"uid": "sr:2", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1002"}},
				{"uid": "sr:3", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1003"}},
			},
		},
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
		targets: targetItemsPayload{
			Entity: "devices",
			Total:  2,
			Items: []map[string]any{
				{
					"uid": "sr:1",
					"fields": map[string]any{
						"metadata.integration_id": "opentext-nom:v1:na-lab:device:1001",
						"metadata.external_revision_ids": map[string]any{
							"running": map[string]any{"external_revision_id": "2001", "secrets_masked": true},
						},
					},
				},
				{
					"uid": "sr:2",
					"fields": map[string]any{
						"metadata.integration_id": "opentext-nom:v1:na-lab:device:1002",
					},
				},
			},
		},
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
		t.Fatalf("coverage = %#v, want %#v", batch.Coverage, wantCov)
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
		"external_revision_ids": map[string]any{
			"running": map[string]any{"external_revision_id": "9999", "secrets_masked": false},
		},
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
		t.Fatalf("target = %#v, want DeviceID=42 and no inferred scalar or unqualified watermarks", target)
	}
}

func TestConfigSyncAuthAbortAccountingAndHighTargetCount(t *testing.T) {
	httpClient := &fakeHTTPDoer{responses: []HTTPResponse{{Status: 401}}}
	collector := &Collector{HTTP: httpClient, Now: time.Now, Sleep: sleepWithContext}
	run := configSyncRun{
		options:          defaultConfigRetrieveOptions(),
		maxTargets:       10,
		runBudgetSeconds: 60,
		targets: targetItemsPayload{
			Entity: "devices",
			Total:  2,
			Items: []map[string]any{
				{"uid": "sr:1", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1001"}},
				{"uid": "sr:2", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1002"}},
			},
		},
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
		targets: targetItemsPayload{
			Entity: "devices",
			Total:  3,
			Items: []map[string]any{
				{
					"uid": "sr:1",
					"fields": map[string]any{
						"metadata.integration_id": "opentext-nom:v1:na-lab:device:1001",
						"metadata.external_revision_ids": map[string]any{
							"running": map[string]any{"external_revision_id": "2001", "secrets_masked": true},
						},
					},
				},
				{"uid": "sr:2", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1002"}},
				{"uid": "sr:3", "fields": map[string]any{"metadata.integration_id": "opentext-nom:v1:na-lab:device:1003"}},
			},
		},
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

	items := make([]map[string]any, 205)
	for i := range items {
		items[i] = map[string]any{
			"uid": fmt.Sprintf("sr:%d", i+1),
			"fields": map[string]any{
				"metadata.integration_id": fmt.Sprintf("opentext-nom:v1:na-lab:device:%d", i+1),
				"metadata.external_revision_ids": map[string]any{
					"running": map[string]any{"external_revision_id": "2001", "secrets_masked": true},
				},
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
		targets: targetItemsPayload{
			Entity: "devices",
			Total:  205,
			Items:  items,
		},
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
		"uppercase kind":       `"config_kinds":["RUNNING"]`,
		"padded kind":          `"config_kinds":[" running "]`,
		"duplicate kind":       `"config_kinds":["running","running"]`,
		"bad mask type":        `"mask_secrets":123`,
	} {
		if _, err := parseConfigSyncRun(base(extra)); err == nil {
			t.Errorf("%s: expected error", name)
		}
	}
}
