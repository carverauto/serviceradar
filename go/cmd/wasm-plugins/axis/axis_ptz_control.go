package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// The camera PTZ contract between the agent and a camera plugin
// (go/pkg/agent/camera_ptz_run.go). The agent puts one request in the
// assignment config and calls control_camera_ptz, which answers with one
// document and never collects inventory.
const (
	cameraPTZRequestConfigKey = "_serviceradar_camera_ptz_request"
	cameraPTZRequestSchemaV1  = "serviceradar.camera_ptz_request.v1"
	cameraPTZSchemaV1         = "serviceradar.camera_ptz.v1"

	cameraPTZActionOpen   = "open"
	cameraPTZActionMove   = "move"
	cameraPTZActionStop   = "stop"
	cameraPTZActionPreset = "preset"
	cameraPTZHomePreset   = "home"

	cameraPTZFailureAuthentication     = "authentication"
	cameraPTZFailureNotPermitted       = "ptz_not_permitted"
	cameraPTZFailureControlQueue       = "camera_control_queue_enabled"
	cameraPTZFailurePresetNotFound     = "preset_not_found"
	cameraPTZFailureUnsupported        = "ptz_unsupported"
	cameraPTZFailureConnectFailed      = "connect_failed"
	cameraPTZFailureTimeout            = "timeout"
	cameraPTZFailureInvalidResponse    = "invalid_response"
	cameraPTZFailureAssignmentNotFound = "assignment_not_found"

	// Just under the agent's own limits, so a slow camera is reported as a
	// timeout by the plugin instead of the run being cut off.
	cameraPTZTimeout       = 1800 * time.Millisecond
	cameraPTZLocateTimeout = 9 * time.Second

	axisPTZPath         = "/axis-cgi/com/ptz.cgi?"
	axisPTZPresetsPath  = axisPTZPath + "query=presetposall"
	axisPTZHomePath     = axisPTZPath + "move=home"
	axisPTZStopPath     = axisPTZPath + "move=stop"
	axisPTZZoomStopPath = axisPTZPath + "continuouszoommove=0"

	axisPresetsHeader = "Preset Positions for camera"
)

type cameraPTZRequest struct {
	Schema         string `json:"schema"`
	VendorCameraID string `json:"vendor_camera_id"`
	Locator        string `json:"locator"`
	Action         string `json:"action"`
	Pan            int    `json:"pan"`
	Tilt           int    `json:"tilt"`
	Zoom           int    `json:"zoom"`
	PresetID       string `json:"preset_id"`
}

type cameraPTZPreset struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

type cameraPTZDocument struct {
	Schema       string            `json:"schema"`
	FailureClass string            `json:"failure_class,omitempty"`
	Locator      string            `json:"locator,omitempty"`
	Capabilities *CameraPTZ        `json:"capabilities,omitempty"`
	Presets      []cameraPTZPreset `json:"presets,omitempty"`
}

// axisPTZLocator is what a later run needs to skip the lookup. The agent keeps
// it in memory for the session and does not read it.
type axisPTZLocator struct {
	Host   string         `json:"host"`
	PTZ    CameraPTZ      `json:"ptz"`
	Digest *axisPTZDigest `json:"digest,omitempty"`
}

// axisPTZDigest is the Digest challenge the camera last accepted an answer to,
// so that the next run can authenticate without asking for a new one. It holds
// nothing derived from the password. A camera that no longer accepts the nonce
// answers 401, which costs the same second request as having no challenge.
type axisPTZDigest struct {
	Realm     string `json:"realm"`
	Nonce     string `json:"nonce"`
	Opaque    string `json:"opaque,omitempty"`
	QOP       string `json:"qop,omitempty"`
	Algorithm string `json:"algorithm,omitempty"`
	NC        uint32 `json:"nc,omitempty"`
}

func newAxisPTZDigest(challenge *digestChallenge) *axisPTZDigest {
	if challenge == nil {
		return nil
	}
	return &axisPTZDigest{
		Realm:     challenge.realm,
		Nonce:     challenge.nonce,
		Opaque:    challenge.opaque,
		QOP:       challenge.qop,
		Algorithm: challenge.algorithm,
		NC:        challenge.nc,
	}
}

func (d *axisPTZDigest) challenge() *digestChallenge {
	if d == nil {
		return nil
	}
	return &digestChallenge{
		realm:     d.Realm,
		nonce:     d.Nonce,
		opaque:    d.Opaque,
		qop:       d.QOP,
		algorithm: d.Algorithm,
		nc:        d.NC,
	}
}

//export control_camera_ptz
func control_camera_ptz() {
	defer limitAxisResponseBuffers()()
	document := cameraPTZDocument{FailureClass: cameraPTZFailureInvalidResponse}
	if raw, err := loadRawConfigBytes(); err == nil {
		if request, ok := parseCameraPTZRequest(raw); ok {
			document = runAxisPTZ(context.Background(), raw, request)
		}
	}
	document.Schema = cameraPTZSchemaV1

	payload, err := json.Marshal(document)
	if err == nil {
		err = sdk.SubmitResult(payload)
	}
	if err != nil {
		sdk.Log.Error("failed to submit camera PTZ result")
	}
}

func parseCameraPTZRequest(raw []byte) (cameraPTZRequest, bool) {
	var config map[string]json.RawMessage
	var request cameraPTZRequest
	if json.Unmarshal(raw, &config) != nil || json.Unmarshal(config[cameraPTZRequestConfigKey], &request) != nil {
		return request, false
	}
	return request, request.Schema == cameraPTZRequestSchemaV1 && strings.TrimSpace(request.VendorCameraID) != ""
}

func runAxisPTZ(ctx context.Context, raw []byte, request cameraPTZRequest) cameraPTZDocument {
	timeout := cameraPTZTimeout
	if request.Locator == "" {
		timeout = cameraPTZLocateTimeout
	}
	ctx = axisDeadlineContext{Context: ctx, deadline: time.Now().Add(timeout)}

	client, locator, failureClass := openAxisPTZCamera(ctx, raw, request, timeout)
	if failureClass != "" {
		return cameraPTZDocument{FailureClass: failureClass}
	}
	var document cameraPTZDocument
	if request.Action == cameraPTZActionOpen {
		document = describeAxisPTZ(ctx, client, locator.PTZ)
	} else {
		document.FailureClass = commandAxisPTZ(ctx, client, request, locator.PTZ)
		if client.otherRealm {
			document.FailureClass = cameraPTZFailureAssignmentNotFound
		}
	}
	if document.FailureClass != "" {
		return document
	}
	locator.Digest = newAxisPTZDigest(client.digest)
	encoded, err := json.Marshal(locator)
	if err != nil {
		return cameraPTZDocument{FailureClass: cameraPTZFailureInvalidResponse}
	}
	document.Locator = string(encoded)
	return document
}

func commandAxisPTZ(ctx context.Context, client cameraHTTPGetter, request cameraPTZRequest, ptz CameraPTZ) string {
	path := axisPTZCommandPath(request, ptz)
	if path == "" {
		return cameraPTZFailureUnsupported
	}
	_, failureClass := getAxisPTZ(ctx, client, path, request.Action)
	if request.Action == cameraPTZActionStop && failureClass == cameraPTZFailureUnsupported &&
		(ptz.PanTilt || ptz.Zoom) {
		// This camera may be moving, and the agent gives up on ptz_unsupported.
		return cameraPTZFailureInvalidResponse
	}
	return failureClass
}

// openAxisPTZCamera returns a client for the requested camera. Without a
// locator it finds the camera in the assignment, confirms its identity and
// reads what it can do.
func openAxisPTZCamera(
	ctx context.Context,
	raw []byte,
	request cameraPTZRequest,
	timeout time.Duration,
) (*axisHTTPClient, axisPTZLocator, string) {
	var locator axisPTZLocator
	target := request.VendorCameraID
	if request.Locator != "" {
		if err := json.Unmarshal([]byte(request.Locator), &locator); err != nil {
			return nil, locator, cameraPTZFailureInvalidResponse
		}
	}

	selectTarget := selectAxisTarget
	if request.Locator != "" {
		target, selectTarget = locator.Host, selectAxisTargetAt
	}
	_, cfg, failure := selectTarget(ctx, raw, target)
	if failure != nil {
		return nil, locator, axisPTZFailureClass(failure)
	}
	client, err := newAxisHTTPClient(cfg, timeout)
	if err != nil {
		return nil, locator, cameraPTZFailureConnectFailed
	}
	client.base.Timeout = min(client.Timeout(), timeout)
	if request.Locator != "" {
		if locator.Digest != nil {
			client.digest = locator.Digest.challenge()
			// An AXIS camera's realm carries its serial number. Another realm is
			// another camera at this address, which must not be moved.
			client.expectedRealm = locator.Digest.Realm
		}
		return client, locator, ""
	}

	if failure := checkAxisCameraIdentity(ctx, client, cfg, request.VendorCameraID); failure != nil {
		return nil, locator, axisPTZFailureClass(failure)
	}
	ptz, failureClass := readAxisPTZ(ctx, client)
	return client, axisPTZLocator{Host: axisHTTPBaseHost(cfg), PTZ: ptz}, failureClass
}

func readAxisPTZ(ctx context.Context, client cameraHTTPGetter) (CameraPTZ, string) {
	resp, err := client.GetContext(ctx, axisParamPTZPath)
	switch {
	case err != nil:
		return CameraPTZ{}, axisPTZFailureClass(classifyAxisTransportError(err))
	case resp.Status == http.StatusUnauthorized, resp.Status == http.StatusForbidden:
		return CameraPTZ{}, cameraPTZFailureAuthentication
	case resp.Status != http.StatusOK:
		return CameraPTZ{}, cameraPTZFailureInvalidResponse
	}
	ptz := parseAxisPTZ(string(resp.Body))
	switch {
	case ptz == nil:
		return CameraPTZ{}, cameraPTZFailureInvalidResponse
	case *ptz == CameraPTZ{}:
		return CameraPTZ{}, cameraPTZFailureUnsupported
	}
	return *ptz, ""
}

func describeAxisPTZ(ctx context.Context, client cameraHTTPGetter, ptz CameraPTZ) cameraPTZDocument {
	document := cameraPTZDocument{Capabilities: &ptz}
	if ptz.Presets {
		body, failureClass := getAxisPTZ(ctx, client, axisPTZPresetsPath, cameraPTZActionOpen)
		if failureClass != "" {
			return cameraPTZDocument{FailureClass: failureClass}
		}
		document.Presets = parseAxisPresets(body)
	}
	return document
}

// axisPTZCommandPath returns "" for what the camera cannot do. A move names only
// the axes the camera has, and always all of them, so a new direction also ends
// the movement of the previous one.
func axisPTZCommandPath(request cameraPTZRequest, ptz CameraPTZ) string {
	switch request.Action {
	case cameraPTZActionStop:
		// VAPIX documents move=stop for pan and tilt only, and a refusal rejects
		// the whole request. A camera that can only zoom gets just the zoom stop;
		// every other camera is asked, because a preset travel can be stopped too.
		if ptz.Zoom && !ptz.PanTilt && !ptz.Presets {
			return axisPTZZoomStopPath
		}
		if ptz.Zoom {
			return axisPTZStopPath + "&continuouszoommove=0"
		}
		return axisPTZStopPath
	case cameraPTZActionMove:
		var speeds []string
		if ptz.PanTilt {
			speeds = append(speeds, fmt.Sprintf("continuouspantiltmove=%d,%d",
				axisPTZSpeed(request.Pan), axisPTZSpeed(request.Tilt)))
		}
		if ptz.Zoom {
			speeds = append(speeds, fmt.Sprintf("continuouszoommove=%d", axisPTZSpeed(request.Zoom)))
		}
		if len(speeds) == 0 {
			return ""
		}
		return axisPTZPath + strings.Join(speeds, "&")
	case cameraPTZActionPreset:
		if request.PresetID == cameraPTZHomePreset {
			return axisPTZHomePath
		}
		if !ptz.Presets || strings.TrimSpace(request.PresetID) == "" {
			return ""
		}
		return axisPTZPath + "gotoserverpresetname=" + url.QueryEscape(request.PresetID)
	default:
		return ""
	}
}

func axisPTZSpeed(speed int) int {
	return max(-100, min(100, speed))
}

// getAxisPTZ sends one ptz.cgi request. VAPIX answers a command with 204, and
// reports a refusal as 200 with a body that starts with "Error:".
func getAxisPTZ(ctx context.Context, client cameraHTTPGetter, path, action string) (string, string) {
	resp, err := client.GetContext(ctx, path)
	if err != nil {
		return "", axisPTZFailureClass(classifyAxisTransportError(err))
	}
	body := strings.TrimSpace(string(resp.Body))
	switch {
	case resp.Status == http.StatusUnauthorized, resp.Status == http.StatusForbidden:
		// The camera accepted this account for the requests before this one.
		return "", cameraPTZFailureNotPermitted
	case resp.Status == http.StatusOK && strings.HasPrefix(body, "Error:"):
		return "", axisPTZRefusalClass(body, action)
	case resp.Status == http.StatusNoContent,
		resp.Status == http.StatusOK && (body == "" || action == cameraPTZActionOpen):
		return body, ""
	default:
		return "", cameraPTZFailureInvalidResponse
	}
}

// axisPTZRefusalClass reads a refusal. VAPIX documents its form but not its
// wording, so only the control queue is recognized by name.
func axisPTZRefusalClass(body, action string) string {
	switch {
	case strings.Contains(strings.ToLower(body), "queue"):
		return cameraPTZFailureControlQueue
	case action == cameraPTZActionPreset:
		return cameraPTZFailurePresetNotFound
	default:
		return cameraPTZFailureUnsupported
	}
}

func axisPTZFailureClass(failure *axisSourceFailure) string {
	switch failure.class {
	case sdk.CameraSourceFailureAuthentication:
		return cameraPTZFailureAuthentication
	case sdk.CameraSourceFailureConnectTimeout:
		return cameraPTZFailureTimeout
	case sdk.CameraSourceFailureNotFound:
		return cameraPTZFailureAssignmentNotFound
	default:
		return cameraPTZFailureConnectFailed
	}
}

// parseAxisPresets reads the "presetposno<n>=<name>" lines of the first video
// channel, which is the one commands move and the reported streams show.
func parseAxisPresets(body string) []cameraPTZPreset {
	var presets []cameraPTZPreset
	for _, line := range strings.Split(body, "\n") {
		line = strings.TrimSpace(line)
		if channel, ok := strings.CutPrefix(line, axisPresetsHeader); ok && strings.TrimSpace(channel) != "1" {
			break
		}
		key, name, ok := strings.Cut(line, "=")
		if ok && strings.HasPrefix(key, "presetposno") && name != "" {
			presets = append(presets, cameraPTZPreset{ID: name, Name: name})
		}
	}
	return presets
}
