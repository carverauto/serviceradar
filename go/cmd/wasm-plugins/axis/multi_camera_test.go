package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// Every value below is synthetic and invented for tests.
type fleetMockCamera struct {
	serial   string
	mac      string
	model    string
	fullName string
	failAuth bool
}

type fleetMockHandler struct {
	mu       sync.Mutex
	cameras  map[string]fleetMockCamera
	requests map[string][]string
}

func (f *fleetMockHandler) handle(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
	parsed, err := url.Parse(req.URL)
	if err != nil {
		return nil, err
	}
	host := parsed.Hostname()
	method := strings.ToUpper(req.Method)

	f.mu.Lock()
	if f.requests == nil {
		f.requests = map[string][]string{}
	}
	f.requests[host] = append(f.requests[host], method+" "+parsed.RequestURI())
	cam, ok := f.cameras[host]
	f.mu.Unlock()

	if !ok {
		return &sdk.HTTPResponse{Status: http.StatusNotFound}, nil
	}
	if cam.failAuth {
		return &sdk.HTTPResponse{Status: http.StatusUnauthorized}, nil
	}

	switch {
	case method == http.MethodPost && parsed.Path == axisBasicDeviceInfoPath:
		body, _ := json.Marshal(map[string]any{
			"apiVersion": "1.3",
			"data": map[string]any{
				"propertyList": map[string]string{
					"Brand":        "AXIS",
					"ProdNbr":      cam.model,
					"ProdFullName": cam.fullName,
					"Version":      "11.99.0",
					"SerialNumber": cam.serial,
				},
			},
		})
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: body}, nil

	case method == http.MethodGet && parsed.RequestURI() == axisParamDeviceInfoPath:
		return &sdk.HTTPResponse{
			Status: http.StatusOK,
			Body:   []byte("root.Network.eth0.MACAddress=" + cam.mac + "\n"),
		}, nil

	case method == http.MethodPost && parsed.Path == axisAPIDiscoveryPath:
		return &sdk.HTTPResponse{
			Status: http.StatusOK,
			Body:   []byte(`{"apiVersion":"1.1","data":{"apiList":[{"id":"basic-device-info","version":"1.3"}]}}`),
		}, nil

	case method == http.MethodPost && parsed.Path == axisStreamProfilePath:
		return &sdk.HTTPResponse{
			Status: http.StatusOK,
			Body:   []byte(`{"apiVersion":"1.0","method":"list","data":{"streamProfile":[],"maxProfiles":26}}`),
		}, nil

	default:
		return &sdk.HTTPResponse{Status: http.StatusMethodNotAllowed}, nil
	}
}

func multiCameraEnvelope(items []map[string]any, omitAddresses bool) map[string]any {
	env := map[string]any{
		"schema": sdk.PluginInputsSchemaV1,
		"template": map[string]any{
			"scheme":               "https",
			"timeout_ms":           15000,
			"username":             "invented-user",
			"password":             "invented-pass",
			"insecure_skip_verify": true,
			"discover_streams":     true,
		},
		"inputs": []map[string]any{
			{
				"entity": "devices",
				"items":  items,
			},
		},
	}
	if omitAddresses {
		env[sdk.CameraStreamAddressesConfigKey] = sdk.CameraStreamAddressesOmit
	}
	return env
}

func TestAxisMultiCameraInventoryPollsAllTargetsInOneAssignment(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.11": {serial: "02005E100011", mac: "02:00:5E:10:00:11", model: "P3999-TEST", fullName: "AXIS P3999-TEST Dome"},
			"192.0.2.12": {serial: "02005E100012", mac: "02:00:5E:10:00:12", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST Thermal"},
			"192.0.2.13": {serial: "02005E100013", mac: "02:00:5E:10:00:13", model: "M2999-TEST", fullName: "AXIS M2999-TEST Bullet"},
		},
	}

	rawCfg, err := json.Marshal(multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-11", "ip": "192.0.2.11", "mac": "02:00:5E:10:00:11"},
		{"uid": "sr:cam-12", "ip": "192.0.2.12", "mac": "02:00:5E:10:00:12"},
		{"uid": "sr:cam-13", "ip": "192.0.2.13", "mac": "02:00:5E:10:00:13"},
	}, true))
	if err != nil {
		t.Fatalf("marshal config: %v", err)
	}

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  rawCfg,
		HTTPHandler: fleet.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	var result struct {
		Status  string            `json:"status"`
		Summary string            `json:"summary"`
		Details string            `json:"details"`
		Labels  map[string]string `json:"labels"`
	}
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatalf("decode result: %v", err)
	}
	if result.Status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", result.Status, result.Summary)
	}
	if result.Summary != "AXIS fleet: 3/3 cameras ok, 3 streams" {
		t.Fatalf("summary = %q", result.Summary)
	}
	if result.Labels["camera_count"] != "3" {
		t.Fatalf("camera_count label = %q, want 3", result.Labels["camera_count"])
	}

	var details ResultDetails
	if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
		t.Fatalf("decode details: %v", err)
	}
	if len(details.CameraDescriptors) != 3 {
		t.Fatalf("camera_descriptors = %d, want 3", len(details.CameraDescriptors))
	}
	if len(details.Cameras) != 3 {
		t.Fatalf("cameras = %d, want 3", len(details.Cameras))
	}
	if len(details.Streams) != 3 {
		t.Fatalf("streams = %d, want 3", len(details.Streams))
	}
	for i, wantOrigin := range []string{"rtsp://192.0.2.11", "rtsp://192.0.2.12", "rtsp://192.0.2.13"} {
		if details.Streams[i].URL != "" || details.Streams[i].SourceOrigin != wantOrigin {
			t.Fatalf("stream[%d] = %+v, want omitted URL with origin %q", i, details.Streams[i], wantOrigin)
		}
		if details.CameraDescriptors[i].SourceURL != "" {
			t.Fatalf("descriptor[%d] leaked source_url under D8 omit", i)
		}
	}
	if len(capture.TelemetryJSON) != 3 {
		t.Fatalf("expected 3 per-camera metric telemetry batches, got %d", len(capture.TelemetryJSON))
	}
}

func TestAxisMultiCameraPartialFailureStillPublishesHealthyCameras(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.11": {serial: "02005E100011", mac: "02:00:5E:10:00:11", model: "P3999-TEST", fullName: "AXIS P3999-TEST Dome"},
			"192.0.2.12": {serial: "02005E100012", failAuth: true},
		},
	}

	rawCfg, _ := json.Marshal(multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-11", "ip": "192.0.2.11"},
		{"uid": "sr:cam-12", "ip": "192.0.2.12"},
	}, false))

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  rawCfg,
		HTTPHandler: fleet.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	var result struct {
		Status  string `json:"status"`
		Summary string `json:"summary"`
		Details string `json:"details"`
	}
	_ = json.Unmarshal(capture.ResultJSON, &result)
	if result.Status != string(sdk.StatusWarning) {
		t.Fatalf("status = %q, want WARNING", result.Status)
	}
	if result.Summary != "AXIS fleet: 1/2 cameras ok, 1 streams" {
		t.Fatalf("summary = %q", result.Summary)
	}
	var details ResultDetails
	_ = json.Unmarshal([]byte(result.Details), &details)
	if len(details.CameraDescriptors) != 1 || details.CameraDescriptors[0].CameraID != "02005E100011" {
		t.Fatalf("expected only healthy camera descriptor, got %+v", details.CameraDescriptors)
	}
	if details.Cameras[0].Status != string(sdk.StatusOK) || details.Cameras[1].Status != string(sdk.StatusCritical) {
		t.Fatalf("unexpected per-camera statuses: %+v", details.Cameras)
	}
}

func TestAxisMultiCameraSourceResolutionMatchesByMACInO1WithoutProbingOtherCameras(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.11": {serial: "02005E100011", mac: "02:00:5E:10:00:11", model: "P3999-TEST", fullName: "AXIS P3999-TEST"},
			"192.0.2.12": {serial: "02005E100012", mac: "02:00:5E:10:00:12", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST"},
		},
	}

	env := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-11", "ip": "192.0.2.11", "mac": "02:00:5E:10:00:11"},
		{"uid": "sr:cam-12", "ip": "192.0.2.12", "mac": "02:00:5E:10:00:12"},
	}, false)
	env[sdk.CameraSourceResolutionRequestConfigKey] = map[string]any{
		"schema":            sdk.CameraSourceResolutionRequestSchemaV1,
		"vendor_camera_id":  "02005E100012",
		"vendor_profile_id": "default",
	}
	rawCfg, _ := json.Marshal(env)

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  rawCfg,
		HTTPHandler: fleet.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	var resolution sdk.CameraSourceResolution
	if err := json.Unmarshal(capture.ResultJSON, &resolution); err != nil {
		t.Fatalf("decode resolution: %v", err)
	}
	wantURL := "rtsp://invented-user:invented-pass@192.0.2.12/axis-media/media.amp?videocodec=h264"
	if resolution.URL != wantURL {
		t.Fatalf("url = %q, want %q (failure=%q %q)", resolution.URL, wantURL, resolution.FailureClass, resolution.FailureDetail)
	}
	if len(fleet.requests["192.0.2.11"]) != 0 {
		t.Fatalf("O(1) MAC match should not have probed 192.0.2.11, got %v", fleet.requests["192.0.2.11"])
	}
	if got := strings.Join(fleet.requests["192.0.2.12"], ","); got != "POST "+axisStreamProfilePath {
		t.Fatalf("192.0.2.12 requests = %q, want single streamprofile POST", got)
	}
}

func TestAxisMultiCameraSourceResolutionFallsBackToIdentityProbeWhenMACAbsent(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.11": {serial: "02005E100011", mac: "02:00:5E:10:00:11", model: "P3999-TEST", fullName: "AXIS P3999-TEST"},
			"192.0.2.12": {serial: "02005E100012", mac: "02:00:5E:10:00:12", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST"},
		},
	}

	env := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-11", "ip": "192.0.2.11"},
		{"uid": "sr:cam-12", "ip": "192.0.2.12"},
	}, false)
	env[sdk.CameraSourceResolutionRequestConfigKey] = map[string]any{
		"schema":            sdk.CameraSourceResolutionRequestSchemaV1,
		"vendor_camera_id":  "02005E100012",
		"vendor_profile_id": "default",
	}
	rawCfg, _ := json.Marshal(env)

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  rawCfg,
		HTTPHandler: fleet.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	var resolution sdk.CameraSourceResolution
	if err := json.Unmarshal(capture.ResultJSON, &resolution); err != nil {
		t.Fatalf("decode resolution: %v", err)
	}
	wantURL := "rtsp://invented-user:invented-pass@192.0.2.12/axis-media/media.amp?videocodec=h264"
	if resolution.URL != wantURL {
		t.Fatalf("url = %q, want %q (failure=%q %q)", resolution.URL, wantURL, resolution.FailureClass, resolution.FailureDetail)
	}
}

func TestAxisMultiCameraSourceResolutionUnknownCameraIsNotFound(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.11": {serial: "02005E100011", mac: "02:00:5E:10:00:11", model: "P3999-TEST", fullName: "AXIS P3999-TEST"},
			"192.0.2.12": {serial: "02005E100012", mac: "02:00:5E:10:00:12", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST"},
		},
	}

	env := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-11", "ip": "192.0.2.11", "mac": "02:00:5E:10:00:11"},
		{"uid": "sr:cam-12", "ip": "192.0.2.12", "mac": "02:00:5E:10:00:12"},
	}, false)
	env[sdk.CameraSourceResolutionRequestConfigKey] = map[string]any{
		"schema":            sdk.CameraSourceResolutionRequestSchemaV1,
		"vendor_camera_id":  "02005E109999",
		"vendor_profile_id": "default",
	}
	rawCfg, _ := json.Marshal(env)

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  rawCfg,
		HTTPHandler: fleet.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	var resolution sdk.CameraSourceResolution
	_ = json.Unmarshal(capture.ResultJSON, &resolution)
	if resolution.FailureClass != sdk.CameraSourceFailureNotFound {
		t.Fatalf("failure_class = %q, want %q", resolution.FailureClass, sdk.CameraSourceFailureNotFound)
	}
}
