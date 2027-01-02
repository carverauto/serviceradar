package main

import (
	"crypto/rand"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

func TestTryFiRunsUnderWasmWithoutStart(t *testing.T) {
	sessionSecret := rand.Text()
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
						"bases": [{"id": "base-1", "name": "Porch", "online": true, "position": {"latitude": 37.7749, "longitude": -122.4194}}]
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
			if strings.HasSuffix(req.URL, "/auth/login") {
				return wasmHTTPEnvelopeResponse{
					Status:  http.StatusOK,
					Headers: map[string]string{"Set-Cookie": "fi_session=" + sessionSecret + "; Path=/; Secure"},
					Body:    []byte(`{"userId":"user-1"}`),
				}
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
	if len(host.telemetry) == 0 {
		t.Fatal("expected emitted telemetry batch")
	}
	rawTelemetry := string(host.telemetry[0])
	if !strings.Contains(rawTelemetry, "geofence_breach") || !strings.Contains(rawTelemetry, "condition_scope_complete") {
		t.Fatalf("telemetry missing geofence_breach or condition_scope_complete: %s", rawTelemetry)
	}
	if strings.Contains(rawTelemetry, sessionSecret) {
		t.Fatal("telemetry leaked session cookie")
	}
}
