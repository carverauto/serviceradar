package main

import (
	"context"
	"net/http"
	"net/url"
	"strings"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// viewerAxisCamera refuses getAllProperties with a bare 401, as a camera does
// for an account that may not read it, and answers getAllUnrestrictedProperties.
// Once serial is set, getAllProperties answers with it.
type viewerAxisCamera struct {
	serial string
}

func (c *viewerAxisCamera) handle(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
	parsed, err := url.Parse(req.URL)
	if err != nil {
		return nil, err
	}
	if req.Method != http.MethodPost || parsed.Path != "/axis-cgi/basicdeviceinfo.cgi" {
		return &sdk.HTTPResponse{Status: http.StatusNotFound}, nil
	}
	body := string(req.Body)
	switch {
	case strings.Contains(body, `"getAllUnrestrictedProperties"`):
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"data":{"propertyList":{"ProdType":"Network Camera"}}}`)}, nil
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
	descriptors := buildCameraDescriptors(ResultDetails{CameraHost: "192.0.2.21", DeviceInfo: map[string]string{"ProdType": "Network Camera"}})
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
