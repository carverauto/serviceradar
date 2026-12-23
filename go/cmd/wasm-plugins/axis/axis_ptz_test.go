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

// axisTwoPageFleet runs two cameras on two pages, with or without events, and answers
// their PTZ requests with ptz. It returns the run's details, the PTZ request
// timeouts by host and the event dials made before each host's PTZ request.
func axisTwoPageFleet(
	t *testing.T,
	events bool,
	ptz func(host string, timeoutMS int) (*sdk.HTTPResponse, error),
) (ResultDetails, map[string]int, map[string]int) {
	t.Helper()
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
	timeouts := map[string]int{}
	dialsBefore := map[string]int{}
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if parsed, err := url.Parse(req.URL); err == nil && parsed.RequestURI() == axisParamPTZPath {
				timeouts[parsed.Hostname()] = req.TimeoutMS
				dialsBefore[parsed.Hostname()] = dials
				return ptz(parsed.Hostname(), req.TimeoutMS)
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
	template["collect_events"] = events

	_, status, summary, details := runFleetCheck(t, fleet, env)
	if status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", status, summary)
	}
	return details, timeouts, dialsBefore
}

func axisReportedPTZ(details ResultDetails) map[string]*CameraPTZ {
	reported := map[string]*CameraPTZ{}
	for _, descriptor := range details.CameraDescriptors {
		reported[descriptor.CameraID] = descriptor.PTZ
	}
	return reported
}

// Every page is probed after it has its events, so every page reports.
func TestAxisPTZReportedForEveryPage(t *testing.T) {
	answer := axisMechanicalPTZ + axisPTZSupport("true", "true", "true", "true")
	details, _, dialsBefore := axisTwoPageFleet(t, true, func(string, int) (*sdk.HTTPResponse, error) {
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(answer)}, nil
	})

	full := &CameraPTZ{PanTilt: true, Zoom: true, Presets: true}
	want := map[string]*CameraPTZ{"INVENTED0051": full, "INVENTED0052": full}
	if got := axisReportedPTZ(details); !reflect.DeepEqual(got, want) {
		t.Fatalf("ptz = %+v, want both pages' cameras reported", got)
	}
	if want := map[string]int{"192.0.2.51": 1, "192.0.2.52": 2}; !reflect.DeepEqual(dialsBefore, want) {
		t.Fatalf("event dials before each ptz request = %v, want %v", dialsBefore, want)
	}
}

// While a page is followed by another, its PTZ pass may use a quarter of the
// time left in the run, so a slow PTZ answer on page one leaves page two its
// streams, events and PTZ report.
func TestAxisPTZSlowFirstPageLeavesTheNextPageItsTime(t *testing.T) {
	answer := axisMechanicalPTZ + axisPTZSupport("false", "false", "false", "true")
	details, timeouts, dialsBefore := axisTwoPageFleet(t, true, func(host string, timeoutMS int) (*sdk.HTTPResponse, error) {
		if host == "192.0.2.51" {
			time.Sleep(time.Duration(timeoutMS) * time.Millisecond)
			return nil, errors.New("invented: request timed out")
		}
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(answer)}, nil
	})

	if quarter := int(axisFleetRunBudget.Milliseconds()) / 4; timeouts["192.0.2.51"] <= 0 || timeouts["192.0.2.51"] > quarter {
		t.Fatalf("page one ptz timeout = %dms, want at most a quarter of the %v budget", timeouts["192.0.2.51"], axisFleetRunBudget)
	}
	want := map[string]*CameraPTZ{"INVENTED0051": nil, "INVENTED0052": {Presets: true}}
	if got := axisReportedPTZ(details); !reflect.DeepEqual(got, want) {
		t.Fatalf("ptz = %+v, want only page two reported", got)
	}
	if dialsBefore["192.0.2.52"] != 2 {
		t.Fatalf("event dials before page two's ptz request = %d, want 2", dialsBefore["192.0.2.52"])
	}
	for _, host := range []string{"192.0.2.51", "192.0.2.52"} {
		found := false
		for _, stream := range details.Streams {
			found = found || strings.Contains(stream.URL, host)
		}
		if !found {
			t.Fatalf("no stream reported for %s among %d streams", host, len(details.Streams))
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
	cameras, err := executor.pollPage(context.Background(), targets, axisEventModeDisabled, len(targets))
	if err != nil {
		t.Fatalf("pollPage: %v", err)
	}

	const cutoff = 400 * time.Millisecond
	executor.budget = axisFleetBudget{deadline: time.Now().Add(cutoff)}
	executor.collectPTZBatch(cameras, executor.budget)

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
	executor.collectPTZBatch(cameras, executor.budget)
	if len(ptzTimeouts) != 0 {
		t.Fatalf("ptz requests = %v with a spent budget, want none", ptzTimeouts)
	}
}

// A camera whose rule binding sets a shorter timeout than the fleet default
// gets PTZ probes bounded by its own timeout.
func TestAxisPTZProbeUsesTheCameraTimeout(t *testing.T) {
	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
		"192.0.2.55": {serial: "INVENTED0055", mac: "02:00:5E:10:00:55", model: "Q3999-TEST"},
		"192.0.2.56": {serial: "INVENTED0056", mac: "02:00:5E:10:00:56", model: "Q3998-TEST"},
	}}
	ptzTimeouts := map[string]int{}
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if strings.HasSuffix(req.URL, axisParamPTZPath) {
				ptzTimeouts[req.URL] = req.TimeoutMS
				return nil, errors.New("invented: request timed out")
			}
			return fleet.handle(ctx, req)
		}, nil),
	})

	cfg := defaultConfig()
	cfg.Scheme = "https"
	cfg.RuleBindings = map[string]json.RawMessage{"rule-fast": json.RawMessage(`{"timeout_ms": 500}`)}
	executor := newBatchHTTPExecutor(cfg)
	targets := []axisTarget{
		{Host: "192.0.2.55", CredentialRuleID: "rule-fast"},
		{Host: "192.0.2.56", CredentialRuleID: "rule-fast"},
	}
	cameras, err := executor.pollPage(context.Background(), targets, axisEventModeDisabled, len(targets))
	if err != nil {
		t.Fatalf("pollPage: %v", err)
	}

	executor.budget = axisFleetBudget{deadline: time.Now().Add(time.Minute)}
	executor.collectPTZBatch(cameras, executor.budget)

	if len(ptzTimeouts) != 2 {
		t.Fatalf("ptz request timeouts = %v, want one per camera", ptzTimeouts)
	}
	for url, timeout := range ptzTimeouts {
		if timeout <= 0 || timeout > 500 {
			t.Fatalf("ptz request %s timeout = %dms, want at most the camera's 500ms", url, timeout)
		}
	}
}
