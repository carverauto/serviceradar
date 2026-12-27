package main

import (
	"encoding/json"
	"net/http"
	"slices"
	"strings"
	"testing"
)

// The agent calls control_camera_ptz in the built module, where TinyGo decodes
// the request, the locator and the assignment config by reflection.
func TestAXISCameraPTZUnderWasm(t *testing.T) {
	const origin = "https://192.0.2.20/axis-cgi/"
	var requests []string
	run := func(request map[string]any) map[string]any {
		t.Helper()
		request["schema"] = "serviceradar.camera_ptz_request.v1"
		request["vendor_camera_id"] = "192.0.2.20"
		config, err := json.Marshal(map[string]any{
			"host": "192.0.2.20", "scheme": "https", "username": "invented-user", "password": "invented-pass",
			"_serviceradar_camera_ptz_request": request,
		})
		if err != nil {
			t.Fatal(err)
		}
		host := &wasmHost{config: config, httpEnvelope: func(_ *testing.T, req wasmHTTPRequest) wasmHTTPEnvelopeResponse {
			path := strings.TrimPrefix(req.URL, origin)
			requests = append(requests, path)
			switch {
			case strings.HasPrefix(path, "param.cgi"):
				return wasmHTTPEnvelopeResponse{Status: http.StatusOK, Body: []byte(
					"root.Properties.PTZ.PTZ=yes\nroot.Properties.PTZ.DigitalPTZ=no\n" +
						"root.PTZ.Support.S1.ContinuousPan=true\nroot.PTZ.Support.S1.ContinuousTilt=true\n" +
						"root.PTZ.Support.S1.ContinuousZoom=true\nroot.PTZ.Support.S1.ServerPreset=true\n")}
			case path == "com/ptz.cgi?query=presetposall":
				return wasmHTTPEnvelopeResponse{Status: http.StatusOK, Body: []byte("presetposno1=Loading dock\n")}
			default:
				return wasmHTTPEnvelopeResponse{Status: http.StatusNoContent}
			}
		}}
		host.run(t, loadBuiltWasm(t, "axis_camera.wasm"), "control_camera_ptz")
		if len(host.results) != 1 || host.results[0]["schema"] != "serviceradar.camera_ptz.v1" ||
			host.results[0]["failure_class"] != nil {
			t.Fatalf("results = %v", host.results)
		}
		return host.results[0]
	}

	opened := run(map[string]any{"action": "open"})
	presets, _ := opened["presets"].([]any)
	if len(presets) != 1 || presets[0].(map[string]any)["id"] != "Loading dock" {
		t.Fatalf("presets = %v", opened["presets"])
	}

	requests = nil
	run(map[string]any{"action": "move", "pan": -40, "tilt": 20, "locator": opened["locator"]})
	run(map[string]any{"action": "stop", "locator": opened["locator"]})
	want := []string{
		"com/ptz.cgi?continuouspantiltmove=-40,20&continuouszoommove=0",
		"com/ptz.cgi?move=stop&continuouszoommove=0",
	}
	if !slices.Equal(requests, want) {
		t.Fatalf("requests = %q, want %q", requests, want)
	}
}

// The IPv6 address spells the other camera's MAC when punctuation is removed.
// Exercise the production Wasm URL handling with a credentialed stream.
func TestAXISIPv6StreamUnderWasm(t *testing.T) {
	host := &wasmHost{
		config: []byte(`{
			"schema":"serviceradar.plugin_inputs.v1",
			"template":{"scheme":"https","username":"example","password":"test@only"},
			"inputs":[{"entity":"devices","items":[
				{"uid":"sr:a","ip":"192.0.2.47","mac":"20:01:DB:8A:BC:D1"},
				{"uid":"sr:b","ip":"2001:db8:abcd::1"}
			]}],
			"_serviceradar_camera_source_resolution_request":{
				"schema":"serviceradar.camera_source_resolution_request.v1",
				"vendor_camera_id":"2001:db8:abcd::1","vendor_profile_id":"default"
			}
		}`),
		httpEnvelope: func(t *testing.T, req wasmHTTPRequest) wasmHTTPEnvelopeResponse {
			if req.URL != "https://[2001:db8:abcd::1]/axis-cgi/streamprofile.cgi" {
				t.Fatalf("unexpected stream profile endpoint %q", req.URL)
			}
			return wasmHTTPEnvelopeResponse{
				Status: http.StatusOK,
				Body:   []byte(`{"apiVersion":"1.0","method":"list","data":{"streamProfile":[],"maxProfiles":26}}`),
			}
		},
	}
	host.run(t, loadBuiltWasm(t, "axis_camera.wasm"), "run_check")
	const want = "rtsp://example:test%40only@[2001:db8:abcd::1]/axis-media/media.amp?videocodec=h264"
	if host.httpCalls != 1 || len(host.results) != 1 || host.results[0]["url"] != want {
		t.Fatalf("calls=%d results=%v, want one request and %q", host.httpCalls, host.results, want)
	}
}
