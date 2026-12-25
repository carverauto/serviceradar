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
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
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

// Prepared cameras open through the real cameraPTZManager and compiled AXIS
// 0.7.0 Wasm plugin with zero camera requests, reuse the Digest challenge on
// the first command and stop, and refuse to log in to another camera that
// takes the address.
func TestAxisCameraWasmPTZPrepareAndRealmGuard(t *testing.T) {
	const (
		user         = "invented-user"
		cameraRealm  = "AXIS_02005E100022"
		otherRealm   = "AXIS_02005E100099"
		cameraSerial = "02005E100022"
		otherSerial  = "02005E100099"
		nonce        = "1122334455667788"
		otherNonce   = "8877665544332211"
	)
	digestFixtureValue := "fixture-digest-delta"

	var (
		mu             sync.Mutex
		replacedCamera bool
		requests       []string
		challenges     int
		otherRealmAuth bool
		basicAuthSeen  bool
		otherMoved     bool
	)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		replaced := replacedCamera
		auth := r.Header.Get("Authorization")
		if strings.HasPrefix(auth, "Basic ") {
			basicAuthSeen = true
		}
		if replaced {
			requests = append(requests, "other:"+r.URL.RequestURI())
			if r.URL.Path == "/axis-cgi/com/ptz.cgi" && strings.Contains(auth, `realm="`+otherRealm+`"`) {
				otherRealmAuth = true
			}
			// Camera B rejects Camera A's Digest realm and advertises its own.
			if !axisFleetVerifyDigest(r.Method, r.URL.RequestURI(), auth, user, digestFixtureValue, otherRealm, otherNonce) {
				mu.Unlock()
				w.Header().Set("WWW-Authenticate", `Digest realm="`+otherRealm+`", nonce="`+otherNonce+`", algorithm=SHA-256, qop="auth"`)
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			if r.URL.Path == "/axis-cgi/com/ptz.cgi" {
				otherMoved = true
			}
			mu.Unlock()
			if r.URL.Path == "/axis-cgi/basicdeviceinfo.cgi" {
				_, _ = w.Write([]byte(`{"apiVersion":"1.3","data":{"propertyList":{"SerialNumber":"` + otherSerial + `"}}}`))
				return
			}
			w.WriteHeader(http.StatusNoContent)
			return
		}
		mu.Unlock()

		if !axisFleetVerifyDigest(r.Method, r.URL.RequestURI(), auth, user, digestFixtureValue, cameraRealm, nonce) {
			mu.Lock()
			challenges++
			mu.Unlock()
			w.Header().Set("WWW-Authenticate", `Digest realm="`+cameraRealm+`", nonce="`+nonce+`", algorithm=SHA-256, qop="auth"`)
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		mu.Lock()
		requests = append(requests, r.URL.RequestURI())
		mu.Unlock()
		switch r.URL.Path {
		case "/axis-cgi/basicdeviceinfo.cgi":
			_, _ = w.Write([]byte(`{"apiVersion":"1.3","data":{"propertyList":{"SerialNumber":"` + cameraSerial + `"}}}`))
		case "/axis-cgi/param.cgi":
			_, _ = w.Write([]byte("root.Properties.PTZ.PTZ=yes\nroot.Properties.PTZ.DigitalPTZ=no\n" +
				"root.PTZ.Support.S1.ContinuousPan=true\nroot.PTZ.Support.S1.ContinuousTilt=true\n" +
				"root.PTZ.Support.S1.ContinuousZoom=true\nroot.PTZ.Support.S1.ServerPreset=true\n"))
		case "/axis-cgi/com/ptz.cgi":
			if r.URL.RawQuery == "query=presetposall" {
				_, _ = w.Write([]byte("Preset Positions for camera 1\npresetposno1=Loading dock\n"))
				return
			}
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

	pluginManager := NewPluginManager(t.Context(), PluginManagerConfig{
		Logger:        logger.NewTestLogger(),
		CacheDir:      t.TempDir(),
		LocalStoreDir: t.TempDir(),
		HTTPClient:    newLoopbackRoutingHTTPClient(srv.Listener.Addr().String()),
	})
	t.Cleanup(pluginManager.Stop)

	params, err := json.Marshal(map[string]any{
		"schema": pluginInputsSchemaV1,
		"template": map[string]any{
			"scheme": "http", "http_port": port, "username": user, "password": digestFixtureValue,
		},
		"inputs": []map[string]any{{
			"entity": "devices",
			"items": []map[string]any{
				{"uid": "sr:axis-synth-22", "ip": "192.0.2.22", "mac": "02:00:5E:10:00:22"},
			},
		}},
	})
	require.NoError(t, err)

	wasm := loadAxisCameraWasmBytes(t)
	module, err := verifiedPluginModule(wasm, "")
	require.NoError(t, err)
	assignment := &pluginAssignment{
		AssignmentID: "assign-axis-ptz-prepare",
		PluginID:     "axis-camera",
		Entrypoint:   "run_check",
		ContentHash:  module.contentHash,
		WasmObject:   "axis-camera.wasm",
		ParamsJSON:   params,
		generation:   "gen-1",
		Capabilities: map[string]bool{
			"get_config": true, "log": true, "submit_result": true, "http_request": true,
		},
		Permissions: pluginPermissions{AllowedNetworks: []string{"192.0.2.0/24"}, AllowedPorts: []int{port}},
		Resources:   pluginResources{RequestedMemoryMB: 64},
	}
	assignment.Permissions.normalize()
	pluginManager.persistCache(pluginManager.cachePath(assignment), wasm)
	pluginManager.runners[assignment.AssignmentID] = newPluginRunner(pluginManager, assignment)
	close(pluginManager.runners[assignment.AssignmentID].done)

	markerDir := t.TempDir()
	events := make(chan *proto.CameraPtzEvent, 16)
	ptzManager := newCameraPTZManager(
		func(ctx context.Context, assignmentID string, req cameraPTZRequest) cameraPTZDocument {
			return pluginManager.RunCameraPTZ(ctx, assignmentID, req)
		},
		pluginManager.ReleaseCameraPTZ,
		pluginManager.CameraPTZRevision,
		markerDir,
		logger.NewTestLogger(),
	)
	t.Cleanup(ptzManager.Shutdown)
	ptzManager.StreamOpened(func(ev *proto.CameraPtzEvent) { events <- ev })

	nextEvent := func() *proto.CameraPtzEvent {
		t.Helper()
		select {
		case ev := <-events:
			return ev
		case <-time.After(10 * time.Second):
			t.Fatal("timed out waiting for CameraPtzEvent")
			return nil
		}
	}

	// 1. Prepare reads the camera once, returns its presets, holds the module,
	//    and creates no control session or movement marker.
	ptzManager.Handle(&proto.CameraPtzRequest{
		SessionId: "page-1",
		Seq:       1,
		Action: &proto.CameraPtzRequest_Prepare{
			Prepare: &proto.CameraPtzOpen{
				PluginAssignmentId: assignment.AssignmentID,
				VendorCameraId:     cameraSerial,
			},
		},
	})
	preparedEv := nextEvent()
	require.Equal(t, "page-1", preparedEv.GetSessionId())
	require.NotNil(t, preparedEv.GetPrepared())
	require.Len(t, preparedEv.GetPrepared().GetPresets(), 1)
	require.Equal(t, "Loading dock", preparedEv.GetPrepared().GetPresets()[0].GetName())
	require.True(t, pluginManager.cameraPTZModules.holds(assignment.AssignmentID, assignment.ContentHash))
	markers, err := cameraPTZMarkers{dir: markerDir}.load()
	require.NoError(t, err)
	require.Empty(t, markers)

	// 2. Taking control opens from memory with ZERO HTTP requests to the camera.
	mu.Lock()
	requests = nil
	challengesBeforeOpen := challenges
	mu.Unlock()

	ptzManager.Handle(&proto.CameraPtzRequest{
		SessionId: "s1",
		Seq:       1,
		Action: &proto.CameraPtzRequest_Open{
			Open: &proto.CameraPtzOpen{
				PluginAssignmentId: assignment.AssignmentID,
				VendorCameraId:     cameraSerial,
			},
		},
	})
	openedEv := nextEvent()
	require.Equal(t, "s1", openedEv.GetSessionId())
	require.NotNil(t, openedEv.GetOpened())
	require.Len(t, openedEv.GetOpened().GetPresets(), 1)

	mu.Lock()
	require.Empty(t, requests, "opening a prepared camera must make zero camera requests")
	mu.Unlock()

	// 3. The first command goes directly to ptz.cgi reusing the prepared Digest
	//    nonce. It is a preset: a move also needs a confirmation every second,
	//    which plugin runs under the race detector can outlast.
	ptzManager.Handle(&proto.CameraPtzRequest{
		SessionId: "s1",
		Seq:       2,
		Action: &proto.CameraPtzRequest_Preset{
			Preset: &proto.CameraPtzGotoPreset{PresetId: openedEv.GetOpened().GetPresets()[0].GetId()},
		},
	})
	appliedEv := nextEvent()
	require.Equal(t, "s1", appliedEv.GetSessionId())
	require.NotNil(t, appliedEv.GetApplied())

	ptzManager.Handle(&proto.CameraPtzRequest{
		SessionId: "s1",
		Seq:       3,
		Action:    &proto.CameraPtzRequest_Stop{Stop: &proto.CameraPtzStop{}},
	})
	stoppedEv := nextEvent()
	require.Equal(t, "s1", stoppedEv.GetSessionId())
	require.Equal(t, cameraPTZStopReleased, stoppedEv.GetStopped().GetReason())
	require.True(t, stoppedEv.GetStopped().GetConfirmed())
	ptzManager.Handle(&proto.CameraPtzRequest{
		SessionId: "s1",
		Seq:       4,
		Action:    &proto.CameraPtzRequest_Close{Close: &proto.CameraPtzClose{}},
	})
	require.Equal(t, cameraPTZStopClosed, nextEvent().GetStopped().GetReason())

	mu.Lock()
	require.Equal(t, []string{
		"/axis-cgi/com/ptz.cgi?gotoserverpresetname=Loading+dock",
		"/axis-cgi/com/ptz.cgi?move=stop&continuouszoommove=0",
	}, requests)
	require.Equal(t, challengesBeforeOpen, challenges, "preset and stop reuse the prepared Digest challenge")

	// 4. Adversarial: another camera now answers at the prepared address with a
	//    different Digest realm. The prepared command must not log into it or move it.
	replacedCamera = true
	requests = nil
	mu.Unlock()

	ptzManager.Handle(&proto.CameraPtzRequest{
		SessionId: "s2",
		Seq:       1,
		Action: &proto.CameraPtzRequest_Open{
			Open: &proto.CameraPtzOpen{
				PluginAssignmentId: assignment.AssignmentID,
				VendorCameraId:     cameraSerial,
			},
		},
	})
	require.NotNil(t, nextEvent().GetOpened())

	ptzManager.Handle(&proto.CameraPtzRequest{
		SessionId: "s2",
		Seq:       2,
		Action: &proto.CameraPtzRequest_Preset{
			Preset: &proto.CameraPtzGotoPreset{PresetId: openedEv.GetOpened().GetPresets()[0].GetId()},
		},
	})
	failedEv := nextEvent()
	require.Equal(t, "s2", failedEv.GetSessionId())
	require.Equal(t, cameraPTZFailureAssignmentNotFound, failedEv.GetFailed().GetFailureClass())

	mu.Lock()
	require.False(t, otherMoved, "another camera at the prepared address must never be moved")
	require.False(t, basicAuthSeen, "must not downgrade to Basic auth against another camera")
	// The first request hit ptz.cgi with Camera A's stale realm and did NOT
	// answer Camera B's Digest challenge (only 1 ptz.cgi request); then the
	// agent dropped the prepared state and ran basicdeviceinfo.cgi which
	// rejected Camera B's serial without issuing any ptz.cgi command.
	ptzHits := 0
	for _, req := range requests {
		if strings.Contains(req, "/axis-cgi/com/ptz.cgi") {
			ptzHits++
		}
	}
	require.Equal(t, 1, ptzHits, "prepared command must not retry ptz.cgi against another realm")
	require.False(t, otherRealmAuth, "prepared login must never answer another camera's Digest realm on ptz.cgi")
	mu.Unlock()
}
