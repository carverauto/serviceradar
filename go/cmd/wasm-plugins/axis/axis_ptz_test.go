package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func axisPTZSupport(pan, tilt, zoom, presets string) string {
	return strings.Join([]string{
		"root.PTZ.Support.S1.ContinuousPan=" + pan,
		"root.PTZ.Support.S1.ContinuousTilt=" + tilt,
		"root.PTZ.Support.S1.ContinuousZoom=" + zoom,
		"root.PTZ.Support.S1.ServerPreset=" + presets,
	}, "\n") + "\n"
}

const (
	axisMechanicalPTZ = "root.Properties.PTZ.PTZ=yes\nroot.Properties.PTZ.DigitalPTZ=no\n"
	axisDigitalPTZ    = "root.Properties.PTZ.PTZ=yes\nroot.Properties.PTZ.DigitalPTZ=yes\n"
)

func TestAxisPTZCapabilityInInventory(t *testing.T) {
	cases := []struct {
		name  string
		route fakeAxisRoute
		want  *CameraPTZ
	}{
		{
			name:  "ptz camera",
			route: fakeAxisRoute{status: http.StatusOK, body: axisMechanicalPTZ + axisPTZSupport("true", "true", "true", "true")},
			want:  &CameraPTZ{PanTilt: true, Zoom: true, Presets: true},
		},
		{
			name:  "zoom only",
			route: fakeAxisRoute{status: http.StatusOK, body: axisMechanicalPTZ + axisPTZSupport("false", "false", "true", "false")},
			want:  &CameraPTZ{Zoom: true},
		},
		{
			name:  "fixed camera without a PTZ.Support group",
			route: fakeAxisRoute{status: http.StatusOK, body: "root.Properties.PTZ.PTZ=no\n# Error: invented group error\n"},
			want:  &CameraPTZ{},
		},
		{
			name:  "digital-only ptz",
			route: fakeAxisRoute{status: http.StatusOK, body: axisDigitalPTZ + axisPTZSupport("true", "true", "true", "true")},
			want:  &CameraPTZ{},
		},
		{
			name:  "support flags cut short",
			route: fakeAxisRoute{status: http.StatusOK, body: axisMechanicalPTZ + "root.PTZ.Support.S1.ContinuousPan=true\n"},
		},
		{
			name:  "support flag not a boolean",
			route: fakeAxisRoute{status: http.StatusOK, body: axisMechanicalPTZ + axisPTZSupport("true", "true", "1", "true")},
		},
		{
			name:  "digital ptz flag not yes or no",
			route: fakeAxisRoute{status: http.StatusOK, body: "root.Properties.PTZ.PTZ=yes\nroot.Properties.PTZ.DigitalPTZ=invented\n" + axisPTZSupport("true", "true", "true", "true")},
		},
		{
			name:  "fixed camera whose digital ptz flag is not yes or no",
			route: fakeAxisRoute{status: http.StatusOK, body: "root.Properties.PTZ.PTZ=no\nroot.Properties.PTZ.DigitalPTZ=invented\n"},
		},
		{
			name:  "support flags not readable",
			route: fakeAxisRoute{status: http.StatusOK, body: axisMechanicalPTZ + "# Error: invented group error\n"},
		},
		{
			name:  "error body with status 200",
			route: fakeAxisRoute{status: http.StatusOK, body: "# Error: invented\n"},
		},
		{name: "request refused", route: fakeAxisRoute{status: http.StatusForbidden}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			camera := newFakeAxisCamera(map[string]fakeAxisRoute{"GET " + axisParamPTZPath: tc.route})
			details := decodeAxisInventoryDetails(t, runAxisCheck(t, axisConfig(true), camera))
			if len(details.CameraDescriptors) != 1 || !details.InventoryComplete {
				t.Fatalf("descriptors = %d, inventory_complete = %v", len(details.CameraDescriptors), details.InventoryComplete)
			}
			if got := details.CameraDescriptors[0].PTZ; !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("ptz = %+v, want %+v", got, tc.want)
			}
		})
	}
}

func TestAxisPTZCapabilityInBatchedFleetPoll(t *testing.T) {
	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
		"192.0.2.31": {serial: "INVENTED0031", mac: "02:00:5E:10:00:31", model: "Q3999-TEST"},
		"192.0.2.32": {serial: "INVENTED0032", mac: "02:00:5E:10:00:32", model: "P3999-TEST"},
		"192.0.2.33": {serial: "INVENTED0033", mac: "02:00:5E:10:00:33", model: "P3998-TEST"},
	}}
	answers := map[string]string{
		"192.0.2.31": axisMechanicalPTZ + axisPTZSupport("true", "true", "true", "true"),
		"192.0.2.32": "root.Properties.PTZ.PTZ=no\n",
	}
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			parsed, err := url.Parse(req.URL)
			if err != nil {
				return nil, err
			}
			if body, ok := answers[parsed.Hostname()]; ok && parsed.RequestURI() == axisParamPTZPath {
				return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(body)}, nil
			}
			return fleet.handle(ctx, req)
		}, nil),
	})

	_, status, summary, details := runFleetCheck(t, fleet, multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-31", "ip": "192.0.2.31"},
		{"uid": "sr:cam-32", "ip": "192.0.2.32"},
		{"uid": "sr:cam-33", "ip": "192.0.2.33"},
	}, false))
	if status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", status, summary)
	}

	got := map[string]*CameraPTZ{}
	for _, descriptor := range details.CameraDescriptors {
		got[descriptor.CameraID] = descriptor.PTZ
	}
	want := map[string]*CameraPTZ{
		"INVENTED0031": {PanTilt: true, Zoom: true, Presets: true},
		"INVENTED0032": {},
		"INVENTED0033": nil,
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("ptz = %+v, want %+v", got, want)
	}
}

func TestAxisPTZBatchFailureKeepsFleetInventory(t *testing.T) {
	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
		"192.0.2.41": {serial: "INVENTED0041", mac: "02:00:5E:10:00:41", model: "Q3999-TEST"},
		"192.0.2.42": {serial: "INVENTED0042", mac: "02:00:5E:10:00:42", model: "P3999-TEST"},
	}}
	batch := batchHTTPHandlerFromSingle(fleet.handle, nil)
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: func(reqBytes, respBuf []byte) int32 {
			var payload batchHTTPRequestPayload
			if err := json.Unmarshal(reqBytes, &payload); err != nil {
				return hostErrCodeInvalid
			}
			for _, item := range payload.Requests {
				if strings.HasSuffix(item.URL, axisParamPTZPath) {
					return hostErrCodeInternal
				}
			}
			return batch(reqBytes, respBuf)
		},
	})

	_, status, summary, details := runFleetCheck(t, fleet, multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-41", "ip": "192.0.2.41"},
		{"uid": "sr:cam-42", "ip": "192.0.2.42"},
	}, false))
	if status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", status, summary)
	}

	got := map[string]*CameraPTZ{}
	for _, descriptor := range details.CameraDescriptors {
		got[descriptor.CameraID] = descriptor.PTZ
	}
	want := map[string]*CameraPTZ{"INVENTED0041": nil, "INVENTED0042": nil}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("ptz = %+v, want both cameras without a report", got)
	}
}

// The PTZ pass runs once, on the run's last page, after every page has
// collected its events, so a slow PTZ answer costs no page its events.
func TestAxisPTZRunsAfterEveryPageCollectedItsEvents(t *testing.T) {
	origDial := axisEventWebSocketConnect
	t.Cleanup(func() { axisEventWebSocketConnect = origDial })
	dials := 0
	axisEventWebSocketConnect = func(string, map[string]string, time.Duration, bool) (axisEventWebSocket, error) {
		dials++
		return &stubAxisEventWebSocket{}, nil
	}

	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
		"192.0.2.51": {serial: "INVENTED0051", mac: "02:00:5E:10:00:51", model: "Q3999-TEST"},
		"192.0.2.52": {serial: "INVENTED0052", mac: "02:00:5E:10:00:52", model: "Q3998-TEST"},
	}}
	var ptzHosts []string
	var ptzTimeouts []int
	dialsBeforePTZ := -1
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if parsed, err := url.Parse(req.URL); err == nil && parsed.RequestURI() == axisParamPTZPath {
				ptzHosts = append(ptzHosts, parsed.Hostname())
				ptzTimeouts = append(ptzTimeouts, req.TimeoutMS)
				dialsBeforePTZ = dials
				return nil, errors.New("invented: request timed out")
			}
			return fleet.handle(ctx, req)
		}, nil),
	})

	env := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-51", "ip": "192.0.2.51"},
		{"uid": "sr:cam-52", "ip": "192.0.2.52"},
	}, false)
	template := env["template"].(map[string]any)
	template["batch_size"] = 1
	template["collect_events"] = true

	_, status, summary, details := runFleetCheck(t, fleet, env)
	if status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", status, summary)
	}
	if !reflect.DeepEqual(ptzHosts, []string{"192.0.2.52"}) || dialsBeforePTZ != 2 {
		t.Fatalf("ptz asked of %v after %d event dials, want only the last page's camera after both pages' events", ptzHosts, dialsBeforePTZ)
	}
	if budget := int(axisFleetRunBudget.Milliseconds()); ptzTimeouts[0] <= 0 || ptzTimeouts[0] > budget {
		t.Fatalf("ptz request timeout = %dms, want within the %dms fleet budget", ptzTimeouts[0], budget)
	}
	if len(details.CameraDescriptors) != 2 || len(details.Streams) == 0 {
		t.Fatalf("descriptors = %d, streams = %d; want both cameras and their streams", len(details.CameraDescriptors), len(details.Streams))
	}
	for _, descriptor := range details.CameraDescriptors {
		if descriptor.PTZ != nil {
			t.Fatalf("camera %s reported ptz %+v, want no report", descriptor.CameraID, descriptor.PTZ)
		}
	}
}

// Requests queued behind one another share the time left: with one request at
// a time, two cameras that never answer stay within the cutoff together.
func TestAxisPTZQueuedRequestsShareTheTimeLeft(t *testing.T) {
	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
		"192.0.2.53": {serial: "INVENTED0053", mac: "02:00:5E:10:00:53", model: "Q3999-TEST"},
		"192.0.2.54": {serial: "INVENTED0054", mac: "02:00:5E:10:00:54", model: "Q3998-TEST"},
	}}
	var ptzTimeouts []int
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if strings.HasSuffix(req.URL, axisParamPTZPath) {
				ptzTimeouts = append(ptzTimeouts, req.TimeoutMS)
				time.Sleep(time.Duration(req.TimeoutMS) * time.Millisecond)
				return nil, errors.New("invented: request timed out")
			}
			return fleet.handle(ctx, req)
		}, nil),
	})

	cfg := defaultConfig()
	cfg.Scheme = "https"
	cfg.HTTPBatchConcurrency = 1
	executor := newBatchHTTPExecutor(cfg)
	targets := []axisTarget{{Host: "192.0.2.53"}, {Host: "192.0.2.54"}}
	cameras, err := executor.pollPage(context.Background(), targets, axisEventModeDisabled)
	if err != nil {
		t.Fatalf("pollPage: %v", err)
	}

	const cutoff = 400 * time.Millisecond
	executor.budget = axisFleetBudget{deadline: time.Now().Add(cutoff)}
	executor.collectPTZBatch(cameras)

	total := 0
	for _, timeout := range ptzTimeouts {
		if timeout <= 0 {
			t.Fatalf("ptz request timeouts = %v, want each above zero", ptzTimeouts)
		}
		total += timeout
	}
	if len(ptzTimeouts) != 2 || total > int(cutoff.Milliseconds()) {
		t.Fatalf("ptz request timeouts = %v, want two that add up to at most %v", ptzTimeouts, cutoff)
	}
	if late := time.Since(executor.budget.deadline); late > 100*time.Millisecond {
		t.Fatalf("ptz pass ended %v after its cutoff", late)
	}

	ptzTimeouts = nil
	executor.budget = axisFleetBudget{deadline: time.Now()}
	executor.collectPTZBatch(cameras)
	if len(ptzTimeouts) != 0 {
		t.Fatalf("ptz requests = %v with a spent budget, want none", ptzTimeouts)
	}
}
