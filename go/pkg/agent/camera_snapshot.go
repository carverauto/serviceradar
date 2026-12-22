/*
 * Copyright 2025 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package agent

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"image/jpeg"
	"strings"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/proto"
)

// The camera snapshot contract between the agent and a camera inventory
// plugin. The request reaches the plugin as a host-owned key in its assignment
// config, next to the credential a scheduled run uses; the plugin submits one
// still or a failure class as its result.
const (
	cameraSnapshotRequestSchema    = "serviceradar.camera_snapshot_request.v1"
	cameraSnapshotSchema           = "serviceradar.camera_snapshot.v1"
	cameraSnapshotRequestConfigKey = "_serviceradar_camera_snapshot_request"
)

const (
	maxCameraSnapshotBytes = 256 * 1024
	// A still is decoded once to prove it is whole; this bounds the memory the
	// decode may take, well above a 4K frame.
	maxCameraSnapshotPixels = 4096 * 4096
	// A wall asks for many cameras at once. Two runs at a time leave plugin
	// slots for scheduled checks; the rest wait inside the command's lifetime.
	maxConcurrentCameraSnapshots  = 2
	cameraSnapshotRunTimeout      = 20 * time.Second
	defaultCameraSnapshotDeadline = 45 * time.Second
	cameraSnapshotSlotRetry       = time.Second
)

// Camera snapshot failure classes, beside the source resolution classes a
// plugin may report. Core stores them, so they are a wire contract.
const (
	cameraSnapshotFailureInvalidRequest = "invalid_request"
	cameraSnapshotFailureUnsupported    = "snapshot_unsupported"
	cameraSnapshotFailureTooLarge       = "image_too_large"
	cameraSnapshotFailureNotJPEG        = "image_invalid"
	cameraSnapshotFailureAPIKeyRequired = "api_key_required"
)

type cameraSnapshotCommand struct {
	PluginAssignmentID string `json:"plugin_assignment_id"`
	VendorCameraID     string `json:"vendor_camera_id"`
}

type cameraSnapshotRequest struct {
	Schema         string `json:"schema"`
	VendorCameraID string `json:"vendor_camera_id"`
}

type cameraSnapshotDocument struct {
	Schema       string `json:"schema"`
	ImageBase64  string `json:"image_base64"`
	FailureClass string `json:"failure_class"`
}

// cameraSnapshotResult is the command result payload: an image or a class.
type cameraSnapshotResult struct {
	ImageBase64  string `json:"image_base64,omitempty"`
	FailureClass string `json:"failure_class,omitempty"`
}

// cameraSnapshotRunner runs one assignment on demand with configJSON.
type cameraSnapshotRunner func(ctx context.Context, assignment *pluginAssignment, configJSON []byte) ([]byte, error)

// cameraSnapshotGate bounds snapshot runs on this agent.
type cameraSnapshotGate struct {
	slots chan struct{}

	mu sync.Mutex
	// unsupported holds the content hashes of plugin modules that answered a
	// snapshot request with something else. Such a plugin ran a whole
	// inventory instead, so no assignment running that module is asked again
	// until its code changes. Concurrent first requests may each probe the
	// module before one records it: they are bounded by the snapshot slots and
	// happen once per module per agent start, which does not justify a lock
	// around the probe.
	unsupported map[string]struct{}
}

func newCameraSnapshotGate() *cameraSnapshotGate {
	return &cameraSnapshotGate{
		slots:       make(chan struct{}, maxConcurrentCameraSnapshots),
		unsupported: make(map[string]struct{}),
	}
}

func (g *cameraSnapshotGate) isUnsupported(assignment *pluginAssignment) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	_, known := g.unsupported[assignment.ContentHash]
	return known
}

// markUnsupported records the module. A module with no known hash cannot be
// told apart from another, so it is not recorded.
func (g *cameraSnapshotGate) markUnsupported(assignment *pluginAssignment) {
	if assignment.ContentHash == "" {
		return
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	g.unsupported[assignment.ContentHash] = struct{}{}
}

// capture returns one still, or the failure class that explains its absence.
func (g *cameraSnapshotGate) capture(
	ctx context.Context,
	assignment *pluginAssignment,
	vendorCameraID string,
	run cameraSnapshotRunner,
) ([]byte, string) {
	configJSON, err := buildCameraSnapshotConfig(assignment.ParamsJSON, vendorCameraID)
	if err != nil {
		return nil, cameraRelayFailureInvalidSourceConfig
	}

	select {
	case g.slots <- struct{}{}:
		defer func() { <-g.slots }()
	case <-ctx.Done():
		return nil, cameraRelayFailureStartDeadline
	}

	// Checked with the slot held, so requests queued behind the first one do
	// not each repeat an inventory run.
	if g.isUnsupported(assignment) {
		return nil, cameraSnapshotFailureUnsupported
	}

	result, err := runCameraSnapshot(ctx, assignment, configJSON, run)
	if err != nil {
		return nil, cameraSnapshotRunFailureClass(err)
	}

	image, failureClass := decodeCameraSnapshot(result)
	if failureClass == cameraSnapshotFailureUnsupported {
		g.markUnsupported(assignment)
	}
	return image, failureClass
}

// runCameraSnapshot waits for a plugin slot while scheduled runs hold them all.
func runCameraSnapshot(
	ctx context.Context,
	assignment *pluginAssignment,
	configJSON []byte,
	run cameraSnapshotRunner,
) ([]byte, error) {
	for {
		result, err := run(ctx, assignment, configJSON)
		if !errors.Is(err, errPluginAdmissionDenied) {
			return result, err
		}
		select {
		case <-time.After(cameraSnapshotSlotRetry):
		case <-ctx.Done():
			return nil, errPluginAdmissionDenied
		}
	}
}

func cameraSnapshotRunFailureClass(err error) string {
	switch {
	case errors.Is(err, errPluginAdmissionDenied):
		// The camera was never asked, so core retries sooner.
		return cameraRelayFailureStartDeadline
	case errors.Is(err, context.DeadlineExceeded), errors.Is(err, context.Canceled):
		return cameraRelayFailureResponseTimeout
	case errors.As(err, new(*pluginModuleLoadError)):
		return cameraRelayFailureSourceResolverUnavailable
	default:
		return cameraRelayFailureUnknown
	}
}

// buildCameraSnapshotConfig returns the assignment's own params with the
// snapshot request added, so the plugin authenticates exactly as a scheduled
// run does.
func buildCameraSnapshotConfig(paramsJSON []byte, vendorCameraID string) ([]byte, error) {
	config := map[string]json.RawMessage{}
	if len(bytes.TrimSpace(paramsJSON)) > 0 {
		if err := json.Unmarshal(paramsJSON, &config); err != nil || config == nil {
			return nil, errCameraSourceResolverParams
		}
	}
	request, err := json.Marshal(cameraSnapshotRequest{
		Schema:         cameraSnapshotRequestSchema,
		VendorCameraID: vendorCameraID,
	})
	if err != nil {
		return nil, fmt.Errorf("encode camera snapshot request: %w", err)
	}
	config[cameraSnapshotRequestConfigKey] = request
	return json.Marshal(config)
}

// decodeCameraSnapshot reads a plugin's answer. An older plugin answers with
// its ordinary inventory result, which is snapshot_unsupported.
func decodeCameraSnapshot(result []byte) ([]byte, string) {
	var document cameraSnapshotDocument
	if err := json.Unmarshal(result, &document); err != nil || document.Schema != cameraSnapshotSchema {
		return nil, cameraSnapshotFailureUnsupported
	}
	if class := strings.TrimSpace(document.FailureClass); class != "" {
		if !isCameraSnapshotFailureClass(class) {
			class = cameraRelayFailureUnknown
		}
		return nil, class
	}
	if base64.StdEncoding.DecodedLen(len(document.ImageBase64)) > maxCameraSnapshotBytes+2 {
		return nil, cameraSnapshotFailureTooLarge
	}
	image, err := base64.StdEncoding.DecodeString(document.ImageBase64)
	if err != nil {
		return nil, cameraSnapshotFailureNotJPEG
	}
	return normalizeCameraSnapshotImage(image)
}

// normalizeCameraSnapshotImage accepts a bounded JPEG that decodes whole and
// drops the padding some cameras send after its end marker.
func normalizeCameraSnapshotImage(image []byte) ([]byte, string) {
	if len(image) > maxCameraSnapshotBytes {
		return nil, cameraSnapshotFailureTooLarge
	}
	end := bytes.LastIndex(image, []byte{0xFF, 0xD9})
	if end < 0 {
		return nil, cameraSnapshotFailureNotJPEG
	}
	image = image[:end+2]
	config, err := jpeg.DecodeConfig(bytes.NewReader(image))
	if err != nil || config.Width <= 0 || config.Height <= 0 ||
		config.Width*config.Height > maxCameraSnapshotPixels {
		return nil, cameraSnapshotFailureNotJPEG
	}
	if _, err := jpeg.Decode(bytes.NewReader(image)); err != nil {
		return nil, cameraSnapshotFailureNotJPEG
	}
	return image, ""
}

func isCameraSnapshotFailureClass(class string) bool {
	switch class {
	case cameraSnapshotFailureInvalidRequest,
		cameraSnapshotFailureTooLarge,
		cameraSnapshotFailureNotJPEG,
		cameraSnapshotFailureAPIKeyRequired:
		return true
	default:
		return isCameraSourceResolutionFailureClass(class)
	}
}

// CaptureCameraSnapshot asks the assignment's plugin for one camera's still.
// It returns the image, or the class that explains its absence.
func (m *PluginManager) CaptureCameraSnapshot(ctx context.Context, assignmentID, vendorCameraID string) ([]byte, string) {
	assignment, ok := m.lookupRunnerAssignment(assignmentID)
	if !ok {
		return nil, cameraRelayFailureSourceResolverUnavailable
	}
	return m.cameraSnapshots.capture(ctx, assignment, vendorCameraID,
		func(ctx context.Context, assignment *pluginAssignment, configJSON []byte) ([]byte, error) {
			return m.runAssignmentOnDemand(ctx, assignment, configJSON, nil, nil, nil, cameraSnapshotRunTimeout)
		})
}

func (p *PushLoop) handleCameraSnapshot(ctx context.Context, cmd *proto.CommandRequest, sender *controlStreamSender) {
	var command cameraSnapshotCommand
	if err := json.Unmarshal(cmd.GetPayloadJson(), &command); err != nil {
		command = cameraSnapshotCommand{}
	}
	assignmentID := strings.TrimSpace(command.PluginAssignmentID)
	vendorCameraID := strings.TrimSpace(command.VendorCameraID)

	p.server.mu.RLock()
	pluginManager := p.server.pluginManager
	p.server.mu.RUnlock()

	var image []byte
	var failureClass string
	switch {
	case assignmentID == "" || vendorCameraID == "":
		failureClass = cameraSnapshotFailureInvalidRequest
	case pluginManager == nil:
		failureClass = cameraRelayFailureSourceResolverUnavailable
	default:
		captureCtx, cancel := context.WithTimeout(ctx, commandRemainingTimeout(cmd, defaultCameraSnapshotDeadline))
		defer cancel()
		image, failureClass = pluginManager.CaptureCameraSnapshot(captureCtx, assignmentID, vendorCameraID)
	}

	message, payload := "camera snapshot captured", cameraSnapshotResult{ImageBase64: base64.StdEncoding.EncodeToString(image)}
	if failureClass != "" {
		message, payload = "camera snapshot failed", cameraSnapshotResult{FailureClass: failureClass}
	}
	if err := sender.Send(commandResult(cmd, failureClass == "", message, payload)); err != nil {
		p.logger.Warn().
			Err(err).
			Str("command_id", cmd.GetCommandId()).
			Msg("Failed to send camera snapshot result")
	}
}
