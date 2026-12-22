package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/url"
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
	// cameraSnapshotFailureAPIKeyRequired: the assignment signs in with a
	// username and password. A sign-in per still would trip the controller's
	// login limit and lock out the inventory run that shares the account.
	cameraSnapshotFailureAPIKeyRequired = "api_key_required"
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

// handleProtectSnapshot answers a camera snapshot request when the run carries
// one. It reports whether it did; such a run never falls through to inventory.
func handleProtectSnapshot(raw []byte) bool {
	cameraID, requested := parseCameraSnapshotRequest(raw)
	if !requested {
		return false
	}
	if cameraID == "" {
		submitCameraSnapshot(nil, cameraSnapshotFailureInvalidRequest)
		return true
	}
	image, failureClass := fetchProtectSnapshotImage(context.Background(), raw, cameraID)
	submitCameraSnapshot(image, failureClass)
	return true
}

func fetchProtectSnapshotImage(ctx context.Context, raw []byte, cameraID string) ([]byte, string) {
	cfg, err := decodeConfig(raw)
	if err != nil {
		return nil, sdk.CameraSourceFailureConnectFailed
	}
	if strings.TrimSpace(cfg.APIKey) == "" && strings.TrimSpace(cfg.Cookie) == "" &&
		(strings.TrimSpace(cfg.Username) != "" || strings.TrimSpace(cfg.Password) != "") {
		return nil, cameraSnapshotFailureAPIKeyRequired
	}
	cfg.Host = strings.TrimSpace(cfg.Host)
	client, err := sdk.NewCameraHTTPClient(cfg.CameraPluginConfig, cameraSnapshotTimeout)
	if err != nil {
		return nil, sdk.CameraSourceFailureConnectFailed
	}
	headers, _, err := protectSessionHeaders(ctx, cfg, client)
	if err != nil {
		return nil, classifyProtectControllerError("snapshot", err).class
	}

	// The integration API answers a 640x360 still. A controller without it
	// answers 404, and its web API is asked for the same size.
	id := url.PathEscape(cameraID)
	image, status, err := getProtectSnapshot(ctx, client, headers,
		"/proxy/protect/integration/v1/cameras/"+id+"/snapshot?highQuality=false")
	if err == nil && status == http.StatusNotFound {
		image, status, err = getProtectSnapshot(ctx, client, headers,
			"/proxy/protect/api/cameras/"+id+"/snapshot?h=360&w=640")
	}
	switch {
	case err != nil:
		return nil, classifyProtectControllerError("snapshot", err).class
	case status == http.StatusOK:
		return image, checkCameraSnapshotImage(image)
	case status == http.StatusNotFound:
		return nil, sdk.CameraSourceFailureNotFound
	default:
		return nil, classifyProtectControllerError("snapshot", protectStatusError{request: "snapshot", status: status}).class
	}
}

func getProtectSnapshot(
	ctx context.Context,
	client protectHTTPClient,
	headers map[string]string,
	path string,
) ([]byte, int, error) {
	resp, err := client.DoContext(ctx, sdk.HTTPRequest{Method: http.MethodGet, URL: client.URL(path), Headers: headers})
	if err != nil {
		return nil, 0, err
	}
	return resp.Body, resp.Status, nil
}
