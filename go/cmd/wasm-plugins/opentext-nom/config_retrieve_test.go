//go:build !tinygo

package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const syntheticIOS = `
!
hostname host01.example.com
!
interface GigabitEthernet0/1
 description Uplink to core
 ip address 192.0.2.1 255.255.255.0
 no shutdown
!
`

// syntheticConfigList mirrors NA's list config shape: oldest revision first,
// plus a non-configuration block that must be ignored.
const syntheticConfigList = `[
  {"deviceDataID":5001,"deviceID":71061,"blockType":"configuration","createDate":"2026-01-02T03:04:05.000Z[UTC]"},
  {"deviceDataID":5009,"deviceID":71061,"blockType":"diagnostic","createDate":"2026-03-01T00:00:00.000Z[UTC]"},
  {"deviceDataID":5007,"deviceID":71061,"blockType":"configuration","createDate":"2026-02-02T03:04:05.000Z[UTC]"}
]`

func decodeCommand(t *testing.T, request HTTPRequest) (string, map[string]any) {
	t.Helper()
	var envelope struct {
		Command    string         `json:"command"`
		Parameters map[string]any `json:"parameters"`
	}
	if err := json.Unmarshal(request.Body, &envelope); err != nil {
		t.Fatal(err)
	}
	return envelope.Command, envelope.Parameters
}

func TestRetrieveRunningConfigReadsNewestMaskedStoredConfig(t *testing.T) {
	httpClient := &fakeHTTPDoer{
		responses: []HTTPResponse{
			{Status: 200, Body: []byte(syntheticConfigList)},
			{Status: 200, Body: []byte(`{"result":` + jsonString(syntheticIOS) + `}`)},
		},
	}
	collector := &Collector{HTTP: httpClient, Now: func() time.Time { return time.Unix(1, 0).UTC() }, Sleep: sleepWithContext}
	cfg := mustValidConfig(t)

	got, err := collector.RetrieveRunningConfig(context.Background(), cfg, "71061", "sr:host01.example.com")
	if err != nil {
		t.Fatalf("RetrieveRunningConfig: %v", err)
	}
	if got.DeviceID != "71061" || got.DeviceUID != "sr:host01.example.com" || got.ConfigID != "5007" {
		t.Fatalf("identity = %#v, want newest configuration revision 5007", got)
	}
	if !strings.Contains(got.Body, "interface GigabitEthernet0/1") {
		t.Fatalf("unexpected body: %#v", got)
	}
	wantSum := sha256.Sum256([]byte(syntheticIOS))
	if gotSum := sha256.Sum256([]byte(got.Body)); hex.EncodeToString(gotSum[:]) != hex.EncodeToString(wantSum[:]) {
		t.Fatalf("retrieved body digest = %x, want %x", gotSum, wantSum)
	}
	if len(httpClient.requests) != 2 {
		t.Fatalf("requests = %d, want list config then show config", len(httpClient.requests))
	}

	command, params := decodeCommand(t, httpClient.requests[0])
	if command != listConfigCommand || len(params) != 1 || params["deviceid"] != "71061" {
		t.Fatalf("first request = %q %#v", command, params)
	}
	command, params = decodeCommand(t, httpClient.requests[1])
	if command != showConfigCommand || params["id"] != "5007" || len(params) != 2 {
		t.Fatalf("second request = %q %#v", command, params)
	}
	if mask, ok := params["mask"]; !ok || mask != "" {
		t.Fatalf("mask flag = %#v, want an empty-string flag", params["mask"])
	}
	for _, request := range httpClient.requests {
		if command, _ := decodeCommand(t, request); command == "show running-config" || command == "show device config" {
			t.Fatalf("config retrieve sent %q; it must only read NA's masked stored config", command)
		}
	}
}

func TestNewestStoredConfigIDHandlesEnvelopesAndEmptyLists(t *testing.T) {
	wrapped := `{"result":` + syntheticConfigList + `}`
	if id, err := newestStoredConfigID([]byte(wrapped)); err != nil || id != "5007" {
		t.Fatalf("wrapped list: id=%q err=%v", id, err)
	}
	sameDate := `[
	  {"deviceDataID":10,"blockType":"configuration","createDate":"2026-01-01T00:00:00.000Z[UTC]"},
	  {"deviceDataID":12,"blockType":"configuration","createDate":"2026-01-01T00:00:00.000Z[UTC]"}
	]`
	if id, err := newestStoredConfigID([]byte(sameDate)); err != nil || id != "12" {
		t.Fatalf("tie on date: id=%q err=%v, want the higher revision", id, err)
	}
	for name, body := range map[string]string{
		"empty list":       `[]`,
		"no configuration": `[{"deviceDataID":3,"blockType":"diagnostic","createDate":"2026-01-01T00:00:00.000Z[UTC]"}]`,
		"not a list":       `{"message":"nope"}`,
	} {
		if _, err := newestStoredConfigID([]byte(body)); err == nil {
			t.Fatalf("%s: expected an error", name)
		}
	}
}

func TestRetrieveRunningConfigRequiresDeviceUID(t *testing.T) {
	httpClient := &fakeHTTPDoer{}
	collector := &Collector{HTTP: httpClient, Now: func() time.Time { return time.Unix(1, 0).UTC() }, Sleep: sleepWithContext}

	_, err := collector.RetrieveRunningConfig(context.Background(), mustValidConfig(t), "71061", "  ")
	if err == nil || !strings.Contains(err.Error(), "opentext_nom_config_device_uid_invalid") {
		t.Fatalf("err = %v, want opentext_nom_config_device_uid_invalid", err)
	}
	if len(httpClient.requests) != 0 {
		t.Fatalf("requests = %d, want none before identity is valid", len(httpClient.requests))
	}
}

func TestConfigRetrieveResultContractOmitsBodyAndDiscoveryFacts(t *testing.T) {
	const syntheticVLANConfig = `
!
hostname host01.example.com
vlan 42
 name USERS_VLAN
!
interface GigabitEthernet0/1
 description Uplink to core
 switchport mode access
 switchport access vlan 42
 ip address 192.0.2.1 255.255.255.0
 no shutdown
!
`
	config := []byte(`{
		"instance_id":"nom-test",
		"api_url":"https://nom.example.com/api/v1/commands",
		"max_retries":0,
		"action_invocation":{
			"action_id":"opentext-nom.config.retrieve",
			"input_values":{
				"device_id":"71061",
				"device_uid":"sr:host01.example.com",
				"driver_name":"Cisco IOS"
			}
		}
	}`)
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  config,
		ArtifactDir: t.TempDir(),
		HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			var cmd struct {
				Command string `json:"command"`
			}
			if err := json.Unmarshal(req.Body, &cmd); err != nil {
				t.Fatal(err)
			}
			if cmd.Command == listConfigCommand {
				return &sdk.HTTPResponse{Status: 200, Body: []byte(syntheticConfigList)}, nil
			}
			return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"result":` + jsonString(syntheticVLANConfig) + `}`)}, nil
		},
	}, runPlugin)
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}
	if len(capture.Artifacts) != 1 {
		t.Fatalf("artifacts = %d, want 1", len(capture.Artifacts))
	}

	var result sdk.Result
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatal(err)
	}
	if result.Status != sdk.StatusOK {
		t.Fatalf("status = %q, summary = %q", result.Status, result.Summary)
	}
	if result.Labels["kind"] != sdk.NcmConfigResultKind || result.Labels["schema"] != sdk.NcmConfigBatchSchemaV1 {
		t.Fatalf("labels = %#v, want %s + %s", result.Labels, sdk.NcmConfigResultKind, sdk.NcmConfigBatchSchemaV1)
	}
	if len(result.DeviceDiscovery) != 0 {
		t.Fatalf("plugin must not emit device discovery from config retrieve: %#v", result.DeviceDiscovery)
	}
	for _, forbidden := range []string{"vlan", "USERS_VLAN", "GigabitEthernet0/1", "192.0.2.1", `"body"`} {
		if strings.Contains(strings.ToLower(result.Summary), strings.ToLower(forbidden)) ||
			strings.Contains(result.Details, forbidden) {
			t.Fatalf("config content %q leaked into result summary/details", forbidden)
		}
	}

	var decoded sdk.NcmConfigBatch
	if err := json.Unmarshal([]byte(result.Details), &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded.Schema != sdk.NcmConfigBatchSchemaV1 || !decoded.Complete || len(decoded.Entries) != 1 {
		t.Fatalf("decoded batch = %#v", decoded)
	}
	wantSum := sha256.Sum256([]byte(syntheticVLANConfig))
	entry := decoded.Entries[0]
	if entry.Artifact.ObjectKey != capture.Artifacts[0].ObjectKey ||
		entry.Artifact.SHA256 != hex.EncodeToString(wantSum[:]) ||
		entry.ExternalRevisionID != "5007" ||
		entry.VendorSyntax != "cisco_ios" ||
		!entry.SecretsMasked {
		t.Fatalf("entry = %#v", entry)
	}
	stagedBytes, err := os.ReadFile(capture.Artifacts[0].Path)
	if err != nil {
		t.Fatal(err)
	}
	if string(stagedBytes) != syntheticVLANConfig {
		t.Fatalf("staged artifact mismatch: got %d bytes, want %d", len(stagedBytes), len(syntheticVLANConfig))
	}
}

func TestDecodeRunningConfigBodyUnwrapsAutomationEnvelope(t *testing.T) {
	cases := map[string]string{
		"top-level config":       `{"config":` + jsonString(syntheticIOS) + `}`,
		"result string":          `{"result":` + jsonString(syntheticIOS) + `}`,
		"result object output":   `{"result":{"output":` + jsonString(syntheticIOS) + `}}`,
		"data object config":     `{"data":{"config":` + jsonString(syntheticIOS) + `}}`,
		"plain text, no wrapper": syntheticIOS,
		"json string scalar":     jsonString(syntheticIOS),
	}
	for name, body := range cases {
		t.Run(name, func(t *testing.T) {
			got, err := decodeRunningConfigBody([]byte(body))
			if err != nil {
				t.Fatalf("decodeRunningConfigBody: %v", err)
			}
			if !strings.Contains(got, "interface GigabitEthernet0/1") {
				t.Fatalf("decoded body = %q", got)
			}
		})
	}

	for name, body := range map[string]string{
		"empty result":    `{"result":""}`,
		"unknown wrapper": `{"result":{"rows":[]}}`,
		"empty string":    `""`,
		"json array":      `[]`,
		"json null":       `null`,
		"json number":     `42`,
		"json boolean":    `true`,
		"html error page": `<html><body>Bad Gateway</body></html>`,
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := decodeRunningConfigBody([]byte(body)); err == nil {
				t.Fatal("expected opentext_nom_config_invalid")
			}
		})
	}
}

func TestDecodeRunningConfigBodyPreservesVerbatimRawBytes(t *testing.T) {
	for name, raw := range map[string]string{
		"leading spaces and trailing LF": "  ! leading comment\nhostname router01.example.com\n",
		"leading tabs and trailing CRLF": "\thostname router02.example.com\r\n!\r\n",
		"trailing blank lines preserved": "hostname router03.example.com\n\n",
	} {
		t.Run(name, func(t *testing.T) {
			got, err := decodeRunningConfigBody([]byte(raw))
			if err != nil {
				t.Fatalf("decodeRunningConfigBody: %v", err)
			}
			if got != raw {
				t.Fatalf("decoded raw body = %q, want verbatim %q", got, raw)
			}
		})
	}
}

func TestRetrieveDeviceConfigsSupportsStartupAndUnmaskedMode(t *testing.T) {
	const mixedList = `[
	  {"deviceDataID":5001,"deviceID":71061,"blockType":"configuration","createDate":"2026-01-02T03:04:05.000Z[UTC]"},
	  {"deviceDataID":5002,"deviceID":71061,"blockType":"Startup Configuration","createDate":"2026-01-02T03:05:00.000Z[UTC]"},
	  {"deviceDataID":5008,"deviceID":71061,"blockType":"startup-config","createDate":"2026-02-03T04:05:06.000Z[UTC]"},
	  {"deviceDataID":5007,"deviceID":71061,"blockType":"configuration","createDate":"2026-02-02T03:04:05.000Z[UTC]"},
	  {"deviceDataID":5009,"deviceID":71061,"blockType":"diagnostic","createDate":"2026-03-01T00:00:00.000Z[UTC]"}
	]`
	httpClient := &fakeHTTPDoer{
		responses: []HTTPResponse{
			{Status: 200, Body: []byte(mixedList)},
			{Status: 200, Body: []byte(`{"result":` + jsonString(syntheticIOS) + `}`)},
			{Status: 200, Body: []byte(`{"result":` + jsonString(syntheticIOS) + `}`)},
		},
	}
	collector := &Collector{HTTP: httpClient, Now: func() time.Time { return time.Unix(1, 0).UTC() }, Sleep: sleepWithContext}
	cfg := mustValidConfig(t)

	got, err := collector.RetrieveDeviceConfigs(
		context.Background(),
		cfg,
		"71061",
		"sr:host01.example.net",
		configRetrieveOptions{
			ConfigKinds: []sdk.NcmConfigKind{sdk.NcmConfigKindRunning, sdk.NcmConfigKindStartup},
			MaskSecrets: false,
		},
		"cisco_ios",
	)
	if err != nil {
		t.Fatalf("RetrieveDeviceConfigs: %v", err)
	}
	if len(got) != 2 {
		t.Fatalf("configs = %d, want running and startup", len(got))
	}
	if got[0].ConfigKind != sdk.NcmConfigKindRunning || got[0].ConfigID != "5007" || got[0].SecretsMasked || got[0].RetrievedAt != "2026-02-02T03:04:05Z" || got[0].VendorSyntax != "cisco_ios" {
		t.Fatalf("running = %#v", got[0])
	}
	if got[1].ConfigKind != sdk.NcmConfigKindStartup || got[1].ConfigID != "5008" || got[1].SecretsMasked || got[1].RetrievedAt != "2026-02-03T04:05:06Z" {
		t.Fatalf("startup = %#v", got[1])
	}
	if len(httpClient.requests) != 3 {
		t.Fatalf("requests = %d, want 1 list config + 2 show config", len(httpClient.requests))
	}
	for _, req := range httpClient.requests[1:] {
		command, params := decodeCommand(t, req)
		if command != showConfigCommand {
			t.Fatalf("command = %q, want %q", command, showConfigCommand)
		}
		if _, hasMask := params["mask"]; hasMask {
			t.Fatalf("unmasked mode must omit mask parameter, got %#v", params)
		}
	}
}

func TestParseConfigRetrieveOptionsValidation(t *testing.T) {
	defaults, err := parseConfigRetrieveOptions(rawConfig(t, `{}`))
	if err != nil {
		t.Fatalf("defaults: %v", err)
	}
	if !defaults.MaskSecrets || len(defaults.ConfigKinds) != 1 || defaults.ConfigKinds[0] != sdk.NcmConfigKindRunning {
		t.Fatalf("defaults = %#v", defaults)
	}

	both, err := parseConfigRetrieveOptions(rawConfig(t, `{"config_kinds":["running","startup"],"mask_secrets":false}`))
	if err != nil {
		t.Fatalf("both: %v", err)
	}
	if both.MaskSecrets || len(both.ConfigKinds) != 2 || both.ConfigKinds[0] != sdk.NcmConfigKindRunning || both.ConfigKinds[1] != sdk.NcmConfigKindStartup {
		t.Fatalf("both = %#v", both)
	}

	for name, doc := range map[string]string{
		"empty kinds":          `{"config_kinds":[]}`,
		"duplicate kind":       `{"config_kinds":["running","running"]}`,
		"three kinds with dup": `{"config_kinds":["running","startup","running"]}`,
		"uppercase kind":       `{"config_kinds":["RUNNING"]}`,
		"whitespace kind":      `{"config_kinds":[" running "]}`,
		"mixed case startup":   `{"config_kinds":["Startup"]}`,
		"unsupported kind":     `{"config_kinds":["scoped_gnmi"]}`,
		"non-bool mask":        `{"mask_secrets":"false"}`,
		"non-array kinds":      `{"config_kinds":"running"}`,
	} {
		if _, err := parseConfigRetrieveOptions(rawConfig(t, doc)); err == nil {
			t.Errorf("%s: expected error", name)
		}
	}
}

func jsonString(value string) string {
	encoded, _ := json.Marshal(value)
	return string(encoded)
}

func mustValidConfig(t *testing.T) Config {
	t.Helper()
	cfg, err := ParseConfig([]byte(`{
		"instance_id":"na-lab",
		"api_url":"https://na.example.com/nom/api/automation/v1/wrapper",
		"queries":[{"name":"switches","parameters":{"type":"Switch"}}]
	}`))
	if err != nil {
		t.Fatal(err)
	}
	return cfg
}
