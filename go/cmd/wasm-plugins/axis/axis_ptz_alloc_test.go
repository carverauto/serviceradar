package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"reflect"
	"sort"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// Without events read over the WebSocket there is no event time to protect, so
// a page followed by another may wait 300 ms for a PTZ answer.
func TestAxisPTZWithoutEventsANonFinalPageWaitsForASlowAnswer(t *testing.T) {
	answer := axisMechanicalPTZ + axisPTZSupport("false", "false", "false", "true")
	details, timeouts, _ := axisTwoPageFleet(t, false, func(_ string, timeoutMS int) (*sdk.HTTPResponse, error) {
		const takes = 300 * time.Millisecond
		if wait := time.Duration(timeoutMS) * time.Millisecond; wait < takes {
			time.Sleep(wait)
			return nil, errors.New("invented: request timed out")
		}
		time.Sleep(takes)
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(answer)}, nil
	})

	want := map[string]*CameraPTZ{"INVENTED0051": {Presets: true}, "INVENTED0052": {Presets: true}}
	if got := axisReportedPTZ(details); !reflect.DeepEqual(got, want) {
		t.Fatalf("ptz = %+v (timeouts %v), want both pages reported", got, timeouts)
	}
}

// A page with more cameras than its PTZ time can give 50 ms each asks only as
// many as fit, from the camera the start is drawn at, wrapping round the page.
func TestAxisPTZPassTooShortForThePageAsksTheCamerasThatFit(t *testing.T) {
	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{}}
	var targets []axisTarget
	for i := 60; i < 70; i++ {
		host := fmt.Sprintf("192.0.2.%d", i)
		fleet.cameras[host] = fleetMockCamera{
			serial: fmt.Sprintf("INVENTED00%d", i),
			mac:    fmt.Sprintf("02:00:5E:10:00:%d", i),
			model:  "Q3999-TEST",
		}
		targets = append(targets, axisTarget{Host: host})
	}
	asked := map[string]int{}
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if parsed, err := url.Parse(req.URL); err == nil && parsed.RequestURI() == axisParamPTZPath {
				asked[parsed.Hostname()] = req.TimeoutMS
				return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte("root.Properties.PTZ.PTZ=no\n")}, nil
			}
			return fleet.handle(ctx, req)
		}, nil),
	})
	origFirst := axisPTZFirstCamera
	t.Cleanup(func() { axisPTZFirstCamera = origFirst })

	cfg := defaultConfig()
	cfg.Scheme = "https"
	cfg.HTTPBatchConcurrency = 1
	executor := newBatchHTTPExecutor(cfg)
	cameras, err := executor.pollPage(context.Background(), targets, axisEventModeDisabled, len(targets))
	if err != nil {
		t.Fatalf("pollPage: %v", err)
	}

	for _, tc := range []struct {
		first int
		want  []string
	}{
		{first: 3, want: []string{"192.0.2.63", "192.0.2.64", "192.0.2.65", "192.0.2.66"}},
		{first: 8, want: []string{"192.0.2.60", "192.0.2.61", "192.0.2.68", "192.0.2.69"}},
	} {
		axisPTZFirstCamera = func(int) int { return tc.first }
		clear(asked)
		executor.collectPTZBatch(cameras, axisFleetBudget{deadline: time.Now().Add(220 * time.Millisecond)})

		var got []string
		for host, timeoutMS := range asked {
			if timeoutMS < 50 {
				t.Fatalf("first=%d: ptz timeouts %v, want at least 50ms each", tc.first, asked)
			}
			got = append(got, host)
		}
		sort.Strings(got)
		if !reflect.DeepEqual(got, tc.want) {
			t.Fatalf("first=%d: asked %v, want %v", tc.first, got, tc.want)
		}
	}
}

// A trailing device input the envelope announces as empty is not another page,
// so the cameras before it are the last page and their PTZ pass may use the
// time left in the run rather than the quarter a page followed by another gets.
func TestAxisPTZKnownEmptyTrailingInputLeavesTheLastPageItsTime(t *testing.T) {
	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
		"192.0.2.91": {serial: "INVENTED0091", mac: "02:00:5E:10:00:91", model: "Q3999-TEST"},
		"192.0.2.92": {serial: "INVENTED0092", mac: "02:00:5E:10:00:92", model: "Q3998-TEST"},
	}}
	cams := []map[string]any{
		{"uid": "sr:cam-91", "ip": "192.0.2.91"},
		{"uid": "sr:cam-92", "ip": "192.0.2.92"},
	}
	byInput := map[string][]map[string]any{"cameras": cams, "spares": nil}
	timeouts := map[string]int{}
	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage: func(reqBytes, respBuf []byte) int32 {
			var req targetPageRequestPayload
			if err := json.Unmarshal(reqBytes, &req); err != nil {
				return hostErrCodeInvalid
			}
			return paginatedTargetPageHandler(byInput[req.InputName])(reqBytes, respBuf)
		},
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if parsed, err := url.Parse(req.URL); err == nil && parsed.RequestURI() == axisParamPTZPath {
				timeouts[parsed.Hostname()] = req.TimeoutMS
				return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte("root.Properties.PTZ.PTZ=no\n")}, nil
			}
			return fleet.handle(ctx, req)
		}, nil),
	})

	env := multiCameraEnvelope(cams, false)
	env["template"].(map[string]any)["collect_events"] = false
	env["inputs"] = []map[string]any{
		{"name": "uplinks", "entity": "interfaces", "items": []map[string]any{{"uid": "sr:if-1"}}},
		{"name": "cameras", "entity": "devices", "delivery": "paginated", "item_count": len(cams), "items": []any{}},
		{"name": "spares", "entity": "devices", "delivery": "paginated", "item_count": 0, "items": []any{}},
	}

	_, status, summary, details := runFleetCheck(t, fleet, env)
	if status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", status, summary)
	}
	if len(details.CameraDescriptors) != 2 {
		t.Fatalf("descriptors = %d, want 2", len(details.CameraDescriptors))
	}
	quarter := int(axisFleetRunBudget.Milliseconds()) / 4
	for _, host := range []string{"192.0.2.91", "192.0.2.92"} {
		if timeouts[host] <= quarter {
			t.Fatalf("ptz timeouts %v, want each above a quarter of the %v run", timeouts, axisFleetRunBudget)
		}
	}
}

// With events read over the WebSocket, one-camera pages share the PTZ reserve
// equally, so seven cameras that each take 120 ms to answer all report: the
// 840 ms they need together fits in the one-second reserve.
func TestAxisPTZOneCameraPagesShareTheReserve(t *testing.T) {
	origDial := axisEventWebSocketConnect
	t.Cleanup(func() { axisEventWebSocketConnect = origDial })
	axisEventWebSocketConnect = func(string, map[string]string, time.Duration, bool) (axisEventWebSocket, error) {
		return &stubAxisEventWebSocket{}, nil
	}

	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{}}
	var items []map[string]any
	want := map[string]*CameraPTZ{}
	for i := 101; i <= 107; i++ {
		host := fmt.Sprintf("192.0.2.%d", i)
		serial := fmt.Sprintf("INVENTED0%d", i)
		fleet.cameras[host] = fleetMockCamera{serial: serial, mac: fmt.Sprintf("02:00:5E:10:01:%02d", i-100), model: "Q3999-TEST"}
		items = append(items, map[string]any{"uid": fmt.Sprintf("sr:cam-%d", i), "ip": host})
		want[serial] = &CameraPTZ{Presets: true}
	}
	answer := axisMechanicalPTZ + axisPTZSupport("false", "false", "false", "true")
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if parsed, err := url.Parse(req.URL); err == nil && parsed.RequestURI() == axisParamPTZPath {
				const takes = 120 * time.Millisecond
				if wait := time.Duration(req.TimeoutMS) * time.Millisecond; wait < takes {
					time.Sleep(wait)
					return nil, errors.New("invented: request timed out")
				}
				time.Sleep(takes)
				return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(answer)}, nil
			}
			return fleet.handle(ctx, req)
		}, nil),
	})

	env := multiCameraEnvelope(items, false)
	template := env["template"].(map[string]any)
	template["batch_size"] = 1
	template["collect_events"] = true

	_, status, summary, details := runFleetCheck(t, fleet, env)
	if status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", status, summary)
	}
	if got := axisReportedPTZ(details); !reflect.DeepEqual(got, want) {
		t.Fatalf("ptz = %+v, want all seven cameras reported", got)
	}
}
