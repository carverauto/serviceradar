package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"net/url"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
	"gopkg.in/yaml.v3"
)

func assertRFC9562UUIDv7(t *testing.T, id string, wantTime time.Time) {
	t.Helper()
	if len(id) != 36 || id[8] != '-' || id[13] != '-' || id[18] != '-' || id[23] != '-' {
		t.Fatalf("id %q is not a canonical UUID", id)
	}
	rawHex := strings.ReplaceAll(id, "-", "")
	b, err := hex.DecodeString(rawHex)
	if err != nil || len(b) != 16 {
		t.Fatalf("id %q has invalid hex: %v", id, err)
	}
	if b[6]>>4 != 7 {
		t.Fatalf("id %q version = %d, want 7", id, b[6]>>4)
	}
	if b[8]>>6 != 2 {
		t.Fatalf("id %q variant bits = %b, want 10", id, b[8]>>6)
	}
	gotMS := uint64(b[0])<<40 | uint64(b[1])<<32 | uint64(b[2])<<24 | uint64(b[3])<<16 | uint64(b[4])<<8 | uint64(b[5])
	wantMS := uint64(wantTime.UTC().UnixMilli())
	if gotMS != wantMS {
		t.Fatalf("id %q timestamp_ms = %d, want %d", id, gotMS, wantMS)
	}
}

func TestParseConfigRejectsCredentialsInvalidZonesAndClampsBounds(t *testing.T) {
	for _, key := range []string{"password", "email", "cookie", "session_id"} {
		if _, err := parseConfig([]byte(`{"` + key + `":"` + rand.Text() + `"}`)); err == nil {
			t.Fatalf("expected error for forbidden config key %q", key)
		}
	}
	invalidZones := []string{
		`{"allowed_zones":[{}]}`,
		`{"allowed_zones":[{"id":"inc","center_lat":37.77,"center_lon":-122.41}]}`,
		`{"allowed_zones":[{"id":"both","center_lat":37.77,"center_lon":-122.41,"radius_m":50,"polygon":[[-122.42,37.77],[-122.41,37.77],[-122.41,37.78]]}]}`,
		`{"allowed_zones":[{"id":"bad-lat","center_lat":95,"center_lon":-122.41,"radius_m":50}]}`,
		`{"allowed_zones":[{"id":"bad-rad","center_lat":37.77,"center_lon":-122.41,"radius_m":0}]}`,
		`{"allowed_zones":[{"id":"short-poly","polygon":[[-122.42,37.77],[-122.41,37.77]]}]}`,
		`{"allowed_zones":[{"id":"bad-pt","polygon":[[-122.42,37.77],[-122.41],[-122.41,37.78]]}]}`,
		`{"allowed_zones":[{"id":"oob-pt","polygon":[[-200,37.77],[-122.41,37.77],[-122.41,37.78]]}]}`,
		`{"allowed_zones":"not-an-array"}`,
	}
	for _, raw := range invalidZones {
		if _, err := parseConfig([]byte(raw)); err == nil {
			t.Fatalf("expected parseConfig to reject invalid zone config: %s", raw)
		}
	}

	raw := `{
		"action_invocation": {
			"action_id": "tryfi.telemetry.collect",
			"input_values": {
				"timeout_ms": 999999,
				"low_battery_warn_pct": 15,
				"low_battery_crit_pct": 25,
				"allowed_zones": [
					{"id":"yard","name":"Yard","polygon":[[-122.42,37.77],[-122.41,37.77],[-122.41,37.78]]},
					{"id":"park","name":"Park","center_lat":37.77,"center_lon":-122.41,"radius_m":80}
				]
			}
		}
	}`
	cfg, err := parseConfig([]byte(raw))
	if err != nil {
		t.Fatalf("parseConfig: %v", err)
	}
	if cfg.TimeoutMS != 30000 || cfg.LowBatteryCritPct != 15 || len(cfg.AllowedZones) != 2 || len(cfg.AllowedZones[0].Polygon) != 3 || !cfg.AllowedZones[1].HasCircle {
		t.Fatalf("unexpected cfg: %+v", cfg)
	}
}

func TestExecuteEmitsMetricsScopedAlertsDeterministicIDsAndRecoveryClear(t *testing.T) {
	now := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)
	reportAt := time.Date(2026, 11, 1, 11, 50, 0, 0, time.UTC)
	petLat := "37.7800"
	mode := "LOST_DOG"
	battery := "8"
	doer := &fakeDoer{fn: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		if strings.HasSuffix(req.URL, "/auth/login") {
			return &sdk.HTTPResponse{Status: 200, Headers: map[string]string{"Set-Cookie": "fi_session=" + rand.Text()}}, nil
		}
		body := `{"data":{"currentUser":{"userHouseholds":[{"household":{"id":"hh-1","name":"Home","pets":[{"id":"pet-1","name":"Scout","device":{"id":"dev-1","info":{"batteryPercent":` + battery + `},"operationParams":{"mode":"` + mode + `"}},"ongoingActivity":{"__typename":"OngoingWalk","lastReportTimestamp":"2026-11-01T11:50:00Z","positions":[{"date":"2026-11-01T11:50:00Z","errorRadius":5,"position":{"latitude":` + petLat + `,"longitude":-122.4194}}]},"currentActivitySummary":{"totalSteps":1200,"totalDistance":800},"restFeed":{"restSummary":{"__typename":"RestSummaryData","sleepSecondsTotal":100,"napSecondsTotal":50}}}],"bases":[{"baseId":"b1","name":"Home","online":true,"infoLastUpdated":"2026-11-01T11:55:00Z","position":{"latitude":37.7749,"longitude":-122.4194}}]}}]}}}`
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
	wantKeys := map[string]string{"tryfi:pet-1:geofence": "", "tryfi:pet-1:lost_mode": "", "tryfi:pet-1:low_battery": ""}
	var marker1 map[string]any
	var marker1ID string
	var metricID1 string
	for _, rec := range records1 {
		if rec.PayloadKind == sdk.SignalSchemaPayloadKindServiceRadarMetrics {
			metricID1 = rec.EventID
			assertRFC9562UUIDv7(t, rec.EventID, now)
			continue
		}
		ev, ok := rec.Payload.(sdk.OCSFEvent)
		if !ok {
			continue
		}
		if rec.EventID != ev.ID {
			t.Fatalf("record EventID %q != OCSFEvent.ID %q", rec.EventID, ev.ID)
		}
		if ev.LogName == scopeMarkerLogName {
			assertRFC9562UUIDv7(t, ev.ID, now)
			marker1 = ev.Unmapped
			marker1ID = ev.ID
			continue
		}
		if k, ok := ev.Unmapped["condition_key"].(string); ok {
			assertRFC9562UUIDv7(t, ev.ID, reportAt)
			if _, tracked := wantKeys[k]; tracked {
				wantKeys[k] = ev.ID
			}
			if !ev.Time.Equal(reportAt) {
				t.Fatalf("alert event time = %v, want server lastReportTimestamp", ev.Time)
			}
		}
	}
	if metricID1 == "" || marker1ID == "" {
		t.Fatalf("missing metric or scope marker record (metricID=%q markerID=%q)", metricID1, marker1ID)
	}
	for k, id := range wantKeys {
		if id == "" {
			t.Fatalf("missing active condition %q", k)
		}
	}
	if marker1["condition_scope_complete"] != "tryfi:hh-1" {
		t.Fatalf("condition_scope_complete = %v, want tryfi:hh-1", marker1["condition_scope_complete"])
	}

	var records1Repeat []sdk.TelemetryRecord
	_ = execute(cfg, doer, now, func(_ string, recs []sdk.TelemetryRecord) error {
		records1Repeat = append(records1Repeat, recs...)
		return nil
	})
	for _, rec := range records1Repeat {
		if rec.PayloadKind == sdk.SignalSchemaPayloadKindServiceRadarMetrics && rec.EventID != metricID1 {
			t.Fatalf("metric record ID not deterministic: %q != %q", rec.EventID, metricID1)
		}
		if ev, ok := rec.Payload.(sdk.OCSFEvent); ok {
			if ev.LogName == scopeMarkerLogName && ev.ID != marker1ID {
				t.Fatalf("scope marker ID not deterministic: %q != %q", ev.ID, marker1ID)
			}
			if k, ok := ev.Unmapped["condition_key"].(string); ok && wantKeys[k] != ev.ID {
				t.Fatalf("alert ID for %q not deterministic: %q != %q", k, ev.ID, wantKeys[k])
			}
		}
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

func TestIncompleteObservationsOmitUnknownMetricsAndWithholdScopeComplete(t *testing.T) {
	now := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)
	cfg := config{ActionID: actionCollect, TimeoutMS: 5000, LowBatteryWarnPct: 20, LowBatteryCritPct: 10, HomeRadiusM: 100}

	t.Run("missing measurements emit no synthetic zeros and no false alerts or scope close", func(t *testing.T) {
		hh := householdSnapshot{
			ID: "hh-1",
			Pets: []petSnapshot{{
				ID:           "pet-1",
				Name:         "Scout",
				HasLocation:  false,
				LastReportAt: now,
			}},
			Bases: []baseSnapshot{{ID: "b1", Name: "Porch", Online: nil, HasPosition: false}},
		}
		metrics, events, breaches := buildHouseholdTelemetry(hh, cfg, now)
		if breaches != 0 {
			t.Fatalf("breaches = %d, want 0", breaches)
		}
		for _, m := range metrics {
			if m.Name != "tryfi.pet.location_age_seconds" {
				t.Fatalf("unexpected synthetic metric emitted for missing data: %s", m.Name)
			}
		}
		if len(events) != 0 {
			t.Fatalf("expected zero alert or scope-complete events for incomplete pet, got %d", len(events))
		}
	})

	t.Run("unavailable base position withholds zone gauges and scope close while preserving sibling metrics", func(t *testing.T) {
		bat := 75.0
		hh := householdSnapshot{
			ID: "hh-1",
			Pets: []petSnapshot{{
				ID:             "pet-1",
				Name:           "Scout",
				HasLocation:    true,
				Latitude:       37.7749,
				Longitude:      -122.4194,
				BatteryPercent: &bat,
				OperationMode:  "NORMAL",
			}},
			Bases: []baseSnapshot{{ID: "b1", Name: "Porch", HasPosition: false}},
		}
		metrics, events, _ := buildHouseholdTelemetry(hh, cfg, now)
		names := map[string]bool{}
		for _, m := range metrics {
			names[m.Name] = true
		}
		if names["tryfi.pet.in_allowed_zone"] || names["tryfi.pet.distance_outside_zone_m"] {
			t.Fatalf("unevaluated zone gauges must be omitted: %v", names)
		}
		if !names["tryfi.pet.battery_percent"] || !names["tryfi.pet.latitude"] {
			t.Fatalf("valid sibling metrics must be preserved: %v", names)
		}
		if len(events) != 0 {
			t.Fatalf("scope completion marker must be withheld when geofence is unevaluated, got %d events", len(events))
		}
	})

	t.Run("incomplete household preserves sibling telemetry and withholds scope close", func(t *testing.T) {
		bat := 80.0
		hh := householdSnapshot{
			ID:         "hh-1",
			Incomplete: true,
			Pets: []petSnapshot{{
				ID:             "pet-1",
				Name:           "Scout",
				HasLocation:    true,
				Latitude:       37.7749,
				Longitude:      -122.4194,
				BatteryPercent: &bat,
				OperationMode:  "NORMAL",
			}},
			Bases: []baseSnapshot{{ID: "b1", Name: "Porch", HasPosition: true, Latitude: 37.7749, Longitude: -122.4194}},
		}
		metrics, events, _ := buildHouseholdTelemetry(hh, cfg, now)
		if len(metrics) == 0 {
			t.Fatal("expected valid sibling metrics for pet-1")
		}
		for _, rec := range events {
			if ev, ok := rec.Payload.(sdk.OCSFEvent); ok && ev.LogName == scopeMarkerLogName {
				t.Fatal("scope completion marker must be withheld when household is incomplete")
			}
		}
	})
}

func TestManifestMatchesSignalSchemaAndGrants(t *testing.T) {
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
			ActionID               string         `yaml:"action_id"`
			SettingsSchema         map[string]any `yaml:"settings_schema"`
			CredentialRequirements map[string]struct {
				Grants []struct {
					Name  string `yaml:"name"`
					Allow struct {
						Methods []string `yaml:"methods"`
						Hosts   []string `yaml:"hosts"`
						Ports   []int    `yaml:"ports"`
						Paths   []string `yaml:"paths"`
					} `yaml:"allow"`
					Inject map[string]string `yaml:"inject"`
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

	type testReq struct {
		method string
		rawURL string
	}
	matchGrants := func(req testReq) (matched int, injecting int) {
		u, _ := url.Parse(req.rawURL)
		port := 443
		if p := u.Port(); p != "" {
			port, _ = strconv.Atoi(p)
		}
		for _, s := range m.ProducerSchedules {
			if s.ActionID != actionCollect {
				continue
			}
			for _, cr := range s.CredentialRequirements {
				for _, g := range cr.Grants {
					methodOK, hostOK, portOK, pathOK := false, false, false, false
					for _, mm := range g.Allow.Methods {
						if strings.EqualFold(mm, req.method) {
							methodOK = true
						}
					}
					for _, h := range g.Allow.Hosts {
						if h == u.Hostname() {
							hostOK = true
						}
					}
					for _, p := range g.Allow.Ports {
						if p == port {
							portOK = true
						}
					}
					for _, p := range g.Allow.Paths {
						if p == u.Path {
							pathOK = true
						}
					}
					if methodOK && hostOK && portOK && pathOK {
						matched++
						if len(g.Inject) > 0 {
							injecting++
						}
					}
				}
			}
		}
		return matched, injecting
	}

	loginMatched, loginInjecting := matchGrants(testReq{"POST", tryfiAPIBase + "/auth/login"})
	gqlMatched, gqlInjecting := matchGrants(testReq{"POST", tryfiAPIBase + "/graphql"})
	otherMatched, _ := matchGrants(testReq{"GET", tryfiAPIBase + "/graphql"})
	wrongHostMatched, _ := matchGrants(testReq{"POST", "https://example.invalid/auth/login"})

	if loginMatched != 1 || loginInjecting != 1 {
		t.Fatalf("login grant matches=%d injecting=%d, want 1/1", loginMatched, loginInjecting)
	}
	if gqlMatched != 1 || gqlInjecting != 0 {
		t.Fatalf("graphql grant matches=%d injecting=%d, want 1/0", gqlMatched, gqlInjecting)
	}
	if otherMatched != 0 || wrongHostMatched != 0 {
		t.Fatalf("unexpected non-allowed matches: getGraphql=%d wrongHost=%d", otherMatched, wrongHostMatched)
	}
}
