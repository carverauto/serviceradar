//go:build !tinygo

package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func TestConfigRetrieveBatchLifecycle(t *testing.T) {
	for _, tc := range []struct {
		name              string
		devices           string
		configuredDevices string
		inputValues       string
		retrieveFailure   bool
		stageFailure      bool
		wantArtifacts     int
		wantStatus        string
		wantCalls         int
		wantSyntax        string
		wantCoverage      *sdk.NcmConfigCoverage
	}{
		{
			name:          "complete batch with metadata",
			devices:       `[{"device_id":"1001","device_uid":"sr:host01.example.com","vendor":"Arista","os":"EOS 4.30"},{"device_id":"1002","device_uid":"sr:host02.example.com","driver_name":"Cisco IOS-XE"}]`,
			wantArtifacts: 2, wantStatus: "OK", wantCalls: 4, wantSyntax: "arista_eos",
			wantCoverage: &sdk.NcmConfigCoverage{TargetsDelivered: 2, TargetsSynced: 2},
		},
		{
			name:              "single action overrides empty configured batch with metadata",
			configuredDevices: `[]`,
			inputValues:       `{"device_id":"1001","device_uid":"sr:host01.example.com","driver_name":"Cisco IOS-XE","vendor":"Cisco","model":"C9300-48P","os":"IOS-XE 17.9"}`,
			wantArtifacts:     1, wantStatus: "OK", wantCalls: 2, wantSyntax: "cisco_iosxe",
			wantCoverage: &sdk.NcmConfigCoverage{TargetsDelivered: 1, TargetsSynced: 1},
		},
		{name: "single action overrides configured batch", configuredDevices: `[{"device_id":"1002","device_uid":"sr:host02.example.com"}]`, inputValues: `{"device_id":"1001","device_uid":"sr:host01.example.com"}`, wantArtifacts: 1, wantStatus: "OK", wantCalls: 2},
		{name: "second retrieval fails before staging", retrieveFailure: true, wantStatus: "CRITICAL", wantCalls: 3},
		{
			name:          "partial staging reports committed references and target coverage",
			inputValues:   `{"config_kinds":["running","startup"],"devices":[{"device_id":"1001","device_uid":"sr:host01.example.com"},{"device_id":"1002","device_uid":"sr:host02.example.com"}]}`,
			stageFailure:  true,
			wantArtifacts: 1, wantStatus: "CRITICAL", wantCalls: 6,
			wantCoverage: &sdk.NcmConfigCoverage{TargetsDelivered: 2, TargetsFailed: 1, TargetsSkipped: 1},
		},
		{name: "invalid second device", devices: `[{"device_id":"1001","device_uid":"sr:host01.example.com"},{"device_id":"../1002","device_uid":"sr:host02.example.com"}]`, wantStatus: "CRITICAL"},
		{name: "duplicate numeric alias", devices: `[{"device_id":"1001","device_uid":"sr:host01.example.com"},{"device_id":"01001","device_uid":"sr:host02.example.com"}]`, wantStatus: "CRITICAL"},
		{name: "empty explicit batch", devices: `[]`, wantStatus: "CRITICAL"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			devices := tc.devices
			if devices == "" {
				devices = `[{"device_id":"1001","device_uid":"sr:host01.example.com"},{"device_id":"1002","device_uid":"sr:host02.example.com"}]`
			}
			inputs := tc.inputValues
			if inputs == "" {
				inputs = fmt.Sprintf(`{"devices":%s}`, devices)
			}
			configured := ""
			if tc.configuredDevices != "" {
				configured = `,"devices":` + tc.configuredDevices
			}
			config := []byte(fmt.Sprintf(`{"instance_id":"nom-test","api_url":"https://nom.example.com/api/v1/commands","max_retries":0%s,"action_invocation":{"action_id":"opentext-nom.config.retrieve","input_values":%s}}`, configured, inputs))
			dir := t.TempDir()
			if tc.stageFailure {
				if err := os.MkdirAll(filepath.Join(dir, "ncm-config"), 0o700); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(dir, "ncm-config/startup"), []byte("synthetic blocked parent"), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			calls := 0
			capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON: config, ArtifactDir: dir,
				HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
					calls++
					if entries, err := os.ReadDir(filepath.Join(dir, "ncm-config/running")); err == nil && len(entries) > 0 {
						t.Fatal("first artifact staged before all device retrievals finished")
					}
					var command struct {
						Command    string         `json:"command"`
						Parameters map[string]any `json:"parameters"`
					}
					if err := json.Unmarshal(req.Body, &command); err != nil {
						t.Fatal(err)
					}
					switch command.Command {
					case listConfigCommand:
						id := command.Parameters["deviceid"]
						if tc.retrieveFailure && id == "1002" {
							return &sdk.HTTPResponse{Status: 400}, nil
						}
						configID := 2001
						if id == "1002" {
							configID = 2002
						}
						return &sdk.HTTPResponse{Status: 200, Body: []byte(fmt.Sprintf(`[
							{"deviceDataID":%d,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"},
							{"deviceDataID":%d,"blockType":"startup","createDate":"2026-01-01T00:01:00Z"}
						]`, configID, configID+1000))}, nil
					case showConfigCommand:
						if command.Parameters["mask"] != "" {
							t.Fatal("stored config must be masked by default")
						}
						return &sdk.HTTPResponse{Status: 200, Body: []byte(fmt.Sprintf(`{"result":%s}`, jsonString(syntheticIOS)))}, nil
					default:
						t.Fatalf("unexpected command %q", command.Command)
					}
					return nil, fmt.Errorf("unexpected command")
				},
			}, runPlugin)
			if err != nil {
				t.Fatal(err)
			}
			if calls != tc.wantCalls {
				t.Fatalf("NOM requests = %d, want %d", calls, tc.wantCalls)
			}
			if len(capture.Artifacts) != tc.wantArtifacts {
				t.Fatalf("committed artifacts = %d, want %d", len(capture.Artifacts), tc.wantArtifacts)
			}
			var result sdk.Result
			if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
				t.Fatal(err)
			}
			if string(result.Status) != tc.wantStatus {
				t.Fatalf("status = %q, want %q", result.Status, tc.wantStatus)
			}
			if strings.Contains(result.Details, "GigabitEthernet0/1") {
				t.Fatal("config body leaked into status details")
			}
			if tc.stageFailure {
				var batch sdk.NcmConfigBatch
				if err := json.Unmarshal([]byte(result.Details), &batch); err != nil {
					t.Fatal(err)
				}
				if batch.Complete || batch.Schema != sdk.NcmConfigBatchSchemaV1 || len(batch.Entries) != tc.wantArtifacts {
					t.Fatalf("stage failure batch = %#v, want incomplete %s with %d entry", batch, sdk.NcmConfigBatchSchemaV1, tc.wantArtifacts)
				}
				if batch.Entries[0].Artifact.ObjectKey != capture.Artifacts[0].ObjectKey {
					t.Fatalf("entry object key = %q, want %q", batch.Entries[0].Artifact.ObjectKey, capture.Artifacts[0].ObjectKey)
				}
				if tc.wantCoverage != nil && (batch.Coverage == nil || *batch.Coverage != *tc.wantCoverage) {
					t.Fatalf("coverage = %#v, want %#v", batch.Coverage, tc.wantCoverage)
				}
			} else if tc.wantArtifacts > 0 {
				if result.Labels["kind"] != sdk.NcmConfigResultKind || result.Labels["schema"] != sdk.NcmConfigBatchSchemaV1 {
					t.Fatalf("labels = %#v", result.Labels)
				}
				var batch sdk.NcmConfigBatch
				if err := json.Unmarshal([]byte(result.Details), &batch); err != nil {
					t.Fatal(err)
				}
				if !batch.Complete || len(batch.Entries) != tc.wantArtifacts {
					t.Fatalf("batch = %#v, want %d complete entries", batch, tc.wantArtifacts)
				}
				if tc.wantSyntax != "" && batch.Entries[0].VendorSyntax != tc.wantSyntax {
					t.Fatalf("entry[0].VendorSyntax = %q, want %q", batch.Entries[0].VendorSyntax, tc.wantSyntax)
				}
				if tc.wantCoverage != nil && (batch.Coverage == nil || *batch.Coverage != *tc.wantCoverage) {
					t.Fatalf("coverage = %#v, want %#v", batch.Coverage, tc.wantCoverage)
				}
				for i, entry := range batch.Entries {
					if entry.Artifact.ObjectKey != capture.Artifacts[i].ObjectKey {
						t.Fatalf("entry %d object key = %q, want %q", i, entry.Artifact.ObjectKey, capture.Artifacts[i].ObjectKey)
					}
					if !strings.HasPrefix(entry.Artifact.ObjectKey, "ncm-config/running/") {
						t.Fatalf("object key = %q, want ncm-config/running/<32-hex>", entry.Artifact.ObjectKey)
					}
					if !entry.SecretsMasked {
						t.Fatalf("entry %d secrets_masked = false, want true", i)
					}
					wantSum := sha256.Sum256([]byte(syntheticIOS))
					if entry.Artifact.SHA256 != hex.EncodeToString(wantSum[:]) {
						t.Fatalf("entry %d artifact sha256 = %q, want %x", i, entry.Artifact.SHA256, wantSum)
					}
				}
			}
		})
	}
}

func TestConfigRetrieveMaxSizeEncodedResponseAndBatchMemoryBound(t *testing.T) {
	// 12-byte CRLF lines expand from 12 to 14 bytes in JSON (>18.6 MiB wire bytes
	// for a valid 16 MiB raw config, exceeding the old 18 MiB envelope cap).
	line := "1234567890\r\n"
	repeats := sdk.MaxNcmConfigBytes / len(line)
	maxConfig := strings.Repeat(line, repeats) + strings.Repeat("!", sdk.MaxNcmConfigBytes-repeats*len(line))
	if len(maxConfig) != sdk.MaxNcmConfigBytes {
		t.Fatalf("len(maxConfig) = %d, want %d", len(maxConfig), sdk.MaxNcmConfigBytes)
	}
	encodedMax := []byte(`{"result":` + jsonString(maxConfig) + `}`)
	if len(encodedMax) <= 18*1024*1024 || len(encodedMax) > maxStoredConfigEnvelopeBytes {
		t.Fatalf("expected dense-CRLF JSON-encoded 16 MiB config in (18 MiB, %d], got %d", maxStoredConfigEnvelopeBytes, len(encodedMax))
	}

	dir := t.TempDir()
	singleCfg := []byte(`{"instance_id":"nom-test","api_url":"https://nom.example.com/api/v1/commands","max_retries":0,"action_invocation":{"action_id":"opentext-nom.config.retrieve","input_values":{"device_id":"1001","device_uid":"sr:host01.example.com"}}}`)
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  singleCfg,
		ArtifactDir: dir,
		HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			var cmd struct {
				Command string `json:"command"`
			}
			_ = json.Unmarshal(req.Body, &cmd)
			if cmd.Command == listConfigCommand {
				return &sdk.HTTPResponse{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)}, nil
			}
			return &sdk.HTTPResponse{Status: 200, Body: encodedMax}, nil
		},
	}, runPlugin)
	if err != nil {
		t.Fatalf("16 MiB dense-CRLF encoded retrieve: %v", err)
	}
	var result sdk.Result
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatal(err)
	}
	if result.Status != sdk.StatusOK || len(capture.Artifacts) != 1 || capture.Artifacts[0].SizeBytes != sdk.MaxNcmConfigBytes {
		t.Fatalf("status=%q artifacts=%#v", result.Status, capture.Artifacts)
	}

	// Verify sync also accepts the dense-CRLF 16 MiB JSON-encoded config verbatim.
	syncCfg := []byte(`{"instance_id":"nom-test","api_url":"https://nom.example.com/api/v1/commands","max_retries":0,"action_invocation":{"action_id":"opentext-nom.config.sync","target_items":{"entity":"devices","total":1,"items":[{"uid":"sr:host01.example.com","fields":{"metadata.integration_id":"opentext-nom:v1:nom-test:device:1001"}}]}}}`)
	syncCap, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  syncCfg,
		ArtifactDir: t.TempDir(),
		HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			var cmd struct {
				Command string `json:"command"`
			}
			_ = json.Unmarshal(req.Body, &cmd)
			if cmd.Command == listConfigCommand {
				return &sdk.HTTPResponse{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)}, nil
			}
			return &sdk.HTTPResponse{Status: 200, Body: encodedMax}, nil
		},
	}, runPlugin)
	if err != nil {
		t.Fatalf("16 MiB dense-CRLF encoded sync: %v", err)
	}
	var syncResult sdk.Result
	if err := json.Unmarshal(syncCap.ResultJSON, &syncResult); err != nil {
		t.Fatal(err)
	}
	if syncResult.Status != sdk.StatusOK || len(syncCap.Artifacts) != 1 || syncCap.Artifacts[0].SizeBytes != sdk.MaxNcmConfigBytes {
		t.Fatalf("sync status=%q artifacts=%#v", syncResult.Status, syncCap.Artifacts)
	}

	// Oversized 16 MiB + 1 config must be rejected cleanly.
	oversized := []byte(`{"result":` + jsonString(maxConfig+"!") + `}`)
	overCap, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  singleCfg,
		ArtifactDir: t.TempDir(),
		HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			var cmd struct {
				Command string `json:"command"`
			}
			_ = json.Unmarshal(req.Body, &cmd)
			if cmd.Command == listConfigCommand {
				return &sdk.HTTPResponse{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)}, nil
			}
			return &sdk.HTTPResponse{Status: 200, Body: oversized}, nil
		},
	}, runPlugin)
	if err != nil {
		t.Fatal(err)
	}
	var overResult sdk.Result
	if err := json.Unmarshal(overCap.ResultJSON, &overResult); err != nil {
		t.Fatal(err)
	}
	if overResult.Status != sdk.StatusCritical || overResult.Summary != "opentext_nom_config_too_large" || len(overCap.Artifacts) != 0 {
		t.Fatalf("oversized result = %#v artifacts=%d", overResult, len(overCap.Artifacts))
	}

	// Aggregate batch memory bound: 5 devices x 16 MiB = 80 MiB > 64 MiB fails before staging any artifact.
	fiveDevices := []byte(`{"instance_id":"nom-test","api_url":"https://nom.example.com/api/v1/commands","max_retries":0,"action_invocation":{"action_id":"opentext-nom.config.retrieve","input_values":{"devices":[{"device_id":"1001","device_uid":"sr:1"},{"device_id":"1002","device_uid":"sr:2"},{"device_id":"1003","device_uid":"sr:3"},{"device_id":"1004","device_uid":"sr:4"},{"device_id":"1005","device_uid":"sr:5"}]}}}`)
	batchCap, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  fiveDevices,
		ArtifactDir: t.TempDir(),
		HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			var cmd struct {
				Command string `json:"command"`
			}
			_ = json.Unmarshal(req.Body, &cmd)
			if cmd.Command == listConfigCommand {
				return &sdk.HTTPResponse{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)}, nil
			}
			return &sdk.HTTPResponse{Status: 200, Body: encodedMax}, nil
		},
	}, runPlugin)
	if err != nil {
		t.Fatal(err)
	}
	var batchResult sdk.Result
	if err := json.Unmarshal(batchCap.ResultJSON, &batchResult); err != nil {
		t.Fatal(err)
	}
	if batchResult.Status != sdk.StatusCritical || batchResult.Summary != "opentext_nom_config_too_large" || len(batchCap.Artifacts) != 0 {
		t.Fatalf("batch bound result = %#v artifacts=%d", batchResult, len(batchCap.Artifacts))
	}

	// Verify raw-text staging preserves leading whitespace and trailing CRLF byte-for-byte.
	rawVerbatim := "  ! leading\r\nhostname raw01.example.com\r\n"
	rawCap, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  singleCfg,
		ArtifactDir: t.TempDir(),
		HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			var cmd struct {
				Command string `json:"command"`
			}
			_ = json.Unmarshal(req.Body, &cmd)
			if cmd.Command == listConfigCommand {
				return &sdk.HTTPResponse{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)}, nil
			}
			return &sdk.HTTPResponse{Status: 200, Body: []byte(rawVerbatim)}, nil
		},
	}, runPlugin)
	if err != nil {
		t.Fatalf("raw verbatim retrieve: %v", err)
	}
	if len(rawCap.Artifacts) != 1 {
		t.Fatalf("raw verbatim artifacts = %d, want 1", len(rawCap.Artifacts))
	}
	stagedRaw, err := os.ReadFile(rawCap.Artifacts[0].Path)
	if err != nil {
		t.Fatal(err)
	}
	if string(stagedRaw) != rawVerbatim {
		t.Fatalf("staged raw bytes = %q, want verbatim %q", string(stagedRaw), rawVerbatim)
	}
}

func TestConfigRetrieveFatalAuthAbortReturnsIncompleteBatchWithCoverage(t *testing.T) {
	for _, tc := range []struct {
		name        string
		failCommand string
		failDevice  string
		statusCode  int
		wantCode    string
	}{
		{
			name:        "401 on first device list config",
			failCommand: listConfigCommand,
			failDevice:  "1001",
			statusCode:  401,
			wantCode:    "opentext_nom_auth_failed",
		},
		{
			name:        "403 on first device show config",
			failCommand: showConfigCommand,
			failDevice:  "2001",
			statusCode:  403,
			wantCode:    "opentext_nom_forbidden",
		},
		{
			name:        "401 on second device after first retrieved in memory",
			failCommand: listConfigCommand,
			failDevice:  "1002",
			statusCode:  401,
			wantCode:    "opentext_nom_auth_failed",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			config := []byte(`{
				"instance_id":"nom-test",
				"api_url":"https://nom.example.com/api/v1/commands",
				"max_retries":0,
				"action_invocation":{
					"action_id":"opentext-nom.config.retrieve",
					"input_values":{
						"devices":[
							{"device_id":"1001","device_uid":"sr:host01.example.com"},
							{"device_id":"1002","device_uid":"sr:host02.example.com"},
							{"device_id":"1003","device_uid":"sr:host03.example.com"}
						]
					}
				}
			}`)
			capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON:  config,
				ArtifactDir: t.TempDir(),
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
						if tc.failCommand == listConfigCommand && cmd.Parameters["deviceid"] == tc.failDevice {
							return &sdk.HTTPResponse{Status: tc.statusCode}, nil
						}
						return &sdk.HTTPResponse{Status: 200, Body: []byte(`[{"deviceDataID":2001,"blockType":"configuration","createDate":"2026-01-01T00:00:00Z"}]`)}, nil
					case showConfigCommand:
						if tc.failCommand == showConfigCommand && cmd.Parameters["id"] == tc.failDevice {
							return &sdk.HTTPResponse{Status: tc.statusCode}, nil
						}
						return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"result":` + jsonString(syntheticIOS) + `}`)}, nil
					default:
						t.Fatalf("unexpected command %q", cmd.Command)
						return nil, nil
					}
				},
			}, runPlugin)
			if err != nil {
				t.Fatalf("RunLocalHost: %v", err)
			}
			if len(capture.Artifacts) != 0 {
				t.Fatalf("committed artifacts = %d, want 0 (no staging before retrieval succeeds)", len(capture.Artifacts))
			}

			var result sdk.Result
			if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
				t.Fatal(err)
			}
			if result.Status != sdk.StatusCritical || result.Summary != tc.wantCode {
				t.Fatalf("status=%q summary=%q, want CRITICAL / %q", result.Status, result.Summary, tc.wantCode)
			}
			var batch sdk.NcmConfigBatch
			if err := json.Unmarshal([]byte(result.Details), &batch); err != nil {
				t.Fatal(err)
			}
			wantCov := sdk.NcmConfigCoverage{
				TargetsDelivered: 3,
				TargetsFailed:    1,
				TargetsSkipped:   2,
			}
			if batch.Schema != sdk.NcmConfigBatchSchemaV1 || batch.Complete || len(batch.Entries) != 0 || batch.Coverage == nil || *batch.Coverage != wantCov {
				t.Fatalf("batch=%#v coverage=%#v, want incomplete with 0 entries and %#v", batch, batch.Coverage, wantCov)
			}
		})
	}
}
