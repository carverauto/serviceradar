package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// axisHostDefaultWait is what the agent waits on a websocket call whose
// timeout, in the whole milliseconds the host is given, is zero.
const axisHostDefaultWait = 2 * time.Second

// quietAxisEventWebSocket is a camera with nothing to say: every read waits out
// its whole timeout, as the host counts it.
type quietAxisEventWebSocket struct{}

func (quietAxisEventWebSocket) Send([]byte, time.Duration) error { return nil }

func (quietAxisEventWebSocket) Recv(_ []byte, timeout time.Duration) (int, error) {
	wait := timeout.Truncate(time.Millisecond)
	if wait <= 0 {
		wait = axisHostDefaultWait
	}
	time.Sleep(wait)
	return 0, errors.New("invented: read timed out")
}

func (quietAxisEventWebSocket) Close() error { return nil }

const axisTalkativeHost = "192.0.2.80"

// axisQuietFleet is a fleet of quiet cameras followed by one with an event.
// Zero batchSize and concurrency keep the plugin defaults; slowPTZHost, when
// set, never answers its PTZ request. With namedInputs the host pages the
// quiet cameras and the talkative one as two named device inputs, beside an
// input of another entity.
type axisQuietFleet struct {
	quiet       int
	batchSize   int
	concurrency int
	slowPTZHost string
	namedInputs bool
}

// axisQuietFleetRun polls the fleet with events on. It returns the run's
// details, the hosts that were asked for PTZ, the hosts whose events arrived
// and how long the run took.
func axisQuietFleetRun(t *testing.T, batched bool, shape axisQuietFleet) (ResultDetails, map[string]bool, []string, time.Duration) {
	t.Helper()
	origDial := axisEventWebSocketConnect
	t.Cleanup(func() { axisEventWebSocketConnect = origDial })
	axisEventWebSocketConnect = func(wsURL string, _ map[string]string, _ time.Duration, _ bool) (axisEventWebSocket, error) {
		if parsed, err := url.Parse(wsURL); err == nil && parsed.Hostname() == axisTalkativeHost {
			return &scriptedAxisWebSocket{responses: [][]byte{
				[]byte(`{"apiVersion":"1.0","method":"events:configure","data":{}}`),
				[]byte(`{"apiVersion":"1.0","method":"events:notify","params":{"notification":{"topic":"tns1:VideoSource/Motion","timestamp":1767225600000}}}`),
			}}, nil
		}
		return quietAxisEventWebSocket{}, nil
	}

	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{}}
	var targets []map[string]any
	for i := 80 - shape.quiet; i <= 80; i++ {
		host := fmt.Sprintf("192.0.2.%d", i)
		fleet.cameras[host] = fleetMockCamera{
			serial: fmt.Sprintf("INVENTED00%d", i),
			mac:    fmt.Sprintf("02:00:5E:10:00:%d", i),
			model:  "Q3999-TEST",
		}
		targets = append(targets, map[string]any{"uid": fmt.Sprintf("sr:cam-%d", i), "ip": host})
	}

	var mu sync.Mutex
	asked := map[string]bool{}
	handle := func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		parsed, err := url.Parse(req.URL)
		if err != nil {
			return nil, err
		}
		if parsed.RequestURI() == axisParamPTZPath {
			mu.Lock()
			asked[parsed.Hostname()] = req.TimeoutMS > 0
			mu.Unlock()
			if parsed.Hostname() == shape.slowPTZHost {
				time.Sleep(time.Duration(req.TimeoutMS) * time.Millisecond)
				return nil, errors.New("invented: request timed out")
			}
			return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte("root.Properties.PTZ.PTZ=no\n")}, nil
		}
		return fleet.handle(ctx, req)
	}
	hooks := &nativeHostABIHooks{httpRequestBatch: batchHTTPHandlerFromSingle(handle, nil)}
	if !batched {
		hooks.httpRequestBatch = func(_, _ []byte) int32 { return hostErrCodeDenied }
	}
	env := multiCameraEnvelope(targets, false)
	if shape.namedInputs {
		byInput := map[string][]map[string]any{"quiet": targets[:shape.quiet], "talkative": targets[shape.quiet:]}
		hooks.getTargetPage = func(reqBytes, respBuf []byte) int32 {
			var req targetPageRequestPayload
			if err := json.Unmarshal(reqBytes, &req); err != nil {
				return hostErrCodeInvalid
			}
			return paginatedTargetPageHandler(byInput[req.InputName])(reqBytes, respBuf)
		}
		env["inputs"] = []map[string]any{
			{"name": "uplinks", "entity": "interfaces", "items": []map[string]any{{"uid": "sr:if-1"}}},
			{"name": "quiet", "entity": "devices", "delivery": "paginated", "item_count": shape.quiet, "items": []any{}},
			{"name": "talkative", "entity": "devices", "delivery": "paginated", "item_count": 1, "items": []any{}},
		}
	}
	installNativeHostABI(t, hooks)

	env["template"].(map[string]any)["collect_events"] = true
	if shape.batchSize > 0 {
		env["template"].(map[string]any)["batch_size"] = shape.batchSize
	}
	if shape.concurrency > 0 {
		env["template"].(map[string]any)["http_batch_concurrency"] = shape.concurrency
	}
	raw, err := json.Marshal(env)
	if err != nil {
		t.Fatalf("marshal config: %v", err)
	}
	started := time.Now()
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: raw, HTTPHandler: handle}, func() error {
		run_check()
		return nil
	})
	elapsed := time.Since(started)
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

	var eventHosts []string
	for _, rawBatch := range capture.TelemetryJSON {
		var batch struct {
			Source  sdk.TelemetrySource `json:"source"`
			Records []struct {
				PayloadKind string `json:"payload_kind"`
			} `json:"records"`
		}
		if err := json.Unmarshal(rawBatch, &batch); err != nil {
			t.Fatalf("decode telemetry batch: %v", err)
		}
		for _, record := range batch.Records {
			if record.PayloadKind == sdk.SignalSchemaPayloadKindOCSFEvent {
				eventHosts = append(eventHosts, batch.Source.SourceInstance)
			}
		}
	}
	return details, asked, eventHosts, elapsed
}

// Quiet cameras whose event reads use their whole windows still leave the PTZ
// pass its share of the run, in both the batched and the sequential fleet poll.
func TestAxisPTZQuietEventCamerasStillReportPTZ(t *testing.T) {
	for _, batched := range []bool{true, false} {
		t.Run(fmt.Sprintf("batched=%v", batched), func(t *testing.T) {
			details, asked, eventHosts, elapsed := axisQuietFleetRun(t, batched, axisQuietFleet{quiet: 10})

			if len(asked) != 11 {
				t.Fatalf("ptz asked of %d cameras (%v), want all 11", len(asked), asked)
			}
			for host, withTime := range asked {
				if !withTime {
					t.Fatalf("ptz request to %s had no time left", host)
				}
			}
			if len(details.CameraDescriptors) != 11 {
				t.Fatalf("descriptors = %d, want 11", len(details.CameraDescriptors))
			}
			for _, descriptor := range details.CameraDescriptors {
				if !reflect.DeepEqual(descriptor.PTZ, &CameraPTZ{}) {
					t.Fatalf("camera %s ptz = %+v, want a fixed-camera report", descriptor.CameraID, descriptor.PTZ)
				}
			}
			if strings.Join(eventHosts, ",") != axisTalkativeHost {
				t.Fatalf("events from %v, want the one from %s", eventHosts, axisTalkativeHost)
			}
			if limit := axisFleetRunBudget + 500*time.Millisecond; elapsed > limit {
				t.Fatalf("run took %v, want within %v", elapsed, limit)
			}
		})
	}
}

// A page of quiet cameras shares the event time with the cameras on the pages
// after it, so the camera alone on the second page still has its events read.
func TestAxisFleetQuietFirstPageLeavesTheNextPageEventTime(t *testing.T) {
	details, asked, eventHosts, elapsed := axisQuietFleetRun(t, true, axisQuietFleet{quiet: 10, batchSize: 10})

	if strings.Join(eventHosts, ",") != axisTalkativeHost {
		t.Fatalf("events from %v, want the one from %s on page two", eventHosts, axisTalkativeHost)
	}
	if len(asked) != 11 || len(details.CameraDescriptors) != 11 {
		t.Fatalf("ptz asked of %d and descriptors for %d cameras, want 11 each", len(asked), len(details.CameraDescriptors))
	}
	if limit := axisFleetRunBudget + 500*time.Millisecond; elapsed > limit {
		t.Fatalf("run took %v, want within %v", elapsed, limit)
	}
}

// A page followed by another takes its PTZ time from the PTZ reserve, so a
// slow PTZ answer on a full page of quiet cameras still leaves the camera on
// the last page its share of the event time.
func TestAxisFleetSlowPTZOnQuietPageLeavesTheNextPageEventTime(t *testing.T) {
	details, _, eventHosts, elapsed := axisQuietFleetRun(t, true, axisQuietFleet{
		quiet: 32, batchSize: 32, concurrency: 32, slowPTZHost: "192.0.2.48",
	})

	if strings.Join(eventHosts, ",") != axisTalkativeHost {
		t.Fatalf("events from %v, want the one from %s on page two", eventHosts, axisTalkativeHost)
	}
	if len(details.CameraDescriptors) != 33 {
		t.Fatalf("descriptors = %d, want 33", len(details.CameraDescriptors))
	}
	if limit := axisFleetRunBudget + 500*time.Millisecond; elapsed > limit {
		t.Fatalf("run took %v, want within %v", elapsed, limit)
	}
}

// Cameras paged as separate named device inputs share the event time as one
// fleet, so the quiet cameras of the first input leave the camera of the
// second its share.
func TestAxisFleetQuietFirstInputLeavesTheNextInputEventTime(t *testing.T) {
	details, _, eventHosts, elapsed := axisQuietFleetRun(t, true, axisQuietFleet{quiet: 9, namedInputs: true})

	if strings.Join(eventHosts, ",") != axisTalkativeHost {
		t.Fatalf("events from %v, want the one from %s in the second input", eventHosts, axisTalkativeHost)
	}
	if len(details.CameraDescriptors) != 10 {
		t.Fatalf("descriptors = %d, want 10", len(details.CameraDescriptors))
	}
	if limit := axisFleetRunBudget + 500*time.Millisecond; elapsed > limit {
		t.Fatalf("run took %v, want within %v", elapsed, limit)
	}
}
