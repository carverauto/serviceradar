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
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/proto"
)

// A plugin that predates PTZ must not run at all: its ordinary entrypoint would
// start a whole inventory instead.
func TestCameraPTZNeedsAPluginThatKnowsIt(t *testing.T) {
	t.Parallel()

	manager, assignmentID := newCameraPTZTestPlugin(t, submitResultTestModule([]byte(`{"status":"OK"}`)))

	got := manager.RunCameraPTZ(t.Context(), assignmentID, cameraPTZRequest{Action: cameraPTZActionMove, VendorCameraID: "camera-vendor-1"})
	require.Equal(t, cameraPTZDocument{FailureClass: "plugin_upgrade_required"}, got)

	got = manager.RunCameraPTZ(t.Context(), "assignment-missing", cameraPTZRequest{Action: cameraPTZActionStop})
	require.Equal(t, cameraPTZDocument{FailureClass: "assignment_not_found"}, got)
	require.NotEmpty(t, manager.CameraPTZRevision(assignmentID))
	require.Empty(t, manager.CameraPTZRevision("assignment-missing"))
}

// The compiled plugin outlives a run, so that the next one need not compile it
// again, but not the session or the assignment.
func TestCameraPTZHoldsTheCompiledPluginForTheSession(t *testing.T) {
	t.Parallel()

	answer := submitResultEntrypointTestModule(cameraPTZEntrypoint, []byte(`{"schema":"serviceradar.camera_ptz.v1"}`))
	manager, assignmentID := newCameraPTZTestPlugin(t, answer)
	assignment, ok := manager.lookupRunnerAssignment(assignmentID)
	require.True(t, ok)
	held := func() bool { return manager.cameraPTZModules.holds(assignmentID, assignment.ContentHash) }
	run := func() string {
		return manager.RunCameraPTZ(t.Context(), assignmentID, cameraPTZRequest{Action: cameraPTZActionStop}).FailureClass
	}

	require.Empty(t, run())
	require.True(t, held())
	manager.ReleaseCameraPTZ(assignmentID)
	require.False(t, held())

	require.Empty(t, run())
	require.True(t, held())
	delete(manager.runners, assignmentID)
	require.Equal(t, cameraPTZFailureAssignmentNotFound, run())
	require.False(t, held())
}

func TestDecodeCameraPTZDocument(t *testing.T) {
	t.Parallel()

	for name, tc := range map[string]struct{ result, wantClass string }{
		"accepted":              {`{"schema":"serviceradar.camera_ptz.v1"}`, ""},
		"reported class":        {`{"schema":"serviceradar.camera_ptz.v1","failure_class":"ptz_not_permitted"}`, "ptz_not_permitted"},
		"class it cannot claim": {`{"schema":"serviceradar.camera_ptz.v1","failure_class":"https://viewer@192.0.2.10/"}`, "invalid_response"},
		"another document":      {`{"status":"OK"}`, "invalid_response"},
		"not json":              {`Error`, "invalid_response"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			require.Equal(t, tc.wantClass, decodeCameraPTZDocument([]byte(tc.result)).FailureClass)
		})
	}
}

// newCameraPTZTestPlugin loads wasm as the only assignment of a plugin manager.
func newCameraPTZTestPlugin(t *testing.T, wasm []byte) (*PluginManager, string) {
	t.Helper()

	module, err := verifiedPluginModule(wasm, "")
	require.NoError(t, err)
	manager := newTestPluginManager(t)
	registerTestPluginRunner(t, manager, &proto.PluginAssignmentConfig{
		AssignmentId:  "assignment-example",
		PluginId:      "example-camera",
		Entrypoint:    "run_check",
		Capabilities:  []string{"get_config", "submit_result"},
		WasmObjectKey: "example-camera.wasm",
		ContentHash:   module.contentHash,
	})
	assignment, ok := manager.lookupRunnerAssignment("assignment-example")
	require.True(t, ok)
	manager.persistCache(manager.cachePath(assignment), wasm)
	return manager, assignment.AssignmentID
}
