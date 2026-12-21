package main

import (
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const (
	// The first bytes of a JPEG around invented text.
	fakeProtectStill          = "\xFF\xD8\xFF\xE0invented-still\xFF\xD9"
	fakeIntegrationSnapshot   = "/proxy/protect/integration/v1/cameras/" + fakeIntegrationCamID + "/snapshot"
	fakeControllerWebSnapshot = "/proxy/protect/api/cameras/" + fakeIntegrationCamID + "/snapshot"
)

func TestProtectCameraSnapshot(t *testing.T) {
	cases := []struct {
		name         string
		config       map[string]any
		routes       map[string]fakeProtectRoute
		wantClass    string
		wantRequests []string
	}{
		{
			name:         "integration API",
			routes:       map[string]fakeProtectRoute{"GET " + fakeIntegrationSnapshot: {status: http.StatusOK, body: fakeProtectStill}},
			wantRequests: []string{"GET " + fakeIntegrationSnapshot},
		},
		{
			name:         "controller without the integration API",
			routes:       map[string]fakeProtectRoute{"GET " + fakeControllerWebSnapshot: {status: http.StatusOK, body: fakeProtectStill}},
			wantRequests: []string{"GET " + fakeIntegrationSnapshot, "GET " + fakeControllerWebSnapshot},
		},
		{
			name:         "unknown camera",
			wantClass:    sdk.CameraSourceFailureNotFound,
			wantRequests: []string{"GET " + fakeIntegrationSnapshot, "GET " + fakeControllerWebSnapshot},
		},
		{
			name:         "refused key is not retried elsewhere",
			routes:       map[string]fakeProtectRoute{"GET " + fakeIntegrationSnapshot: {status: http.StatusUnauthorized}},
			wantClass:    sdk.CameraSourceFailureAuthentication,
			wantRequests: []string{"GET " + fakeIntegrationSnapshot},
		},
		{
			name: "a username and password are never used to sign in for a still",
			config: map[string]any{
				"host": fakeControllerHost, "scheme": "https", "username": "invented-user", "password": fakeOperatorPhrase,
			},
			wantClass: cameraSnapshotFailureAPIKeyRequired,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			controller := &fakeProtectController{routes: tc.routes}
			config := tc.config
			if config == nil {
				config = protectAPIKeyConfig()
			}
			config[cameraSnapshotRequestConfigKey] = map[string]any{
				"schema": cameraSnapshotRequestSchemaV1, "vendor_camera_id": fakeIntegrationCamID,
			}

			capture := runProtectCheck(t, config, controller)

			var document cameraSnapshotDocument
			if err := json.Unmarshal(capture.ResultJSON, &document); err != nil {
				t.Fatalf("result is not a snapshot document: %v", err)
			}
			wantImage := ""
			if tc.wantClass == "" {
				wantImage = base64.StdEncoding.EncodeToString([]byte(fakeProtectStill))
			}
			if document.Schema != cameraSnapshotSchemaV1 || document.FailureClass != tc.wantClass || document.ImageBase64 != wantImage {
				t.Fatalf("schema %q, failure_class %q, image %d bytes; want class %q",
					document.Schema, document.FailureClass, len(document.ImageBase64), tc.wantClass)
			}
			if got, want := strings.Join(controller.requestedPaths(), ","), strings.Join(tc.wantRequests, ","); got != want {
				t.Fatalf("requests = %q, want %q", got, want)
			}
			if len(capture.TelemetryJSON) != 0 {
				t.Fatal("a snapshot run emitted telemetry")
			}
			for _, entry := range capture.Logs {
				if strings.Contains(entry.Message, fakeAPIKey) || strings.Contains(entry.Message, fakeOperatorPhrase) {
					t.Fatalf("log carries a credential: %q", entry.Message)
				}
			}
		})
	}
}
