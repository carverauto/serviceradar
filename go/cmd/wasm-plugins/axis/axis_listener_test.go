package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// Every camera, account and event here is invented.
const (
	listenerMotion    = "tns1:VideoSource/MotionAlarm"
	listenerInput     = "tns1:Device/tnsaxis:IO/VirtualInput"
	listenerChallenge = `Digest realm="AXIS_INVENTED0001", nonce="invented-nonce", algorithm=SHA-256, qop="auth"`
	listenerStamp     = int64(1_767_225_600_000)
)

// listenerFleet asks for events from its first two cameras; the third is under
// a credential rule that keeps sampling.
func listenerFleet() map[string]any {
	config := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-21", "ip": "192.0.2.21", "mac": "02:00:5E:10:00:21", "credential_rule_id": "live"},
		{"uid": "sr:cam-22", "ip": "192.0.2.22", "credential_rule_id": "live"},
		{"uid": "sr:cam-23", "ip": "192.0.2.23", "credential_rule_id": "sampled"},
	}, false)
	template := config["template"].(map[string]any)
	template["collect_events"] = true
	template["rule_bindings"] = map[string]any{
		"live":    map[string]any{"event_mode": "listen_websocket"},
		"sampled": map[string]any{"event_mode": "pull_websocket"},
	}
	return config
}

// runListener calls the plugin's event entrypoint the way the agent does.
func runListener(t *testing.T, config, request map[string]any, handle sdk.LocalHTTPHandler) (cameraEventsDocument, sdk.LocalHostCapture) {
	t.Helper()
	request["schema"] = "serviceradar.camera_events_request.v1"
	merged := map[string]any{"_serviceradar_camera_events_request": request}
	for key, value := range config {
		merged[key] = value
	}
	raw, err := json.Marshal(merged)
	if err != nil {
		t.Fatal(err)
	}
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: raw, HTTPHandler: handle}, func() error {
		listen_camera_events()
		return nil
	})
	if err != nil {
		t.Fatalf("local host run: %v", err)
	}
	var document cameraEventsDocument
	if err := json.Unmarshal(capture.ResultJSON, &document); err != nil {
		t.Fatalf("result is not a camera events document: %v", err)
	}
	if document.Schema != "serviceradar.camera_events.v1" {
		t.Fatalf("schema = %q", document.Schema)
	}
	return document, capture
}

func planListener(t *testing.T, config map[string]any) []cameraEventsDeviceAnswer {
	t.Helper()
	document, capture := runListener(t, config, map[string]any{"action": "plan"}, nil)
	if document.FailureClass != "" || document.NextOffset != 0 {
		t.Fatalf("plan = %+v", document)
	}
	if strings.Contains(string(capture.ResultJSON), "invented-pass") {
		t.Fatal("the plan carries a password")
	}
	return document.Devices
}

func connectListener(t *testing.T, config map[string]any, device map[string]any, handle sdk.LocalHTTPHandler) cameraEventsDeviceAnswer {
	t.Helper()
	document, capture := runListener(t, config, map[string]any{"action": "connect", "devices": []any{device}}, handle)
	if len(document.Devices) != 1 || document.Devices[0].ID != device["id"] || len(capture.TelemetryJSON) != 0 {
		t.Fatalf("connect = %+v", document)
	}
	return document.Devices[0]
}

func listenerEvent(topic, key string, data map[string]any, seconds int64) string {
	message := map[string]any{"data": data}
	if key != "" {
		message["source"] = map[string]any{"port": key}
	}
	raw, _ := json.Marshal(map[string]any{
		"apiVersion": "1.0",
		"method":     "events:notify",
		"params": map[string]any{"notification": map[string]any{
			"topic": topic, "timestamp": listenerStamp + seconds*1000, "message": message,
		}},
	})
	return string(raw)
}

// listenedEvent is one event as the agent receives it.
type listenedEvent struct {
	ID     string
	Topic  string
	Data   map[string]any
	Device string
	Host   string
}

func readListener(t *testing.T, state string, messages ...string) (string, []listenedEvent) {
	t.Helper()
	document, capture := runListener(t, nil, map[string]any{"action": "events", "devices": []any{
		map[string]any{"id": "192.0.2.21", "state": state, "messages": messages},
	}}, nil)
	if len(document.Devices) != 1 || document.Devices[0].FailureClass != "" {
		t.Fatalf("events = %+v", document)
	}
	return document.Devices[0].State, listenedEvents(t, capture)
}

func listenedEvents(t *testing.T, capture sdk.LocalHostCapture) []listenedEvent {
	t.Helper()
	var events []listenedEvent
	for _, raw := range capture.TelemetryJSON {
		var batch struct {
			Records []struct {
				Payload json.RawMessage `json:"payload"`
			} `json:"records"`
		}
		if err := json.Unmarshal(raw, &batch); err != nil {
			t.Fatal(err)
		}
		for _, record := range batch.Records {
			var event struct {
				ID       string         `json:"id"`
				Device   map[string]any `json:"device"`
				Unmapped struct {
					Host    string `json:"camera_host"`
					Payload struct {
						Params struct {
							Notification struct {
								Topic   string `json:"topic"`
								Message struct {
									Data map[string]any `json:"data"`
								} `json:"message"`
							} `json:"notification"`
						} `json:"params"`
					} `json:"axis_ws_payload"`
				} `json:"unmapped"`
			}
			if json.Unmarshal(record.Payload, &event) != nil || event.Unmapped.Payload.Params.Notification.Topic == "" {
				continue // a metric
			}
			uid, _ := event.Device["uid"].(string)
			notification := event.Unmapped.Payload.Params.Notification
			events = append(events, listenedEvent{
				ID: event.ID, Topic: notification.Topic, Data: notification.Message.Data, Device: uid, Host: event.Unmapped.Host,
			})
		}
	}
	return events
}

func activeValues(events []listenedEvent) []string {
	values := make([]string, 0, len(events))
	for _, event := range events {
		values = append(values, fmt.Sprint(event.Data["active"]))
	}
	return values
}

func connectedListenerState(t *testing.T) string {
	t.Helper()
	config := listenerFleet()
	device := map[string]any{"id": "192.0.2.21", "locator": planListener(t, config)[0].Locator, "challenge": listenerChallenge}
	return connectListener(t, config, device, newFakeAxisCamera(nil).handle).State
}

func TestAxisListenerPlansOnlyCamerasThatListen(t *testing.T) {
	devices := planListener(t, listenerFleet())
	hosts := make([]string, 0, len(devices))
	for _, device := range devices {
		hosts = append(hosts, device.ID)
		if device.URL != "wss://"+device.ID+"/vapix/ws-data-stream?sources=events" || !device.InsecureSkipVerify {
			t.Errorf("device = %+v", device)
		}
	}
	if !slices.Equal(hosts, []string{"192.0.2.21", "192.0.2.22"}) {
		t.Fatalf("planned hosts = %v", hosts)
	}

	config := listenerFleet()
	config["template"].(map[string]any)["collect_events"] = false
	if devices := planListener(t, config); len(devices) != 0 {
		t.Fatalf("planned %d devices with event collection off", len(devices))
	}
}

func TestAxisListenerPlansALargeFleetInPages(t *testing.T) {
	items := make([]map[string]any, 0, axisListenerPlanPage+5)
	for i := range axisListenerPlanPage + 5 {
		items = append(items, map[string]any{"ip": fmt.Sprintf("198.18.%d.%d", i/250, i%250+1)})
	}
	installNativeHostABI(t, &nativeHostABIHooks{getTargetPage: paginatedTargetPageHandler(items)})
	config := multiCameraEnvelope(nil, false)
	template := config["template"].(map[string]any)
	template["collect_events"], template["event_mode"] = true, "listen_websocket"
	config["inputs"] = []map[string]any{
		{"name": "cameras", "entity": "devices", "delivery": "paginated", "item_count": len(items), "items": []any{}},
	}

	planned := map[string]bool{}
	offset, pages := 0, 0
	for {
		document, _ := runListener(t, config, map[string]any{"action": "plan", "offset": offset}, nil)
		if document.FailureClass != "" {
			t.Fatalf("plan at %d = %q", offset, document.FailureClass)
		}
		pages++
		for _, device := range document.Devices {
			planned[device.ID] = true
		}
		if document.NextOffset <= offset {
			break
		}
		offset = document.NextOffset
	}
	if len(planned) != len(items) || pages != 2 {
		t.Fatalf("planned %d of %d cameras in %d pages", len(planned), len(items), pages)
	}
}

func TestAxisListenerLogsInAndSubscribes(t *testing.T) {
	config := listenerFleet()
	locator := planListener(t, config)[0].Locator
	camera := newFakeAxisCamera(nil)
	device := map[string]any{"id": "192.0.2.21", "locator": locator, "challenge": listenerChallenge}
	answer := connectListener(t, config, device, camera.handle)
	header := answer.Headers["Authorization"]
	if answer.FailureClass != "" || !strings.HasPrefix(header, "Digest ") ||
		!strings.Contains(header, `uri="/vapix/ws-data-stream?sources=events"`) || !strings.Contains(header, "invented-nonce") {
		t.Fatalf("answer = %+v", answer)
	}
	if len(answer.Messages) != 1 || !strings.Contains(answer.Messages[0], `"events:configure"`) {
		t.Fatalf("messages = %v", answer.Messages)
	}
	if strings.Contains(answer.State, "invented-pass") || !strings.Contains(answer.State, "INVENTED0001") {
		t.Fatalf("state = %s", answer.State)
	}

	// The camera is known now, so a reconnect asks it nothing.
	asked := len(camera.requests)
	device["state"] = answer.State
	if again := connectListener(t, config, device, camera.handle); again.State != answer.State || len(camera.requests) != asked {
		t.Fatalf("reconnect sent %v and left state %s", camera.requests[asked:], again.State)
	}

	device["challenge"] = `Basic realm="invented"`
	if basic := connectListener(t, config, device, camera.handle); !strings.HasPrefix(basic.Headers["Authorization"], "Basic ") {
		t.Fatalf("answer to a Basic challenge = %+v", basic)
	}
}

func TestAxisListenerSubscribesARadarToRadarEvents(t *testing.T) {
	config := listenerFleet()
	camera := newFakeAxisCamera(map[string]fakeAxisRoute{
		wantAxisDeviceInfoGet: {status: http.StatusOK, body: "SerialNumber=INVENTED0001\nProdType=Security Radar\n"},
	})
	answer := connectListener(t, config, map[string]any{
		"id": "192.0.2.21", "locator": planListener(t, config)[0].Locator, "challenge": listenerChallenge,
	}, camera.handle)
	want := map[string]any{
		"apiVersion": "1.0",
		"method":     "events:configure",
		"params": map[string]any{"eventFilterList": []any{
			map[string]any{"topicFilter": "tnsaxis:RadarSource//."},
			map[string]any{"topicFilter": "tns1:Device/tnsaxis:HardwareFailure/RadarFailure"},
		}},
	}
	if len(answer.Messages) != 1 {
		t.Fatalf("messages = %v", answer.Messages)
	}
	var got map[string]any
	if err := json.Unmarshal([]byte(answer.Messages[0]), &got); err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("message = %s, want %v", answer.Messages[0], want)
	}
}

func TestAxisListenerReportsARefusedLogin(t *testing.T) {
	refuse := func(context.Context, sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		return &sdk.HTTPResponse{Status: http.StatusUnauthorized, Headers: map[string]string{"WWW-Authenticate": listenerChallenge}}, nil
	}
	config := listenerFleet()
	device := map[string]any{"id": "192.0.2.21", "locator": planListener(t, config)[0].Locator, "challenge": listenerChallenge}
	if answer := connectListener(t, config, device, refuse); answer.FailureClass != "authentication" || len(answer.Headers) != 0 {
		t.Fatalf("answer = %+v", answer)
	}

	template := config["template"].(map[string]any)
	delete(template, "username")
	delete(template, "password")
	if answer := connectListener(t, config, device, refuse); answer.FailureClass != "authentication" {
		t.Fatalf("answer without credentials = %+v", answer)
	}
}

func TestAxisListenerSendsActiveStatesFirstAndThenChanges(t *testing.T) {
	state := connectedListenerState(t)
	replay := []string{
		`{"apiVersion":"1.0","method":"events:configure","data":{}}`,
		listenerEvent(listenerMotion, "1", map[string]any{"active": "1"}, 0),
		listenerEvent(listenerInput, "1", map[string]any{"active": "0"}, 0),
		listenerEvent(listenerInput, "2", map[string]any{"active": "0"}, 0),
	}
	state, first := readListener(t, state, replay...)
	if !slices.Equal(activeValues(first), []string{"1"}) || first[0].Topic != listenerMotion {
		t.Fatalf("first connection sent %+v", first)
	}
	if first[0].Device != "axis:camera:INVENTED0001" || first[0].Host != "192.0.2.21" {
		t.Fatalf("event = %+v", first[0])
	}

	// A short alarm starts and ends within one batch; both are events.
	state, alarm := readListener(t, state,
		listenerEvent(listenerInput, "1", map[string]any{"active": "1"}, 10),
		listenerEvent(listenerInput, "1", map[string]any{"active": "0"}, 11))
	if !slices.Equal(activeValues(alarm), []string{"1", "0"}) || alarm[0].ID == alarm[1].ID {
		t.Fatalf("a short alarm sent %+v", alarm)
	}

	// Reconnected: motion ended and input 2 began in the meantime. Input 1 is
	// as it was, although the camera gives its rest state a new time.
	state, changed := readListener(t, state,
		listenerEvent(listenerMotion, "1", map[string]any{"active": "0"}, 20),
		listenerEvent(listenerInput, "1", map[string]any{"active": "0"}, 21),
		listenerEvent(listenerInput, "2", map[string]any{"active": "1"}, 22))
	if !slices.Equal(activeValues(changed), []string{"0", "1"}) || changed[0].Topic != listenerMotion {
		t.Fatalf("a reconnect sent %+v", changed)
	}

	// An alarm that ended and began again while disconnected is a new alarm.
	_, again := readListener(t, state, listenerEvent(listenerInput, "2", map[string]any{"active": "1"}, 30))
	if len(again) != 1 {
		t.Fatalf("a new alarm sent %+v", again)
	}
}

func TestAxisListenerKeepsEventIDsWhenItsStateIsLost(t *testing.T) {
	alarm := listenerEvent(listenerMotion, "1", map[string]any{"active": "1"}, 0)
	_, before := readListener(t, connectedListenerState(t), alarm)
	_, after := readListener(t, connectedListenerState(t), alarm)
	if len(before) != 1 || len(after) != 1 || before[0].ID != after[0].ID {
		t.Fatalf("events = %+v and %+v", before, after)
	}
}

func TestAxisListenerSendsEventsWithoutAState(t *testing.T) {
	reading := func(seconds int64) string {
		return listenerEvent("tns1:Device/tnsaxis:Status/Temperature", "1", map[string]any{"degrees": "41"}, seconds)
	}
	state, first := readListener(t, connectedListenerState(t), reading(0))
	state, repeated := readListener(t, state, reading(0))
	_, later := readListener(t, state, reading(5))
	if len(first) != 1 || len(repeated) != 0 || len(later) != 1 {
		t.Fatalf("sent %d, %d and %d events", len(first), len(repeated), len(later))
	}
}

func TestAxisListenerBoundsWhatItRemembers(t *testing.T) {
	state := decodeAxisListenerState(connectedListenerState(t))
	for i := range axisListenerMaxSeen {
		state.Seen[fmt.Sprintf("%016x", i)] = strings.Repeat("0", 16)
	}
	next, events := readListener(t, state.encode(), listenerEvent(listenerMotion, "1", map[string]any{"active": "0"}, 0))
	if len(events) != 1 {
		t.Fatal("a state that is not remembered was dropped")
	}
	if len(decodeAxisListenerState(next).Seen) != axisListenerMaxSeen || len(next) > 128*1024 {
		t.Fatalf("state grew to %d bytes", len(next))
	}
}

func TestAxisListenerForgetsStatesOfAReplacedCamera(t *testing.T) {
	alarm := listenerEvent(listenerMotion, "1", map[string]any{"active": "1"}, 0)
	state, before := readListener(t, connectedListenerState(t), alarm)

	config := listenerFleet()
	camera := newFakeAxisCamera(map[string]fakeAxisRoute{
		wantAxisDeviceInfoGet: {status: http.StatusOK, body: "SerialNumber=INVENTED0002\n"},
	})
	answer := connectListener(t, config, map[string]any{
		"id": "192.0.2.21", "locator": planListener(t, config)[0].Locator, "state": state,
		"challenge": strings.Replace(listenerChallenge, "INVENTED0001", "INVENTED0002", 1),
	}, camera.handle)
	_, after := readListener(t, answer.State, alarm)
	if len(before) != 1 || len(after) != 1 || after[0].Device != "axis:camera:INVENTED0002" || after[0].ID == before[0].ID {
		t.Fatalf("events = %+v and %+v", before, after)
	}
}

func TestAxisListenerReportsARefusedSubscription(t *testing.T) {
	document, capture := runListener(t, nil, map[string]any{"action": "events", "devices": []any{
		map[string]any{"id": "192.0.2.21", "messages": []string{`{"apiVersion":"1.0","error":{"code":2100,"message":"invented"}}`}},
		map[string]any{"id": "192.0.2.22", "messages": []string{listenerEvent(listenerMotion, "1", map[string]any{"active": "1"}, 0)}},
	}}, nil)
	if len(document.Devices) != 2 || document.Devices[0].FailureClass != "unsupported" || document.Devices[1].FailureClass != "" {
		t.Fatalf("document = %+v", document)
	}
	if len(listenedEvents(t, capture)) != 1 {
		t.Fatal("one refused camera held back the events of another")
	}
}

// Every poll reads the unchanged states again. Core stores an event id once.
func TestAxisListenerAndSamplingGiveAStateTheSameID(t *testing.T) {
	original := axisEventWebSocketConnect
	t.Cleanup(func() { axisEventWebSocketConnect = original })
	alarm := listenerEvent(listenerMotion, "1", map[string]any{"active": "1"}, 0)
	axisEventWebSocketConnect = func(string, map[string]string, time.Duration, bool) (axisEventWebSocket, error) {
		return &scriptedAxisWebSocket{responses: [][]byte{[]byte(alarm)}}, nil
	}
	config := axisConfig(true)
	config["collect_events"] = true

	var events []listenedEvent
	for range 2 {
		events = append(events, listenedEvents(t, runAxisCheck(t, config, newFakeAxisCamera(nil)))...)
	}
	_, listened := readListener(t, connectedListenerState(t), alarm)
	events = append(events, listened...)
	if len(events) != 3 || events[0].ID != events[1].ID || events[0].ID != events[2].ID {
		t.Fatalf("events = %+v", events)
	}
	if events[0].Device != "axis:camera:INVENTED0001" {
		t.Fatalf("device = %q", events[0].Device)
	}
}

func TestAxisListenerStatusOfCamerasSharingAHostIsKeptApartByHTTPPort(t *testing.T) {
	config := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-8443", "ip": "192.0.2.45", "credential_rule_id": "rule-8443"},
		{"uid": "sr:cam-9443", "ip": "192.0.2.45", "credential_rule_id": "rule-9443"},
	}, false)
	template := config["template"].(map[string]any)
	template["collect_events"] = true
	template["rule_bindings"] = map[string]any{
		"rule-8443": map[string]any{"event_mode": "listen_websocket", "http_port": 8443},
		"rule-9443": map[string]any{"event_mode": "listen_websocket", "http_port": 9443},
	}
	devices := planListener(t, config)
	if len(devices) != 2 || devices[0].ID == devices[1].ID {
		t.Fatalf("planned devices = %+v, want two with distinct ids", devices)
	}

	status, err := json.Marshal(map[string]any{
		"_serviceradar_camera_events_status": map[string]any{
			"schema":  cameraEventsStatusSchemaV1,
			"planned": true,
			"devices": []any{map[string]any{"id": devices[0].ID, "failure_class": cameraEventsFailureConnectionLost}},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	report := parseAxisListenerReport(status)

	raw, err := json.Marshal(config)
	if err != nil {
		t.Fatal(err)
	}
	baseCfg, batch, err := decodeTargets(raw)
	if err != nil || len(batch.Targets) != 2 {
		t.Fatalf("decodeTargets = %+v, %v", batch.Targets, err)
	}
	var states []string
	for _, target := range batch.Targets {
		cfg, err := resolveTargetConfig(baseCfg, target)
		if err != nil {
			t.Fatal(err)
		}
		cfg.listeners = report
		details := ResultDetails{CameraDescriptors: []CameraDescriptor{{Metadata: map[string]interface{}{}}}}
		attachAxisListener(&details, cfg)
		state, _ := details.CameraDescriptors[0].Metadata["event_listener"].(string)
		states = append(states, state)
	}
	if states[0] != axisListenerDisconnected || states[1] != axisListenerConnected {
		t.Fatalf("listener states = %v, want the 8443 camera disconnected and the 9443 camera connected", states)
	}
}
