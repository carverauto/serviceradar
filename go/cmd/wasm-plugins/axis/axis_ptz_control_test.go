package main

import (
	"context"
	"encoding/json"
	"net/http"
	"reflect"
	"strings"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const (
	axisPTZPresetReply = "Preset Positions for camera 1\npresetposno1=Home\npresetposno4=Loading dock\n" +
		"Preset Positions for camera 2\npresetposno1=Other channel\n"

	wantAxisPTZProbe   = "GET " + axisParamPTZPath
	wantAxisPTZPresets = "GET /axis-cgi/com/ptz.cgi?query=presetposall"
	wantAxisPTZStop    = "GET /axis-cgi/com/ptz.cgi?move=stop&continuouszoommove=0"
	wantAxisPTZLeft    = "GET /axis-cgi/com/ptz.cgi?continuouspantiltmove=-40,0&continuouszoommove=0"
	wantAxisPTZDock    = "GET /axis-cgi/com/ptz.cgi?gotoserverpresetname=Loading+dock"
	wantAxisPTZHome    = "GET /axis-cgi/com/ptz.cgi?move=home"
)

// runAxisPTZRequest calls the plugin's PTZ entrypoint the way the agent does.
func runAxisPTZRequest(t *testing.T, config, request map[string]any, handle sdk.LocalHTTPHandler) cameraPTZDocument {
	t.Helper()

	request["schema"] = "serviceradar.camera_ptz_request.v1"
	config["_serviceradar_camera_ptz_request"] = request
	raw, err := json.Marshal(config)
	if err != nil {
		t.Fatal(err)
	}
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: raw, HTTPHandler: handle}, func() error {
		control_camera_ptz()
		return nil
	})
	if err != nil {
		t.Fatalf("local host run: %v", err)
	}
	var document cameraPTZDocument
	if err := json.Unmarshal(capture.ResultJSON, &document); err != nil {
		t.Fatalf("result is not a PTZ document: %v", err)
	}
	if document.Schema != "serviceradar.camera_ptz.v1" {
		t.Fatalf("schema = %q", document.Schema)
	}
	if strings.Contains(string(capture.ResultJSON), "invented-p") || len(capture.TelemetryJSON) != 0 {
		t.Fatal("a PTZ run returned a credential or emitted telemetry")
	}
	return document
}

func TestAxisPTZOpenDescribesTheCamera(t *testing.T) {
	fleet := func() map[string]any {
		return multiCameraEnvelope([]map[string]any{
			{"uid": "sr:cam-21", "ip": "192.0.2.21", "mac": "02:00:5E:10:00:21"},
			{"uid": "sr:cam-22", "ip": "192.0.2.22", "mac": "02:00:5E:10:00:22"},
		}, false)
	}
	camera22 := fakeAxisRoute{status: http.StatusOK, body: "SerialNumber=INVENTED0022\nMACAddress=02:00:5E:10:00:22\n"}
	full := fakeAxisRoute{status: http.StatusOK, body: axisMechanicalPTZ + axisPTZSupport("true", "true", "true", "true")}
	presets := fakeAxisRoute{status: http.StatusOK, body: axisPTZPresetReply}

	cases := []struct {
		name         string
		config       map[string]any
		cameraID     string
		routes       map[string]fakeAxisRoute
		wantClass    string
		wantPTZ      *CameraPTZ
		wantPresets  []cameraPTZPreset
		wantRequests []string
	}{
		{
			name:         "a fleet camera reports its abilities and the presets of its first channel",
			config:       fleet(),
			cameraID:     "02005E100022",
			routes:       map[string]fakeAxisRoute{wantAxisDeviceInfoGet: camera22, wantAxisPTZProbe: full, wantAxisPTZPresets: presets},
			wantPTZ:      &CameraPTZ{PanTilt: true, Zoom: true, Presets: true},
			wantPresets:  []cameraPTZPreset{{ID: "Home", Name: "Home"}, {ID: "Loading dock", Name: "Loading dock"}},
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet, wantAxisPTZProbe, wantAxisPTZPresets},
		},
		{
			name: "a camera without presets is not asked for them",
			routes: map[string]fakeAxisRoute{wantAxisPTZProbe: {
				status: http.StatusOK, body: axisMechanicalPTZ + axisPTZSupport("false", "false", "true", "false"),
			}},
			wantPTZ:      &CameraPTZ{Zoom: true},
			wantRequests: []string{wantAxisPTZProbe},
		},
		{
			name: "a first channel without presets does not borrow those of the second",
			routes: map[string]fakeAxisRoute{wantAxisPTZProbe: full, wantAxisPTZPresets: {
				status: http.StatusOK,
				body:   "Preset Positions for camera 1\r\n Preset Positions for camera 2\r\npresetposno1=Back door\r\n",
			}},
			wantPTZ:      &CameraPTZ{PanTilt: true, Zoom: true, Presets: true},
			wantRequests: []string{wantAxisPTZProbe, wantAxisPTZPresets},
		},
		{
			name:         "digital-only PTZ",
			routes:       map[string]fakeAxisRoute{wantAxisPTZProbe: {status: http.StatusOK, body: axisDigitalPTZ}},
			wantClass:    "ptz_unsupported",
			wantRequests: []string{wantAxisPTZProbe},
		},
		{
			name:         "refused credentials",
			routes:       map[string]fakeAxisRoute{wantAxisPTZProbe: {status: http.StatusForbidden}},
			wantClass:    "authentication",
			wantRequests: []string{wantAxisPTZProbe},
		},
		{
			name: "an account that may view but not move",
			routes: map[string]fakeAxisRoute{
				wantAxisPTZProbe: full, wantAxisPTZPresets: {status: http.StatusForbidden},
			},
			wantClass:    "ptz_not_permitted",
			wantRequests: []string{wantAxisPTZProbe, wantAxisPTZPresets},
		},
		{
			name:     "a camera installed in place of the requested one",
			config:   fleet(),
			cameraID: "02005E100022",
			routes: map[string]fakeAxisRoute{
				wantAxisDeviceInfoGet: {status: http.StatusOK, body: "SerialNumber=INVENTED0099\nMACAddress=02:00:5E:10:00:99\n"},
				wantAxisPTZProbe:      full,
			},
			wantClass:    "assignment_not_found",
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			camera := newFakeAxisCamera(tc.routes)
			config, cameraID := tc.config, tc.cameraID
			if config == nil {
				config, cameraID = axisConfig(true), fakeAxisHost
			}
			got := runAxisPTZRequest(t, config, map[string]any{"action": "open", "vendor_camera_id": cameraID}, camera.handle)

			if got.FailureClass != tc.wantClass || !reflect.DeepEqual(got.Capabilities, tc.wantPTZ) ||
				!reflect.DeepEqual(got.Presets, tc.wantPresets) {
				t.Fatalf("document = %+v, capabilities %+v", got, got.Capabilities)
			}
			if (got.Locator != "") != (tc.wantClass == "") {
				t.Fatalf("locator = %q with class %q", got.Locator, tc.wantClass)
			}
			if !reflect.DeepEqual(camera.requests, tc.wantRequests) {
				t.Fatalf("requests = %q, want %q", camera.requests, tc.wantRequests)
			}
		})
	}
}

func TestAxisPTZCommands(t *testing.T) {
	const (
		fullLocator        = `{"host":"192.0.2.20","ptz":{"pan_tilt":true,"zoom":true,"presets":true}}`
		zoomOnlyLocator    = `{"host":"192.0.2.20","ptz":{"zoom":true}}`
		presetsOnlyLocator = `{"host":"192.0.2.20","ptz":{"presets":true}}`
		wantStopTravel     = "GET /axis-cgi/com/ptz.cgi?move=stop"
		wantStopZoom       = "GET /axis-cgi/com/ptz.cgi?continuouszoommove=0"
	)
	accepted := fakeAxisRoute{status: http.StatusNoContent}
	refused := func(text string) fakeAxisRoute { return fakeAxisRoute{status: http.StatusOK, body: "Error: " + text} }

	cases := []struct {
		name         string
		locator      string
		request      map[string]any
		routes       map[string]fakeAxisRoute
		wantClass    string
		wantRequests []string
	}{
		{
			name:         "move",
			request:      map[string]any{"action": "move", "pan": -40},
			routes:       map[string]fakeAxisRoute{wantAxisPTZLeft: accepted},
			wantRequests: []string{wantAxisPTZLeft},
		},
		{
			name:         "stop ends pan, tilt and zoom",
			request:      map[string]any{"action": "stop"},
			routes:       map[string]fakeAxisRoute{wantAxisPTZStop: accepted},
			wantRequests: []string{wantAxisPTZStop},
		},
		{
			// It may refuse move=stop, and with it the zoom stop beside it.
			name:         "stop on a zoom-only camera names zoom alone",
			locator:      zoomOnlyLocator,
			request:      map[string]any{"action": "stop"},
			routes:       map[string]fakeAxisRoute{wantStopZoom: accepted},
			wantRequests: []string{wantStopZoom},
		},
		{
			name:         "stop interrupts the preset travel of a presets-only camera",
			locator:      presetsOnlyLocator,
			request:      map[string]any{"action": "stop"},
			routes:       map[string]fakeAxisRoute{wantStopTravel: accepted},
			wantRequests: []string{wantStopTravel},
		},
		{
			name:         "a presets-only camera that refuses stop",
			locator:      presetsOnlyLocator,
			request:      map[string]any{"action": "stop"},
			routes:       map[string]fakeAxisRoute{wantStopTravel: refused("invented text")},
			wantClass:    "ptz_unsupported",
			wantRequests: []string{wantStopTravel},
		},
		{
			name:      "a preset on a camera without presets",
			locator:   zoomOnlyLocator,
			request:   map[string]any{"action": "preset", "preset_id": "Loading dock"},
			wantClass: "ptz_unsupported",
		},
		{
			name:      "a blank preset",
			request:   map[string]any{"action": "preset", "preset_id": " "},
			wantClass: "ptz_unsupported",
		},
		{
			name:         "a zoom-only camera is not told to pan, and speeds stay in range",
			locator:      zoomOnlyLocator,
			request:      map[string]any{"action": "move", "pan": 10, "zoom": 400},
			routes:       map[string]fakeAxisRoute{"GET /axis-cgi/com/ptz.cgi?continuouszoommove=100": accepted},
			wantRequests: []string{"GET /axis-cgi/com/ptz.cgi?continuouszoommove=100"},
		},
		{
			name:         "home",
			request:      map[string]any{"action": "preset", "preset_id": "home"},
			routes:       map[string]fakeAxisRoute{wantAxisPTZHome: accepted},
			wantRequests: []string{wantAxisPTZHome},
		},
		{
			name:         "named preset",
			request:      map[string]any{"action": "preset", "preset_id": "Loading dock"},
			routes:       map[string]fakeAxisRoute{wantAxisPTZDock: accepted},
			wantRequests: []string{wantAxisPTZDock},
		},
		{
			name:         "a preset deleted on the camera",
			request:      map[string]any{"action": "preset", "preset_id": "Loading dock"},
			routes:       map[string]fakeAxisRoute{wantAxisPTZDock: refused("invented text")},
			wantClass:    "preset_not_found",
			wantRequests: []string{wantAxisPTZDock},
		},
		{
			name:         "control queue enabled",
			request:      map[string]any{"action": "move", "pan": -40},
			routes:       map[string]fakeAxisRoute{wantAxisPTZLeft: refused("invented control queue text")},
			wantClass:    "camera_control_queue_enabled",
			wantRequests: []string{wantAxisPTZLeft},
		},
		{
			// The agent retries every class but ptz_unsupported.
			name:         "refused stop on a camera that may be moving",
			request:      map[string]any{"action": "stop"},
			routes:       map[string]fakeAxisRoute{wantAxisPTZStop: refused("invented text")},
			wantClass:    "invalid_response",
			wantRequests: []string{wantAxisPTZStop},
		},
		{
			name:         "account without PTZ rights",
			request:      map[string]any{"action": "move", "pan": -40},
			routes:       map[string]fakeAxisRoute{wantAxisPTZLeft: {status: http.StatusForbidden}},
			wantClass:    "ptz_not_permitted",
			wantRequests: []string{wantAxisPTZLeft},
		},
		{
			name:         "a page instead of an acknowledgement",
			request:      map[string]any{"action": "stop"},
			routes:       map[string]fakeAxisRoute{wantAxisPTZStop: {status: http.StatusOK, body: "<html></html>"}},
			wantClass:    "invalid_response",
			wantRequests: []string{wantAxisPTZStop},
		},
		{
			name:         "no answer",
			request:      map[string]any{"action": "stop"},
			routes:       map[string]fakeAxisRoute{wantAxisPTZStop: {err: context.DeadlineExceeded}},
			wantClass:    "timeout",
			wantRequests: []string{wantAxisPTZStop},
		},
		{
			name:    "a stop without a locator finds the camera first",
			locator: "none",
			request: map[string]any{"action": "stop"},
			routes: map[string]fakeAxisRoute{
				wantAxisPTZProbe: {status: http.StatusOK, body: axisMechanicalPTZ + axisPTZSupport("true", "true", "true", "false")},
				wantAxisPTZStop:  accepted,
			},
			wantRequests: []string{wantAxisPTZProbe, wantAxisPTZStop},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			camera := newFakeAxisCamera(tc.routes)
			tc.request["vendor_camera_id"] = fakeAxisHost
			switch tc.locator {
			case "":
				tc.request["locator"] = fullLocator
			case "none":
			default:
				tc.request["locator"] = tc.locator
			}
			got := runAxisPTZRequest(t, axisConfig(true), tc.request, camera.handle)
			if got.FailureClass != tc.wantClass {
				t.Fatalf("failure class = %q, want %q", got.FailureClass, tc.wantClass)
			}
			if !reflect.DeepEqual(camera.requests, tc.wantRequests) {
				t.Fatalf("requests = %q, want %q", camera.requests, tc.wantRequests)
			}
		})
	}
}

// A camera that demands Digest answers the first command with a challenge; the
// locator from open then lets a move reach it in those two round trips.
func TestAxisPTZMoveAnswersADigestChallenge(t *testing.T) {
	verifier := &syntheticAxisOS11Camera{algorithm: "SHA-256", requireDigest: true}
	var moved []string
	config := map[string]any{
		"host": "192.0.2.20", "scheme": "https", "username": fakeDigestUser, "password": fakeDigestPassword,
	}
	got := runAxisPTZRequest(t, config, map[string]any{
		"action": "move", "pan": -40, "vendor_camera_id": "INVENTEDSN001",
		"locator": `{"host":"192.0.2.20","ptz":{"pan_tilt":true,"zoom":true}}`,
	}, func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		resp, err := verifier.handle(ctx, req)
		if err != nil || resp.Status == http.StatusUnauthorized {
			return resp, err
		}
		moved = append(moved, strings.TrimPrefix(req.URL, "https://192.0.2.20"))
		return &sdk.HTTPResponse{Status: http.StatusNoContent}, nil
	})

	want := strings.TrimPrefix(wantAxisPTZLeft, "GET ")
	if got.FailureClass != "" || len(moved) != 1 || moved[0] != want || len(verifier.requests) != 2 {
		t.Fatalf("class %q, moved %q, requests %q", got.FailureClass, moved, verifier.requests)
	}
}
