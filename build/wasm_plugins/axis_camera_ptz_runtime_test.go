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
		"com/ptz.cgi?continuouspantiltmove=0,0&continuouszoommove=0",
	}
	if !slices.Equal(requests, want) {
		t.Fatalf("requests = %q, want %q", requests, want)
	}
}
