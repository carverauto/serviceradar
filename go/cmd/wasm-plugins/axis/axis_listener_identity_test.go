package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"reflect"
	"strings"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// viewerAxisCamera refuses getAllProperties with a bare 401, as a camera does
// for an account that may not read it, and answers getAllUnrestrictedProperties.
// Once serial is set, getAllProperties answers with it; while down is set, the
// camera fails every request with a server error.
type viewerAxisCamera struct {
	serial   string
	prodType string
	down     bool
}

func (c *viewerAxisCamera) handle(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
	parsed, err := url.Parse(req.URL)
	if err != nil {
		return nil, err
	}
	if req.Method != http.MethodPost || parsed.Path != "/axis-cgi/basicdeviceinfo.cgi" {
		return &sdk.HTTPResponse{Status: http.StatusNotFound}, nil
	}
	if c.down {
		return &sdk.HTTPResponse{Status: http.StatusServiceUnavailable}, nil
	}
	prodType := c.prodType
	if prodType == "" {
		prodType = "Network Camera"
	}
	body := string(req.Body)
	switch {
	case strings.Contains(body, `"getAllUnrestrictedProperties"`):
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"data":{"propertyList":{"ProdType":"` + prodType + `"}}}`)}, nil
	case strings.Contains(body, `"getAllProperties"`) && c.serial != "":
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(
			`{"data":{"propertyList":{"SerialNumber":"` + c.serial + `","ProdType":"Network Camera"}}}`)}, nil
	default:
		return &sdk.HTTPResponse{Status: http.StatusUnauthorized}, nil
	}
}

func listenedDevice(t *testing.T, state string) string {
	t.Helper()
	_, events := readListener(t, state, listenerEvent(listenerMotion, "1", map[string]any{"active": "1"}, 0))
	if len(events) != 1 {
		t.Fatalf("events = %+v", events)
	}
	return events[0].Device
}

func TestAxisListenerAnswersTheWebSocketDigestAfterARefusedLookup(t *testing.T) {
	config := listenerFleet()
	device := map[string]any{"id": "192.0.2.21", "locator": planListener(t, config)[0].Locator, "challenge": listenerChallenge}
	answer := connectListener(t, config, device, (&viewerAxisCamera{}).handle)
	header := answer.Headers["Authorization"]
	if answer.FailureClass != "" || !strings.HasPrefix(header, "Digest ") || !strings.Contains(header, `nonce="invented-nonce"`) {
		t.Fatalf("answer = %+v", answer)
	}
}

func TestAxisListenerIdentifiesTheCameraOnceItGivesItsSerial(t *testing.T) {
	config := listenerFleet()
	camera := &viewerAxisCamera{}
	device := map[string]any{"id": "192.0.2.21", "locator": planListener(t, config)[0].Locator, "challenge": listenerChallenge}

	// The first camera of the fleet has a MAC; without a serial, inventory
	// names it by its address, and so do its events.
	first := connectListener(t, config, device, camera.handle)
	if got := listenedDevice(t, first.State); got != "axis:camera:192.0.2.21" {
		t.Fatalf("device without a serial = %q", got)
	}
	descriptors := buildCameraDescriptors(ResultDetails{CameraHost: "192.0.2.21", CameraEndpoint: "192.0.2.21", DeviceInfo: map[string]string{"ProdType": "Network Camera"}})
	if len(descriptors) != 1 || descriptors[0].CameraID != "192.0.2.21" {
		t.Fatalf("inventory descriptors = %+v", descriptors)
	}

	// The password is fixed: the next connection asks again and learns the serial.
	camera.serial = "INVENTED0042"
	device["state"] = first.State
	second := connectListener(t, config, device, camera.handle)
	if got := listenedDevice(t, second.State); got != "axis:camera:INVENTED0042" {
		t.Fatalf("device after the serial is known = %q", got)
	}
}

func TestAxisListenerKeepsWhatItKnowsWhenALookupFails(t *testing.T) {
	config := listenerFleet()
	radar := &viewerAxisCamera{prodType: "Security Radar"}
	device := map[string]any{"id": "192.0.2.21", "locator": planListener(t, config)[0].Locator, "challenge": listenerChallenge}
	first := connectListener(t, config, device, radar.handle)
	alarm := listenerEvent(listenerMotion, "1", map[string]any{"active": "1"}, 0)
	seen, before := readListener(t, first.State, alarm)
	if len(before) != 1 || before[0].Device != "axis:camera:192.0.2.21" {
		t.Fatalf("events before the reconnect = %+v", before)
	}

	// The radar is briefly unreachable for the lookup on the next connection.
	radar.down = true
	device["state"] = seen
	second := connectListener(t, config, device, radar.handle)
	want := map[string]any{
		"apiVersion": "1.0",
		"method":     "events:configure",
		"params": map[string]any{"eventFilterList": []any{
			map[string]any{"topicFilter": "tnsaxis:RadarSource//."},
			map[string]any{"topicFilter": "tns1:Device/tnsaxis:HardwareFailure/RadarFailure"},
		}},
	}
	var got map[string]any
	if second.FailureClass != "" || len(second.Messages) != 1 ||
		json.Unmarshal([]byte(second.Messages[0]), &got) != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("answer after a failed lookup = %+v", second)
	}
	_, after := readListener(t, second.State, alarm, listenerEvent(listenerInput, "2", map[string]any{"active": "1"}, 5))
	if len(after) != 1 || after[0].Topic != listenerInput || after[0].Device != "axis:camera:192.0.2.21" {
		t.Fatalf("events after a failed lookup = %+v", after)
	}
}

func TestAxisListenerForgetsStatesWhenAnotherCameraTakesTheAddress(t *testing.T) {
	config := listenerFleet()
	camera := &viewerAxisCamera{}
	locator := planListener(t, config)[0].Locator
	first := connectListener(t, config, map[string]any{"id": "192.0.2.21", "locator": locator, "challenge": listenerChallenge}, camera.handle)
	seen, before := readListener(t, first.State, listenerEvent(listenerMotion, "1", map[string]any{"active": "1"}, 0))
	if len(before) != 1 {
		t.Fatalf("events before the reconnect = %+v", before)
	}
	ended := listenerEvent(listenerMotion, "1", map[string]any{"active": "0"}, 20)

	// The same camera reconnects: motion that ended meanwhile is an event.
	same := connectListener(t, config, map[string]any{"id": "192.0.2.21", "locator": locator, "challenge": listenerChallenge, "state": seen}, camera.handle)
	if _, events := readListener(t, same.State, ended); len(events) != 1 || events[0].Device != "axis:camera:192.0.2.21" {
		t.Fatalf("events from the same camera = %+v", events)
	}

	// Another camera without a serial answers at the address with its own realm;
	// its rest state ends nothing.
	other := strings.Replace(listenerChallenge, "INVENTED0001", "INVENTED0009", 1)
	replaced := connectListener(t, config, map[string]any{"id": "192.0.2.21", "locator": locator, "challenge": other, "state": seen}, camera.handle)
	if _, events := readListener(t, replaced.State, ended); len(events) != 0 {
		t.Fatalf("events from the replacing camera = %+v", events)
	}
}
