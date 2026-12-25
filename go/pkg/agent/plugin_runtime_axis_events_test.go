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
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

const (
	axisEventsMotion = "tns1:VideoSource/MotionAlarm"
	axisEventsInput  = "tns1:Device/tnsaxis:IO/VirtualInput"
)

func axisEventsMessage(topic, active string, seconds int64) string {
	return `{"apiVersion":"1.0","method":"events:notify","params":{"notification":{"topic":"` + topic +
		`","timestamp":` + strconv.FormatInt(1_767_225_600_000+seconds*1000, 10) +
		`,"message":{"source":{"port":"1"},"data":{"active":"` + active + `"}}}}}`
}

// The built AXIS module and the agent together keep a Digest-protected event
// stream open: active states first, every change after that, only changes after
// a reconnect, and no connection once the assignment is gone. Another camera
// that refuses the login holds nothing back.
func TestAxisCameraWasmListensForEvents(t *testing.T) {
	const (
		user  = "invented-user"
		realm = "AXIS_02005E100021"
		nonce = "0123456789abcdef"
	)
	password := strings.Join([]string{"fixture", "digest", "epsilon"}, "-")
	sockets := make(chan *websocket.Conn, 4)
	closed := make(chan struct{}, 4)
	subscriptions := make(chan string, 4)
	refused := make(chan struct{}, 16)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		authorization := r.Header.Get("Authorization")
		otherCamera := strings.HasPrefix(r.Host, "192.0.2.22")
		if otherCamera || !axisFleetVerifyDigest(r.Method, r.URL.RequestURI(), authorization, user, password, realm, nonce) {
			if otherCamera && authorization != "" {
				select {
				case refused <- struct{}{}:
				default:
				}
			}
			w.Header().Set("WWW-Authenticate", `Digest realm="`+realm+`", nonce="`+nonce+`", algorithm=SHA-256, qop="auth"`)
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/axis-cgi/basicdeviceinfo.cgi":
			_, _ = w.Write([]byte(`{"apiVersion":"1.3","data":{"propertyList":{"SerialNumber":"02005E100021"}}}`))
		case "/vapix/ws-data-stream":
			upgrader := websocket.Upgrader{}
			conn, err := upgrader.Upgrade(w, r, nil)
			if err != nil {
				return
			}
			_, subscription, err := conn.ReadMessage()
			if err != nil {
				return
			}
			subscriptions <- string(subscription)
			sockets <- conn
			_, _, _ = conn.ReadMessage()
			_ = conn.Close()
			closed <- struct{}{}
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(srv.Close)
	srvURL, err := url.Parse(srv.URL)
	require.NoError(t, err)
	port, err := strconv.Atoi(srvURL.Port())
	require.NoError(t, err)
	address := srv.Listener.Addr().String()

	type event struct{ ID, Device, Active string }
	events := make(chan event, 16)
	manager := NewPluginManager(t.Context(), PluginManagerConfig{
		Logger: logger.NewTestLogger(), CacheDir: t.TempDir(), LocalStoreDir: t.TempDir(),
		HTTPClient: newLoopbackRoutingHTTPClient(address),
	})
	t.Cleanup(manager.Stop)
	manager.admitTelemetry = func(signal PluginSignalTelemetry) error {
		for _, record := range signal.Batch.GetRecords() {
			var payload struct {
				ID       string            `json:"id"`
				Device   map[string]string `json:"device"`
				Unmapped struct {
					Message struct {
						Params struct {
							Notification struct {
								Message struct {
									Data map[string]string `json:"data"`
								} `json:"message"`
							} `json:"notification"`
						} `json:"params"`
					} `json:"axis_ws_payload"`
				} `json:"unmapped"`
			}
			if err := json.Unmarshal(record.GetPayload(), &payload); err != nil {
				return err
			}
			events <- event{payload.ID, payload.Device["uid"], payload.Unmapped.Message.Params.Notification.Message.Data["active"]}
		}
		return nil
	}
	manager.cameraEvents.deps = cameraEventDeps{
		netDial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, address)
		},
		// Reconnect at once instead of waiting.
		jitter: func(time.Duration) time.Duration { return 0 },
	}

	params, err := json.Marshal(map[string]any{
		"schema": pluginInputsSchemaV1,
		"template": map[string]any{
			"scheme": "http", "http_port": port, "username": user, "password": password,
			"collect_events": true, "event_mode": "listen_websocket",
		},
		"inputs": []map[string]any{{"entity": "devices", "items": []map[string]any{
			{"uid": "sr:axis-synth-21", "ip": "192.0.2.21"},
			{"uid": "sr:axis-synth-22", "ip": "192.0.2.22"},
		}}},
	})
	require.NoError(t, err)
	wasm := loadAxisCameraWasmBytes(t)
	module, err := verifiedPluginModule(wasm, "")
	require.NoError(t, err)
	assignment := &pluginAssignment{
		AssignmentID: "assign-axis-events", generation: "1", PluginID: "axis-camera", Entrypoint: "run_check",
		ContentHash: module.contentHash, WasmObject: "axis-camera.wasm", ParamsJSON: params,
		Capabilities: map[string]bool{
			"get_config": true, "log": true, "submit_result": true, "http_request": true,
			"websocket_connect": true, pluginCapabilityEmitTelemetry: true,
		},
		Permissions: pluginPermissions{AllowedNetworks: []string{"192.0.2.0/24"}, AllowedPorts: []int{port}},
		Resources:   pluginResources{RequestedMemoryMB: 64},
	}
	assignment.Permissions.normalize()
	manager.persistCache(manager.cachePath(assignment), wasm)

	say := func(conn *websocket.Conn, messages ...string) {
		for _, message := range messages {
			require.NoError(t, conn.WriteMessage(websocket.TextMessage, []byte(message)))
		}
	}

	manager.syncCameraEventListeners([]*pluginAssignment{assignment})
	conn := <-sockets
	require.Contains(t, <-subscriptions, `"events:configure"`)
	<-refused

	say(conn,
		axisEventsMessage(axisEventsInput, "0", 0),
		axisEventsMessage(axisEventsMotion, "1", 0))
	motion := <-events
	require.Equal(t, "1", motion.Active, "a state that is not active is not sent at first")
	require.Equal(t, "axis:camera:02005E100021", motion.Device)
	say(conn, axisEventsMessage(axisEventsInput, "1", 5), axisEventsMessage(axisEventsInput, "0", 6))
	require.Equal(t, []string{"1", "0"}, []string{(<-events).Active, (<-events).Active}, "a short alarm starts and ends")

	require.NoError(t, conn.Close())
	<-closed
	conn = <-sockets
	<-subscriptions
	// The camera repeats both states; motion ended in the meantime.
	say(conn,
		axisEventsMessage(axisEventsInput, "0", 6),
		axisEventsMessage(axisEventsMotion, "0", 20))
	ended := <-events
	require.Equal(t, "0", ended.Active)
	require.NotEqual(t, motion.ID, ended.ID)

	manager.syncCameraEventListeners(nil)
	<-closed
	manager.Stop()
	require.Empty(t, events, "nothing is sent twice")
	require.Zero(t, manager.Snapshot().OpenConnections)
}
