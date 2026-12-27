package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// Every value below is synthetic and invented for tests.
type fleetMockCamera struct {
	serial   string
	mac      string
	model    string
	fullName string
	failAuth bool
	// identityDown fails the device identity endpoints while the stream
	// profile endpoint still answers.
	identityDown bool
	// apiDiscoveryDown fails only API discovery, which leaves the camera
	// identified but degraded.
	apiDiscoveryDown bool
	// stalled never answers; each request waits out its own timeout.
	stalled bool
}

type fleetMockHandler struct {
	mu       sync.Mutex
	cameras  map[string]fleetMockCamera
	requests map[string][]string
}

func (f *fleetMockHandler) handle(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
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
	if cam.stalled {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if cam.apiDiscoveryDown && parsed.Path == axisAPIDiscoveryPath {
		return &sdk.HTTPResponse{Status: http.StatusInternalServerError}, nil
	}
	if cam.identityDown && parsed.Path != axisStreamProfilePath {
		return &sdk.HTTPResponse{Status: http.StatusInternalServerError}, nil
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
	if !details.InventoryComplete {
		t.Fatal("all three cameras reported but fleet inventory was incomplete")
	}
	if len(details.CameraDescriptors) != 3 {
		t.Fatalf("camera_descriptors = %d, want 3", len(details.CameraDescriptors))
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
	if details.InventoryComplete {
		t.Fatal("failed authentication on one camera must leave fleet inventory incomplete")
	}
	if len(details.CameraDescriptors) != 1 || details.CameraDescriptors[0].CameraID != "02005E100011" {
		t.Fatalf("expected only healthy camera descriptor, got %+v", details.CameraDescriptors)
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
	if len(fleet.requests) != 0 {
		t.Fatalf("cameras with known MACs must not be probed, got %v", fleet.requests)
	}
}

func TestAxisMultiCameraSourceResolutionInAOneCameraFleetMatchesIdentity(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.12": {serial: "02005E100012", mac: "02:00:5E:10:00:12", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST"},
		},
	}

	// Camera 11 left the fleet; inventory has not yet marked it missing.
	env := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-12", "ip": "192.0.2.12", "mac": "02:00:5E:10:00:12"},
	}, false)
	env[sdk.CameraSourceResolutionRequestConfigKey] = map[string]any{
		"schema":            sdk.CameraSourceResolutionRequestSchemaV1,
		"vendor_camera_id":  "02005E100011",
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
	if resolution.FailureClass != sdk.CameraSourceFailureNotFound || resolution.URL != "" {
		t.Fatalf("resolution = %+v, want %q and no address", resolution, sdk.CameraSourceFailureNotFound)
	}
	if len(fleet.requests) != 0 {
		t.Fatalf("the remaining camera must not be contacted, got %v", fleet.requests)
	}
}

func runFleetCheck(t *testing.T, fleet *fleetMockHandler, env map[string]any) (sdk.LocalHostCapture, string, string, ResultDetails) {
	t.Helper()
	rawCfg, err := json.Marshal(env)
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
		Status  string `json:"status"`
		Summary string `json:"summary"`
		Details string `json:"details"`
	}
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatalf("decode result: %v", err)
	}
	var details ResultDetails
	if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
		t.Fatalf("decode details: %v", err)
	}
	return capture, result.Status, result.Summary, details
}

func TestAxisMultiCameraCriticalCameraPublishesNoDescriptorOrStreams(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.11": {serial: "02005E100011", mac: "02:00:5E:10:00:11", model: "P3999-TEST", fullName: "AXIS P3999-TEST Dome"},
			"192.0.2.12": {identityDown: true},
		},
	}

	_, status, summary, details := runFleetCheck(t, fleet, multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-11", "ip": "192.0.2.11"},
		{"uid": "sr:cam-12", "ip": "192.0.2.12"},
	}, false))

	if status != string(sdk.StatusWarning) {
		t.Fatalf("status = %q, want WARNING", status)
	}
	if summary != "AXIS fleet: 1/2 cameras ok, 1 streams" {
		t.Fatalf("summary = %q", summary)
	}
	if len(details.CameraDescriptors) != 1 || details.CameraDescriptors[0].CameraID != "02005E100011" {
		t.Fatalf("camera without identity must not publish a host-derived descriptor, got %+v", details.CameraDescriptors)
	}
	if len(details.Streams) != 1 {
		t.Fatalf("streams = %d, want only the healthy camera's stream", len(details.Streams))
	}
}

func TestAxisMultiCameraStalledCameraDoesNotConsumeTheRun(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.11": {stalled: true},
			"192.0.2.12": {serial: "02005E100012", mac: "02:00:5E:10:00:12", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST Thermal"},
		},
	}

	start := time.Now()
	_, status, summary, details := runFleetCheck(t, fleet, multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-11", "ip": "192.0.2.11"},
		{"uid": "sr:cam-12", "ip": "192.0.2.12"},
	}, false))
	elapsed := time.Since(start)

	if elapsed >= axisFleetRunBudget {
		t.Fatalf("fleet run took %s, want under the %s run budget", elapsed, axisFleetRunBudget)
	}
	if status != string(sdk.StatusWarning) {
		t.Fatalf("status = %q, want WARNING (summary=%q)", status, summary)
	}
	if len(details.CameraDescriptors) != 1 || details.CameraDescriptors[0].CameraID != "02005E100012" {
		t.Fatalf("healthy camera after a stalled one must still publish, got %+v", details.CameraDescriptors)
	}
}

func TestAxisMultiCameraEventTelemetryCarriesCameraHost(t *testing.T) {
	originalDial := axisEventWebSocketConnect
	defer func() { axisEventWebSocketConnect = originalDial }()
	axisEventWebSocketConnect = func(string, map[string]string, time.Duration, bool) (axisEventWebSocket, error) {
		return &scriptedAxisWebSocket{
			responses: [][]byte{
				[]byte(`{"apiVersion":"1.0","method":"events:configure","data":{}}`),
				[]byte(`{"apiVersion":"1.0","method":"events:notify","params":{"notification":{"topic":"tns1:VideoSource/Motion","timestamp":1767225600000}}}`),
			},
		}, nil
	}

	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.11": {serial: "02005E100011", mac: "02:00:5E:10:00:11", model: "P3999-TEST", fullName: "AXIS P3999-TEST Dome"},
			"192.0.2.12": {serial: "02005E100012", mac: "02:00:5E:10:00:12", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST Thermal"},
		},
	}
	env := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-11", "ip": "192.0.2.11"},
		{"uid": "sr:cam-12", "ip": "192.0.2.12"},
	}, false)
	env["template"].(map[string]any)["collect_events"] = true

	capture, _, _, _ := runFleetCheck(t, fleet, env)

	var eventHosts []string
	for _, raw := range capture.TelemetryJSON {
		var batch struct {
			Source  sdk.TelemetrySource `json:"source"`
			Records []struct {
				PayloadKind string          `json:"payload_kind"`
				Payload     json.RawMessage `json:"payload"`
			} `json:"records"`
		}
		if err := json.Unmarshal(raw, &batch); err != nil {
			t.Fatalf("decode telemetry batch: %v", err)
		}
		for _, record := range batch.Records {
			if record.PayloadKind != sdk.SignalSchemaPayloadKindOCSFEvent {
				continue
			}
			var event struct {
				Unmapped map[string]any `json:"unmapped"`
			}
			if err := json.Unmarshal(record.Payload, &event); err != nil {
				t.Fatalf("decode event payload: %v", err)
			}
			host, _ := event.Unmapped["camera_host"].(string)
			if host != batch.Source.SourceInstance {
				t.Fatalf("event camera_host = %q in batch for %q", host, batch.Source.SourceInstance)
			}
			eventHosts = append(eventHosts, host)
		}
	}
	if strings.Join(eventHosts, ",") != "192.0.2.11,192.0.2.12" {
		t.Fatalf("event camera_host tags = %v, want one event per camera", eventHosts)
	}
}

func TestAxisMultiCameraDescriptorsCarryPerCameraAvailability(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.11": {serial: "02005E100011", mac: "02:00:5E:10:00:11", model: "P3999-TEST", fullName: "AXIS P3999-TEST Dome"},
			"192.0.2.12": {serial: "02005E100012", mac: "02:00:5E:10:00:12", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST Thermal", apiDiscoveryDown: true},
		},
	}

	_, status, _, details := runFleetCheck(t, fleet, multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-11", "ip": "192.0.2.11"},
		{"uid": "sr:cam-12", "ip": "192.0.2.12"},
	}, false))

	if status != string(sdk.StatusWarning) {
		t.Fatalf("status = %q, want WARNING", status)
	}
	got := map[string]string{}
	for _, descriptor := range details.CameraDescriptors {
		got[descriptor.CameraID] = descriptor.AvailabilityStatus
	}
	want := map[string]string{"02005E100011": "available", "02005E100012": "degraded"}
	if len(got) != len(want) || got["02005E100011"] != want["02005E100011"] || got["02005E100012"] != want["02005E100012"] {
		t.Fatalf("descriptor availability = %v, want %v", got, want)
	}
}

func TestAxisTargetLookupMatchesOnlyTheSuppliedHost(t *testing.T) {
	raw, _ := json.Marshal(multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-a", "host": "cam.example.test:8443"},
		{"uid": "sr:cam-b", "host": "cam.example.test"},
	}, false))
	_, batch, err := decodeTargets(raw)
	if err != nil {
		t.Fatalf("decodeTargets: %v", err)
	}
	target, matches := batch.lookupAddress("cam.example.test")
	if matches != 1 || target.UID != "sr:cam-b" {
		t.Fatalf("lookupAddress(cam.example.test) = %+v, %d; want sr:cam-b", target, matches)
	}
	target, matches = batch.lookupAddress("cam.example.test:8443")
	if matches != 1 || target.UID != "sr:cam-a" {
		t.Fatalf("lookupAddress(cam.example.test:8443) = %+v, %d; want sr:cam-a", target, matches)
	}
}

func TestAxisMultiCameraSourceResolutionRuleBindings(t *testing.T) {
	credsByHost := map[string]struct {
		user  string
		pass  string
		realm string
		nonce string
	}{
		"192.0.2.10":    {user: "stream-user-a", pass: "synth-stream-pass-a", realm: "AXIS_STREAM_A", nonce: "1111aaaa2222bbbb"},
		"198.51.100.11": {user: "stream-user-b", pass: "synth-stream-pass-b", realm: "AXIS_STREAM_B", nonce: "3333cccc4444dddd"},
	}

	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.10":    {serial: "02005E300010", mac: "02:00:5E:30:00:10", model: "P3999-TEST"},
			"198.51.100.11": {serial: "02005E300011", mac: "02:00:5E:30:00:11", model: "Q1999-TEST"},
		},
	}

	digestHandler := func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		parsed, err := url.Parse(req.URL)
		if err != nil {
			return nil, err
		}
		cred, ok := credsByHost[parsed.Hostname()]
		if !ok {
			return &sdk.HTTPResponse{Status: http.StatusNotFound}, nil
		}
		if !verifySyntheticDigestAuth(req.Method, parsed.RequestURI(), req.Headers["Authorization"], cred.user, cred.pass, cred.realm, cred.nonce) {
			return &sdk.HTTPResponse{
				Status: http.StatusUnauthorized,
				Headers: map[string]string{
					"WWW-Authenticate": `Digest realm="` + cred.realm + `", nonce="` + cred.nonce + `", algorithm=SHA-256, qop="auth"`,
				},
			}, nil
		}
		return fleet.handle(ctx, req)
	}

	items := []map[string]any{
		{"uid": "sr:cam-a", "ip": "192.0.2.10", "mac": "02:00:5E:30:00:10", "credential_rule_id": "rule-a"},
		{"uid": "sr:cam-b", "ip": "198.51.100.11", "mac": "02:00:5E:30:00:11", "credential_rule_id": "rule-b"},
		{"uid": "sr:cam-missing", "ip": "192.0.2.99", "mac": "02:00:5E:30:00:99", "credential_rule_id": "rule-missing"},
	}
	ruleBindings := map[string]any{
		"rule-a": map[string]any{
			"username":  "stream-user-a",
			"password":  "synth-stream-pass-a",
			"scheme":    "https",
			"rtsp_port": 554,
		},
		"rule-b": map[string]any{
			"username":  "stream-user-b",
			"password":  "synth-stream-pass-b",
			"scheme":    "https",
			"rtsp_port": 8554,
		},
	}

	cases := []struct {
		name      string
		paged     bool
		cameraID  string
		wantURL   string
		wantClass string
	}{
		{
			name:     "inline resolves rule-a camera",
			paged:    false,
			cameraID: "02005E300010",
			wantURL:  "rtsp://stream-user-a:synth-stream-pass-a@192.0.2.10/axis-media/media.amp?videocodec=h264",
		},
		{
			name:     "inline resolves rule-b camera with non-default rtsp port",
			paged:    false,
			cameraID: "02005E300011",
			wantURL:  "rtsp://stream-user-b:synth-stream-pass-b@198.51.100.11:8554/axis-media/media.amp?videocodec=h264",
		},
		{
			name:     "paged resolves rule-b camera on second page",
			paged:    true,
			cameraID: "02005E300011",
			wantURL:  "rtsp://stream-user-b:synth-stream-pass-b@198.51.100.11:8554/axis-media/media.amp?videocodec=h264",
		},
		{
			name:      "paged missing rule binding returns authentication_failed without secret leak",
			paged:     true,
			cameraID:  "02005E300099",
			wantClass: sdk.CameraSourceFailureAuthentication,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var inputs []map[string]any
			if tc.paged {
				installNativeHostABI(t, &nativeHostABIHooks{
					getTargetPage: paginatedTargetPageHandler(items),
				})
				inputs = []map[string]any{
					{
						"name":       "targets",
						"entity":     "devices",
						"delivery":   "paginated",
						"item_count": len(items),
						"items":      []any{},
					},
				}
			} else {
				inputs = []map[string]any{
					{"entity": "devices", "items": items},
				}
			}

			rawCfg, err := json.Marshal(map[string]any{
				"schema": sdk.PluginInputsSchemaV1,
				"template": map[string]any{
					"batch_size":    1,
					"rule_bindings": ruleBindings,
				},
				"inputs": inputs,
				sdk.CameraSourceResolutionRequestConfigKey: map[string]any{
					"schema":            sdk.CameraSourceResolutionRequestSchemaV1,
					"vendor_camera_id":  tc.cameraID,
					"vendor_profile_id": "default",
				},
			})
			if err != nil {
				t.Fatalf("marshal config: %v", err)
			}

			capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON:  rawCfg,
				HTTPHandler: digestHandler,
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
			if resolution.URL != tc.wantURL {
				t.Fatalf("url = %q, want %q (failure=%q %q)", resolution.URL, tc.wantURL, resolution.FailureClass, resolution.FailureDetail)
			}
			if resolution.FailureClass != tc.wantClass {
				t.Fatalf("failure_class = %q, want %q (detail=%q)", resolution.FailureClass, tc.wantClass, resolution.FailureDetail)
			}
			if tc.wantClass != "" {
				for _, secret := range []string{"synth-stream-pass-a", "synth-stream-pass-b", "192.0.2."} {
					if strings.Contains(string(capture.ResultJSON), secret) {
						t.Fatalf("failure document leaked %q: %s", secret, capture.ResultJSON)
					}
				}
			}
		})
	}
}

func TestAxisFleetKeepsTargetsSharingAHostApartByHTTPPort(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.45": {model: "P3999-TEST", fullName: "AXIS P3999-TEST Dome"},
		},
	}
	env := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-8443", "ip": "192.0.2.45", "credential_rule_id": "rule-8443"},
		{"uid": "sr:cam-9443", "ip": "192.0.2.45", "credential_rule_id": "rule-9443"},
	}, true)
	env["template"].(map[string]any)["rule_bindings"] = map[string]any{
		"rule-8443": map[string]any{"http_port": 8443},
		"rule-9443": map[string]any{"http_port": 9443},
	}
	rawCfg, err := json.Marshal(env)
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
		Details string `json:"details"`
	}
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatalf("decode result: %v", err)
	}
	var details ResultDetails
	if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
		t.Fatalf("decode details: %v", err)
	}
	got := map[string]bool{}
	for _, descriptor := range details.CameraDescriptors {
		got[descriptor.CameraID] = true
	}
	if len(got) != 2 || !got["192.0.2.45:8443"] || !got["192.0.2.45:9443"] {
		t.Fatalf("camera ids = %v, want one per HTTP endpoint 192.0.2.45:8443 and 192.0.2.45:9443", got)
	}

	instances := map[string]bool{}
	for _, raw := range capture.TelemetryJSON {
		var batch struct {
			Source sdk.TelemetrySource `json:"source"`
		}
		if err := json.Unmarshal(raw, &batch); err != nil {
			t.Fatalf("decode telemetry batch: %v", err)
		}
		instances[batch.Source.SourceInstance] = true
	}
	if len(instances) != 2 || !instances["192.0.2.45:8443"] || !instances["192.0.2.45:9443"] {
		t.Fatalf("telemetry source instances = %v, want one per HTTP endpoint", instances)
	}
}

func TestAxisTargetLookupPrefersHardwareIdentityOverAnAddress(t *testing.T) {
	raw, _ := json.Marshal(multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-a", "host": "00408C123456"},
		{"uid": "sr:cam-b", "ip": "192.0.2.31", "mac": "00:40:8C:12:34:56"},
	}, false))
	_, batch, err := decodeTargets(raw)
	if err != nil {
		t.Fatalf("decodeTargets: %v", err)
	}
	target, ok := batch.lookupHardware("00408C123456")
	if !ok || target.UID != "sr:cam-b" {
		t.Fatalf("lookup(00408C123456) = %+v, %v; want the camera with that MAC, sr:cam-b", target, ok)
	}
}

func TestAxisMultiCameraSourceResolutionProbesHardwareBeforeANameThatSpellsIt(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"00408C123456": {serial: "INVENTED0077", mac: "02:00:5E:40:00:77", model: "P3999-TEST", fullName: "AXIS P3999-TEST Dome"},
			"192.0.2.34":   {mac: "00:40:8C:12:34:56", model: "P3999-TEST", fullName: "AXIS P3999-TEST Dome"},
		},
	}
	env := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-a", "host": "00408C123456"},
		{"uid": "sr:cam-b", "ip": "192.0.2.34"},
	}, false)
	env[sdk.CameraSourceResolutionRequestConfigKey] = map[string]any{
		"schema":            sdk.CameraSourceResolutionRequestSchemaV1,
		"vendor_camera_id":  "00408C123456",
		"vendor_profile_id": "default",
	}
	rawCfg, err := json.Marshal(env)
	if err != nil {
		t.Fatalf("marshal config: %v", err)
	}
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: rawCfg, HTTPHandler: fleet.handle}, func() error {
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
	if !strings.Contains(resolution.URL, "@192.0.2.34/") {
		t.Fatalf("url = %q (failure=%q %q), want the camera reporting MAC 00:40:8C:12:34:56 at 192.0.2.34",
			resolution.URL, resolution.FailureClass, resolution.FailureDetail)
	}
}
