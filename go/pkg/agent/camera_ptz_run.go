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
	"encoding/json"
	"errors"
	"fmt"
)

// The camera PTZ contract between the agent and a camera plugin. The request
// reaches the plugin as a host-owned key in its assignment config, next to the
// credential a scheduled run uses. It has its own entrypoint: a plugin that
// predates it has no such export, so it is refused before any of its code runs.
const (
	cameraPTZRequestSchema    = "serviceradar.camera_ptz_request.v1"
	cameraPTZSchema           = "serviceradar.camera_ptz.v1"
	cameraPTZRequestConfigKey = "_serviceradar_camera_ptz_request"
	cameraPTZEntrypoint       = "control_camera_ptz"

	// Bounds what one session's answer may put on the control stream.
	maxCameraPTZDocumentBytes = 64 * 1024
)

const (
	cameraPTZActionOpen   = "open"
	cameraPTZActionMove   = "move"
	cameraPTZActionStop   = "stop"
	cameraPTZActionPreset = "preset"
)

// Camera PTZ failure classes. Core turns them into operator text, so they are
// a wire contract.
const (
	cameraPTZFailureAuthentication     = "authentication"
	cameraPTZFailureNotPermitted       = "ptz_not_permitted"
	cameraPTZFailureControlQueue       = "camera_control_queue_enabled"
	cameraPTZFailurePresetNotFound     = "preset_not_found"
	cameraPTZFailureUnsupported        = "ptz_unsupported"
	cameraPTZFailureConnectFailed      = "connect_failed"
	cameraPTZFailureTimeout            = "timeout"
	cameraPTZFailureInvalidResponse    = "invalid_response"
	cameraPTZFailureAssignmentNotFound = "assignment_not_found"
	cameraPTZFailurePluginUpgrade      = "plugin_upgrade_required"
)

// cameraPTZRequest is one request to the plugin. Locator is what the plugin
// last returned, passed back unread.
type cameraPTZRequest struct {
	Schema         string `json:"schema"`
	VendorCameraID string `json:"vendor_camera_id"`
	Locator        string `json:"locator,omitempty"`
	Action         string `json:"action"`
	Pan            int32  `json:"pan,omitempty"`
	Tilt           int32  `json:"tilt,omitempty"`
	Zoom           int32  `json:"zoom,omitempty"`
	PresetID       string `json:"preset_id,omitempty"`
}

type cameraPTZPreset struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

type cameraPTZDocument struct {
	Schema       string            `json:"schema"`
	FailureClass string            `json:"failure_class"`
	Locator      string            `json:"locator"`
	Capabilities json.RawMessage   `json:"capabilities"`
	Presets      []cameraPTZPreset `json:"presets"`
}

// RunCameraPTZ asks the assignment's plugin for one camera movement and returns
// its answer, whose FailureClass is empty when the camera accepted it. The run
// takes no shared plugin slot, so scheduled checks can never hold up a stop;
// the PTZ session manager bounds how many there are.
func (m *PluginManager) RunCameraPTZ(ctx context.Context, assignmentID string, request cameraPTZRequest) cameraPTZDocument {
	assignment, ok := m.lookupRunnerAssignment(assignmentID)
	if !ok {
		m.ReleaseCameraPTZ(assignmentID)
		return cameraPTZDocument{FailureClass: cameraPTZFailureAssignmentNotFound}
	}

	result, err := m.executeCameraPTZ(ctx, assignment, request)
	m.recordExecution(err == nil)
	if err != nil {
		class := cameraPTZRunFailureClass(ctx, err)
		m.logger.Warn().
			Err(err).
			Str("assignment_id", assignment.AssignmentID).
			Str("failure_class", class).
			Msg("Camera PTZ plugin run failed")
		return cameraPTZDocument{FailureClass: class}
	}
	return decodeCameraPTZDocument(result)
}

func (m *PluginManager) executeCameraPTZ(ctx context.Context, assignment *pluginAssignment, request cameraPTZRequest) ([]byte, error) {
	configJSON, err := buildCameraPTZConfig(assignment.ParamsJSON, request)
	if err != nil {
		return nil, err
	}
	module, err := m.loadWasm(ctx, assignment)
	if err != nil {
		return nil, &pluginModuleLoadError{err: err}
	}
	m.holdPluginModule(ctx, &m.cameraPTZModules, assignment, module)
	return m.executeActionWithWasm(ctx, assignment, cameraPTZEntrypoint, module.wasm, configJSON, nil, nil, nil)
}

func cameraPTZRunFailureClass(ctx context.Context, err error) string {
	switch {
	case errors.Is(err, errEntrypointNotFound):
		return cameraPTZFailurePluginUpgrade
	case ctx.Err() != nil:
		return cameraPTZFailureTimeout
	case errors.As(err, new(*pluginModuleLoadError)):
		return cameraPTZFailureAssignmentNotFound
	default:
		return cameraPTZFailureInvalidResponse
	}
}

// buildCameraPTZConfig returns the assignment's own params with the request
// added, so the plugin authenticates exactly as a scheduled run does.
func buildCameraPTZConfig(paramsJSON []byte, request cameraPTZRequest) ([]byte, error) {
	request.Schema = cameraPTZRequestSchema
	return addHostConfigKey(paramsJSON, cameraPTZRequestConfigKey, request)
}

// addHostConfigKey returns paramsJSON with a host-owned top-level key set,
// replacing whatever the assignment carried under that name.
func addHostConfigKey(paramsJSON []byte, key string, value any) ([]byte, error) {
	config := map[string]json.RawMessage{}
	if len(bytes.TrimSpace(paramsJSON)) > 0 {
		if err := json.Unmarshal(paramsJSON, &config); err != nil || config == nil {
			return nil, errCameraSourceResolverParams
		}
	}
	encoded, err := json.Marshal(value)
	if err != nil {
		return nil, fmt.Errorf("encode %s: %w", key, err)
	}
	config[key] = encoded
	return json.Marshal(config)
}

func decodeCameraPTZDocument(result []byte) cameraPTZDocument {
	invalid := cameraPTZDocument{FailureClass: cameraPTZFailureInvalidResponse}
	var document cameraPTZDocument
	if len(result) > maxCameraPTZDocumentBytes || json.Unmarshal(result, &document) != nil ||
		document.Schema != cameraPTZSchema {
		return invalid
	}
	switch document.FailureClass {
	case "",
		cameraPTZFailureAuthentication,
		cameraPTZFailureNotPermitted,
		cameraPTZFailureControlQueue,
		cameraPTZFailurePresetNotFound,
		cameraPTZFailureUnsupported,
		cameraPTZFailureConnectFailed,
		cameraPTZFailureTimeout,
		cameraPTZFailureInvalidResponse,
		cameraPTZFailureAssignmentNotFound:
		return document
	default:
		return invalid
	}
}
