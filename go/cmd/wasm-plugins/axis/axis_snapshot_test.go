package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// The first bytes of a JPEG around invented text.
const fakeAxisStill = "\xFF\xD8\xFF\xE0invented-still\xFF\xD9"

func TestAxisSnapshot(t *testing.T) {
	fleet := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-21", "ip": "192.0.2.21", "mac": "02:00:5E:10:00:21"},
		{"uid": "sr:cam-22", "ip": "192.0.2.22", "mac": "02:00:5E:10:00:22"},
	}, false)

	cases := []struct {
		name         string
		config       map[string]any
		cameraID     string
		routes       map[string]fakeAxisRoute
		wantClass    string
		wantRequests []string
	}{
		{
			name:         "one camera answers at the wall tile size",
			routes:       map[string]fakeAxisRoute{"GET " + axisSnapshotPath: {status: http.StatusOK, body: fakeAxisStill}},
			wantRequests: []string{"GET " + axisSnapshotPath},
		},
		{
			name: "a 4:3 camera is asked again for a size it offers",
			routes: map[string]fakeAxisRoute{
				"GET " + axisSnapshotPath:         {status: http.StatusBadRequest},
				"GET " + axisSnapshotFallbackPath: {status: http.StatusOK, body: fakeAxisStill},
			},
			wantRequests: []string{"GET " + axisSnapshotPath, "GET " + axisSnapshotFallbackPath},
		},
		{
			name:         "refused credentials",
			routes:       map[string]fakeAxisRoute{"GET " + axisSnapshotPath: {status: http.StatusForbidden}},
			wantClass:    sdk.CameraSourceFailureAuthentication,
			wantRequests: []string{"GET " + axisSnapshotPath},
		},
		{
			name:         "transport timeout",
			routes:       map[string]fakeAxisRoute{"GET " + axisSnapshotPath: {err: context.DeadlineExceeded}},
			wantClass:    sdk.CameraSourceFailureConnectTimeout,
			wantRequests: []string{"GET " + axisSnapshotPath},
		},
		{
			name:         "a page instead of an image",
			routes:       map[string]fakeAxisRoute{"GET " + axisSnapshotPath: {status: http.StatusOK, body: "<html></html>"}},
			wantClass:    cameraSnapshotFailureNotJPEG,
			wantRequests: []string{"GET " + axisSnapshotPath},
		},
		{
			name: "an image over the limit",
			routes: map[string]fakeAxisRoute{
				"GET " + axisSnapshotPath: {status: http.StatusOK, body: fakeAxisStill + strings.Repeat("x", maxCameraSnapshotBytes)},
			},
			wantClass:    cameraSnapshotFailureTooLarge,
			wantRequests: []string{"GET " + axisSnapshotPath},
		},
		{
			name:      "a request without a camera contacts nothing",
			cameraID:  " ",
			wantClass: cameraSnapshotFailureInvalidRequest,
		},
		{
			name:         "a fleet asks only the named camera",
			config:       fleet,
			cameraID:     "02005E100022",
			routes:       map[string]fakeAxisRoute{"GET " + axisSnapshotPath: {status: http.StatusOK, body: fakeAxisStill}},
			wantRequests: []string{"GET " + axisSnapshotPath},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			camera := newFakeAxisCamera(tc.routes)
			var hosts []string
			config := tc.config
			if config == nil {
				config = axisConfig(true)
			}
			cameraID := tc.cameraID
			if cameraID == "" {
				cameraID = "INVENTED0001"
			}
			config[cameraSnapshotRequestConfigKey] = map[string]any{
				"schema": cameraSnapshotRequestSchemaV1, "vendor_camera_id": cameraID,
			}
			raw, err := json.Marshal(config)
			if err != nil {
				t.Fatal(err)
			}

			capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON: raw,
				HTTPHandler: func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
					hosts = append(hosts, req.URL)
					return camera.handle(ctx, req)
				},
			}, func() error {
				run_check()
				return nil
			})
			if err != nil {
				t.Fatalf("local host run: %v", err)
			}

			var document cameraSnapshotDocument
			if err := json.Unmarshal(capture.ResultJSON, &document); err != nil {
				t.Fatalf("result is not a snapshot document: %v", err)
			}
			wantImage := ""
			if tc.wantClass == "" {
				wantImage = base64.StdEncoding.EncodeToString([]byte(fakeAxisStill))
			}
			if document.Schema != cameraSnapshotSchemaV1 || document.FailureClass != tc.wantClass || document.ImageBase64 != wantImage {
				t.Fatalf("schema %q, failure_class %q, image %d bytes; want class %q",
					document.Schema, document.FailureClass, len(document.ImageBase64), tc.wantClass)
			}
			if got, want := strings.Join(camera.requests, ","), strings.Join(tc.wantRequests, ","); got != want {
				t.Fatalf("requests = %q, want %q", got, want)
			}
			if tc.config != nil && !strings.Contains(hosts[0], "192.0.2.22") {
				t.Fatalf("asked %q, not the named camera", hosts[0])
			}
			if len(capture.TelemetryJSON) != 0 {
				t.Fatal("a snapshot run emitted telemetry")
			}
			for _, entry := range capture.Logs {
				if strings.Contains(entry.Message, "invented-p") {
					t.Fatalf("log carries a credential: %q", entry.Message)
				}
			}
		})
	}
}
