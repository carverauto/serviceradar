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

// The VAPIX image request (AXIS VAPIX "JPEG/MJPG" API, jpg/image.cgi) at the
// wall tile size, and at the 4:3 size asked for when the sensor refuses 16:9.
const (
	wantAxisStill    = "GET /axis-cgi/jpg/image.cgi?compression=40&resolution=640x360"
	wantAxisStill4x3 = "GET /axis-cgi/jpg/image.cgi?compression=40&resolution=640x480"
)

// The device identity reads a camera answers before its still: the VAPIX
// basicdeviceinfo JSON-RPC call, then the legacy GET form.
const (
	wantAxisDeviceInfoPost = "POST /axis-cgi/basicdeviceinfo.cgi"
	wantAxisDeviceInfoGet  = "GET /axis-cgi/basicdeviceinfo.cgi"
)

func TestAxisSnapshot(t *testing.T) {
	fleet := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-21", "ip": "192.0.2.21", "mac": "02:00:5E:10:00:21"},
		{"uid": "sr:cam-22", "ip": "192.0.2.22", "mac": "02:00:5E:10:00:22"},
	}, false)
	// Camera 21 left the fleet; inventory has not yet marked it missing.
	shrunk := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-22", "ip": "192.0.2.22", "mac": "02:00:5E:10:00:22"},
	}, false)
	// The same two cameras delivered one page at a time.
	pages := []map[string]any{
		{"uid": "sr:cam-21", "ip": "192.0.2.21", "mac": "02:00:5E:10:00:21"},
		{"uid": "sr:cam-22", "ip": "192.0.2.22", "mac": "02:00:5E:10:00:22"},
	}
	// What camera 22 reports about itself, and what a camera installed at its
	// address in its place reports.
	camera22 := map[string]fakeAxisRoute{
		wantAxisDeviceInfoGet: {status: http.StatusOK, body: "SerialNumber=INVENTED0022\nMACAddress=02:00:5E:10:00:22\n"},
		wantAxisStill:         {status: http.StatusOK, body: fakeAxisStill},
	}
	replacement := map[string]fakeAxisRoute{
		wantAxisDeviceInfoGet: {status: http.StatusOK, body: "SerialNumber=INVENTED0099\nMACAddress=02:00:5E:10:00:99\n"},
		wantAxisStill:         {status: http.StatusOK, body: fakeAxisStill},
	}

	standaloneWithPort := axisConfig(true)
	standaloneWithPort["host"] = "192.0.2.45:8443"
	// Two cameras with neither serial nor MAC behind different ports of one
	// address, which inventory reports by their IP endpoints.
	portFleet := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-44", "ip": "192.0.2.44", "mac": "02:00:5E:10:00:44"},
		{"uid": "sr:cam-45", "ip": "192.0.2.45:8443"},
		{"uid": "sr:cam-46", "ip": "192.0.2.45:9443"},
	}, false)
	portPages := []map[string]any{
		{"uid": "sr:cam-44", "ip": "192.0.2.44", "mac": "02:00:5E:10:00:44"},
		{"uid": "sr:cam-45", "ip": "192.0.2.45:8443"},
		{"uid": "sr:cam-46", "ip": "192.0.2.45:9443"},
	}
	stillOnly := map[string]fakeAxisRoute{wantAxisStill: {status: http.StatusOK, body: fakeAxisStill}}
	// A camera whose DNS name spells another camera's MAC.
	hostnamedLikeMAC := axisConfig(true)
	hostnamedLikeMAC["host"] = "00408C123456"
	macHostFleet := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-a", "host": "00408C123456"},
		{"uid": "sr:cam-b", "ip": "192.0.2.31", "mac": "00:40:8C:12:34:56"},
	}, false)
	cameraB := map[string]fakeAxisRoute{
		wantAxisDeviceInfoGet: {status: http.StatusOK, body: "SerialNumber=00408C123456\nMACAddress=00:40:8C:12:34:56\n"},
		wantAxisStill:         {status: http.StatusOK, body: fakeAxisStill},
	}
	macHostPages := []map[string]any{
		{"uid": "sr:cam-a", "host": "00408C123456"},
		{"uid": "sr:cam-b", "ip": "192.0.2.31", "mac": "00:40:8C:12:34:56"},
	}
	// An IPv6 camera id whose hex digits spell another camera's MAC.
	ipv6Fleet := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-v6", "ip": "[2001:db8:abcd::1]"},
		{"uid": "sr:cam-mac", "ip": "192.0.2.32", "mac": "20:01:DB:8A:BC:D1"},
	}, false)
	ipv6Standalone := axisConfig(true)
	ipv6Standalone["host"] = "192.0.2.33"
	spelledMACCamera := map[string]fakeAxisRoute{
		wantAxisDeviceInfoGet: {status: http.StatusOK, body: "MACAddress=20:01:DB:8A:BC:D1\n"},
		wantAxisStill:         {status: http.StatusOK, body: fakeAxisStill},
	}
	// A camera assigned a placeholder MAC, which reports its real one.
	placeholderMACFleet := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-z", "ip": "192.0.2.35", "mac": "00:00:00:00:00:00"},
		{"uid": "sr:cam-y", "ip": "192.0.2.36", "mac": "02:00:5E:10:00:36"},
	}, false)
	placeholderMACPages := []map[string]any{
		{"uid": "sr:cam-y", "ip": "192.0.2.36", "mac": "02:00:5E:10:00:36"},
		{"uid": "sr:cam-z", "ip": "192.0.2.35", "mac": "00:00:00:00:00:00"},
	}
	realMACCamera := map[string]fakeAxisRoute{
		wantAxisDeviceInfoGet: {status: http.StatusOK, body: "MACAddress=00:40:8C:12:34:56\n"},
		wantAxisStill:         {status: http.StatusOK, body: fakeAxisStill},
	}
	separateHTTPPort := axisConfig(true)
	separateHTTPPort["host"] = "192.0.2.45"
	separateHTTPPort["http_port"] = 9443

	cases := []struct {
		name         string
		config       map[string]any
		pages        []map[string]any
		cameraID     string
		routes       map[string]fakeAxisRoute
		wantClass    string
		wantRequests []string
		wantHost     string
	}{
		{
			name:         "one camera answers at the wall tile size",
			routes:       map[string]fakeAxisRoute{wantAxisStill: {status: http.StatusOK, body: fakeAxisStill}},
			wantRequests: []string{wantAxisStill},
		},
		{
			name: "a 4:3 camera is asked again for a size it offers",
			routes: map[string]fakeAxisRoute{
				wantAxisStill:    {status: http.StatusBadRequest},
				wantAxisStill4x3: {status: http.StatusOK, body: fakeAxisStill},
			},
			wantRequests: []string{wantAxisStill, wantAxisStill4x3},
		},
		{
			name:         "refused credentials",
			routes:       map[string]fakeAxisRoute{wantAxisStill: {status: http.StatusForbidden}},
			wantClass:    sdk.CameraSourceFailureAuthentication,
			wantRequests: []string{wantAxisStill},
		},
		{
			name:         "transport timeout",
			routes:       map[string]fakeAxisRoute{wantAxisStill: {err: context.DeadlineExceeded}},
			wantClass:    sdk.CameraSourceFailureConnectTimeout,
			wantRequests: []string{wantAxisStill},
		},
		{
			name:         "a page instead of an image",
			routes:       map[string]fakeAxisRoute{wantAxisStill: {status: http.StatusOK, body: "<html></html>"}},
			wantClass:    cameraSnapshotFailureNotJPEG,
			wantRequests: []string{wantAxisStill},
		},
		{
			name: "an image over the limit",
			routes: map[string]fakeAxisRoute{
				wantAxisStill: {status: http.StatusOK, body: fakeAxisStill + strings.Repeat("x", maxCameraSnapshotBytes)},
			},
			wantClass:    cameraSnapshotFailureTooLarge,
			wantRequests: []string{wantAxisStill},
		},
		{
			name:         "a camera named by its serial is identified before it is asked",
			cameraID:     "INVENTED0001",
			routes:       map[string]fakeAxisRoute{wantAxisStill: {status: http.StatusOK, body: fakeAxisStill}},
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet, wantAxisStill},
		},
		{
			name:         "a replaced camera does not answer for the one it replaced",
			cameraID:     "INVENTED0002",
			routes:       map[string]fakeAxisRoute{wantAxisStill: {status: http.StatusOK, body: fakeAxisStill}},
			wantClass:    sdk.CameraSourceFailureNotFound,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet},
		},
		{
			name:     "a camera whose identity cannot be read is not asked for a still",
			cameraID: "INVENTED0001",
			routes: map[string]fakeAxisRoute{
				wantAxisDeviceInfoPost: {err: context.DeadlineExceeded},
				wantAxisDeviceInfoGet:  {err: context.DeadlineExceeded},
				wantAxisStill:          {status: http.StatusOK, body: fakeAxisStill},
			},
			wantClass: sdk.CameraSourceFailureConnectFailed,
			wantRequests: []string{
				wantAxisDeviceInfoPost,
				wantAxisDeviceInfoGet,
				"GET /axis-cgi/basicdeviceinfo.cgi?method=getAllProperties",
				"GET " + axisParamDeviceInfoPath,
			},
		},
		{
			name:         "a camera known by its host is asked directly",
			cameraID:     fakeAxisHost,
			routes:       map[string]fakeAxisRoute{wantAxisStill: {status: http.StatusOK, body: fakeAxisStill}},
			wantRequests: []string{wantAxisStill},
		},
		{
			name:      "a request without a camera contacts nothing",
			cameraID:  " ",
			wantClass: cameraSnapshotFailureInvalidRequest,
		},
		{
			name:         "a fleet asks only the named camera, once it has confirmed who answers",
			config:       fleet,
			cameraID:     "02005E100022",
			routes:       camera22,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet, wantAxisStill},
			wantHost:     "192.0.2.22",
		},
		{
			name:         "a replaced fleet camera does not answer for the one it replaced",
			config:       fleet,
			cameraID:     "02005E100022",
			routes:       replacement,
			wantClass:    sdk.CameraSourceFailureNotFound,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet},
			wantHost:     "192.0.2.22",
		},
		{
			name:         "a paged fleet asks only the named camera, once it has confirmed who answers",
			pages:        pages,
			cameraID:     "02005E100022",
			routes:       camera22,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet, wantAxisStill},
			wantHost:     "192.0.2.22",
		},
		{
			name:         "a replaced camera in a paged fleet does not answer for the one it replaced",
			pages:        pages,
			cameraID:     "02005E100022",
			routes:       replacement,
			wantClass:    sdk.CameraSourceFailureNotFound,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet},
			wantHost:     "192.0.2.22",
		},
		{
			name:         "a camera configured with a port is asked directly by its IP endpoint",
			config:       standaloneWithPort,
			cameraID:     "192.0.2.45:8443",
			routes:       stillOnly,
			wantRequests: []string{wantAxisStill},
			wantHost:     "192.0.2.45:8443",
		},
		{
			name:         "a fleet camera behind a second port of one address is found by its endpoint",
			config:       portFleet,
			cameraID:     "192.0.2.45:9443",
			routes:       stillOnly,
			wantRequests: []string{wantAxisStill},
			wantHost:     "192.0.2.45:9443",
		},
		{
			name:         "a paged fleet camera behind one port of a shared address is found by its endpoint",
			pages:        portPages,
			cameraID:     "192.0.2.45:8443",
			routes:       stillOnly,
			wantRequests: []string{wantAxisStill},
			wantHost:     "192.0.2.45:8443",
		},
		{
			name:      "a bare address shared by two fleet endpoints selects neither camera directly",
			config:    portFleet,
			cameraID:  "192.0.2.45",
			routes:    stillOnly,
			wantClass: sdk.CameraSourceFailureNotFound,
		},
		{
			name:         "a camera whose name spells a MAC is identified before it is asked",
			config:       hostnamedLikeMAC,
			cameraID:     "00408C123456",
			routes:       replacement,
			wantClass:    sdk.CameraSourceFailureNotFound,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet},
		},
		{
			name:         "a fleet asks the camera with a MAC, not one whose name spells it",
			config:       macHostFleet,
			cameraID:     "00408C123456",
			routes:       cameraB,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet, wantAxisStill},
			wantHost:     "192.0.2.31",
		},
		{
			name:         "a paged fleet asks the camera with a MAC on a later page, not one whose name spells it",
			pages:        macHostPages,
			cameraID:     "00408C123456",
			routes:       cameraB,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet, wantAxisStill},
			wantHost:     "192.0.2.31",
		},
		{
			name:         "an IPv6 camera id selects its address, not a MAC its digits spell",
			config:       ipv6Fleet,
			cameraID:     "2001:db8:abcd::1",
			routes:       stillOnly,
			wantRequests: []string{wantAxisStill},
			wantHost:     "2001:db8:abcd::1",
		},
		{
			name:         "a camera whose MAC an IPv6 camera id spells does not answer for it",
			config:       ipv6Standalone,
			cameraID:     "2001:db8:abcd::1",
			routes:       spelledMACCamera,
			wantClass:    sdk.CameraSourceFailureNotFound,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet},
		},
		{
			name:         "a camera on a separate HTTP port is asked directly by its endpoint",
			config:       separateHTTPPort,
			cameraID:     "192.0.2.45:9443",
			routes:       stillOnly,
			wantRequests: []string{wantAxisStill},
			wantHost:     "192.0.2.45:9443",
		},
		{
			name:         "a fleet camera assigned a placeholder MAC is found by the MAC it reports",
			config:       placeholderMACFleet,
			cameraID:     "00408C123456",
			routes:       realMACCamera,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet, wantAxisDeviceInfoPost, wantAxisDeviceInfoGet, wantAxisStill},
			wantHost:     "192.0.2.35",
		},
		{
			name:         "a paged fleet camera assigned a placeholder MAC is found by the MAC it reports",
			pages:        placeholderMACPages,
			cameraID:     "00408C123456",
			routes:       realMACCamera,
			wantRequests: []string{wantAxisDeviceInfoPost, wantAxisDeviceInfoGet, wantAxisDeviceInfoPost, wantAxisDeviceInfoGet, wantAxisStill},
			wantHost:     "192.0.2.35",
		},
		{
			name:      "a one-camera fleet does not answer for a camera it no longer holds",
			config:    shrunk,
			cameraID:  "02005E100021",
			routes:    map[string]fakeAxisRoute{wantAxisStill: {status: http.StatusOK, body: fakeAxisStill}},
			wantClass: sdk.CameraSourceFailureNotFound,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			camera := newFakeAxisCamera(tc.routes)
			var hosts []string
			config := tc.config
			if tc.pages != nil {
				installNativeHostABI(t, &nativeHostABIHooks{getTargetPage: paginatedTargetPageHandler(tc.pages)})
				config = pagedAxisEnvelope(len(tc.pages))
			}
			if config == nil {
				config = axisConfig(true)
			}
			cameraID := tc.cameraID
			if cameraID == "" {
				cameraID = fakeAxisHost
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
			if tc.wantHost != "" && !strings.Contains(hosts[0], tc.wantHost) {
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

// pagedAxisEnvelope is a fleet assignment whose targets the host delivers
// through get_target_page, one camera per page.
func pagedAxisEnvelope(itemCount int) map[string]any {
	return map[string]any{
		"schema": sdk.PluginInputsSchemaV1,
		"template": map[string]any{
			"scheme":     "https",
			"username":   "invented-user",
			"password":   "invented-pass",
			"batch_size": 1,
		},
		"inputs": []map[string]any{
			{
				"name":       "targets",
				"entity":     "devices",
				"delivery":   "paginated",
				"item_count": itemCount,
				"items":      []any{},
			},
		},
	}
}
