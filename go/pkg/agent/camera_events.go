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
	"slices"
	"strings"
)

// The camera events contract between the agent and a camera plugin. The agent
// keeps the connections open; everything that is specific to a vendor (address,
// login, subscription, what a message means) is asked of the plugin in short
// runs of its own entrypoint, with the request as a host-owned config key.
const (
	cameraEventsRequestSchema    = "serviceradar.camera_events_request.v1"
	cameraEventsSchema           = "serviceradar.camera_events.v1"
	cameraEventsStatusSchema     = "serviceradar.camera_events_status.v1"
	cameraEventsRequestConfigKey = "_serviceradar_camera_events_request"
	cameraEventsStatusConfigKey  = "_serviceradar_camera_events_status"
	cameraEventsEntrypoint       = "listen_camera_events"

	// An assignment asks for connections by naming this event mode anywhere in
	// its params. The plugin then decides which devices it is meant for.
	cameraEventsListenMode = "listen_websocket"
)

const (
	// plan lists devices and their addresses, a page at a time, without network
	// access.
	cameraEventsActionPlan = "plan"
	// connect turns a device's login challenge into headers and first messages.
	cameraEventsActionConnect = "connect"
	// events hands over received messages. The plugin emits what is worth
	// storing and returns what it wants to remember about each device.
	cameraEventsActionEvents = "events"
)

// Failure classes. The plugin turns them into operator text, so they are a wire
// contract.
const (
	cameraEventsFailureAuthentication  = "authentication"
	cameraEventsFailureUnreachable     = "unreachable"
	cameraEventsFailureUnsupported     = "unsupported"
	cameraEventsFailureNotPermitted    = "not_permitted"
	cameraEventsFailureConnectionLimit = "connection_limit"
	cameraEventsFailureConnectionLost  = "connection_lost"
	cameraEventsFailurePlugin          = "plugin_failed"
	cameraEventsFailurePluginUpgrade   = "plugin_upgrade_required"

	// cameraEventsFailureEmit is the one a plugin reports for a device whose
	// events the agent did not accept. The same messages are offered again.
	cameraEventsFailureEmit = "emit_failed"
)

const (
	// Bounds what the plugin may have the agent remember for one device.
	maxCameraEventsStateBytes = 128 * 1024
	// Bounds the failing devices named to one scheduled run.
	maxCameraEventsStatusDevices = 1000
)

type cameraEventsRequest struct {
	Schema string `json:"schema"`
	Action string `json:"action"`
	// plan
	Offset int `json:"offset,omitempty"`
	// connect and events
	Devices []cameraEventsDeviceInput `json:"devices,omitempty"`
}

// cameraEventsDeviceInput carries Locator and State as the plugin last returned
// them, unread.
type cameraEventsDeviceInput struct {
	ID        string   `json:"id"`
	Locator   string   `json:"locator,omitempty"`
	State     string   `json:"state,omitempty"`
	Challenge string   `json:"challenge,omitempty"`
	Messages  []string `json:"messages,omitempty"`
}

type cameraEventsDocument struct {
	Schema       string                     `json:"schema"`
	FailureClass string                     `json:"failure_class"`
	NextOffset   int                        `json:"next_offset"`
	Devices      []cameraEventsDeviceAnswer `json:"devices"`
}

type cameraEventsDeviceAnswer struct {
	ID           string `json:"id"`
	FailureClass string `json:"failure_class"`
	// plan
	URL                string `json:"url"`
	InsecureSkipVerify bool   `json:"insecure_skip_verify"`
	Locator            string `json:"locator"`
	// connect
	Headers  map[string]string `json:"headers"`
	Messages []string          `json:"messages"`
	// connect and events
	State string `json:"state"`
}

// cameraEventsStatus tells a scheduled run which devices have no connection.
type cameraEventsStatus struct {
	Schema       string `json:"schema"`
	FailureClass string `json:"failure_class,omitempty"`
	// Planned is false until the devices are known.
	Planned   bool                       `json:"planned"`
	Total     int                        `json:"total"`
	Connected int                        `json:"connected"`
	Devices   []cameraEventsDeviceStatus `json:"devices,omitempty"`
	// Omitted counts the devices without a connection that Devices leaves out.
	Omitted int `json:"omitted,omitempty"`
}

// cameraEventsDeviceStatus is a device without a connection. An empty
// FailureClass means the first attempt has not ended.
type cameraEventsDeviceStatus struct {
	ID           string `json:"id"`
	FailureClass string `json:"failure_class,omitempty"`
}

var (
	errCameraEventsInvalidDocument = errors.New("invalid camera events document")
	errCameraEventsState           = errors.New("camera events state is too large")
)

// listensForCameraEvents says whether to ask the assignment's plugin which of
// its devices to keep a connection to.
func (a *pluginAssignment) listensForCameraEvents() bool {
	return a != nil && !a.proxmoxHostAuthorityRequired &&
		a.Capabilities["websocket_connect"] && a.Capabilities[pluginCapabilityEmitTelemetry] &&
		bytes.Contains(a.ParamsJSON, []byte(`"`+cameraEventsListenMode+`"`))
}

// runCameraEvents runs the plugin once. Like a camera movement it takes no
// shared plugin slot: the listener bounds its own runs, and scheduled checks
// must not hold up an alarm.
func (m *PluginManager) runCameraEvents(ctx context.Context, assignment *pluginAssignment, request cameraEventsRequest) (cameraEventsDocument, error) {
	configJSON, err := buildCameraEventsConfig(assignment.ParamsJSON, request)
	if err != nil {
		return cameraEventsDocument{}, err
	}
	// The current assignment has the current download credentials.
	if current, ok := m.lookupRunnerAssignment(assignment.AssignmentID); ok && current.generation == assignment.generation {
		assignment = current
	}
	module, err := m.loadWasm(ctx, assignment)
	if err != nil {
		return cameraEventsDocument{}, &pluginModuleLoadError{err: err}
	}
	m.holdPluginModule(ctx, &m.cameraEventModules, assignment, module)
	result, err := m.executeActionWithWasm(ctx, assignment, cameraEventsEntrypoint, module.wasm, configJSON, nil, nil, nil)
	m.recordExecution(err == nil)
	if err != nil {
		return cameraEventsDocument{}, err
	}
	return decodeCameraEventsDocument(result)
}

// buildCameraEventsConfig gives a run no more than it needs. An assignment can
// name thousands of devices, and a batch of events arrives several times a
// second: reading messages needs no params, and connecting not the target list.
func buildCameraEventsConfig(paramsJSON []byte, request cameraEventsRequest) ([]byte, error) {
	request.Schema = cameraEventsRequestSchema
	switch request.Action {
	case cameraEventsActionEvents:
		paramsJSON = nil
	case cameraEventsActionConnect:
		var params map[string]json.RawMessage
		if err := json.Unmarshal(paramsJSON, &params); err != nil {
			return nil, errCameraSourceResolverParams
		}
		if strings.Contains(string(params["schema"]), pluginInputsSchemaV1) {
			delete(params, "inputs")
		}
		stripped, err := json.Marshal(params)
		if err != nil {
			return nil, fmt.Errorf("encode plugin params: %w", err)
		}
		paramsJSON = stripped
	}
	return addHostConfigKey(paramsJSON, cameraEventsRequestConfigKey, request)
}

func decodeCameraEventsDocument(result []byte) (cameraEventsDocument, error) {
	var document cameraEventsDocument
	if json.Unmarshal(result, &document) != nil || document.Schema != cameraEventsSchema {
		return cameraEventsDocument{}, errCameraEventsInvalidDocument
	}
	tooLarge := func(device cameraEventsDeviceAnswer) bool { return len(device.State) > maxCameraEventsStateBytes }
	if slices.ContainsFunc(document.Devices, tooLarge) {
		return cameraEventsDocument{}, errCameraEventsState
	}
	return document, nil
}

// addCameraEventsStatus tells a scheduled run how its listener is doing.
func (e *pluginExecution) addCameraEventsStatus() {
	listener := e.manager.cameraEvents.listener(e.assignment.AssignmentID)
	if listener == nil {
		return
	}
	config, err := addHostConfigKey(e.configJSON, cameraEventsStatusConfigKey, listener.status())
	if err != nil {
		e.manager.logger.Warn().Err(err).Str("assignment_id", e.assignment.AssignmentID).
			Msg("Running plugin without camera events status")
		return
	}
	e.configJSON = config
}
