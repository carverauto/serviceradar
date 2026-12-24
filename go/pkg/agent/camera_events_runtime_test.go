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
	"crypto/tls"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/proto"
)

const testCameraEventsSubscribe = "subscribe"

type loopbackCameraPeer struct {
	wsURL        string
	port         int
	subscribed   chan string
	socketClosed chan struct{}
	sendEvent    chan string
}

func startLoopbackCameraPeer(t *testing.T) *loopbackCameraPeer {
	t.Helper()

	peer := &loopbackCameraPeer{
		subscribed:   make(chan string, 1),
		socketClosed: make(chan struct{}, 1),
		sendEvent:    make(chan string, 1),
	}
	upgrader := websocket.Upgrader{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		conn, err := upgrader.Upgrade(w, req, nil)
		if err != nil {
			return
		}
		defer func() {
			_ = conn.Close()
			select {
			case peer.socketClosed <- struct{}{}:
			default:
			}
		}()
		_, sub, err := conn.ReadMessage()
		if err != nil {
			return
		}
		select {
		case peer.subscribed <- string(sub):
		default:
		}
		go func() {
			if msg, ok := <-peer.sendEvent; ok {
				_ = conn.WriteMessage(websocket.TextMessage, []byte(msg))
			}
		}()
		_, _, _ = conn.ReadMessage()
	}))
	t.Cleanup(server.Close)

	parsed, err := url.Parse(server.URL)
	require.NoError(t, err)
	_, portStr, err := net.SplitHostPort(parsed.Host)
	require.NoError(t, err)
	peer.port, err = strconv.Atoi(portStr)
	require.NoError(t, err)
	peer.wsURL = "ws://" + parsed.Host + "/events"
	return peer
}

// TestCameraEventsRealWasmApplyConfigAndHeldModules drives PluginManager.ApplyConfig
// end-to-end with real Wazero Wasm modules and a real loopback WebSocket device:
// opt-in gating, upgrade-required suppression until assignment changes, live
// listen_camera_events execution, scheduled run_check status injection, and
// independent cameraEventModules vs cameraPTZModules retention.
func TestCameraEventsRealWasmApplyConfigAndHeldModules(t *testing.T) {
	t.Parallel()

	const (
		assignmentID = "assignment-live-wasm"
		listenParams = `{"event_mode":"listen_websocket"}`
	)
	manager := newTestPluginManager(t)
	peer := startLoopbackCameraPeer(t)
	permissionsJSON := fmt.Sprintf(`{"allowed_networks":["127.0.0.0/8"],"allowed_ports":[%d]}`, peer.port)

	persistModule := func(wasm []byte) pluginModule {
		mod, err := verifiedPluginModule(wasm, "")
		require.NoError(t, err)
		manager.persistCache(manager.cachePath(&pluginAssignment{
			AssignmentID: assignmentID,
			ContentHash:  mod.contentHash,
		}), wasm)
		return mod
	}

	makeConfig := func(contentHash, paramsJSON string) *proto.PluginConfig {
		return &proto.PluginConfig{
			Assignments: []*proto.PluginAssignmentConfig{{
				AssignmentId:    assignmentID,
				PluginId:        "invented-camera",
				Entrypoint:      "run_check",
				Enabled:         true,
				IntervalSec:     3600,
				TimeoutSec:      10,
				Capabilities:    []string{"get_config", "submit_result", "websocket_connect", pluginCapabilityEmitTelemetry},
				ParamsJson:      []byte(paramsJSON),
				PermissionsJson: []byte(permissionsJSON),
				WasmObjectKey:   "invented-camera.wasm",
				ContentHash:     contentHash,
			}},
		}
	}

	waitInitialScheduledRun := func() map[string]json.RawMessage {
		var results []PluginResult
		require.Eventually(t, func() bool {
			results = manager.DrainResults(8)
			return len(results) > 0
		}, 10*time.Second, 10*time.Millisecond)
		var echoed map[string]json.RawMessage
		require.NoError(t, json.Unmarshal(results[len(results)-1].Payload, &echoed))
		return echoed
	}

	runScheduledCheck := func() map[string]json.RawMessage {
		assignment, ok := manager.lookupRunnerAssignment(assignmentID)
		require.True(t, ok)
		mod, err := manager.loadWasm(t.Context(), assignment)
		require.NoError(t, err)
		_ = manager.DrainResults(64)
		require.NoError(t, manager.executeWithWasm(t.Context(), assignment, mod))
		results := manager.DrainResults(8)
		require.Len(t, results, 1)
		var echoed map[string]json.RawMessage
		require.NoError(t, json.Unmarshal(results[0].Payload, &echoed))
		return echoed
	}

	// 1. Without listen_websocket in params, no listener starts and scheduled runs stay unchanged.
	legacyMod := persistModule(cameraEventsEchoAndActionTestModule("", nil))
	manager.ApplyConfig(makeConfig(legacyMod.contentHash, `{"event_mode":"poll"}`))
	require.Nil(t, manager.cameraEvents.listener(assignmentID))
	require.False(t, manager.cameraEventModules.holds(assignmentID, legacyMod.contentHash))
	require.NotContains(t, waitInitialScheduledRun(), cameraEventsStatusConfigKey)

	// 2. With listen_websocket and a plugin lacking listen_camera_events, the
	// listener reports plugin_upgrade_required and does not re-ask while unchanged.
	manager.ApplyConfig(makeConfig(legacyMod.contentHash, listenParams))
	upgradeListener := manager.cameraEvents.listener(assignmentID)
	require.NotNil(t, upgradeListener)
	select {
	case <-upgradeListener.done:
	case <-time.After(10 * time.Second):
		t.Fatal("upgrade-required listener did not stop")
	}
	_ = waitInitialScheduledRun()
	require.Equal(t, cameraEventsFailurePluginUpgrade, upgradeListener.status().FailureClass)

	echoed := runScheduledCheck()
	var upgradeStatus cameraEventsStatus
	require.NoError(t, json.Unmarshal(echoed[cameraEventsStatusConfigKey], &upgradeStatus))
	require.Equal(t, cameraEventsFailurePluginUpgrade, upgradeStatus.FailureClass)

	failuresBefore := manager.Snapshot().ExecFailures
	manager.ApplyConfig(makeConfig(legacyMod.contentHash, listenParams))
	require.Same(t, upgradeListener, manager.cameraEvents.listener(assignmentID))
	require.Equal(t, failuresBefore, manager.Snapshot().ExecFailures, "unchanged assignment must not re-run missing entrypoint")

	// 3. Upgrade to a Wasm module exporting listen_camera_events: connect,
	// subscribe, process an event, verify scheduled status and independent held modules.
	actionDoc := fmt.Sprintf(
		`{"schema":"serviceradar.camera_events.v1","devices":[{"id":"cam-loopback","url":%q,"messages":[%q]}]}`,
		peer.wsURL, testCameraEventsSubscribe,
	)
	liveMod := persistModule(cameraEventsEchoAndActionTestModule(cameraEventsEntrypoint, []byte(actionDoc)))
	manager.ApplyConfig(makeConfig(liveMod.contentHash, listenParams))

	select {
	case gotSub := <-peer.subscribed:
		require.Equal(t, testCameraEventsSubscribe, gotSub)
	case <-time.After(10 * time.Second):
		t.Fatal("camera server did not receive subscribe message")
	}
	_ = waitInitialScheduledRun()

	require.Eventually(t, func() bool {
		l := manager.cameraEvents.listener(assignmentID)
		return l != nil && l.status().Connected == 1
	}, 5*time.Second, 20*time.Millisecond)

	execsBeforeEvent := manager.Snapshot().ExecTotal
	peer.sendEvent <- `{"topic":"motion","active":true}`
	require.Eventually(t, func() bool {
		return manager.Snapshot().ExecTotal > execsBeforeEvent
	}, 5*time.Second, 20*time.Millisecond, "incoming WebSocket message should run listen_camera_events")

	var liveStatus cameraEventsStatus
	require.NoError(t, json.Unmarshal(runScheduledCheck()[cameraEventsStatusConfigKey], &liveStatus))
	require.Equal(t, cameraEventsStatus{
		Schema:    cameraEventsStatusSchema,
		Planned:   true,
		Total:     1,
		Connected: 1,
	}, liveStatus)

	// Held compiled module is stored in cameraEventModules independently of cameraPTZModules.
	require.True(t, manager.cameraEventModules.holds(assignmentID, liveMod.contentHash))
	ptzWasm := submitResultEntrypointTestModule(cameraPTZEntrypoint, []byte(`{"schema":"serviceradar.camera_ptz.v1"}`))
	ptzMod, err := verifiedPluginModule(ptzWasm, "")
	require.NoError(t, err)
	assignment, ok := manager.lookupRunnerAssignment(assignmentID)
	require.True(t, ok)
	manager.holdPluginModule(t.Context(), &manager.cameraPTZModules, assignment, ptzMod)
	require.True(t, manager.cameraPTZModules.holds(assignmentID, ptzMod.contentHash))

	manager.ReleaseCameraPTZ(assignmentID)
	require.False(t, manager.cameraPTZModules.holds(assignmentID, ptzMod.contentHash))
	require.True(t, manager.cameraEventModules.holds(assignmentID, liveMod.contentHash),
		"releasing PTZ module must not evict camera event module")

	manager.holdPluginModule(t.Context(), &manager.cameraPTZModules, assignment, ptzMod)
	manager.ApplyConfig(&proto.PluginConfig{})

	select {
	case <-peer.socketClosed:
	case <-time.After(10 * time.Second):
		t.Fatal("removing assignment did not close camera WebSocket")
	}
	require.Eventually(t, func() bool {
		return !manager.cameraEventModules.holds(assignmentID, liveMod.contentHash)
	}, 5*time.Second, 20*time.Millisecond)
	require.True(t, manager.cameraPTZModules.holds(assignmentID, ptzMod.contentHash),
		"stopping camera event listener must not evict PTZ module")
	require.Zero(t, manager.Snapshot().OpenConnections)
}

func TestCameraEventsStaleChallengeRetriesConnect(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble

		var mu sync.Mutex
		var challenges []string
		device := rig.devices[eventsCamA]
		device.server.Handler = http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			switch req.Header.Get("Authorization") {
			case "":
				w.Header().Set("WWW-Authenticate", `Digest realm="cam", nonce="n1"`)
				w.WriteHeader(http.StatusUnauthorized)
				return
			case "stale-answer":
				w.Header().Set("WWW-Authenticate", `Digest realm="cam", nonce="n2", stale=true`)
				w.WriteHeader(http.StatusUnauthorized)
				return
			case "fresh-answer":
			default:
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			upgrader := websocket.Upgrader{}
			conn, err := upgrader.Upgrade(w, req, nil)
			if err != nil {
				return
			}
			defer func() { _ = conn.Close() }()
			_, sub, err := conn.ReadMessage()
			if err != nil || string(sub) != testCameraEventsSubscribe {
				return
			}
			rig.edit(func() {
				device.sockets = append(device.sockets, conn)
				device.open++
			})
			_, _, _ = conn.ReadMessage()
			rig.edit(func() { device.open-- })
		})

		baseRun := rig.manager.cameraEvents.deps.run
		rig.manager.cameraEvents.deps.run = func(ctx context.Context, a *pluginAssignment, req cameraEventsRequest) (cameraEventsDocument, error) {
			if req.Action != cameraEventsActionConnect {
				return baseRun(ctx, a, req)
			}
			input := req.Devices[0]
			mu.Lock()
			challenges = append(challenges, input.Challenge)
			mu.Unlock()
			token := "stale-answer"
			if strings.Contains(input.Challenge, "stale=true") {
				token = "fresh-answer"
			}
			return cameraEventsDocument{
				Schema: cameraEventsSchema,
				Devices: []cameraEventsDeviceAnswer{{
					ID:       input.ID,
					Headers:  map[string]string{"Authorization": token},
					Messages: []string{testCameraEventsSubscribe},
					State:    input.State,
				}},
			}, nil
		}

		rig.assign("revision-1")
		require.Empty(t, rig.disconnected())
		require.Equal(t, []int{0, 0, 0}, rig.tookAttempts(eventsCamA), "stale=true retries immediately without backoff")
		mu.Lock()
		require.Equal(t, []string{
			`Digest realm="cam", nonce="n1"`,
			`Digest realm="cam", nonce="n2", stale=true`,
		}, challenges)
		mu.Unlock()

		rig.say("alarm-on")
		require.Equal(t, []string{eventsCamA + ` alarm-on after ""`}, rig.tookEvents())
	}, eventsCamA)
}

func TestCameraEventsDisallowedPortNotPermitted(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.manager.cameraEvents.deps.run = func(_ context.Context, _ *pluginAssignment, req cameraEventsRequest) (cameraEventsDocument, error) {
			if req.Action == cameraEventsActionPlan && req.Offset == 0 {
				return cameraEventsDocument{
					Schema: cameraEventsSchema,
					Devices: []cameraEventsDeviceAnswer{{
						ID:  eventsCamA,
						URL: "ws://" + eventsCamA + ":8080/events",
					}},
				}, nil
			}
			return cameraEventsDocument{Schema: cameraEventsSchema}, nil
		}

		rig.assign("revision-1")
		require.Equal(t, map[string]string{eventsCamA: cameraEventsFailureNotPermitted}, rig.disconnected())
		require.Empty(t, rig.tookAttempts(eventsCamA))
	}, eventsCamA)
}

func TestPluginWebSocketDialHonorsHTTPTLSTrust(t *testing.T) {
	t.Parallel()

	serverTLS, roots := eventsRigCertificates(t, "127.0.0.1")
	upgrader := websocket.Upgrader{}
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer func() { _ = conn.Close() }()
		_, _, _ = conn.ReadMessage()
	}))
	server.TLS = serverTLS
	server.StartTLS()
	defer server.Close()

	wssURL := "wss" + strings.TrimPrefix(server.URL, "https")

	manager := newTestPluginManager(t)
	manager.httpClient = &http.Client{Transport: &http.Transport{
		TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: roots},
	}}
	exec := &pluginExecution{
		manager:    manager,
		assignment: &pluginAssignment{AssignmentID: "ws-trust-test"},
	}

	conn, resp, err := exec.dialPluginWebSocket(t.Context(), wssURL, nil, 5*time.Second, false)
	if resp != nil && resp.Body != nil {
		_ = resp.Body.Close()
	}
	require.NoError(t, err, "dialPluginWebSocket should trust PluginManager.httpClient roots")
	require.NoError(t, conn.Close())

	manager.httpClient = unavailablePluginHTTPClient(nil)
	for _, skipVerify := range []bool{false, true} {
		failedConn, failedResp, dialErr := exec.dialPluginWebSocket(t.Context(), wssURL, nil, 5*time.Second, skipVerify)
		if failedResp != nil && failedResp.Body != nil {
			_ = failedResp.Body.Close()
		}
		if failedConn != nil {
			_ = failedConn.Close()
		}
		require.Error(t, dialErr, "unavailable HTTP trust must fail closed (insecureSkipVerify=%v)", skipVerify)
	}
}

// cameraEventsEchoAndActionTestModule builds a minimal real WebAssembly module
// whose run_check entrypoint echoes get_config to submit_result, and optionally
// exports actionEntrypoint submitting actionPayload.
func cameraEventsEchoAndActionTestModule(actionEntrypoint string, actionPayload []byte) []byte {
	const payloadOffset = 16384

	section := func(id byte, content []byte) []byte {
		return append(append([]byte{id}, wasmULEB128(uint32(len(content)))...), content...)
	}
	name := func(value string) []byte {
		return append(wasmULEB128(uint32(len(value))), value...)
	}

	types := []byte{
		0x02,
		0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f, // type 0: (i32, i32) -> i32
		0x60, 0x00, 0x00, // type 1: () -> ()
	}

	imports := make([]byte, 0, 38)
	imports = append(imports, 0x02)
	imports = append(imports, name("env")...)
	imports = append(imports, name("get_config")...)
	imports = append(imports, 0x00, 0x00)
	imports = append(imports, name("env")...)
	imports = append(imports, name("submit_result")...)
	imports = append(imports, 0x00, 0x00)

	hasAction := actionEntrypoint != ""
	functions := []byte{0x01, 0x01}
	exportCount := byte(0x02)
	if hasAction {
		functions = []byte{0x02, 0x01, 0x01}
		exportCount = 0x03
	}
	memory := []byte{0x01, 0x00, 0x01}

	exports := append([]byte{exportCount}, name("memory")...)
	exports = append(exports, 0x02, 0x00)
	exports = append(exports, name("run_check")...)
	exports = append(exports, 0x00, 0x02)
	if hasAction {
		exports = append(exports, name(actionEntrypoint)...)
		exports = append(exports, 0x00, 0x03)
	}

	echoBody := make([]byte, 0, 24)
	echoBody = append(echoBody, 0x01, 0x01, 0x7f, 0x41, 0x00, 0x41)
	echoBody = append(echoBody, wasmSLEB128(payloadOffset)...)
	echoBody = append(echoBody, 0x10, 0x00, 0x21, 0x00, 0x41, 0x00, 0x20, 0x00, 0x10, 0x01, 0x1a, 0x0b)

	code := append([]byte{0x01}, wasmULEB128(uint32(len(echoBody)))...)
	code = append(code, echoBody...)
	if hasAction {
		actionBody := make([]byte, 0, 20)
		actionBody = append(actionBody, 0x00, 0x41)
		actionBody = append(actionBody, wasmSLEB128(payloadOffset)...)
		actionBody = append(actionBody, 0x41)
		actionBody = append(actionBody, wasmSLEB128(int32(len(actionPayload)))...)
		actionBody = append(actionBody, 0x10, 0x01, 0x1a, 0x0b)
		code[0] = 0x02
		code = append(code, wasmULEB128(uint32(len(actionBody)))...)
		code = append(code, actionBody...)
	}

	sections := [][]byte{
		section(1, types),
		section(2, imports),
		section(3, functions),
		section(5, memory),
		section(7, exports),
		section(10, code),
	}
	if len(actionPayload) > 0 {
		data := make([]byte, 0, 16+len(actionPayload))
		data = append(data, 0x01, 0x00, 0x41)
		data = append(data, wasmSLEB128(payloadOffset)...)
		data = append(data, 0x0b)
		data = append(data, wasmULEB128(uint32(len(actionPayload)))...)
		data = append(data, actionPayload...)
		sections = append(sections, section(11, data))
	}

	module := []byte{0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00}
	for _, s := range sections {
		module = append(module, s...)
	}
	return module
}
