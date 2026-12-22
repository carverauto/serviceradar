package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"reflect"
	"testing"
	"time"
)

func protectReportedPTZ(t *testing.T, config map[string]any, controller *fakeProtectController) map[string]*CameraPTZ {
	t.Helper()
	var result struct {
		Details string `json:"details"`
	}
	if err := json.Unmarshal(runProtectCheck(t, config, controller).ResultJSON, &result); err != nil {
		t.Fatalf("decode result: %v", err)
	}
	var details ResultDetails
	if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
		t.Fatalf("decode details: %v", err)
	}
	reported := make(map[string]*CameraPTZ, len(details.CameraDescriptors))
	for _, descriptor := range details.CameraDescriptors {
		reported[descriptor.CameraID] = descriptor.PTZ
	}
	return reported
}

func TestProtectPTZCapabilityFromFlagOrModelName(t *testing.T) {
	cases := []struct {
		name   string
		path   string
		camera string
		want   *CameraPTZ
	}{
		{name: "flag set", path: "bootstrap", camera: `"marketName":"Invented Dome","featureFlags":{"isPtz":true}`, want: &CameraPTZ{Presets: true}},
		{name: "flag cleared wins over the model name", path: "bootstrap", camera: `"marketName":"Invented PTZ","featureFlags":{"isPtz":false}`, want: &CameraPTZ{}},
		{name: "no flag, ptz model", path: "bootstrap", camera: `"marketName":"Invented PTZ","featureFlags":{}`, want: &CameraPTZ{Presets: true}},
		{name: "no flag, fixed model", path: "bootstrap", camera: `"type":"UVC Invented Dome"`, want: &CameraPTZ{}},
		{name: "unreadable flag, ptz model", path: "bootstrap", camera: `"marketName":"Invented PTZ","featureFlags":{"isPtz":"unknown"}`},
		{name: "unreadable feature flags, ptz model", path: "bootstrap", camera: `"marketName":"Invented PTZ","featureFlags":"invented"`},
		{name: "public api, ptz model", path: "integration", camera: `"type":"UVC Invented PTZ","featureFlags":{"hasHdr":true}`, want: &CameraPTZ{Presets: true}},
		{name: "only the operator's name says ptz", path: "integration", camera: `"type":null`},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			config, controller := protectInventoryFixture(tc.path)
			camera := `{"id":"` + fakeIntegrationCamID + `","mac":"02:00:5E:00:53:01","name":"Yard PTZ","state":"CONNECTED",` + tc.camera + `}`
			controller.routes["GET "+fakeIntegrationList] = fakeProtectRoute{status: http.StatusOK, body: "[" + camera + "]"}
			if tc.path == "bootstrap" {
				delete(controller.routes, "GET "+fakeIntegrationList)
				controller.routes["GET "+fakeBootstrapPath] = fakeProtectRoute{status: http.StatusOK, body: `{"cameras":[` + camera + `]}`}
			}

			reported := protectReportedPTZ(t, config, controller)
			got, ok := reported[fakeIntegrationCamID]
			if !ok || !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("ptz = %+v (reported %v), want %+v", got, ok, tc.want)
			}
		})
	}
}

// A session that collects events reads the bootstrap next to the public API,
// which is then the only one of the two that carries the flag.
func TestProtectPTZFlagIsAddedToPublicAPICameras(t *testing.T) {
	previous := protectEventDial
	protectEventDial = func(string, map[string]string, bool, time.Duration) (protectEventConn, error) {
		return nil, errors.New("invented: no event stream")
	}
	t.Cleanup(func() { protectEventDial = previous })

	cases := []struct {
		name         string
		featureFlags string
		want         *CameraPTZ
	}{
		{name: "flag cleared", featureFlags: `{"isPtz":false}`, want: &CameraPTZ{}},
		{name: "flag unreadable", featureFlags: `{"isPtz":"unknown"}`},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			config, controller := protectInventoryFixture("bootstrap")
			config["collect_events"] = true
			controller.routes["GET "+fakeIntegrationList] = fakeProtectRoute{
				status: http.StatusOK,
				body:   `[{"id":"` + fakeIntegrationCamID + `","mac":"02:00:5E:00:53:01","name":"Yard","type":"UVC Invented PTZ"}]`,
			}
			controller.routes["GET "+fakeBootstrapPath] = fakeProtectRoute{
				status: http.StatusOK,
				body:   `{"cameras":[{"id":"` + fakeIntegrationCamID + `","featureFlags":` + tc.featureFlags + `}],"lastUpdateId":"invented-update-id"}`,
			}

			want := map[string]*CameraPTZ{fakeIntegrationCamID: tc.want}
			if got := protectReportedPTZ(t, config, controller); !reflect.DeepEqual(got, want) {
				t.Fatalf("ptz = %+v, want %+v", got[fakeIntegrationCamID], tc.want)
			}
		})
	}
}
