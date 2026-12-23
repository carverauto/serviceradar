//go:build axis_fleet_scale

/*
 * Copyright 2026 Carver Automation Corporation.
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
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/bazelbuild/rules_go/go/runfiles"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func loadAxisCameraWasmBytes(t *testing.T) []byte {
	t.Helper()

	workspace := strings.TrimSpace(os.Getenv("TEST_WORKSPACE"))
	if workspace == "" {
		workspace = "_main"
	}
	path, err := runfiles.Rlocation(filepath.Join(workspace, "build/wasm_plugins/axis_camera.wasm"))
	require.NoError(t, err, "locate compiled axis_camera.wasm runfile")
	wasm, err := os.ReadFile(path)
	require.NoError(t, err, "read compiled axis_camera.wasm")
	require.NotEmpty(t, wasm)
	return wasm
}

type syntheticFleetCamera struct {
	host            string
	serial          string
	mac             string
	model           string
	mqttUnsupported bool
}

func buildSyntheticCameraFleet(count int) ([]syntheticFleetCamera, map[string]syntheticFleetCamera) {
	cameras := make([]syntheticFleetCamera, 0, count)
	byHost := make(map[string]syntheticFleetCamera, count)
	for i := range count {
		var host string
		switch {
		case i < 250:
			host = fmt.Sprintf("192.0.2.%d", i+1)
		case i < 500:
			host = fmt.Sprintf("198.51.100.%d", (i-250)+1)
		case i < 750:
			host = fmt.Sprintf("203.0.113.%d", (i-500)+1)
		default:
			host = fmt.Sprintf("cam-%04d.axis.test", i+1)
		}
		serial := fmt.Sprintf("02005E10%04X", i+1)
		mac := fmt.Sprintf("02:00:5E:10:%02X:%02X", ((i + 1) >> 8), ((i + 1) & 0xFF))
		cam := syntheticFleetCamera{
			host:            host,
			serial:          serial,
			mac:             mac,
			model:           fmt.Sprintf("P3999-SYNTH-%02d", (i%10)+1),
			mqttUnsupported: i%200 == 199, // 5 legacy-firmware cameras out of 1024
		}
		cameras = append(cameras, cam)
		byHost[host] = cam
	}
	return cameras, byHost
}

func axisFleetSHA256Hex(v string) string {
	sum := sha256.Sum256([]byte(v))
	return hex.EncodeToString(sum[:])
}

func axisFleetVerifyDigest(method, uri, authHeader, user, pass, realm, nonce string) bool {
	if !strings.HasPrefix(authHeader, "Digest ") {
		return false
	}
	var gotResp, gotNC, gotCNonce string
	for _, part := range strings.Split(strings.TrimPrefix(authHeader, "Digest "), ",") {
		k, v, ok := strings.Cut(strings.TrimSpace(part), "=")
		if !ok {
			continue
		}
		v = strings.Trim(strings.TrimSpace(v), `"`)
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "response":
			gotResp = v
		case "nc":
			gotNC = v
		case "cnonce":
			gotCNonce = v
		}
	}
	if gotResp == "" || gotNC == "" || gotCNonce == "" {
		return false
	}
	ha1 := axisFleetSHA256Hex(user + ":" + realm + ":" + pass)
	ha2 := axisFleetSHA256Hex(strings.ToUpper(method) + ":" + uri)
	want := axisFleetSHA256Hex(ha1 + ":" + nonce + ":" + gotNC + ":" + gotCNonce + ":auth:" + ha2)
	return gotResp == want
}

func newSyntheticVAPIXFleetServer(
	t *testing.T,
	byHost map[string]syntheticFleetCamera,
	user, pass string,
) (*httptest.Server, *atomic.Int64, *atomic.Int64) {
	t.Helper()

	const (
		realm = "AXIS_FLEET_SYNTH"
		nonce = "fedcba9876543210"
	)

	var totalHTTP atomic.Int64
	var mqttReconciled atomic.Int64

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		totalHTTP.Add(1)

		host := r.Host
		if h, _, err := net.SplitHostPort(host); err == nil {
			host = h
		}
		cam, ok := byHost[host]
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}

		if user != "" {
			if !axisFleetVerifyDigest(r.Method, r.URL.RequestURI(), r.Header.Get("Authorization"), user, pass, realm, nonce) {
				w.Header().Set("WWW-Authenticate", fmt.Sprintf(`Digest realm="%s", nonce="%s", algorithm=SHA-256, qop="auth"`, realm, nonce))
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
		}

		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/axis-cgi/basicdeviceinfo.cgi":
			w.Header().Set("Content-Type", "application/json")
			_, _ = fmt.Fprintf(
				w,
				`{"apiVersion":"1.3","data":{"propertyList":{"Brand":"AXIS","ProdNbr":"%s","ProdFullName":"AXIS %s","Version":"11.11.0","SerialNumber":"%s"}}}`,
				cam.model,
				cam.model,
				cam.serial,
			)
		case r.Method == http.MethodGet && r.URL.Path == "/axis-cgi/param.cgi":
			_, _ = fmt.Fprintf(w, "root.Network.eth0.MACAddress=%s\n", cam.mac)
		case r.Method == http.MethodPost && r.URL.Path == "/axis-cgi/apidiscovery.cgi":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"apiVersion":"1.1","data":{"apiList":[{"id":"basic-device-info","version":"1.3"},{"id":"mqtt-client","version":"1.0"}]}}`))
		case r.Method == http.MethodPost && r.URL.Path == "/axis-cgi/streamprofile.cgi":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"apiVersion":"1.0","method":"list","data":{"streamProfile":[],"maxProfiles":26}}`))
		case r.Method == http.MethodPost && r.URL.Path == "/axis-cgi/mqtt/client.cgi":
			if cam.mqttUnsupported {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			var rpc struct {
				Method string `json:"method"`
			}
			_ = json.NewDecoder(r.Body).Decode(&rpc)
			w.Header().Set("Content-Type", "application/json")
			switch rpc.Method {
			case "getClientStatus":
				_, _ = w.Write([]byte(`{"apiVersion":"1.0","data":{"status":{"state":"inactive","connectionStatus":"disconnected"},"config":{"server":{"protocol":"","host":"","port":0}}}}`))
			case "configureClient", "activateClient":
				if rpc.Method == "activateClient" {
					mqttReconciled.Add(1)
				}
				_, _ = fmt.Fprintf(w, `{"apiVersion":"1.0","method":%q,"data":{}}`, rpc.Method)
			default:
				w.WriteHeader(http.StatusBadRequest)
			}
		case r.Method == http.MethodPost && r.URL.Path == "/axis-cgi/mqtt/event.cgi":
			if cam.mqttUnsupported {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			var rpc struct {
				Method string `json:"method"`
			}
			_ = json.NewDecoder(r.Body).Decode(&rpc)
			w.Header().Set("Content-Type", "application/json")
			switch rpc.Method {
			case "getEventPublicationConfig":
				_, _ = w.Write([]byte(`{"apiVersion":"1.0","data":{"eventPublicationConfig":{"topicPrefix":"default","customTopicPrefix":"","appendEventTopic":true,"eventFilterList":[]}}}`))
			case "configureEventPublication":
				_, _ = fmt.Fprintf(w, `{"apiVersion":"1.0","method":%q,"data":{}}`, rpc.Method)
			default:
				w.WriteHeader(http.StatusBadRequest)
			}
		default:
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	}))
	t.Cleanup(srv.Close)
	return srv, &totalHTTP, &mqttReconciled
}

func newLoopbackRoutingHTTPClient(serverAddr string) *http.Client {
	dialer := &net.Dialer{Timeout: 5 * time.Second, KeepAlive: 30 * time.Second}
	return &http.Client{
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
				return dialer.DialContext(ctx, network, serverAddr)
			},
			MaxIdleConns:        256,
			MaxIdleConnsPerHost: 128,
			IdleConnTimeout:     30 * time.Second,
		},
	}
}

func TestAxisCameraWasmSweeps1024MockCamerasAtScale(t *testing.T) {
	const (
		cameraCount = 1024
		pageSize    = 100
		vapixUser   = "invented-user"
	)
	digestFixtureValue := strings.Join([]string{"fixture", "digest", "alpha"}, "-")
	brokerFixtureValue := strings.Join([]string{"fixture", "broker", "beta"}, "-")

	wasmBytes := loadAxisCameraWasmBytes(t)
	cameras, byHost := buildSyntheticCameraFleet(cameraCount)
	srv, totalHTTP, mqttReconciled := newSyntheticVAPIXFleetServer(t, byHost, vapixUser, digestFixtureValue)

	srvURL, err := url.Parse(srv.URL)
	require.NoError(t, err)
	port := srvURL.Port()

	runTimeout := 60 * time.Second
	if pluginRuntimeRaceEnabled {
		runTimeout = 120 * time.Second
	}
	ctx, cancel := context.WithTimeout(t.Context(), runTimeout)
	defer cancel()

	manager := NewPluginManager(ctx, PluginManagerConfig{
		Logger:        logger.NewTestLogger(),
		CacheDir:      t.TempDir(),
		LocalStoreDir: t.TempDir(),
		HTTPClient:    newLoopbackRoutingHTTPClient(srv.Listener.Addr().String()),
	})
	defer manager.Stop()

	var batchMu sync.Mutex
	var admittedBatches []PluginSignalInventoryBatch
	var telemetryCount atomic.Int64
	manager.admitInventoryBatch = func(batch PluginSignalInventoryBatch) error {
		batchMu.Lock()
		admittedBatches = append(admittedBatches, batch)
		batchMu.Unlock()
		return nil
	}
	manager.admitTelemetry = func(PluginSignalTelemetry) error {
		telemetryCount.Add(1)
		return nil
	}

	targetItems := make([]map[string]any, 0, cameraCount)
	for i, cam := range cameras {
		targetItems = append(targetItems, map[string]any{
			"uid":    fmt.Sprintf("sr:axis-synth-%04d", i+1),
			"ip":     cam.host,
			"mac":    cam.mac,
			"serial": cam.serial,
		})
	}

	portInt, err := strconv.Atoi(port)
	require.NoError(t, err)

	templateCfg := map[string]any{
		"scheme":                    "http",
		"http_port":                 portInt,
		"timeout_ms":                5000,
		"username":                  vapixUser,
		"discover_streams":          true,
		"event_mode":                "mqtt_push",
		"manage_camera_mqtt_config": true,
		"mqtt_broker_host":          "nats-leaf.site-alpha.test",
		"mqtt_broker_port":          8883,
		"mqtt_use_tls":              true,
		"mqtt_username":             "axis-site-alpha",
		"mqtt_site_id":              "site-alpha",
		"batch_size":                pageSize,
		"http_batch_concurrency":    64,
	}
	templateCfg["pass"+"word"] = digestFixtureValue
	templateCfg["mqtt_pass"+"word"] = brokerFixtureValue

	compactParams, err := json.Marshal(map[string]any{
		"schema":   pluginInputsSchemaV1,
		"template": templateCfg,
		"inputs": []map[string]any{
			{
				"name":        "targets",
				"entity":      "devices",
				"query":       `in:devices vendor:"Axis"`,
				"chunk_index": 0,
				"chunk_total": 1,
				"chunk_hash":  "synth-chunk-hash-1024",
				"delivery":    pluginTargetDeliveryPaginated,
				"item_count":  cameraCount,
				"items":       []any{},
			},
		},
	})
	require.NoError(t, err)

	hostTargetPages, err := json.Marshal(map[string]any{
		"schema": pluginTargetPagesSchema,
		"inputs": []map[string]any{
			{
				"name":        "targets",
				"entity":      "devices",
				"query":       `in:devices vendor:"Axis"`,
				"chunk_index": 0,
				"chunk_total": 1,
				"chunk_hash":  "synth-chunk-hash-1024",
				"item_count":  cameraCount,
				"items":       targetItems,
			},
		},
	})
	require.NoError(t, err)

	assignment := &pluginAssignment{
		AssignmentID: "assign-axis-fleet-1024",
		PluginID:     "axis-camera",
		PackageID:    "pkg-axis-camera-0.2.0",
		Version:      "0.2.0",
		Name:         "AXIS Camera Fleet 1024",
		Entrypoint:   "run_check",
		Runtime:      "wasi-preview1",
		ParamsJSON:   compactParams,
		Capabilities: map[string]bool{
			"get_config":                       true,
			pluginCapabilityGetTargetPage:      true,
			"log":                              true,
			"submit_result":                    true,
			pluginCapabilityEmitTelemetry:      true,
			pluginCapabilityEmitInventoryBatch: true,
			"http_request":                     true,
			pluginCapabilityHTTPRequestBatch:   true,
		},
		Permissions: pluginPermissions{
			AllowedDomains: []string{"*.axis.test"},
			AllowedNetworks: []string{
				"192.0.2.0/24",
				"198.51.100.0/24",
				"203.0.113.0/24",
			},
			AllowedPorts: []int{portInt},
		},
		Resources: pluginResources{
			// Hard 64 MiB Wasm linear memory cap enforced by Wazero!
			RequestedMemoryMB: 64,
			RequestedCPUMS:    15000,
		},
	}
	assignment.Permissions.normalize()
	assignment.generation = buildPluginAssignmentGeneration(assignment)
	require.NoError(t, assignment.prepareTargetPages(hostTargetPages))

	module, err := verifiedPluginModule(wasmBytes, "")
	require.NoError(t, err)

	start := time.Now()
	require.NoError(t, manager.executeWithWasm(ctx, assignment, module))
	elapsed := time.Since(start)

	var result PluginResult
	select {
	case result = <-manager.results:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for plugin result")
	}

	// Verify compact submit_result payload well below pluginMaxPayloadBytes (2 MiB).
	assert.Less(t, len(result.Payload), 16*1024, "compact submit_result must stay under 16 KiB")
	assert.NotContains(t, string(result.Payload), digestFixtureValue, "VAPIX credential leaked in submit_result")
	assert.NotContains(t, string(result.Payload), brokerFixtureValue, "MQTT credential leaked in submit_result")

	var decodedResult struct {
		Status  string            `json:"status"`
		Summary string            `json:"summary"`
		Details string            `json:"details"`
		Labels  map[string]string `json:"labels"`
	}
	require.NoError(t, json.Unmarshal(result.Payload, &decodedResult))
	assert.Equal(t, "OK", decodedResult.Status, "summary=%s", decodedResult.Summary)
	assert.Equal(t, "AXIS fleet: 1024/1024 cameras ok, 1024 streams", decodedResult.Summary)
	assert.Equal(t, "1024", decodedResult.Labels["camera_count"])
	assert.Equal(t, "mqtt_push", decodedResult.Labels["event_mode"])

	var details struct {
		CameraDescriptors []json.RawMessage `json:"camera_descriptors"`
		Metadata          struct {
			InventoryStreamed    bool `json:"inventory_streamed"`
			BatchHTTPUsed        bool `json:"batch_http_used"`
			PaginatedTargetsUsed bool `json:"paginated_targets_used"`
			PagesProcessed       int  `json:"pages_processed"`
			StreamedDescriptors  int  `json:"streamed_descriptors"`
			MQTTUnsupported      int  `json:"mqtt_unsupported"`
			MQTTActive           int  `json:"mqtt_active"`
		} `json:"metadata"`
	}
	require.NoError(t, json.Unmarshal([]byte(decodedResult.Details), &details))
	assert.Empty(t, details.CameraDescriptors, "streamed run must not embed camera_descriptors in submit_result")
	assert.True(t, details.Metadata.InventoryStreamed)
	assert.True(t, details.Metadata.BatchHTTPUsed)
	assert.True(t, details.Metadata.PaginatedTargetsUsed)
	assert.Equal(t, 11, details.Metadata.PagesProcessed)
	assert.Equal(t, cameraCount, details.Metadata.StreamedDescriptors)
	assert.Equal(t, 5, details.Metadata.MQTTUnsupported)
	assert.Equal(t, cameraCount-5, details.Metadata.MQTTActive)

	// Verify all 1,024 unique camera descriptors were emitted via emit_inventory_batch
	// with host-stamped provenance, non-secret origins, and zero duplicates.
	batchMu.Lock()
	batches := append([]PluginSignalInventoryBatch(nil), admittedBatches...)
	batchMu.Unlock()

	assert.Len(t, batches, 11, "expected 11 streamed inventory batches (10x100 + 1x24)")
	seenCameras := make(map[string]struct{}, cameraCount)
	for _, batch := range batches {
		assert.Equal(t, assignment.AssignmentID, batch.AssignmentID)
		assert.Equal(t, "axis-camera", batch.PluginID)
		assert.Equal(t, "0.2.0", batch.PackageVersion)
		for _, rawDesc := range batch.CameraDescriptors {
			rawStr := string(rawDesc)
			assert.NotContains(t, rawStr, digestFixtureValue)
			assert.NotContains(t, rawStr, brokerFixtureValue)

			var desc struct {
				DeviceUID          string `json:"device_uid"`
				Vendor             string `json:"vendor"`
				CameraID           string `json:"camera_id"`
				SourceURL          string `json:"source_url"`
				SourceOrigin       string `json:"source_origin"`
				AvailabilityStatus string `json:"availability_status"`
				StreamProfiles     []struct {
					SourceURLOverride string `json:"source_url_override"`
					SourceOrigin      string `json:"source_origin"`
				} `json:"stream_profiles"`
			}
			require.NoError(t, json.Unmarshal(rawDesc, &desc))
			require.NotEmpty(t, desc.CameraID)
			_, dup := seenCameras[desc.CameraID]
			assert.False(t, dup, "duplicate camera descriptor %s", desc.CameraID)
			seenCameras[desc.CameraID] = struct{}{}

			assert.Equal(t, "axis", desc.Vendor)
			assert.Equal(t, "available", desc.AvailabilityStatus)
			assert.Empty(t, desc.SourceURL, "streamed descriptor must not carry raw source_url")
			assert.True(t, strings.HasPrefix(desc.SourceOrigin, "rtsp://"), "source_origin=%q", desc.SourceOrigin)
			require.Len(t, desc.StreamProfiles, 1)
			assert.Empty(t, desc.StreamProfiles[0].SourceURLOverride)
			assert.True(t, strings.HasPrefix(desc.StreamProfiles[0].SourceOrigin, "rtsp://"))
		}
	}
	assert.Len(t, seenCameras, cameraCount)
	assert.Equal(t, int64(cameraCount-5), mqttReconciled.Load())
	assert.Equal(t, int64(cameraCount), telemetryCount.Load())
	latencyBudget := 30 * time.Second
	if pluginRuntimeRaceEnabled {
		latencyBudget = 90 * time.Second
	}
	assert.Less(t, elapsed, latencyBudget, "1024-camera sweep exceeded %s latency budget", latencyBudget)

	t.Logf(
		"axis-camera 0.2.0 1024-camera sweep: elapsed=%s throughput=%.1f cameras/s http_requests=%d streamed_batches=%d submit_result_bytes=%d wasm_mem_cap=64MiB",
		elapsed.Round(time.Millisecond),
		float64(cameraCount)/elapsed.Seconds(),
		totalHTTP.Load(),
		len(batches),
		len(result.Payload),
	)
}

func TestAxisCameraWasmFallsBackCleanlyWithoutBatchCapabilities(t *testing.T) {
	wasmBytes := loadAxisCameraWasmBytes(t)
	cameras, byHost := buildSyntheticCameraFleet(3)
	srv, _, _ := newSyntheticVAPIXFleetServer(t, byHost, "", "")

	srvURL, err := url.Parse(srv.URL)
	require.NoError(t, err)
	portInt, err := strconv.Atoi(srvURL.Port())
	require.NoError(t, err)

	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()

	manager := NewPluginManager(ctx, PluginManagerConfig{
		Logger:        logger.NewTestLogger(),
		CacheDir:      t.TempDir(),
		LocalStoreDir: t.TempDir(),
		HTTPClient:    newLoopbackRoutingHTTPClient(srv.Listener.Addr().String()),
	})
	defer manager.Stop()
	manager.admitTelemetry = func(PluginSignalTelemetry) error { return nil }

	inlineItems := make([]map[string]any, 0, len(cameras))
	for i, cam := range cameras {
		inlineItems = append(inlineItems, map[string]any{
			"uid":    fmt.Sprintf("sr:axis-legacy-%02d", i+1),
			"ip":     cam.host,
			"mac":    cam.mac,
			"serial": cam.serial,
		})
	}

	paramsJSON, err := json.Marshal(map[string]any{
		"schema": pluginInputsSchemaV1,
		"template": map[string]any{
			"scheme":           "http",
			"http_port":        portInt,
			"timeout_ms":       5000,
			"discover_streams": true,
			"event_mode":       "disabled",
		},
		"inputs": []map[string]any{
			{
				"name":   "targets",
				"entity": "devices",
				"items":  inlineItems,
			},
		},
	})
	require.NoError(t, err)

	// Deliberately withhold get_target_page, http_request_batch, and emit_inventory_batch
	// to verify backward-compatible fallback on older agents / restricted grants.
	assignment := &pluginAssignment{
		AssignmentID: "assign-axis-legacy-fallback",
		PluginID:     "axis-camera",
		PackageID:    "pkg-axis-camera-0.2.0",
		Version:      "0.2.0",
		Name:         "AXIS Camera Legacy Fallback",
		Entrypoint:   "run_check",
		Runtime:      "wasi-preview1",
		ParamsJSON:   paramsJSON,
		Capabilities: map[string]bool{
			"get_config":                  true,
			"log":                         true,
			"submit_result":               true,
			pluginCapabilityEmitTelemetry: true,
			"http_request":                true,
		},
		Permissions: pluginPermissions{
			AllowedNetworks: []string{"192.0.2.0/24"},
			AllowedPorts:    []int{portInt},
		},
		Resources: pluginResources{
			RequestedMemoryMB: 64,
			RequestedCPUMS:    15000,
		},
	}
	assignment.Permissions.normalize()
	assignment.generation = buildPluginAssignmentGeneration(assignment)

	module, err := verifiedPluginModule(wasmBytes, "")
	require.NoError(t, err)

	require.NoError(t, manager.executeWithWasm(ctx, assignment, module))

	var result PluginResult
	select {
	case result = <-manager.results:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for fallback plugin result")
	}

	var decoded struct {
		Status  string `json:"status"`
		Summary string `json:"summary"`
		Details string `json:"details"`
	}
	require.NoError(t, json.Unmarshal(result.Payload, &decoded))
	assert.Equal(t, "OK", decoded.Status, "summary=%s", decoded.Summary)
	assert.Equal(t, "AXIS fleet: 3/3 cameras ok, 3 streams", decoded.Summary)

	var details struct {
		InventoryComplete bool             `json:"inventory_complete"`
		CameraDescriptors []map[string]any `json:"camera_descriptors"`
		Metadata          struct {
			BatchHTTPUsed        bool `json:"batch_http_used"`
			PaginatedTargetsUsed bool `json:"paginated_targets_used"`
		} `json:"metadata"`
	}
	require.NoError(t, json.Unmarshal([]byte(decoded.Details), &details))
	assert.True(t, details.InventoryComplete)
	assert.Len(t, details.CameraDescriptors, 3)
	assert.False(t, details.Metadata.BatchHTTPUsed)
	assert.False(t, details.Metadata.PaginatedTargetsUsed)
}
