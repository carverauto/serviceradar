package main

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"

	"github.com/bazelbuild/rules_go/go/runfiles"
	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
	"google.golang.org/protobuf/proto"
	"gopkg.in/yaml.v3"
)

type manifestGrant struct {
	Name  string `yaml:"name"`
	Allow struct {
		Methods []string `yaml:"methods"`
		Hosts   []string `yaml:"hosts"`
		Ports   []int    `yaml:"ports"`
		Paths   []string `yaml:"paths"`
	} `yaml:"allow"`
	Inject map[string]string `yaml:"inject"`
}

func loadTryFiScheduleGrants(t *testing.T) []manifestGrant {
	t.Helper()
	path, err := runfiles.Rlocation(filepath.Join(os.Getenv("TEST_WORKSPACE"), "go/cmd/wasm-plugins/tryfi/plugin.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var m struct {
		ProducerSchedules []struct {
			ActionID               string `yaml:"action_id"`
			CredentialRequirements map[string]struct {
				Grants []manifestGrant `yaml:"grants"`
			} `yaml:"credential_requirements"`
		} `yaml:"producer_schedules"`
	}
	if err := yaml.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	var grants []manifestGrant
	for _, s := range m.ProducerSchedules {
		if s.ActionID != "tryfi.telemetry.collect" {
			continue
		}
		for _, cr := range s.CredentialRequirements {
			grants = append(grants, cr.Grants...)
		}
	}
	return grants
}

func matchManifestGrant(grants []manifestGrant, method, rawURL string) *manifestGrant {
	u, err := url.Parse(rawURL)
	if err != nil {
		return nil
	}
	port := 443
	if p := u.Port(); p != "" {
		port, _ = strconv.Atoi(p)
	}
	for i := range grants {
		g := &grants[i]
		methodOK, hostOK, portOK, pathOK := false, false, false, false
		for _, mm := range g.Allow.Methods {
			if strings.EqualFold(mm, method) {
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
			return g
		}
	}
	return nil
}

func isRFC9562UUIDv7(id string) bool {
	if len(id) != 36 || id[8] != '-' || id[13] != '-' || id[18] != '-' || id[23] != '-' {
		return false
	}
	b, err := hex.DecodeString(strings.ReplaceAll(id, "-", ""))
	return err == nil && len(b) == 16 && b[6]>>4 == 7 && b[8]>>6 == 2
}

func TestTryFiRunsUnderWasmWithoutStart(t *testing.T) {
	sessionSecret := rand.Text()
	grants := loadTryFiScheduleGrants(t)
	if len(grants) == 0 {
		t.Fatal("expected TryFi manifest grants")
	}

	cfg := `{
		"action_invocation": {
			"action_id": "tryfi.telemetry.collect",
			"input_values": {
				"timeout_ms": 10000,
				"low_battery_warn_pct": 20,
				"low_battery_crit_pct": 10,
				"allowed_zones": [
					{
						"id": "home-yard",
						"name": "Home Yard",
						"center_lat": 37.7749,
						"center_lon": -122.4194,
						"radius_m": 50
					}
				]
			}
		}
	}`
	gqlBody := []byte(`{
		"data": {
			"currentUser": {
				"userHouseholds": [{
					"household": {
						"id": "hh-wasm-1",
						"name": "Example Home",
						"pets": [{
							"id": "pet-wasm-1",
							"name": "Scout",
							"device": {
								"id": "dev-1",
								"info": {"batteryPercent": 15, "isCharging": false, "temperature": 2000},
								"lastConnectionState": {"__typename": "ConnectedToCellular", "signalStrengthPercent": 60},
								"operationParams": {"mode": "NORMAL", "ledEnabled": false}
							},
							"ongoingActivity": {
								"__typename": "OngoingWalk",
								"lastReportTimestamp": "2026-11-01T11:55:00Z",
								"positions": [{"date": "2026-11-01T11:55:00Z", "errorRadius": 5, "position": {"latitude": 37.7800, "longitude": -122.4194}}]
							},
							"currentActivitySummary": {"totalSteps": 2500, "totalDistance": 1400},
							"restFeed": {"restSummary": {"__typename": "RestSummaryData", "sleepSecondsTotal": 14400, "napSecondsTotal": 1800}}
						}],
						"bases": [{"baseId": "base-1", "name": "Porch", "online": true, "position": {"latitude": 37.7749, "longitude": -122.4194}}]
					}
				}]
			}
		}
	}`)

	calls := 0
	var gotCookie string
	host := &wasmHost{
		config: []byte(cfg),
		httpEnvelope: func(t *testing.T, req wasmHTTPRequest) wasmHTTPEnvelopeResponse {
			t.Helper()
			calls++
			grant := matchManifestGrant(grants, req.Method, req.URL)
			if grant == nil {
				t.Fatalf("HTTP %s %s denied by manifest credential broker grants", req.Method, req.URL)
			}
			if strings.HasSuffix(req.URL, "/auth/login") {
				if grant.Inject["type"] != "form_urlencoded" || grant.Inject["path"] != "/auth/login" {
					t.Fatalf("login grant missing form_urlencoded injection: %+v", grant.Inject)
				}
				return wasmHTTPEnvelopeResponse{
					Status:  http.StatusOK,
					Headers: map[string]string{"Set-Cookie": "fi_session=" + sessionSecret + "; Path=/; Secure"},
					Body:    []byte(`{"userId":"user-1"}`),
				}
			}
			if len(grant.Inject) != 0 {
				t.Fatalf("graphql grant must not inject credentials: %+v", grant.Inject)
			}
			var gqlReq struct {
				Query string `json:"query"`
			}
			if err := json.Unmarshal([]byte(req.Body), &gqlReq); err != nil {
				t.Fatalf("unmarshal graphql request: %v", err)
			}
			if strings.Contains(gqlReq.Query, "info {") || !strings.Contains(gqlReq.Query, "baseId") {
				t.Fatalf("graphql query violates scalar info / baseId contract: %s", gqlReq.Query)
			}
			gotCookie = req.Headers["Cookie"]
			return wasmHTTPEnvelopeResponse{Status: http.StatusOK, Body: gqlBody}
		},
	}

	host.run(t, loadBuiltWasm(t, "tryfi.wasm"), "run_check")

	if calls != 2 {
		t.Fatalf("http calls = %d, want 2 (login + graphql)", calls)
	}
	if gotCookie != "fi_session="+sessionSecret {
		t.Fatalf("graphql request did not carry expected session cookie")
	}
	final := host.results[len(host.results)-1]
	rawResult, _ := json.Marshal(final)
	if strings.Contains(string(rawResult), sessionSecret) {
		t.Fatal("result leaked session cookie")
	}
	if final["status"] != "WARNING" {
		t.Fatalf("result status = %v, summary = %v", final["status"], final["summary"])
	}
	if len(host.telemetry) != 1 {
		t.Fatalf("telemetry batches = %d, want 1", len(host.telemetry))
	}
	if strings.Contains(string(host.telemetry[0]), sessionSecret) {
		t.Fatal("telemetry leaked session cookie")
	}

	var batch struct {
		Source struct {
			SourceType     string `json:"source_type"`
			SourceInstance string `json:"source_instance"`
		} `json:"source"`
		Records []struct {
			EventID     string          `json:"event_id"`
			PayloadKind string          `json:"payload_kind"`
			Payload     json.RawMessage `json:"payload"`
		} `json:"records"`
	}
	if err := json.Unmarshal(host.telemetry[0], &batch); err != nil {
		t.Fatalf("unmarshal telemetry batch: %v", err)
	}
	if batch.Source.SourceType != "tryfi" || batch.Source.SourceInstance != "hh-wasm-1" {
		t.Fatalf("unexpected source: %+v", batch.Source)
	}

	metricsSeen := map[string]float64{}
	alertsSeen := map[string]map[string]any{}
	var scopeMarker map[string]any
	for _, rec := range batch.Records {
		if !isRFC9562UUIDv7(rec.EventID) {
			t.Fatalf("record event_id %q is not RFC 9562 UUIDv7", rec.EventID)
		}
		switch rec.PayloadKind {
		case "serviceradar_metrics":
			var b64 string
			if err := json.Unmarshal(rec.Payload, &b64); err != nil {
				t.Fatalf("unmarshal metrics payload string: %v", err)
			}
			rawProto, err := base64.StdEncoding.DecodeString(b64)
			if err != nil {
				t.Fatalf("decode metrics base64: %v", err)
			}
			var mb metricpb.MetricBatch
			if err := proto.Unmarshal(rawProto, &mb); err != nil {
				t.Fatalf("unmarshal MetricBatch proto: %v", err)
			}
			for _, m := range mb.GetMetrics() {
				if len(m.GetPoints()) > 0 {
					metricsSeen[m.GetName()] = m.GetPoints()[0].GetValue()
				}
			}
		case "ocsf_event":
			var ev struct {
				ID       string         `json:"id"`
				ClassUID int            `json:"class_uid"`
				TypeUID  int            `json:"type_uid"`
				LogName  string         `json:"log_name"`
				Unmapped map[string]any `json:"unmapped"`
			}
			if err := json.Unmarshal(rec.Payload, &ev); err != nil {
				t.Fatalf("unmarshal ocsf event: %v", err)
			}
			if ev.ID != rec.EventID || !isRFC9562UUIDv7(ev.ID) {
				t.Fatalf("ocsf event id %q != record event_id %q", ev.ID, rec.EventID)
			}
			if ev.ClassUID != 1008 || ev.TypeUID != 100801 {
				t.Fatalf("unexpected OCSF class/type: %d/%d", ev.ClassUID, ev.TypeUID)
			}
			if ev.LogName == "tryfi.condition_scope" {
				scopeMarker = ev.Unmapped
				continue
			}
			if ev.LogName != "tryfi.alert" {
				t.Fatalf("unexpected OCSF log_name %q", ev.LogName)
			}
			key, _ := ev.Unmapped["condition_key"].(string)
			alertsSeen[key] = ev.Unmapped
		}
	}

	if v, ok := metricsSeen["tryfi.pet.in_allowed_zone"]; !ok || v != 0 {
		t.Fatalf("tryfi.pet.in_allowed_zone = %v (ok=%v), want 0", v, ok)
	}
	if v, ok := metricsSeen["tryfi.pet.distance_outside_zone_m"]; !ok || v <= 0 {
		t.Fatalf("tryfi.pet.distance_outside_zone_m = %v (ok=%v), want > 0", v, ok)
	}
	if v, ok := metricsSeen["tryfi.pet.battery_percent"]; !ok || v != 15 {
		t.Fatalf("tryfi.pet.battery_percent = %v (ok=%v), want 15", v, ok)
	}
	if v, ok := metricsSeen["tryfi.base.online"]; !ok || v != 1 {
		t.Fatalf("tryfi.base.online = %v (ok=%v), want 1", v, ok)
	}

	geofenceAlert := alertsSeen["tryfi:pet-wasm-1:geofence"]
	if geofenceAlert == nil || geofenceAlert["alert"] != "geofence_breach" || geofenceAlert["level"] != "critical" || geofenceAlert["condition_scope"] != "tryfi:hh-wasm-1" {
		t.Fatalf("unexpected geofence alert: %+v", geofenceAlert)
	}
	batteryAlert := alertsSeen["tryfi:pet-wasm-1:low_battery"]
	if batteryAlert == nil || batteryAlert["alert"] != "low_battery" || batteryAlert["level"] != "warning" || batteryAlert["condition_scope"] != "tryfi:hh-wasm-1" {
		t.Fatalf("unexpected low_battery alert: %+v", batteryAlert)
	}
	if scopeMarker == nil || scopeMarker["condition_scope_complete"] != "tryfi:hh-wasm-1" {
		t.Fatalf("unexpected scope marker: %+v", scopeMarker)
	}
	rawKeys, ok := scopeMarker["active_condition_keys"].([]any)
	if !ok {
		t.Fatalf("active_condition_keys must be a non-null JSON array, got %#v", scopeMarker["active_condition_keys"])
	}
	gotKeys := make([]string, len(rawKeys))
	for i, item := range rawKeys {
		gotKeys[i], _ = item.(string)
	}
	wantKeys := []string{"tryfi:pet-wasm-1:geofence", "tryfi:pet-wasm-1:low_battery"}
	if !reflect.DeepEqual(gotKeys, wantKeys) {
		t.Fatalf("active_condition_keys = %v, want %v", gotKeys, wantKeys)
	}
}
