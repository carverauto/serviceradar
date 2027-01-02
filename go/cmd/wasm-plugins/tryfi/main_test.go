package main

import (
	"crypto/rand"
	"encoding/json"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
	"gopkg.in/yaml.v3"
)

func TestParseConfigRejectsCredentialsAndClampsBounds(t *testing.T) {
	for _, key := range []string{"password", "email", "cookie", "session_id"} {
		if _, err := parseConfig([]byte(`{"` + key + `":"` + rand.Text() + `"}`)); err == nil {
			t.Fatalf("expected error for forbidden config key %q", key)
		}
	}
	raw := `{
		"action_invocation": {
			"action_id": "tryfi.telemetry.collect",
			"input_values": {
				"timeout_ms": 999999,
				"low_battery_warn_pct": 15,
				"low_battery_crit_pct": 25,
				"allowed_zones": [{"id":"yard","name":"Yard","polygon":[[-122.42,37.77],[-122.41,37.77],[-122.41,37.78]]}]
			}
		}
	}`
	cfg, err := parseConfig([]byte(raw))
	if err != nil {
		t.Fatalf("parseConfig: %v", err)
	}
	if cfg.TimeoutMS != 30000 || cfg.LowBatteryCritPct != 15 || len(cfg.AllowedZones) != 1 || len(cfg.AllowedZones[0].Polygon) != 3 {
		t.Fatalf("unexpected cfg: %+v", cfg)
	}
}

func TestExecuteEmitsMetricsScopedAlertsAndRecoveryClear(t *testing.T) {
	now := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)
	petLat := "37.7800"
	mode := "LOST_DOG"
	battery := "8"
	doer := &fakeDoer{fn: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		if strings.HasSuffix(req.URL, "/auth/login") {
			return &sdk.HTTPResponse{Status: 200, Headers: map[string]string{"Set-Cookie": "fi_session=" + rand.Text()}}, nil
		}
		body := `{"data":{"currentUser":{"userHouseholds":[{"household":{"id":"hh-1","name":"Home","pets":[{"id":"pet-1","name":"Scout","device":{"id":"dev-1","info":{"batteryPercent":` + battery + `},"operationParams":{"mode":"` + mode + `"}},"ongoingActivity":{"__typename":"OngoingWalk","lastReportTimestamp":"2026-11-01T11:50:00Z","positions":[{"date":"2026-11-01T11:50:00Z","errorRadius":5,"position":{"latitude":` + petLat + `,"longitude":-122.4194}}]},"currentActivitySummary":{"totalSteps":1200,"totalDistance":800},"restFeed":{"restSummary":{"sleepSecondsTotal":100,"napSecondsTotal":50}}}],"bases":[{"id":"b1","name":"Home","online":true,"infoLastUpdated":"2026-11-01T11:55:00Z","position":{"latitude":37.7749,"longitude":-122.4194}}]}}]}}}`
		return &sdk.HTTPResponse{Status: 200, Body: []byte(body)}, nil
	}}
	cfg := config{ActionID: actionCollect, TimeoutMS: 5000, LowBatteryWarnPct: 20, LowBatteryCritPct: 10, HomeRadiusM: 100}

	var records1 []sdk.TelemetryRecord
	res1 := execute(cfg, doer, now, func(_ string, recs []sdk.TelemetryRecord) error {
		records1 = append(records1, recs...)
		return nil
	})
	if res1.Status != sdk.StatusWarning {
		t.Fatalf("run1 status = %v, want WARNING", res1.Status)
	}
	wantKeys := map[string]bool{"tryfi:pet-1:geofence": false, "tryfi:pet-1:lost_mode": false, "tryfi:pet-1:low_battery": false}
	var marker1 map[string]any
	hasMetrics := false
	for _, rec := range records1 {
		if rec.PayloadKind == sdk.SignalSchemaPayloadKindServiceRadarMetrics {
			hasMetrics = true
			continue
		}
		ev, ok := rec.Payload.(sdk.OCSFEvent)
		if !ok {
			continue
		}
		if ev.LogName == scopeMarkerLogName {
			marker1 = ev.Unmapped
			continue
		}
		if k, ok := ev.Unmapped["condition_key"].(string); ok {
			if _, tracked := wantKeys[k]; tracked {
				wantKeys[k] = true
			}
			if !ev.Time.Equal(time.Date(2026, 11, 1, 11, 50, 0, 0, time.UTC)) {
				t.Fatalf("alert event time = %v, want server lastReportTimestamp", ev.Time)
			}
		}
	}
	if !hasMetrics {
		t.Fatal("missing serviceradar_metrics record")
	}
	for k, seen := range wantKeys {
		if !seen {
			t.Fatalf("missing active condition %q", k)
		}
	}
	if marker1["condition_scope_complete"] != "tryfi:hh-1" {
		t.Fatalf("condition_scope_complete = %v, want tryfi:hh-1", marker1["condition_scope_complete"])
	}

	// Second poll: pet returns home, normal mode, healthy battery.
	petLat, mode, battery = "37.7749", "NORMAL", "90"
	var records2 []sdk.TelemetryRecord
	res2 := execute(cfg, doer, now.Add(2*time.Minute), func(_ string, recs []sdk.TelemetryRecord) error {
		records2 = append(records2, recs...)
		return nil
	})
	if res2.Status != sdk.StatusOK {
		t.Fatalf("run2 status = %v, want OK", res2.Status)
	}
	for _, rec := range records2 {
		if ev, ok := rec.Payload.(sdk.OCSFEvent); ok && ev.LogName == scopeMarkerLogName {
			keys, ok := ev.Unmapped["active_condition_keys"].([]string)
			if !ok || len(keys) != 0 {
				t.Fatalf("run2 active_condition_keys = %#v, want empty []string{}", ev.Unmapped["active_condition_keys"])
			}
			return
		}
	}
	t.Fatal("run2 missing condition_scope_complete marker")
}

func TestManifestMatchesSignalSchemaAndSingleLoginGrant(t *testing.T) {
	raw, err := os.ReadFile("plugin.yaml")
	if err != nil {
		t.Fatal(err)
	}
	var m struct {
		ID            string `yaml:"id"`
		Version       string `yaml:"version"`
		SignalSchemas []struct {
			ID                     string `yaml:"id"`
			Version                string `yaml:"version"`
			DisplayContract        string `yaml:"display_contract"`
			DisplayContractID      string `yaml:"display_contract_id"`
			DisplayContractVersion string `yaml:"display_contract_version"`
		} `yaml:"signal_schemas"`
		ProducerSchedules []struct {
			ActionID               string `yaml:"action_id"`
			CredentialRequirements map[string]struct {
				Grants []struct {
					Name  string `yaml:"name"`
					Allow struct {
						Methods []string `yaml:"methods"`
						Hosts   []string `yaml:"hosts"`
						Paths   []string `yaml:"paths"`
					} `yaml:"allow"`
				} `yaml:"grants"`
			} `yaml:"credential_requirements"`
		} `yaml:"producer_schedules"`
	}
	if err := yaml.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	ref := alertSignalSchemaRef()
	if m.ID != ref.ProducerID || m.Version != ref.ProducerVersion || len(m.SignalSchemas) != 1 {
		t.Fatalf("manifest id/version mismatch: %+v vs %+v", m, ref)
	}
	sig := m.SignalSchemas[0]
	if sig.ID != ref.SchemaID || sig.Version != ref.SchemaVersion || sig.DisplayContract != ref.DisplayContract ||
		sig.DisplayContractID != ref.DisplayContractID || sig.DisplayContractVersion != ref.DisplayContractVersion {
		t.Fatalf("signal schema mismatch: %+v vs %+v", sig, ref)
	}
	contractRaw, err := os.ReadFile(sig.DisplayContract)
	if err != nil {
		t.Fatal(err)
	}
	var contract map[string]any
	if err := json.Unmarshal(contractRaw, &contract); err != nil {
		t.Fatal(err)
	}
	if contract["id"] != ref.DisplayContractID || contract["schema_id"] != ref.SchemaID {
		t.Fatalf("display contract mismatch: %+v", contract)
	}

	loginURL, _ := url.Parse(tryfiAPIBase + "/auth/login")
	gqlURL, _ := url.Parse(tryfiAPIBase + "/graphql")
	loginMatches, gqlMatches := 0, 0
	for _, s := range m.ProducerSchedules {
		if s.ActionID != actionCollect {
			continue
		}
		for _, req := range s.CredentialRequirements {
			for _, g := range req.Grants {
				match := func(u *url.URL) bool {
					for _, h := range g.Allow.Hosts {
						if h == u.Hostname() {
							for _, p := range g.Allow.Paths {
								if p == u.Path {
									return true
								}
							}
						}
					}
					return false
				}
				if match(loginURL) {
					loginMatches++
				}
				if match(gqlURL) {
					gqlMatches++
				}
			}
		}
	}
	if loginMatches != 1 || gqlMatches != 0 {
		t.Fatalf("grant matches login=%d graphql=%d, want 1/0", loginMatches, gqlMatches)
	}
}
