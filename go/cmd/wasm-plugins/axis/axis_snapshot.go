package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// The camera snapshot contract between the agent and a camera inventory
// plugin (go/pkg/agent/camera_snapshot.go). The agent puts the request in the
// assignment config; the run then answers with one still and does no inventory.
const (
	cameraSnapshotRequestConfigKey = "_serviceradar_camera_snapshot_request"
	cameraSnapshotRequestSchemaV1  = "serviceradar.camera_snapshot_request.v1"
	cameraSnapshotSchemaV1         = "serviceradar.camera_snapshot.v1"

	// maxCameraSnapshotBytes is the largest image the agent accepts.
	maxCameraSnapshotBytes = 256 * 1024
	cameraSnapshotTimeout  = 10 * time.Second

	cameraSnapshotFailureInvalidRequest = "invalid_request"
	cameraSnapshotFailureTooLarge       = "image_too_large"
	cameraSnapshotFailureNotJPEG        = "image_invalid"

	// VAPIX refuses a resolution the sensor does not offer, so a 4:3 camera is
	// asked again for one it does.
	axisSnapshotPath         = "/axis-cgi/jpg/image.cgi?compression=40&resolution=640x360"
	axisSnapshotFallbackPath = "/axis-cgi/jpg/image.cgi?compression=40&resolution=640x480"
)

type cameraSnapshotRequest struct {
	Schema         string `json:"schema"`
	VendorCameraID string `json:"vendor_camera_id"`
}

// cameraSnapshotDocument carries an image or a failure class, and no address,
// credential or vendor error text.
type cameraSnapshotDocument struct {
	Schema       string `json:"schema"`
	ImageBase64  string `json:"image_base64,omitempty"`
	FailureClass string `json:"failure_class,omitempty"`
}

// parseCameraSnapshotRequest reports whether raw asks for a snapshot. A
// request it cannot serve comes back with an empty camera id.
func parseCameraSnapshotRequest(raw []byte) (string, bool) {
	var config map[string]json.RawMessage
	if err := json.Unmarshal(raw, &config); err != nil {
		return "", false
	}
	encoded, ok := config[cameraSnapshotRequestConfigKey]
	if !ok {
		return "", false
	}
	var request cameraSnapshotRequest
	if err := json.Unmarshal(encoded, &request); err != nil || request.Schema != cameraSnapshotRequestSchemaV1 {
		return "", true
	}
	return strings.TrimSpace(request.VendorCameraID), true
}

func submitCameraSnapshot(image []byte, failureClass string) {
	document := cameraSnapshotDocument{Schema: cameraSnapshotSchemaV1, FailureClass: failureClass}
	if failureClass == "" {
		document.ImageBase64 = base64.StdEncoding.EncodeToString(image)
	}
	payload, err := json.Marshal(document)
	if err == nil {
		err = sdk.SubmitResult(payload)
	}
	if err != nil {
		sdk.Log.Error("failed to submit camera snapshot")
	}
}

func checkCameraSnapshotImage(image []byte) string {
	switch {
	case len(image) > maxCameraSnapshotBytes:
		return cameraSnapshotFailureTooLarge
	case !bytes.HasPrefix(image, []byte{0xFF, 0xD8, 0xFF}):
		return cameraSnapshotFailureNotJPEG
	default:
		return ""
	}
}

// handleAxisSnapshot answers a camera snapshot request when the run carries
// one. It reports whether it did; such a run never falls through to inventory.
func handleAxisSnapshot(raw []byte) bool {
	cameraID, requested := parseCameraSnapshotRequest(raw)
	if !requested {
		return false
	}
	if cameraID == "" {
		submitCameraSnapshot(nil, cameraSnapshotFailureInvalidRequest)
		return true
	}
	image, failureClass := fetchAxisSnapshot(context.Background(), raw, cameraID)
	submitCameraSnapshot(image, failureClass)
	return true
}

func fetchAxisSnapshot(ctx context.Context, raw []byte, cameraID string) ([]byte, string) {
	ctx, cfg, identified, failure := selectAxisTarget(ctx, raw, cameraID)
	if failure != nil {
		return nil, failure.class
	}
	client, err := newAxisHTTPClient(cfg, cameraSnapshotTimeout)
	if err != nil {
		return nil, sdk.CameraSourceFailureConnectFailed
	}
	ctx, cancel := context.WithTimeout(ctx, cameraSnapshotTimeout)
	defer cancel()
	if !identified {
		if failure := checkAxisStandaloneCamera(ctx, client, cfg, cameraID); failure != nil {
			return nil, failure.class
		}
	}
	return fetchAxisSnapshotFromCamera(ctx, client)
}

// checkAxisStandaloneCamera confirms that the camera at a standalone
// assignment's address is the one requested, so a camera replaced or
// repointed since inventory ran does not answer for the old one.
func checkAxisStandaloneCamera(ctx context.Context, client cameraHTTPGetter, cfg Config, cameraID string) *axisSourceFailure {
	if strings.EqualFold(cameraID, strings.TrimSpace(cfg.Host)) {
		return nil
	}
	info, endpoints := collectBasicDeviceInfo(ctx, client)
	if len(info) == 0 {
		return classifyProbeEndpointsFailure(endpoints)
	}
	if !deviceInfoMatchesVendorCameraID(info, cameraID, normalizeHexIdentifier(cameraID)) {
		return &axisSourceFailure{sdk.CameraSourceFailureNotFound, "no camera in this assignment matches the requested camera id"}
	}
	return nil
}

func fetchAxisSnapshotFromCamera(ctx context.Context, client cameraHTTPGetter) ([]byte, string) {
	resp, err := client.GetContext(ctx, axisSnapshotPath)
	if err == nil && resp.Status == http.StatusBadRequest {
		resp, err = client.GetContext(ctx, axisSnapshotFallbackPath)
	}
	if err != nil {
		return nil, classifyAxisTransportError(err).class
	}
	switch resp.Status {
	case http.StatusOK:
		return resp.Body, checkCameraSnapshotImage(resp.Body)
	case http.StatusUnauthorized, http.StatusForbidden:
		return nil, sdk.CameraSourceFailureAuthentication
	default:
		return nil, sdk.CameraSourceFailureConnectFailed
	}
}
