//go:build axis_fleet_scale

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
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"sync/atomic"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

// The built AXIS module moves and stops one camera of a fleet, over
// Digest, while scheduled runs hold every shared plugin slot.
func TestAxisCameraWasmPTZRunsOutsideTheSharedPluginLimit(t *testing.T) {
	const (
		user  = "invented-user"
		realm = "AXIS_PTZ_SYNTH"
		nonce = "0123456789abcdef"
	)
	digestFixtureValue := "fixture-digest-gamma"
	var commands []string
	challenges := 0
	var currentNonce atomic.Value
	currentNonce.Store(nonce)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		activeNonce, _ := currentNonce.Load().(string)
		if !axisFleetVerifyDigest(r.Method, r.URL.RequestURI(), r.Header.Get("Authorization"), user, digestFixtureValue, realm, activeNonce) {
			challenges++
			w.Header().Set("WWW-Authenticate", `Digest realm="`+realm+`", nonce="`+activeNonce+`", algorithm=SHA-256, qop="auth"`)
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/axis-cgi/basicdeviceinfo.cgi":
			_, _ = w.Write([]byte(`{"apiVersion":"1.3","data":{"propertyList":{"SerialNumber":"02005E100022"}}}`))
		case "/axis-cgi/param.cgi":
			_, _ = w.Write([]byte("root.Properties.PTZ.PTZ=yes\nroot.Properties.PTZ.DigitalPTZ=no\n" +
				"root.PTZ.Support.S1.ContinuousPan=true\nroot.PTZ.Support.S1.ContinuousTilt=true\n" +
				"root.PTZ.Support.S1.ContinuousZoom=true\nroot.PTZ.Support.S1.ServerPreset=false\n"))
		case "/axis-cgi/com/ptz.cgi":
			commands = append(commands, r.URL.RawQuery)
			w.WriteHeader(http.StatusNoContent)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(srv.Close)
	srvURL, err := url.Parse(srv.URL)
	require.NoError(t, err)
	port, err := strconv.Atoi(srvURL.Port())
	require.NoError(t, err)

	manager := NewPluginManager(t.Context(), PluginManagerConfig{
		Logger:        logger.NewTestLogger(),
		CacheDir:      t.TempDir(),
		LocalStoreDir: t.TempDir(),
		HTTPClient:    newLoopbackRoutingHTTPClient(srv.Listener.Addr().String()),
	})
	t.Cleanup(manager.Stop)
	manager.setLimits(pluginEngineLimits{MaxConcurrent: 1})
	require.True(t, manager.acquireSlot())

	params, err := json.Marshal(map[string]any{
		"schema": pluginInputsSchemaV1,
		"template": map[string]any{
			"scheme": "http", "http_port": port, "username": user, "password": digestFixtureValue,
		},
		"inputs": []map[string]any{{
			"entity": "devices",
			"items": []map[string]any{
				{"uid": "sr:axis-synth-21", "ip": "192.0.2.21", "mac": "02:00:5E:10:00:21"},
				{"uid": "sr:axis-synth-22", "ip": "192.0.2.22", "mac": "02:00:5E:10:00:22"},
			},
		}},
	})
	require.NoError(t, err)
	wasm := loadAxisCameraWasmBytes(t)
	module, err := verifiedPluginModule(wasm, "")
	require.NoError(t, err)
	assignment := &pluginAssignment{
		AssignmentID: "assign-axis-ptz",
		PluginID:     "axis-camera",
		Entrypoint:   "run_check",
		ContentHash:  module.contentHash,
		WasmObject:   "axis-camera.wasm",
		ParamsJSON:   params,
		Capabilities: map[string]bool{
			"get_config": true, "log": true, "submit_result": true, "http_request": true,
		},
		Permissions: pluginPermissions{AllowedNetworks: []string{"192.0.2.0/24"}, AllowedPorts: []int{port}},
		Resources:   pluginResources{RequestedMemoryMB: 64},
	}
	assignment.Permissions.normalize()
	manager.persistCache(manager.cachePath(assignment), wasm)
	manager.runners[assignment.AssignmentID] = newPluginRunner(manager, assignment)
	close(manager.runners[assignment.AssignmentID].done)

	opened := manager.RunCameraPTZ(t.Context(), assignment.AssignmentID, cameraPTZRequest{
		Action: cameraPTZActionOpen, VendorCameraID: "02005E100022",
	})
	require.Empty(t, opened.FailureClass)
	require.JSONEq(t, `{"pan_tilt":true,"zoom":true,"presets":false}`, string(opened.Capabilities))

	locator := opened.Locator
	for _, request := range []cameraPTZRequest{
		{Action: cameraPTZActionMove, Pan: -40, Tilt: 25},
		{Action: cameraPTZActionStop},
	} {
		request.VendorCameraID, request.Locator = "02005E100022", locator
		answer := manager.RunCameraPTZ(t.Context(), assignment.AssignmentID, request)
		require.Empty(t, answer.FailureClass)
		locator = answer.Locator
	}
	require.Equal(t, 1, challenges, "only open asks the camera for a Digest challenge")
	ha1 := axisFleetSHA256Hex(user + ":" + realm + ":" + digestFixtureValue)
	require.NotContains(t, locator, digestFixtureValue, "locator must not contain the password")
	require.NotContains(t, locator, ha1, "locator must not contain a password-derived Digest HA1")
	require.True(t, manager.cameraPTZModules.holds(assignment.AssignmentID, assignment.ContentHash), "compiled AXIS module stays held for the session")

	// When the camera rotates or drops the Digest nonce, the next command
	// recovers with one 401 retry and subsequent commands reuse the new nonce.
	currentNonce.Store("fedcba9876543210")
	for _, request := range []cameraPTZRequest{
		{Action: cameraPTZActionMove, Pan: 30, Tilt: 0},
		{Action: cameraPTZActionStop},
	} {
		request.VendorCameraID, request.Locator = "02005E100022", locator
		answer := manager.RunCameraPTZ(t.Context(), assignment.AssignmentID, request)
		require.Empty(t, answer.FailureClass)
		locator = answer.Locator
	}
	require.Equal(t, 2, challenges, "a rotated nonce costs one extra challenge, then is reused")
	require.NotContains(t, locator, digestFixtureValue)
	require.NotContains(t, locator, ha1)
	require.Equal(t, []string{
		"continuouspantiltmove=-40,25&continuouszoommove=0",
		"move=stop&continuouszoommove=0",
		"continuouspantiltmove=30,0&continuouszoommove=0",
		"move=stop&continuouszoommove=0",
	}, commands)

	manager.ReleaseCameraPTZ(assignment.AssignmentID)
	require.False(t, manager.cameraPTZModules.holds(assignment.AssignmentID, assignment.ContentHash), "releasing the session drops the held AXIS module")
}
