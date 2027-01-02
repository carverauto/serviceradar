package agent

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/tetratelabs/wazero"
	"github.com/tetratelabs/wazero/api"
	"github.com/tetratelabs/wazero/imports/wasi_snapshot_preview1"
	"github.com/tetratelabs/wazero/sys"
)

var errRuntimeClientUsedForDownload = errors.New("runtime HTTP client used for artifact download")

type testRoundTripFunc func(*http.Request) (*http.Response, error)

func (f testRoundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

func TestPluginDownloadUsesHeaderToken(t *testing.T) {
	t.Parallel()

	const expectedToken = "plugin-token-123"
	expectedBody := []byte("wasm-binary")

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			t.Fatalf("expected POST, got %s", r.Method)
		}
		if got := r.Header.Get("X-ServiceRadar-Plugin-Token"); got != expectedToken {
			t.Fatalf("expected plugin token header %q, got %q", expectedToken, got)
		}
		_, _ = w.Write(expectedBody)
	}))
	defer server.Close()

	manager := NewPluginManager(context.Background(), PluginManagerConfig{
		Logger: logger.NewTestLogger(),
	})
	defer manager.Stop()

	data, err := manager.downloadWasm(context.Background(), &pluginAssignment{
		DownloadURL:   server.URL,
		DownloadToken: expectedToken,
	})
	if err != nil {
		t.Fatalf("downloadWasm returned error: %v", err)
	}
	if string(data) != string(expectedBody) {
		t.Fatalf("unexpected body: %q", string(data))
	}
}

func TestPluginDownloadUsesArtifactHTTPClient(t *testing.T) {
	t.Parallel()

	expectedBody := []byte("wasm-binary")
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(expectedBody)
	}))
	defer server.Close()

	runtimeClient := &http.Client{
		Transport: testRoundTripFunc(func(*http.Request) (*http.Response, error) {
			return nil, errRuntimeClientUsedForDownload
		}),
	}

	manager := NewPluginManager(t.Context(), PluginManagerConfig{
		HTTPClient:         runtimeClient,
		ArtifactHTTPClient: server.Client(),
		Logger:             logger.NewTestLogger(),
	})
	defer manager.Stop()

	module, err := manager.loadWasm(context.Background(), &pluginAssignment{
		AssignmentID: "assignment-1",
		PackageID:    "package-1",
		DownloadURL:  server.URL,
	})
	if err != nil {
		t.Fatalf("loadWasm: %v", err)
	}
	if string(module.wasm) != string(expectedBody) {
		t.Fatalf("downloaded wasm = %q, want %q", module.wasm, expectedBody)
	}
}

func TestPluginHTTPClientHonorsRequestTimeoutOverManagerDefault(t *testing.T) {
	var transports pluginHTTPTransportCache
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		time.Sleep(80 * time.Millisecond)
		_, _ = w.Write([]byte("ok"))
	}))
	defer server.Close()

	base := &http.Client{Timeout: 20 * time.Millisecond}
	client := transports.client(base, false, 500*time.Millisecond)

	req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, server.URL, http.NoBody)
	if err != nil {
		t.Fatalf("build request: %v", err)
	}

	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("request should use plugin request timeout instead of base timeout: %v", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want 200", resp.StatusCode)
	}
	if base.Timeout != 20*time.Millisecond {
		t.Fatalf("base client timeout was mutated: %s", base.Timeout)
	}
}

func TestPluginHTTPClientReusesInsecureTransport(t *testing.T) {
	var transports pluginHTTPTransportCache
	baseTransport := &http.Transport{}
	base := &http.Client{Transport: baseTransport, Timeout: 20 * time.Millisecond}

	first := transports.client(base, true, 500*time.Millisecond)
	second := transports.client(base, true, 750*time.Millisecond)

	if first == second {
		t.Fatal("expected per-request client clones, got the same client")
	}
	if first.Transport == nil || first.Transport != second.Transport {
		t.Fatalf("expected insecure transport reuse, got first=%p second=%p", first.Transport, second.Transport)
	}
	httpTransport, ok := first.Transport.(*http.Transport)
	if !ok {
		t.Fatalf("expected *http.Transport, got %T", first.Transport)
	}
	if httpTransport.TLSClientConfig == nil || !httpTransport.TLSClientConfig.InsecureSkipVerify {
		t.Fatalf("expected insecure TLS config on cloned transport, got %#v", httpTransport.TLSClientConfig)
	}
	if baseTransport.TLSClientConfig != nil && baseTransport.TLSClientConfig.InsecureSkipVerify {
		t.Fatal("base transport TLS config was made insecure")
	}
	if first.Timeout != 500*time.Millisecond || second.Timeout != 750*time.Millisecond {
		t.Fatalf("expected request-specific timeouts, got first=%s second=%s", first.Timeout, second.Timeout)
	}
}

func TestPluginHTTPClientPreservesExplicitCustomTransportForInsecureRequest(t *testing.T) {
	var transports pluginHTTPTransportCache
	t.Parallel()

	transport := &countingPluginHTTPTransport{}
	base := &http.Client{Transport: transport, Timeout: 20 * time.Millisecond}
	client := transports.client(base, true, 500*time.Millisecond)

	if client.Transport != transport {
		t.Fatalf("transport = %T, want original explicit transport", client.Transport)
	}

	req, err := http.NewRequestWithContext(
		context.Background(),
		http.MethodGet,
		"https://custom-transport.example.test/",
		http.NoBody,
	)
	if err != nil {
		t.Fatalf("build request: %v", err)
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("custom transport request: %v", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if transport.calls != 1 {
		t.Fatalf("custom transport calls = %d, want 1", transport.calls)
	}
	if base.Timeout != 20*time.Millisecond || client.Timeout != 500*time.Millisecond {
		t.Fatalf("unexpected timeouts: base=%s clone=%s", base.Timeout, client.Timeout)
	}
}

func TestExecuteWithWasmHonorsContextCancellation(t *testing.T) {
	t.Parallel()

	// (module (func (export "run_check") (loop br 0)))
	infiniteLoopWasm := []byte{
		0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
		0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
		0x03, 0x02, 0x01, 0x00,
		0x07, 0x0d, 0x01, 0x09, 'r', 'u', 'n', '_', 'c', 'h', 'e', 'c', 'k', 0x00, 0x00,
		0x0a, 0x09, 0x01, 0x07, 0x00, 0x03, 0x40, 0x0c, 0x00, 0x0b, 0x0b,
	}

	manager := NewPluginManager(context.Background(), PluginManagerConfig{
		Logger: logger.NewTestLogger(),
	})

	assignment := &pluginAssignment{
		AssignmentID: "infinite-loop",
		PluginID:     "infinite-loop",
		Name:         "infinite-loop",
		Entrypoint:   "run_check",
		Runtime:      "wasi-preview1",
		Capabilities: map[string]bool{},
		Timeout:      20 * time.Millisecond,
	}

	ctx, cancel := context.WithTimeout(context.Background(), assignment.Timeout)
	defer cancel()

	done := make(chan error, 1)
	go func() {
		done <- manager.executeWithWasm(ctx, assignment, pluginModule{wasm: infiniteLoopWasm})
	}()

	select {
	case err := <-done:
		if err == nil {
			t.Fatalf("expected context cancellation error")
		}
		manager.Stop()
	case <-time.After(2 * time.Second):
		t.Fatalf("wasm execution did not stop after context cancellation")
	}
}

func TestExecuteWithWasmHarness(t *testing.T) {
	if testing.Short() {
		t.Skip("skipping: WASM execution is too slow for short mode")
	}

	wasmPath := os.Getenv("WASM_PATH")
	if wasmPath == "" {
		_, thisFile, _, ok := runtime.Caller(0)
		if !ok {
			t.Skip("unable to resolve repo root; set WASM_PATH to a wasm file")
		}
		repoRoot := filepath.Dir(filepath.Dir(filepath.Dir(thisFile)))
		wasmPath = filepath.Join(repoRoot, "tools", "wasm-plugin-harness", "dist", "plugin.wasm")
	}

	if _, err := os.Stat(wasmPath); err != nil {
		t.Skipf("wasm file not found at %s (run tools/wasm-plugin-harness/build.sh or set WASM_PATH)", wasmPath)
	}

	wasm, err := os.ReadFile(wasmPath)
	if err != nil {
		t.Fatalf("read wasm: %v", err)
	}

	manager := NewPluginManager(context.Background(), PluginManagerConfig{
		Logger: logger.NewTestLogger(),
	})
	defer manager.Stop()

	assignment := &pluginAssignment{
		AssignmentID: "local-harness",
		PluginID:     "local-harness",
		Name:         "local-harness",
		Entrypoint:   "run_check",
		Runtime:      "wasi-preview1",
		Capabilities: map[string]bool{
			"get_config":    true,
			"log":           true,
			"submit_result": true,
		},
		Resources: pluginResources{
			RequestedMemoryMB: 64,
		},
		Timeout: 5 * time.Second,
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	if err := manager.executeWithWasm(ctx, assignment, pluginModule{wasm: wasm}); err != nil {
		t.Fatalf("executeWithWasm: %v", err)
	}

	results := manager.DrainResults(1)
	if len(results) == 0 {
		t.Fatalf("expected plugin result, got none")
	}
	t.Logf("Plugin result: %s", string(results[0].Payload))
}

func TestDuskCheckerWithConfig(t *testing.T) {
	wasmPath := os.Getenv("WASM_PATH")
	if wasmPath == "" {
		t.Skip("set WASM_PATH to dusk-checker plugin.wasm")
	}

	if _, err := os.Stat(wasmPath); err != nil {
		t.Skipf("wasm file not found at %s", wasmPath)
	}

	wasm, err := os.ReadFile(wasmPath)
	if err != nil {
		t.Fatalf("read wasm: %v", err)
	}

	manager := NewPluginManager(context.Background(), PluginManagerConfig{
		Logger: logger.NewTestLogger(),
	})
	defer manager.Stop()

	// Provide config with node_address to test WebSocket path
	config := map[string]interface{}{
		"node_address": "localhost:9999", // Non-existent server
		"timeout":      "5s",
	}
	configJSON, _ := json.Marshal(config)

	assignment := &pluginAssignment{
		AssignmentID: "dusk-checker-test",
		PluginID:     "dusk-checker",
		Name:         "Dusk Checker",
		Entrypoint:   "run_check",
		Runtime:      "wasi-preview1",
		ParamsJSON:   configJSON,
		Capabilities: map[string]bool{
			"get_config":        true,
			"log":               true,
			"submit_result":     true,
			"http_request":      true,
			"websocket_connect": true,
			"websocket_send":    true,
			"websocket_recv":    true,
			"websocket_close":   true,
		},
		Permissions: pluginPermissions{
			AllowedDomains: []string{"*"},
			AllowedPorts:   []int{9999},
		},
		Resources: pluginResources{
			RequestedMemoryMB:  64,
			MaxOpenConnections: 1,
		},
		Timeout: 10 * time.Second,
	}
	assignment.Permissions.normalize()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	if err := manager.executeWithWasm(ctx, assignment, pluginModule{wasm: wasm}); err != nil {
		t.Fatalf("executeWithWasm: %v", err)
	}

	results := manager.DrainResults(1)
	if len(results) == 0 {
		t.Fatalf("expected plugin result, got none")
	}

	t.Logf("Plugin result: %s", string(results[0].Payload))

	// Parse result to check status
	var result map[string]interface{}
	if err := json.Unmarshal(results[0].Payload, &result); err != nil {
		t.Fatalf("unmarshal result: %v", err)
	}

	status, _ := result["status"].(string)
	summary, _ := result["summary"].(string)
	t.Logf("Status: %s, Summary: %s", status, summary)

	// Expect CRITICAL because we can't connect to the fake server
	const expectedStatus = "CRITICAL"
	if status != expectedStatus {
		t.Logf("Expected %s status (no server), got %s", expectedStatus, status)
	}
}

func TestProxmoxInventoryWasmRuntimeFetchesInventory(t *testing.T) {
	wasmPath := os.Getenv("WASM_PATH")
	if wasmPath == "" {
		t.Skip("set WASM_PATH to proxmox-inventory plugin.wasm")
	}

	if _, err := os.Stat(wasmPath); err != nil {
		t.Skipf("wasm file not found at %s", wasmPath)
	}

	wasm, err := os.ReadFile(wasmPath)
	if err != nil {
		t.Fatalf("read wasm: %v", err)
	}

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api2/json/version":
			_, _ = w.Write([]byte(`{"data":{"version":"8.2.4","release":"8.2","repoid":"test-repo"}}`))
		case "/api2/json/cluster/status":
			_, _ = w.Write([]byte(`{"data":[{"id":"node/pve-a","name":"pve-a","type":"node","online":1,"ip":"10.10.0.11"}]}`))
		case "/api2/json/nodes":
			_, _ = w.Write([]byte(`{"data":[{"node":"pve-a","status":"online","cpu":0.25,"maxcpu":16,"mem":1024,"maxmem":4096,"uptime":3600}]}`))
		case "/api2/json/nodes/pve-a/status":
			_, _ = w.Write([]byte(`{"data":{"wait":0.01}}`))
		case "/api2/json/nodes/pve-a/storage":
			_, _ = w.Write([]byte(`{"data":[{"storage":"local-zfs","type":"zfspool","content":"images,rootdir","used":8192,"total":16384}]}`))
		case "/api2/json/nodes/pve-a/network":
			_, _ = w.Write([]byte(`{"data":[{"iface":"vmbr0","type":"bridge","method":"static","families":["inet"],"bridge-ports":"eno1"}]}`))
		case "/api2/json/nodes/pve-a/disks/list":
			_, _ = w.Write([]byte(`{"data":[{"devpath":"/dev/sda","model":"Test SSD","type":"ssd","size":1024,"health":"PASSED"}]}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	serverURL, err := url.Parse(server.URL)
	if err != nil {
		t.Fatalf("parse server URL: %v", err)
	}
	port, err := strconv.Atoi(serverURL.Port())
	if err != nil {
		t.Fatalf("parse server port: %v", err)
	}

	config := map[string]interface{}{
		"base_url":       server.URL,
		"api_token":      "root@pam!sr=test-token",
		"include_guests": false,
	}
	configJSON, _ := json.Marshal(config)

	manager := NewPluginManager(context.Background(), PluginManagerConfig{
		Logger: logger.NewTestLogger(),
	})
	defer manager.Stop()

	assignment := &pluginAssignment{
		AssignmentID: "proxmox-inventory-test",
		PluginID:     "proxmox-inventory",
		Name:         "Proxmox Inventory",
		Entrypoint:   "run_check",
		Runtime:      "wasi-preview1",
		ParamsJSON:   configJSON,
		Capabilities: map[string]bool{
			"get_config":    true,
			"log":           true,
			"submit_result": true,
			"http_request":  true,
		},
		Permissions: pluginPermissions{
			AllowedDomains: []string{serverURL.Hostname()},
			AllowedPorts:   []int{port},
		},
		Resources: pluginResources{
			RequestedMemoryMB:  64,
			MaxOpenConnections: 2,
		},
		Timeout: 10 * time.Second,
	}
	assignment.Permissions.normalize()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	if err := manager.executeWithWasm(ctx, assignment, pluginModule{wasm: wasm}); err != nil {
		t.Fatalf("executeWithWasm: %v", err)
	}

	results := manager.DrainResults(1)
	if len(results) == 0 {
		t.Fatalf("expected plugin result, got none")
	}

	var result map[string]interface{}
	if err := json.Unmarshal(results[0].Payload, &result); err != nil {
		t.Fatalf("unmarshal plugin result: %v\n%s", err, string(results[0].Payload))
	}

	if status, _ := result["status"].(string); status != "OK" {
		t.Fatalf("expected OK status, got %q payload=%s", status, string(results[0].Payload))
	}
}

func TestAlienVaultOTXWasmRuntimeFetchesAndEmitsThreatIntel(t *testing.T) {
	wasmPath := os.Getenv("OTX_WASM_PATH")
	if wasmPath == "" {
		t.Skip("set OTX_WASM_PATH to alienvault-otx plugin.wasm")
	}

	if _, err := os.Stat(wasmPath); err != nil {
		t.Skipf("wasm file not found at %s", wasmPath)
	}

	const apiKey = "runtime-test-api-key"

	responseBody := []byte(`{
		"count": 1,
		"next": null,
		"previous": null,
		"results": [
			{"indicator": "198.51.100.25", "type": "IPv4", "title": "C2 host"},
			{"indicator": "203.0.113.0/24", "type": "CIDR", "title": "Scanner range"},
			{"indicator": "example.invalid", "type": "domain", "title": "Skipped domain"}
		]
	}`)
	if fixturePath := os.Getenv("OTX_RESPONSE_FIXTURE"); fixturePath != "" {
		fixture, err := os.ReadFile(fixturePath)
		if err != nil {
			t.Fatalf("read OTX response fixture: %v", err)
		}
		responseBody = fixture
	}

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/indicators/export" {
			t.Fatalf("unexpected OTX path: %s", r.URL.Path)
		}
		if got := r.Header.Get("X-OTX-API-KEY"); got != apiKey {
			t.Fatalf("unexpected OTX API key header: %q", got)
		}

		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(responseBody)
	}))
	defer server.Close()

	serverURL, err := url.Parse(server.URL)
	if err != nil {
		t.Fatalf("parse test server URL: %v", err)
	}
	port, err := strconv.Atoi(serverURL.Port())
	if err != nil {
		t.Fatalf("parse test server port: %v", err)
	}

	configJSON, err := json.Marshal(map[string]interface{}{
		"base_url":       server.URL,
		"api_key":        apiKey,
		"limit":          10,
		"page":           1,
		"timeout_ms":     5000,
		"max_indicators": 10,
	})
	if err != nil {
		t.Fatalf("marshal plugin config: %v", err)
	}

	wasm, err := os.ReadFile(wasmPath)
	if err != nil {
		t.Fatalf("read wasm: %v", err)
	}

	manager := NewPluginManager(context.Background(), PluginManagerConfig{
		Logger: logger.NewTestLogger(),
	})
	defer manager.Stop()

	assignment := &pluginAssignment{
		AssignmentID: "otx-runtime-test",
		PluginID:     "alienvault-otx-threat-intel",
		Name:         "AlienVault OTX Threat Intel",
		Entrypoint:   "run_check",
		Runtime:      "wasi-preview1",
		ParamsJSON:   configJSON,
		Capabilities: map[string]bool{
			"get_config":    true,
			"log":           true,
			"submit_result": true,
			"http_request":  true,
		},
		Permissions: pluginPermissions{
			AllowedDomains: []string{serverURL.Hostname()},
			AllowedPorts:   []int{port},
		},
		Resources: pluginResources{
			RequestedMemoryMB:  64,
			MaxOpenConnections: 1,
		},
		Timeout: 10 * time.Second,
	}
	assignment.Permissions.normalize()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	if err := manager.executeWithWasm(ctx, assignment, pluginModule{wasm: wasm}); err != nil {
		t.Fatalf("executeWithWasm: %v", err)
	}

	results := manager.DrainResults(1)
	if len(results) == 0 {
		t.Fatalf("expected OTX plugin result, got none")
	}

	var result map[string]interface{}
	if err := json.Unmarshal(results[0].Payload, &result); err != nil {
		t.Fatalf("unmarshal plugin result: %v\n%s", err, string(results[0].Payload))
	}
	if result["status"] != "OK" {
		t.Fatalf("status = %v, want OK; payload=%s", result["status"], string(results[0].Payload))
	}
	fixtureMode := os.Getenv("OTX_RESPONSE_FIXTURE") != ""
	if got, _ := result["summary"].(string); !fixtureMode && !strings.Contains(got, "2 indicators") {
		t.Fatalf("summary = %q, want indicator count", got)
	}

	detailsRaw, _ := result["details"].(string)
	if detailsRaw == "" {
		t.Fatalf("missing threat-intel details in payload: %s", string(results[0].Payload))
	}

	var details map[string]interface{}
	if err := json.Unmarshal([]byte(detailsRaw), &details); err != nil {
		t.Fatalf("unmarshal details: %v\n%s", err, detailsRaw)
	}

	threatIntel, ok := details["threat_intel"].(map[string]interface{})
	if !ok {
		t.Fatalf("missing threat_intel page: %#v", details)
	}

	indicators, ok := threatIntel["indicators"].([]interface{})
	if !ok || (!fixtureMode && len(indicators) != 2) || (fixtureMode && len(indicators) == 0) {
		t.Fatalf("indicators = %#v, want two normalized IP/CIDR indicators", threatIntel["indicators"])
	}

	payloadText := string(results[0].Payload)
	if strings.Contains(payloadText, apiKey) {
		t.Fatalf("plugin result leaked API key: %s", payloadText)
	}
}

// instantiateEnvModule creates stub implementations of the "env" host module
// functions required by the plugin WASM.
// Signatures from serviceradar-sdk-go/sdk/host_tinygo.go:
//   - get_config(ptr, size uint32) int32
//   - submit_result(ptr, size uint32) int32
//   - log(level, ptr, size uint32)
//   - http_request(reqPtr, reqLen, respPtr, respLen uint32) int32
func instantiateEnvModule(ctx context.Context, rt wazero.Runtime) error {
	_, err := rt.NewHostModuleBuilder("env").
		NewFunctionBuilder().
		WithFunc(func(ctx context.Context, ptr, size uint32) int32 { return 0 }).
		Export("get_config").
		NewFunctionBuilder().
		WithFunc(func(ctx context.Context, ptr, size uint32) int32 { return 0 }).
		Export("submit_result").
		NewFunctionBuilder().
		WithFunc(func(ctx context.Context, level, ptr, size uint32) {}).
		Export("log").
		NewFunctionBuilder().
		WithFunc(func(ctx context.Context, reqPtr, reqLen, respPtr, respLen uint32) int32 { return -1 }).
		Export("http_request").
		Instantiate(ctx)
	return err
}

// runWasmClockTest is a helper that tests WASI clock functions with the given runtime config.
// It instantiates a WASM module and calls its run_check entrypoint.
func runWasmClockTest(t *testing.T, runtimeCfg wazero.RuntimeConfig, moduleName string) {
	t.Helper()

	wasmPath := os.Getenv("WASM_PATH")
	if wasmPath == "" {
		t.Skip("set WASM_PATH to a wasm file that uses time.Now()")
	}

	wasmBytes, err := os.ReadFile(wasmPath)
	if err != nil {
		t.Fatalf("read wasm: %v", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	rt := wazero.NewRuntimeWithConfig(ctx, runtimeCfg)
	defer func() { _ = rt.Close(ctx) }()

	if err := instantiateEnvModule(ctx, rt); err != nil {
		t.Fatalf("instantiate env module: %v", err)
	}

	wasi, err := wasi_snapshot_preview1.Instantiate(ctx, rt)
	if err != nil {
		t.Fatalf("instantiate wasi: %v", err)
	}
	defer func() { _ = wasi.Close(ctx) }()

	// Create module config with walltime enabled.
	// IMPORTANT: Use WithStartFunctions() with NO arguments to prevent _start from being called.
	// TinyGo's _start calls proc_exit(0) which closes the module and clears Sys, preventing
	// subsequent function calls from working.
	modConfig := wazero.NewModuleConfig().
		WithName(moduleName).
		WithSysWalltime().
		WithSysNanotime().
		WithSysNanosleep().
		WithStartFunctions() // Disable automatic _start call

	module, err := rt.InstantiateWithConfig(ctx, wasmBytes, modConfig)
	if err != nil {
		t.Fatalf("instantiate module: %v", err)
	}
	defer func() { _ = module.Close(ctx) }()

	entrypoint := module.ExportedFunction("run_check")
	if entrypoint == nil {
		t.Fatalf("entrypoint 'run_check' not found")
	}

	t.Logf("Calling entrypoint with %s...", moduleName)
	_, err = entrypoint.Call(ctx)
	if err != nil {
		t.Logf("entrypoint.Call error: %v", err)
		var exitErr *sys.ExitError
		if errors.As(err, &exitErr) && exitErr.ExitCode() == 0 {
			t.Log("Clean exit with code 0")
		} else {
			t.Fatalf("entrypoint failed: %v", err)
		}
	}
	t.Log("Entrypoint completed successfully")
}

// TestWasmClockInterpreter tests WASI clock functions using the interpreter engine
// to help diagnose if the issue is specific to the compiler (wazevo) engine.
func TestWasmClockInterpreter(t *testing.T) {
	runWasmClockTest(t, wazero.NewRuntimeConfigInterpreter(), "test-interpreter")
}

// TestWasmClockCompiler tests WASI clock functions using the compiler (wazevo) engine.
func TestWasmClockCompiler(t *testing.T) {
	runWasmClockTest(t, wazero.NewRuntimeConfigCompiler(), "test-compiler")
}

// Ensure api.Module is used (imported for potential future use in test assertions).
var _ api.Module = nil

func TestNewPluginModuleConfigProvidesUniqueEntropyAcrossFreshInstances(t *testing.T) {
	t.Parallel()

	randomGetWasm := []byte{
		0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
		0x01, 0x0b, 0x02,
		0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
		0x60, 0x00, 0x01, 0x7f,
		0x02, 0x25, 0x01,
		0x16, 'w', 'a', 's', 'i', '_', 's', 'n', 'a', 'p', 's', 'h', 'o', 't', '_', 'p', 'r', 'e', 'v', 'i', 'e', 'w', '1',
		0x0a, 'r', 'a', 'n', 'd', 'o', 'm', '_', 'g', 'e', 't',
		0x00, 0x00,
		0x03, 0x02, 0x01, 0x01,
		0x05, 0x03, 0x01, 0x00, 0x01,
		0x07, 0x10, 0x02,
		0x06, 'm', 'e', 'm', 'o', 'r', 'y', 0x02, 0x00,
		0x03, 'r', 'u', 'n', 0x00, 0x01,
		0x0a, 0x0a, 0x01, 0x08, 0x00, 0x41, 0x00, 0x41, 0x10, 0x10, 0x00, 0x0b,
	}

	readEntropy := func() []byte {
		ctx := context.Background()
		rt := wazero.NewRuntime(ctx)
		defer func() { _ = rt.Close(ctx) }()
		if _, err := wasi_snapshot_preview1.Instantiate(ctx, rt); err != nil {
			t.Fatalf("instantiate wasi: %v", err)
		}
		mod, err := rt.InstantiateWithConfig(ctx, randomGetWasm, newPluginModuleConfig("entropy-check"))
		if err != nil {
			t.Fatalf("instantiate module: %v", err)
		}
		defer func() { _ = mod.Close(ctx) }()
		res, err := mod.ExportedFunction("run").Call(ctx)
		if err != nil {
			t.Fatalf("run failed: %v", err)
		}
		if res[0] != 0 {
			t.Fatalf("random_get errno = %d, want 0", res[0])
		}
		raw, ok := mod.Memory().Read(0, 16)
		if !ok {
			t.Fatal("failed to read WASI random_get output")
		}
		return append([]byte(nil), raw...)
	}

	first := readEntropy()
	second := readEntropy()
	if string(first) == string(second) {
		t.Fatalf("fresh WASI instances produced identical random_get bytes: %x", first)
	}
}

func TestHostTCPConnectTimeoutAndIPv4MappedResolution(t *testing.T) {
	t.Parallel()

	t.Run("stalled DNS lookup respects step timeout instead of assignment timeout", func(t *testing.T) {
		t.Parallel()

		memOnlyWasm := []byte{
			0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
			0x05, 0x03, 0x01, 0x00, 0x01,
			0x07, 0x0a, 0x01,
			0x06, 'm', 'e', 'm', 'o', 'r', 'y', 0x02, 0x00,
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		rt := wazero.NewRuntime(ctx)
		defer func() { _ = rt.Close(ctx) }()
		mod, err := rt.Instantiate(ctx, memOnlyWasm)
		if err != nil {
			t.Fatalf("instantiate memory module: %v", err)
		}
		defer func() { _ = mod.Close(ctx) }()

		const host = "pbx01.example.com"
		if !mod.Memory().Write(0, []byte(host)) {
			t.Fatal("failed to write host bytes to guest memory")
		}

		perms := pluginPermissions{
			AllowedNetworks: []string{"192.0.2.0/24"},
			AllowedPorts:    []int{5060},
		}
		perms.normalize()
		exec := newPluginExecution(nil, &pluginAssignment{
			Timeout:      10 * time.Second,
			Capabilities: map[string]bool{"tcp_connect": true},
			Permissions:  perms,
		})
		exec.resolver = &net.Resolver{
			PreferGo: true,
			Dial: func(dialCtx context.Context, _, _ string) (net.Conn, error) {
				<-dialCtx.Done()
				return nil, dialCtx.Err()
			},
		}

		start := time.Now()
		rc := exec.hostTCPConnect(ctx, mod, 0, uint32(len(host)), 5060, 80)
		elapsed := time.Since(start)
		if rc != pluginErrTimeout {
			t.Fatalf("hostTCPConnect rc = %d, want pluginErrTimeout (%d)", rc, pluginErrTimeout)
		}
		if elapsed >= time.Second {
			t.Fatalf("stalled DNS took %v, expected bounded completion < 1s", elapsed)
		}
	})

	t.Run("resolveAllowedAddr unmaps IPv4-mapped IPv6 DNS answers and literals", func(t *testing.T) {
		t.Parallel()

		pc, err := (&net.ListenConfig{}).ListenPacket(context.Background(), "udp", "127.0.0.1:0")
		if err != nil {
			t.Fatalf("listen udp: %v", err)
		}
		defer func() { _ = pc.Close() }()

		go func() {
			buf := make([]byte, 512)
			for {
				n, addr, rErr := pc.ReadFrom(buf)
				if rErr != nil {
					return
				}
				if n < 17 {
					continue
				}
				qend := 12
				for qend < n && buf[qend] != 0 {
					qend += int(buf[qend]) + 1
				}
				qend += 5
				if qend > n {
					continue
				}
				qtype := binary.BigEndian.Uint16(buf[qend-4 : qend-2])
				resp := make([]byte, 0, qend+28)
				resp = append(resp, buf[0], buf[1], 0x81, 0x80, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)
				resp = append(resp, buf[12:qend]...)
				if qtype == 28 {
					resp[7] = 1
					resp = append(resp,
						0xc0, 0x0c,
						0x00, 0x1c,
						0x00, 0x01,
						0x00, 0x00, 0x00, 0x3c,
						0x00, 0x10,
						0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 192, 0, 2, 10,
					)
				}
				_, _ = pc.WriteTo(resp, addr)
			}
		}()

		perms := pluginPermissions{AllowedNetworks: []string{"192.0.2.0/24"}}
		perms.normalize()
		exec := newPluginExecution(nil, &pluginAssignment{Permissions: perms})
		dnsAddr := pc.LocalAddr().String()
		exec.resolver = &net.Resolver{
			PreferGo: true,
			Dial: func(dialCtx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(dialCtx, "udp", dnsAddr)
			},
		}

		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()

		got, ok := exec.resolveAllowedAddr(ctx, "pbx01.example.com")
		want := netip.MustParseAddr("192.0.2.10")
		if !ok || got != want || !got.Is4() {
			t.Fatalf("resolveAllowedAddr(pbx01.example.com) = (%v, %v), want (%v, true)", got, ok, want)
		}
		if lit, litOK := exec.resolveAllowedAddr(ctx, "::ffff:192.0.2.10"); !litOK || lit != want || !lit.Is4() {
			t.Fatalf("resolveAllowedAddr(::ffff:192.0.2.10) = (%v, %v), want (%v, true)", lit, litOK, want)
		}
		if _, badOK := exec.resolveAllowedAddr(ctx, "::ffff:198.51.100.10"); badOK {
			t.Fatal("expected disallowed IPv4-mapped literal to be rejected")
		}
	})
}
