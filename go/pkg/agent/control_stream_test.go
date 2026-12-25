package agent

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent/remoteaccess"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/mtr"
	"github.com/carverauto/serviceradar/go/pkg/scan"
	"github.com/carverauto/serviceradar/proto"
	"github.com/rs/zerolog"
	"google.golang.org/grpc/metadata"
)

type fakeControlStreamClient struct {
	mu   sync.Mutex
	sent []*proto.ControlStreamRequest
}

func (f *fakeControlStreamClient) Send(req *proto.ControlStreamRequest) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sent = append(f.sent, req)
	return nil
}

func (f *fakeControlStreamClient) consoleFrames() []*proto.ConsoleFrame {
	f.mu.Lock()
	defer f.mu.Unlock()

	frames := make([]*proto.ConsoleFrame, 0, len(f.sent))
	for _, req := range f.sent {
		if frame := req.GetConsoleFrame(); frame != nil {
			frames = append(frames, frame)
		}
	}

	return frames
}

func (f *fakeControlStreamClient) Recv() (*proto.ControlStreamResponse, error) {
	return nil, io.EOF
}

func (f *fakeControlStreamClient) Header() (metadata.MD, error) {
	return metadata.MD{}, nil
}

func (f *fakeControlStreamClient) Trailer() metadata.MD {
	return metadata.MD{}
}

func (f *fakeControlStreamClient) CloseSend() error {
	return nil
}

func (f *fakeControlStreamClient) Context() context.Context {
	return context.Background()
}

func (f *fakeControlStreamClient) SendMsg(any) error {
	return nil
}

func (f *fakeControlStreamClient) RecvMsg(any) error {
	return io.EOF
}

func TestCommandTimeoutCap_NoCommandTTLUsesCap(t *testing.T) {
	t.Parallel()

	got := commandTimeoutCap(nil)
	if got != defaultOnDemandMtrDeadline {
		t.Fatalf("expected %v, got %v", defaultOnDemandMtrDeadline, got)
	}
}

func TestCommandTimeoutCap_ExpiredReturnsZero(t *testing.T) {
	t.Parallel()

	cmd := &proto.CommandRequest{
		CreatedAt:  time.Now().Add(-2 * time.Minute).Unix(),
		TtlSeconds: 60,
	}

	got := commandTimeoutCap(cmd)
	if got != 0 {
		t.Fatalf("expected 0, got %v", got)
	}
}

func TestCommandTimeoutCap_CapsToRemainingTTL(t *testing.T) {
	t.Parallel()

	cmd := &proto.CommandRequest{
		CreatedAt:  time.Now().Add(-10 * time.Second).Unix(),
		TtlSeconds: 20,
	}

	got := commandTimeoutCap(cmd)
	if got <= 0 || got > 12*time.Second {
		t.Fatalf("expected timeout close to 10s remaining, got %v", got)
	}
}

func TestCommandTimeoutCap_UsesCapWhenTTLIsLonger(t *testing.T) {
	t.Parallel()

	cmd := &proto.CommandRequest{
		CreatedAt:  time.Now().Unix(),
		TtlSeconds: 120,
	}

	got := commandTimeoutCap(cmd)
	if got != defaultOnDemandMtrDeadline {
		t.Fatalf("expected %v, got %v", defaultOnDemandMtrDeadline, got)
	}
}

func TestOnDemandMtrOptions_UsesPayloadProtocolAndMaxHops(t *testing.T) {
	t.Parallel()

	opts := onDemandMtrOptions(mtrRunPayload{
		Target:   "8.8.8.8",
		Protocol: "udp",
		MaxHops:  12,
	})

	if opts.Target != "8.8.8.8" {
		t.Fatalf("expected target 8.8.8.8, got %q", opts.Target)
	}
	if opts.Protocol != mtr.ProtocolUDP {
		t.Fatalf("expected protocol udp, got %v", opts.Protocol)
	}
	if opts.MaxHops != 12 {
		t.Fatalf("expected max_hops 12, got %d", opts.MaxHops)
	}
}

func TestOnDemandMtrOptions_TCPPort(t *testing.T) {
	t.Parallel()

	opts := onDemandMtrOptions(mtrRunPayload{Target: "192.0.2.10", Protocol: "tcp", TCPPort: 22})
	if opts.TCPPort != 22 {
		t.Fatalf("expected tcp_port 22, got %d", opts.TCPPort)
	}

	opts = onDemandMtrOptions(mtrRunPayload{Target: "192.0.2.10", Protocol: "tcp"})
	if opts.TCPPort != mtr.DefaultTCPPort {
		t.Fatalf("expected default tcp_port %d, got %d", mtr.DefaultTCPPort, opts.TCPPort)
	}
}

func TestOnDemandMtrOptions_ClampsMaxHops(t *testing.T) {
	t.Parallel()

	opts := onDemandMtrOptions(mtrRunPayload{
		Target:  "1.1.1.1",
		MaxHops: 9999,
	})

	if opts.MaxHops != mtrMaxHopsUpperBound {
		t.Fatalf("expected clamped max_hops %d, got %d", mtrMaxHopsUpperBound, opts.MaxHops)
	}
}

func newTestPluginManager(t *testing.T) *PluginManager {
	t.Helper()

	manager := NewPluginManager(t.Context(), PluginManagerConfig{
		Logger:        logger.NewTestLogger(),
		CacheDir:      t.TempDir(),
		LocalStoreDir: t.TempDir(),
	})
	t.Cleanup(manager.Stop)

	return manager
}

func registerTestPluginRunner(t *testing.T, manager *PluginManager, cfg *proto.PluginAssignmentConfig) {
	t.Helper()

	assignment := newPluginAssignment(cfg, logger.NewTestLogger())
	runner := newPluginRunner(manager, assignment)
	close(runner.done)

	manager.mu.Lock()
	manager.runners[cfg.AssignmentId] = runner
	manager.mu.Unlock()
}

func waitForCommandResult(t *testing.T, stream *fakeControlStreamClient, commandID string) *proto.CommandResult {
	t.Helper()

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		stream.mu.Lock()
		for _, req := range stream.sent {
			if result := req.GetCommandResult(); result != nil && result.GetCommandId() == commandID {
				stream.mu.Unlock()
				return result
			}
		}
		stream.mu.Unlock()
		time.Sleep(10 * time.Millisecond)
	}

	t.Fatalf("timed out waiting for command result %q", commandID)
	return nil
}

const (
	testAWXFetchJobVerb   = "awx.fetch_job"
	testAWXPingVerb       = "awx.ping"
	testAWXCommandFailed  = "awx command failed"
	testAWXCommandPayload = `{
	"schema": "serviceradar.awx_command.v1",
	"verb": "awx.ping",
	"args": {},
	"base_url": "https://awx.example.com",
	"controller_id": "ctrl-1",
	"controller_name": "lab-awx",
	"insecure_skip_verify": false,
	"credential_broker": {
		"schema": "serviceradar.edge_credential_broker_grant.v1",
		"grant_id": "grant-1",
		"grant_type": "awx_oauth2_token",
		"credential_secret_ref": "credentialref:network-credential-secret:awx-1",
		"inject": {"type": "http_header", "name": "Authorization", "scheme": "Bearer"},
		"allow": {"hosts": ["awx.example.com"], "methods": ["GET"], "paths": ["/api/v2/"]}
	}
}`
)

func TestHandleCommandRoutesAWXVerbsToAWXPlugin(t *testing.T) {
	t.Parallel()

	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{
		logger: logger.NewTestLogger(),
		server: &Server{pluginManager: newTestPluginManager(t)},
	}

	loop.handleCommand(t.Context(), &proto.CommandRequest{
		CommandId:   "cmd-awx-route",
		CommandType: testAWXPingVerb,
		PayloadJson: []byte(testAWXCommandPayload),
	}, sender)

	result := waitForCommandResult(t, stream, "cmd-awx-route")
	if result.GetSuccess() {
		t.Fatalf("expected failure without an awx assignment, got %v", result)
	}
	if got, want := result.GetMessage(), errAWXPluginNotAssigned.Error(); got != want {
		t.Fatalf("message = %q, want %q (awx.* must route to the awx plugin, not 'unsupported command')", got, want)
	}
}

func TestHandleAWXCommandRequiresCredentialBrokerGrant(t *testing.T) {
	t.Parallel()

	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{logger: logger.NewTestLogger(), server: &Server{}}

	loop.handleAWXCommand(t.Context(), &proto.CommandRequest{
		CommandId:   "cmd-awx-no-grant",
		CommandType: "awx.launch_job",
		PayloadJson: []byte(`{"schema":"serviceradar.awx_command.v1","verb":"awx.launch_job","base_url":"https://awx.example.com"}`),
	}, sender)

	result := waitForCommandResult(t, stream, "cmd-awx-no-grant")
	if result.GetSuccess() {
		t.Fatalf("expected failure without a credential broker grant, got %v", result)
	}
	if got, want := result.GetMessage(), errMissingAWXCredentialBrokerGrant.Error(); got != want {
		t.Fatalf("message = %q, want %q", got, want)
	}
}

func TestBuildAWXPluginConfigShapesRunCheckConfig(t *testing.T) {
	t.Parallel()

	payload := awxCommandPayload{
		Verb:                        "awx.launch_job",
		Args:                        map[string]any{"template_id": float64(42), "host_limit": "web01,web02"},
		AuthorizedRequestBodyBase64: "eyJsaW1pdCI6IndlYjAxLHdlYjAyIn0=",
		BaseURL:                     "https://awx.example.com",
		InsecureSkipVerify:          true,
	}

	configJSON, err := buildAWXPluginConfig(&proto.CommandRequest{CommandType: "awx.launch_job"}, payload)
	if err != nil {
		t.Fatalf("buildAWXPluginConfig() error = %v", err)
	}

	config := map[string]any{}
	if err := json.Unmarshal(configJSON, &config); err != nil {
		t.Fatalf("decode config: %v", err)
	}

	if got := config["verb"]; got != "awx.launch_job" {
		t.Fatalf("verb = %v, want awx.launch_job", got)
	}
	if got := config["base_url"]; got != "https://awx.example.com" {
		t.Fatalf("base_url = %v", got)
	}
	if got := config["api_token"]; got != awxBrokeredAPITokenPlaceholder {
		t.Fatalf("api_token = %v, want host-injection placeholder (material must never enter the wasm config)", got)
	}
	if got := config["insecure_skip_verify"]; got != true {
		t.Fatalf("insecure_skip_verify = %v, want true", got)
	}
	if _, ok := config["authorized_request_body_b64"]; ok {
		t.Fatal("trusted authorized request body leaked into Wasm config")
	}
	args, ok := config["args"].(map[string]any)
	if !ok {
		t.Fatalf("args = %#v, want map", config["args"])
	}
	if got := args["template_id"]; got != float64(42) {
		t.Fatalf("args.template_id = %v, want 42", got)
	}
	if got := args["host_limit"]; got != "web01,web02" {
		t.Fatalf("args.host_limit = %v", got)
	}
}

func TestDecodeAWXAuthorizedRequestBody(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name    string
		encoded string
		want    string
		wantErr bool
	}{
		{name: "absent"},
		{name: "valid strict base64", encoded: "eyJsaW1pdCI6IndlYjAxIn0=", want: `{"limit":"web01"}`},
		{name: "preserves opaque bytes", encoded: "Cg==", want: "\n"},
		{name: "rejects malformed base64", encoded: "%%%", wantErr: true},
		{name: "rejects noncanonical base64", encoded: "eyJsaW1pdCI6IndlYjAxIn0", wantErr: true},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			got, err := decodeAWXAuthorizedRequestBody(tc.encoded)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("decodeAWXAuthorizedRequestBody(%q) succeeded", tc.encoded)
				}
				return
			}
			if err != nil {
				t.Fatalf("decodeAWXAuthorizedRequestBody(%q): %v", tc.encoded, err)
			}
			if string(got) != tc.want {
				t.Fatalf("decoded body = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestDecodeAWXAuthorizedRequestBodyRejectsOversizeBody(t *testing.T) {
	t.Parallel()

	encoded := base64.StdEncoding.EncodeToString(make([]byte, pluginMaxPayloadBytes+1))
	if _, err := decodeAWXAuthorizedRequestBody(encoded); err == nil {
		t.Fatal("decodeAWXAuthorizedRequestBody() accepted oversize body")
	}
}

func TestBuildAWXPluginConfigFallsBackToCommandType(t *testing.T) {
	t.Parallel()

	configJSON, err := buildAWXPluginConfig(
		&proto.CommandRequest{CommandType: testAWXFetchJobVerb},
		awxCommandPayload{BaseURL: "https://awx.example.com"},
	)
	if err != nil {
		t.Fatalf("buildAWXPluginConfig() error = %v", err)
	}

	config := map[string]any{}
	if err := json.Unmarshal(configJSON, &config); err != nil {
		t.Fatalf("decode config: %v", err)
	}
	if got := config["verb"]; got != testAWXFetchJobVerb {
		t.Fatalf("verb = %v, want command type fallback awx.fetch_job", got)
	}
}

func TestParseAWXPluginResultUnwrapsDetailsPayload(t *testing.T) {
	t.Parallel()

	resultBytes := []byte(`{
		"status": "OK",
		"summary": "launched job template 42",
		"details": "{\"verb\":\"awx.launch_job\",\"ok\":true,\"template_id\":42,\"job\":{\"id\":7}}",
		"labels": {"verb": "awx.launch_job"}
	}`)

	success, message, payload := parseAWXPluginResult(resultBytes, "awx.launch_job")
	if !success {
		t.Fatalf("success = false, want true")
	}
	if message != "awx command completed" {
		t.Fatalf("message = %q", message)
	}
	if got := payload["ok"]; got != true {
		t.Fatalf("payload.ok = %v, want true", got)
	}
	job, ok := payload["job"].(map[string]any)
	if !ok {
		t.Fatalf("payload.job = %#v, want map", payload["job"])
	}
	if got := job["id"]; got != float64(7) {
		t.Fatalf("payload.job.id = %v, want 7", got)
	}
}

func TestParseAWXPluginResultMapsCriticalToFailure(t *testing.T) {
	t.Parallel()

	resultBytes := []byte(`{
		"status": "CRITICAL",
		"summary": "awx.ping: connect timeout",
		"details": "{\"verb\":\"awx.ping\",\"ok\":false,\"error\":\"connect timeout\"}"
	}`)

	success, message, payload := parseAWXPluginResult(resultBytes, testAWXPingVerb)
	if success {
		t.Fatal("success = true, want false for CRITICAL plugin status")
	}
	if message != testAWXCommandFailed {
		t.Fatalf("message = %q", message)
	}
	if got := payload["ok"]; got != false {
		t.Fatalf("payload.ok = %v, want false", got)
	}
	if got := payload["verb"]; got != testAWXPingVerb {
		t.Fatalf("payload.verb = %v", got)
	}
}

func TestParseAWXPluginResultPreservesAuthFailedPingDetails(t *testing.T) {
	t.Parallel()

	resultBytes := []byte(`{
		"status": "CRITICAL",
		"summary": "awx.ping: AWX request failed: HTTP 401",
		"details": "{\"verb\":\"awx.ping\",\"ok\":false,\"status\":\"auth_failed\",\"version\":\"23.5.1\",\"active_node\":\"awx-1\",\"error\":\"AWX request failed: HTTP 401\",\"secret\":\"Bearer must-not-survive\"}"
	}`)

	success, message, payload := parseAWXPluginResult(resultBytes, testAWXPingVerb)
	if success {
		t.Fatal("success = true, want false for CRITICAL plugin status")
	}
	if message != testAWXCommandFailed {
		t.Fatalf("message = %q", message)
	}
	if got := payload["status"]; got != "auth_failed" {
		t.Fatalf("payload.status = %v, want auth_failed", got)
	}
	if got := payload["version"]; got != "23.5.1" {
		t.Fatalf("payload.version = %v, want 23.5.1", got)
	}
	if got := payload["active_node"]; got != "awx-1" {
		t.Fatalf("payload.active_node = %v, want awx-1", got)
	}
	if got := payload["error"]; got != "AWX request failed: HTTP 401" {
		t.Fatalf("payload.error = %v, want AWX request failed: HTTP 401", got)
	}
	if _, exists := payload["secret"]; exists {
		t.Fatalf("payload retained unexpected field: %#v", payload)
	}
}

func TestParseAWXPluginResultRejectsNonJSONDetailsWithoutRetainingThem(t *testing.T) {
	t.Parallel()

	success, message, payload := parseAWXPluginResult(
		[]byte(`{"status":"OK","summary":"Bearer secret","details":"not json secret"}`),
		testAWXFetchJobVerb,
	)
	if success {
		t.Fatal("success = true, want false for malformed details")
	}
	if message != "invalid awx plugin result" {
		t.Fatalf("message = %q", message)
	}
	if got := payload["verb"]; got != testAWXFetchJobVerb || payload["ok"] != false || len(payload) != 2 {
		t.Fatalf("payload = %#v, want fixed redacted failure", payload)
	}
}

func TestParseAWXPluginResultRejectsMalformedEnvelopeWithoutRetainingRawBytes(t *testing.T) {
	t.Parallel()

	secret := []byte(`Bearer raw-secret-that-must-not-survive`)
	success, message, payload := parseAWXPluginResult(secret, "awx.launch_job")
	if success || message != "invalid awx plugin result" {
		t.Fatalf("unexpected result: success=%v message=%q", success, message)
	}
	encoded, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("marshal payload: %v", err)
	}
	if bytes.Contains(encoded, secret) || bytes.Contains(encoded, []byte(base64.StdEncoding.EncodeToString(secret))) {
		t.Fatalf("payload retained malformed plugin bytes: %s", encoded)
	}
}

func TestParseAWXPluginResultRejectsMismatchedVerb(t *testing.T) {
	t.Parallel()

	resultBytes := []byte(`{
		"status": "OK",
		"summary": "fetched job",
		"details": "{\"verb\":\"awx.launch_job\",\"ok\":true,\"job\":{\"id\":7}}"
	}`)

	success, _, payload := parseAWXPluginResult(resultBytes, testAWXFetchJobVerb)
	if success || payload["verb"] != testAWXFetchJobVerb || payload["ok"] != false {
		t.Fatalf("mismatched verb was not rejected: %#v", payload)
	}
}

func TestRunPluginVerbRequiresExactPluginIDMatch(t *testing.T) {
	t.Parallel()

	manager := newTestPluginManager(t)

	// The inventory-sync assignment shares the awx wasm but exposes a
	// different entrypoint; it must never satisfy an "awx" lookup.
	registerTestPluginRunner(t, manager, &proto.PluginAssignmentConfig{
		AssignmentId: "assign-awx-sync",
		PluginId:     "awx-inventory-sync",
		Entrypoint:   "inventory_sync",
		Enabled:      true,
	})

	if _, err := manager.RunPluginVerb(t.Context(), "awx", []byte(`{}`), nil, time.Second); !errors.Is(err, errPluginAssignmentNotFound) {
		t.Fatalf("expected errPluginAssignmentNotFound without an exact awx assignment, got %v", err)
	}

	registerTestPluginRunner(t, manager, &proto.PluginAssignmentConfig{
		AssignmentId: "assign-awx",
		PluginId:     "awx",
		Entrypoint:   "run_check",
		Enabled:      true,
	})

	_, err := manager.RunPluginVerb(t.Context(), "awx", []byte(`{}`), nil, time.Second)
	if errors.Is(err, errPluginAssignmentNotFound) {
		t.Fatalf("expected exact awx assignment to be found, got %v", err)
	}
	if !errors.Is(err, errPluginWasmUnavailable) {
		t.Fatalf("expected wasm-unavailable from the found assignment, got %v", err)
	}
}

func TestSendControlHello_IncludesRuntimeMetadata(t *testing.T) {
	t.Parallel()

	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{
		server: &Server{
			config: &ServerConfig{
				AgentID:     "agent-dusk",
				Partition:   defaultSweepGroupID,
				GatewayAddr: "gateway.demo:50051",
			},
		},
	}
	loop.setConfigVersion("cfg-123")

	if err := loop.sendControlHello(sender); err != nil {
		t.Fatalf("sendControlHello() error = %v", err)
	}

	if len(stream.sent) == 0 {
		t.Fatal("expected control stream hello to be sent")
	}

	hello := stream.sent[0].GetHello()
	if hello == nil {
		t.Fatal("expected first control stream message to be hello")
	}
	if hello.GetAgentId() != "agent-dusk" {
		t.Fatalf("hello.AgentId = %q, want %q", hello.GetAgentId(), "agent-dusk")
	}
	if hello.GetPartition() != defaultSweepGroupID {
		t.Fatalf("hello.Partition = %q, want %q", hello.GetPartition(), defaultSweepGroupID)
	}
	if hello.GetConfigVersion() != "cfg-123" {
		t.Fatalf("hello.ConfigVersion = %q, want %q", hello.GetConfigVersion(), "cfg-123")
	}
	if hello.GetVersion() != Version {
		t.Fatalf("hello.Version = %q, want %q", hello.GetVersion(), Version)
	}
	if hello.GetHostname() == "" {
		t.Fatal("expected control stream hello hostname to be populated")
	}
	if hello.GetOs() == "" {
		t.Fatal("expected control stream hello os to be populated")
	}
	if hello.GetArch() == "" {
		t.Fatal("expected control stream hello arch to be populated")
	}
	if len(hello.GetCapabilities()) == 0 {
		t.Fatal("expected control stream hello capabilities to be populated")
	}
	for _, capability := range []string{
		capabilityConfigPushChunks,
		pluginHostAuthorityCapabilityV1,
		proxmoxSemanticConnectorCapabilityV1,
		proxmoxIdentityCapabilityV3,
		proxmoxConsolePolicyBindingCapabilityV1,
		pluginCapabilityGRPCRequest,
		pluginCapabilityGetTargetPage,
		pluginCapabilityHTTPRequestBatch,
		pluginCapabilityEmitInventoryBatch,
		cameraSourceResolutionCapability,
		cameraSnapshotCapability,
		cameraPTZCapability,
		cameraPTZPrepareCapability,
	} {
		if !slices.Contains(hello.GetCapabilities(), capability) {
			t.Fatalf("control stream hello capabilities missing %q: %#v", capability, hello.GetCapabilities())
		}
	}
	if got, want := hello.GetLabels(), deploymentHelloLabels(); len(got) == 0 || got["deployment_type"] != want["deployment_type"] {
		t.Fatalf("hello.Labels = %#v, want deployment_type=%q", got, want["deployment_type"])
	}
	if hello.GetConfigSource() != "remote" {
		t.Fatalf("hello.ConfigSource = %q, want %q", hello.GetConfigSource(), "remote")
	}
}

func TestControlHelloAndConfigAckIncludeHostParsedProxmoxPolicyEvidence(t *testing.T) {
	t.Parallel()

	manager := newTestPluginManager(t)
	assignment := newTestProxmoxHostAuthorityAssignment(t, testConsoleAuthorityOptions())
	policy, ok := assignment.proxmoxAssignmentPolicyBinding()
	if !ok {
		t.Fatal("expected valid Proxmox assignment policy binding")
	}

	manager.mu.Lock()
	manager.streams[assignment.AssignmentID] = assignment
	manager.mu.Unlock()

	loop := &PushLoop{server: &Server{
		config: &ServerConfig{
			AgentID:     "agent-policy-proof",
			Partition:   defaultSweepGroupID,
			GatewayAddr: "gateway.demo:50051",
		},
		pluginManager: manager,
	}}
	loop.setConfigVersion("cfg-policy-proof")

	hello := loop.buildControlHelloRequest().GetHello()
	if hello == nil {
		t.Fatal("expected control hello")
	}
	assertPluginAssignmentPolicyAck(t, hello.GetAppliedPluginAssignments(), assignment, policy)

	ack := loop.buildConfigAck("cfg-policy-proof")
	if got := ack.GetConfigVersion(); got != "cfg-policy-proof" {
		t.Fatalf("config ack version = %q, want cfg-policy-proof", got)
	}
	assertPluginAssignmentPolicyAck(t, ack.GetAppliedPluginAssignments(), assignment, policy)
}

func assertPluginAssignmentPolicyAck(
	t *testing.T,
	acks []*proto.PluginAssignmentPolicyAck,
	assignment *pluginAssignment,
	policy proxmoxAssignmentPolicyBinding,
) {
	t.Helper()
	if len(acks) != 1 {
		t.Fatalf("applied Proxmox assignment proofs = %d, want 1: %#v", len(acks), acks)
	}
	ack := acks[0]
	if ack.GetAssignmentId() != assignment.AssignmentID ||
		ack.GetPluginId() != assignment.PluginID ||
		ack.GetAssignmentPolicyVersion() != policy.PolicyVersion ||
		ack.GetAssignmentPolicyFingerprint() != policy.Fingerprint {
		t.Fatalf("unexpected applied Proxmox assignment proof: %#v", ack)
	}
}

func TestHandleConsoleFrameFailsClosedUntilPTYBridgeExists(t *testing.T) {
	t.Parallel()

	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{}

	loop.handleConsoleFrame(context.Background(), &proto.ConsoleFrame{
		SessionId: "console-session-1",
		FrameType: consoleFrameTypeOpen,
	}, sender)

	if len(stream.sent) != 1 {
		t.Fatalf("expected one console response frame, got %d", len(stream.sent))
	}

	frame := stream.sent[0].GetConsoleFrame()
	if frame == nil {
		t.Fatal("expected console frame response")
	}
	if frame.GetSessionId() != "console-session-1" {
		t.Fatalf("SessionId = %q, want console-session-1", frame.GetSessionId())
	}
	if frame.GetFrameType() != consoleFrameTypeError {
		t.Fatalf("FrameType = %q, want %q", frame.GetFrameType(), consoleFrameTypeError)
	}
	if frame.GetReason() != "proxmox console PTY bridge unavailable" {
		t.Fatalf("Reason = %q", frame.GetReason())
	}
}

func TestHandleConsoleFrameRoutesAppTCPFramesFailClosed(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name          string
		sessionID     string
		inFrameType   string
		outFrameType  string
		messageSubstr string
	}{
		{
			name:          "application",
			sessionID:     "app-session-1",
			inFrameType:   remoteaccess.FrameTypeApplicationOpen,
			outFrameType:  remoteaccess.FrameTypeApplicationError,
			messageSubstr: "invalid_open_payload",
		},
		{
			name:          "tcp",
			sessionID:     "tcp-session-1",
			inFrameType:   remoteaccess.FrameTypeTCPOpen,
			outFrameType:  remoteaccess.FrameTypeTCPError,
			messageSubstr: "invalid_open_payload",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()

			stream := &fakeControlStreamClient{}
			sender := newControlStreamSender(stream)
			loop := &PushLoop{}

			loop.handleConsoleFrame(context.Background(), &proto.ConsoleFrame{
				SessionId: tt.sessionID,
				FrameType: tt.inFrameType,
			}, sender)

			if len(stream.sent) != 1 {
				t.Fatalf("expected one response frame, got %d", len(stream.sent))
			}

			frame := stream.sent[0].GetConsoleFrame()
			if frame == nil {
				t.Fatal("expected response frame")
			}
			if frame.GetSessionId() != tt.sessionID {
				t.Fatalf("SessionId = %q, want %q", frame.GetSessionId(), tt.sessionID)
			}
			if frame.GetFrameType() != tt.outFrameType {
				t.Fatalf("FrameType = %q, want %q", frame.GetFrameType(), tt.outFrameType)
			}
			if !strings.Contains(string(frame.GetData()), tt.messageSubstr) {
				t.Fatalf("Data = %q", string(frame.GetData()))
			}
		})
	}
}

func TestHandleConsoleFrameExecutesApplicationHTTPRequest(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != "private-app.internal" {
			t.Fatalf("Host = %q, want private-app.internal", r.Host)
		}
		if r.URL.Path != "/allowed" {
			t.Fatalf("Path = %q, want /allowed", r.URL.Path)
		}
		_, _ = w.Write([]byte("ok"))
	}))
	defer server.Close()

	host, port := testServerHostPort(t, server.URL)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{}

	openPayload := remoteaccess.ApplicationOpenPayload{
		TargetID:            "app-target-1",
		SessionID:           "app-session-1",
		Scheme:              remoteaccess.ApplicationSchemeHTTP,
		UpstreamHost:        host,
		UpstreamPort:        port,
		HostHeader:          "private-app.internal",
		AllowedMethods:      []string{"GET"},
		AllowedPathPrefixes: []string{"/allowed"},
	}

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "app-session-1", remoteaccess.FrameTypeApplicationOpen, openPayload), sender)
	assertApplicationConsoleFrame(t, stream.sent[0], remoteaccess.FrameTypeApplicationProgress)

	requestPayload := remoteaccess.ApplicationRequestPayload{
		RequestID: "req-1",
		SessionID: "app-session-1",
		Method:    "GET",
		Path:      "/allowed",
	}

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "app-session-1", remoteaccess.FrameTypeApplicationRequest, requestPayload), sender)

	if len(stream.sent) != 4 {
		t.Fatalf("sent frame count = %d, want 4", len(stream.sent))
	}
	assertApplicationConsoleFrame(t, stream.sent[1], remoteaccess.FrameTypeApplicationResponseMetadata)
	dataFrame := assertApplicationConsoleFrame(t, stream.sent[2], remoteaccess.FrameTypeApplicationData)
	assertApplicationConsoleFrame(t, stream.sent[3], remoteaccess.FrameTypeApplicationProgress)

	var dataPayload remoteaccess.ApplicationDataPayload
	if err := json.Unmarshal(dataFrame.GetData(), &dataPayload); err != nil {
		t.Fatalf("unmarshal application data: %v", err)
	}
	if string(dataPayload.Data) != "ok" {
		t.Fatalf("Data = %q, want ok", string(dataPayload.Data))
	}
}

func TestHandleConsoleFrameExecutesApplicationHTTPRequestWithBodyChunks(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Fatalf("read request body: %v", err)
		}
		if r.Method != http.MethodPost {
			t.Fatalf("Method = %q, want POST", r.Method)
		}
		if string(body) != "chunk-onechunk-two" {
			t.Fatalf("body = %q", string(body))
		}
		_, _ = w.Write([]byte("created"))
	}))
	defer server.Close()

	host, port := testServerHostPort(t, server.URL)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{}

	openPayload := remoteaccess.ApplicationOpenPayload{
		TargetID:            "app-target-1",
		SessionID:           "app-session-1",
		Scheme:              remoteaccess.ApplicationSchemeHTTP,
		UpstreamHost:        host,
		UpstreamPort:        port,
		AllowedMethods:      []string{http.MethodPost},
		AllowedPathPrefixes: []string{"/allowed"},
		QuotaPolicy:         map[string]any{"max_request_bytes": 64},
	}

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "app-session-1", remoteaccess.FrameTypeApplicationOpen, openPayload), sender)
	assertApplicationConsoleFrame(t, stream.sent[0], remoteaccess.FrameTypeApplicationProgress)

	requestPayload := remoteaccess.ApplicationRequestPayload{
		RequestID: "req-1",
		SessionID: "app-session-1",
		Method:    http.MethodPost,
		Path:      "/allowed",
	}
	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "app-session-1", remoteaccess.FrameTypeApplicationRequest, requestPayload), sender)
	assertApplicationConsoleFrame(t, stream.sent[1], remoteaccess.FrameTypeApplicationProgress)

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "app-session-1", remoteaccess.FrameTypeApplicationData, remoteaccess.ApplicationDataPayload{
		RequestID: "req-1",
		SessionID: "app-session-1",
		Direction: remoteaccess.ApplicationDataDirectionRequest,
		Sequence:  1,
		Data:      []byte("chunk-one"),
	}), sender)
	assertApplicationConsoleFrame(t, stream.sent[2], remoteaccess.FrameTypeApplicationProgress)

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "app-session-1", remoteaccess.FrameTypeApplicationData, remoteaccess.ApplicationDataPayload{
		RequestID: "req-1",
		SessionID: "app-session-1",
		Direction: remoteaccess.ApplicationDataDirectionRequest,
		Sequence:  2,
		Data:      []byte("chunk-two"),
		EOF:       true,
	}), sender)

	if len(stream.sent) != 6 {
		t.Fatalf("sent frame count = %d, want 6", len(stream.sent))
	}
	assertApplicationConsoleFrame(t, stream.sent[3], remoteaccess.FrameTypeApplicationResponseMetadata)
	dataFrame := assertApplicationConsoleFrame(t, stream.sent[4], remoteaccess.FrameTypeApplicationData)
	progressFrame := assertApplicationConsoleFrame(t, stream.sent[5], remoteaccess.FrameTypeApplicationProgress)

	var dataPayload remoteaccess.ApplicationDataPayload
	if err := json.Unmarshal(dataFrame.GetData(), &dataPayload); err != nil {
		t.Fatalf("unmarshal application data: %v", err)
	}
	if string(dataPayload.Data) != "created" {
		t.Fatalf("Data = %q, want created", string(dataPayload.Data))
	}
	var progressPayload remoteaccess.ApplicationProgressPayload
	if err := json.Unmarshal(progressFrame.GetData(), &progressPayload); err != nil {
		t.Fatalf("unmarshal application progress: %v", err)
	}
	if progressPayload.RequestBytes != int64(len("chunk-onechunk-two")) {
		t.Fatalf("RequestBytes = %d", progressPayload.RequestBytes)
	}
}

func TestHandleConsoleFrameRejectsDuplicateApplicationOpen(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	defer server.Close()

	host, port := testServerHostPort(t, server.URL)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{}

	openPayload := remoteaccess.ApplicationOpenPayload{
		TargetID:            "app-target-1",
		SessionID:           "app-session-1",
		Scheme:              remoteaccess.ApplicationSchemeHTTP,
		UpstreamHost:        host,
		UpstreamPort:        port,
		AllowedMethods:      []string{"GET"},
		AllowedPathPrefixes: []string{"/"},
	}

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "app-session-1", remoteaccess.FrameTypeApplicationOpen, openPayload), sender)
	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "app-session-1", remoteaccess.FrameTypeApplicationOpen, openPayload), sender)

	if len(stream.sent) != 2 {
		t.Fatalf("sent frame count = %d, want 2", len(stream.sent))
	}
	assertApplicationConsoleFrame(t, stream.sent[0], remoteaccess.FrameTypeApplicationProgress)
	errorFrame := assertApplicationConsoleFrame(t, stream.sent[1], remoteaccess.FrameTypeApplicationError)
	if !strings.Contains(string(errorFrame.GetData()), "session_exists") {
		t.Fatalf("Data = %q, want session_exists", string(errorFrame.GetData()))
	}
}

func TestHandleConsoleFrameExecutesTCPStream(t *testing.T) {
	t.Parallel()

	addr, closeServer := startAgentTCPEchoServer(t)
	defer closeServer()

	host, port := testNetHostPort(t, addr)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{}

	openPayload := remoteaccess.TCPOpenPayload{
		TargetID:           "tcp-target-1",
		SessionID:          "tcp-session-1",
		ConnectionID:       "conn-1",
		UpstreamHost:       host,
		UpstreamPort:       port,
		IdleTimeoutSeconds: 30,
		QuotaPolicy: map[string]any{
			"max_bytes_in":  64,
			"max_bytes_out": 64,
		},
	}

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "tcp-session-1", remoteaccess.FrameTypeTCPOpen, openPayload), sender)
	waitForConsoleFrame(t, stream, remoteaccess.FrameTypeTCPProgress)

	dataPayload := remoteaccess.TCPDataPayload{
		SessionID:    "tcp-session-1",
		ConnectionID: "conn-1",
		Direction:    remoteaccess.TCPDataDirectionClient,
		Sequence:     1,
		Data:         []byte("ping"),
	}

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "tcp-session-1", remoteaccess.FrameTypeTCPData, dataPayload), sender)

	dataFrame := waitForConsoleFrame(t, stream, remoteaccess.FrameTypeTCPData)
	var upstreamPayload remoteaccess.TCPDataPayload
	if err := json.Unmarshal(dataFrame.GetData(), &upstreamPayload); err != nil {
		t.Fatalf("unmarshal tcp data: %v", err)
	}
	if upstreamPayload.Direction != remoteaccess.TCPDataDirectionUpstream || string(upstreamPayload.Data) != "ping" {
		t.Fatalf("upstream TCP payload = %#v", upstreamPayload)
	}

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "tcp-session-1", remoteaccess.FrameTypeTCPClose, remoteaccess.TCPClosePayload{
		SessionID:    "tcp-session-1",
		ConnectionID: "conn-1",
		Reason:       "done",
	}), sender)
	waitForConsoleFrame(t, stream, remoteaccess.FrameTypeTCPClose)
}

func TestHandleConsoleFrameClosesTCPSessionWhenContextCancels(t *testing.T) {
	t.Parallel()

	addr, closeServer := startAgentTCPEchoServer(t)
	defer closeServer()

	host, port := testNetHostPort(t, addr)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{}
	ctx, cancel := context.WithCancel(context.Background())

	openPayload := remoteaccess.TCPOpenPayload{
		TargetID:               "tcp-target-1",
		SessionID:              "tcp-session-1",
		ConnectionID:           "conn-1",
		UpstreamHost:           host,
		UpstreamPort:           port,
		IdleTimeoutSeconds:     30,
		AbsoluteTimeoutSeconds: 30,
		QuotaPolicy: map[string]any{
			"max_bytes_in":  64,
			"max_bytes_out": 64,
		},
	}

	loop.handleConsoleFrame(ctx, jsonConsoleFrame(t, "tcp-session-1", remoteaccess.FrameTypeTCPOpen, openPayload), sender)
	waitForConsoleFrame(t, stream, remoteaccess.FrameTypeTCPProgress)

	cancel()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if loop.tcpAdapter("tcp-session-1") == nil {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}

	t.Fatal("tcp adapter remained registered after control context cancellation")
}

func TestHandleConsoleFrameClosesTCPSessionAfterWriteQuotaError(t *testing.T) {
	t.Parallel()

	addr, closeServer, upstreamClosed := startAgentTCPReadCloseServer(t)
	defer closeServer()

	host, port := testNetHostPort(t, addr)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{}

	openPayload := remoteaccess.TCPOpenPayload{
		TargetID:           "tcp-target-1",
		SessionID:          "tcp-session-1",
		ConnectionID:       "conn-1",
		UpstreamHost:       host,
		UpstreamPort:       port,
		IdleTimeoutSeconds: 30,
		QuotaPolicy: map[string]any{
			"max_bytes_in": 3,
		},
	}

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "tcp-session-1", remoteaccess.FrameTypeTCPOpen, openPayload), sender)
	waitForConsoleFrame(t, stream, remoteaccess.FrameTypeTCPProgress)

	loop.handleConsoleFrame(context.Background(), jsonConsoleFrame(t, "tcp-session-1", remoteaccess.FrameTypeTCPData, remoteaccess.TCPDataPayload{
		SessionID:    "tcp-session-1",
		ConnectionID: "conn-1",
		Direction:    remoteaccess.TCPDataDirectionClient,
		Sequence:     1,
		Data:         []byte("toolong"),
	}), sender)

	waitForConsoleFrame(t, stream, remoteaccess.FrameTypeTCPError)
	if loop.tcpAdapter("tcp-session-1") != nil {
		t.Fatal("tcp adapter remained registered after write quota error")
	}

	select {
	case <-upstreamClosed:
	case <-time.After(2 * time.Second):
		t.Fatal("upstream TCP connection was not closed after write quota error")
	}
}

// Core withholds ICMP and MTR sweep work only from an agent reporting the
// unavailable marker, so a failed probe must report it rather than just omit
// the capability. Both reports, the control-stream hello and the agent
// capability status, advertise the probe the Server took when it was built.
func TestCapabilityReportsAdvertiseTheServerSocketProbe(t *testing.T) {
	errDenied := syscall.EPERM

	for _, tc := range []struct {
		name    string
		sockets socketProbe
		want    []string
		notWant []string
	}{
		{
			name: "no sockets",
			sockets: socketProbe{
				icmp:   scan.ICMPSocketProbe{IPv4Err: errDenied, IPv6Err: errDenied},
				mtrErr: errDenied,
			},
			want:    []string{"icmp.unavailable", "mtr.unavailable"},
			notWant: []string{"icmp", "mtr", "mtr_protocol_set", "mtr_tcp_syn"},
		},
		{
			// Linux without CAP_NET_RAW: MTR falls back to unprivileged ICMP,
			// the sweep scanner has no fallback.
			name: "mtr through the unprivileged fallback",
			sockets: socketProbe{
				icmp: scan.ICMPSocketProbe{IPv4Err: errDenied, IPv6Err: errDenied},
				mtr:  true,
			},
			want:    []string{"icmp.unavailable", "mtr", "mtr_protocol_set"},
			notWant: []string{"icmp", "mtr.unavailable", "mtr_tcp_syn"},
		},
		{
			name: "raw sockets on one address family",
			sockets: socketProbe{
				icmp:      scan.ICMPSocketProbe{IPv4: true, IPv6Err: errDenied},
				mtr:       true,
				mtrTCPSyn: true,
			},
			want:    []string{"icmp", "mtr", "mtr_protocol_set", "mtr_tcp_syn"},
			notWant: []string{"icmp.unavailable", "mtr.unavailable"},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := &ServerConfig{AgentID: "agent-1", Partition: "default"}
			pl := newTestPushLoop(t, &Server{config: cfg, sockets: tc.sockets}, nil, 30*time.Second, logger.NewTestLogger())

			var status agentCapabilityStatusPayload
			if err := json.Unmarshal(pl.buildAgentCapabilityGatewayStatus(cfg, nil, nil).GetMessage(), &status); err != nil {
				t.Fatalf("failed to decode capability payload: %v", err)
			}

			for report, capabilities := range map[string][]string{
				"hello":  pl.getAgentCapabilities(cfg),
				"status": status.Capabilities,
			} {
				for _, capability := range tc.want {
					if !slices.Contains(capabilities, capability) {
						t.Errorf("%s capabilities missing %q: %#v", report, capability, capabilities)
					}
				}
				for _, capability := range tc.notWant {
					if slices.Contains(capabilities, capability) {
						t.Errorf("%s capabilities must not contain %q: %#v", report, capability, capabilities)
					}
				}
			}
		})
	}
}

// socketEventLogger records Info and Warn lines and drops every other level.
type socketEventLogger struct {
	logger.Logger
	output zerolog.Logger
}

func (l socketEventLogger) Info() *zerolog.Event { return l.output.Info() }

func (l socketEventLogger) Warn() *zerolog.Event { return l.output.Warn() }

// Startup logs the probe once, including the marker core will withhold on and
// the socket error that explains it.
func TestLogSocketProbeStatesTheProbeResult(t *testing.T) {
	t.Parallel()

	errICMPDenied := fmt.Errorf("ICMPv4 raw socket: %w", syscall.EPERM)
	errMTRDenied := fmt.Errorf("MTR ICMP socket: %w", syscall.EACCES)

	for _, tc := range []struct {
		name    string
		sockets socketProbe
		want    []string
		notWant []string
	}{
		{
			name:    "sockets available",
			sockets: socketProbe{icmp: scan.ICMPSocketProbe{IPv4: true, IPv6: true}, mtr: true},
			want:    []string{"ICMP sweep capability available", "MTR capability available"},
			notWant: []string{"unavailable"},
		},
		{
			name: "sockets denied",
			sockets: socketProbe{
				icmp:   scan.ICMPSocketProbe{IPv4Err: errICMPDenied},
				mtrErr: errMTRDenied,
			},
			want: []string{
				"advertising icmp.unavailable", errICMPDenied.Error(),
				"advertising mtr.unavailable", errMTRDenied.Error(),
			},
			notWant: []string{"capability available"},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			var output bytes.Buffer
			logSocketProbe(socketEventLogger{
				Logger: logger.NewTestLogger(),
				output: zerolog.New(&output),
			}, tc.sockets)

			text := output.String()
			for _, line := range tc.want {
				if !strings.Contains(text, line) {
					t.Errorf("probe log missing %q: %s", line, text)
				}
			}
			for _, line := range tc.notWant {
				if strings.Contains(text, line) {
					t.Errorf("probe log must not contain %q: %s", line, text)
				}
			}
			if strings.Count(text, "ICMP sweep capability") != 1 || strings.Count(text, "MTR capability") != 1 {
				t.Errorf("probe log should be one ICMP line and one MTR line: %s", text)
			}
		})
	}
}

func TestAgentCapabilitiesAdvertiseRemoteAccessAndGateBPF(t *testing.T) {
	t.Parallel()

	base := agentCapabilities(agentCapabilityOptions{hostNetworkVisibilitySupported: true})
	for _, capability := range []string{
		remoteaccess.CapabilityRemoteAccess,
		remoteaccess.CapabilityRemoteAccessSSH,
		remoteaccess.CapabilityRemoteAccessApp,
		remoteaccess.CapabilityRemoteAccessTCP,
		remoteaccess.CapabilityRemoteAccessFile,
		remoteaccess.CapabilityRemoteAccessSFTP,
		remoteaccess.CapabilityRemoteAccessRecording,
		capabilityHostNetworkVisibility,
		capabilityHostNetworkVisibilityFingerprintUnavailable,
		capabilityHostNetworkVisibilityDPIUnavailable,
		capabilityHostNetworkVisibilityFlowUnavailable,
		capabilityHostNetworkVisibilitySnapshotUnavailable,
		capabilitySweepBannerGrab,
		capabilitySweepBannerGrabUnavailable,
	} {
		if !slices.Contains(base, capability) {
			t.Fatalf("base capabilities missing %q: %#v", capability, base)
		}
	}
	if slices.Contains(base, remoteaccess.CapabilityRemoteAccessBPF) {
		t.Fatalf("base capabilities should not advertise BPF: %#v", base)
	}
	if slices.Contains(base, remoteaccess.CapabilityRemoteAccessRDP) ||
		slices.Contains(base, remoteaccess.CapabilityRemoteAccessDesktop) {
		t.Fatalf("base capabilities should not advertise RDP: %#v", base)
	}
	if slices.Contains(base, capabilityHostNetworkVisibilityFingerprintEnabled) {
		t.Fatalf("base capabilities should not advertise enabled fingerprinting: %#v", base)
	}
	if slices.Contains(base, capabilitySweepBannerGrabAvailable) {
		t.Fatalf("base capabilities should not advertise available banner grab: %#v", base)
	}

	withNetprobe := agentCapabilities(agentCapabilityOptions{hostNetworkVisibilityFingerprintEnabled: true})
	if !slices.Contains(withNetprobe, capabilityHostNetworkVisibilityFingerprintEnabled) {
		t.Fatalf("netprobe capabilities missing enabled fingerprinting: %#v", withNetprobe)
	}
	if slices.Contains(withNetprobe, capabilityHostNetworkVisibilityFingerprintUnavailable) {
		t.Fatalf("netprobe capabilities should not advertise unavailable fingerprinting: %#v", withNetprobe)
	}

	withBannerGrab := agentCapabilities(agentCapabilityOptions{sweepBannerGrabAvailable: true})
	if !slices.Contains(withBannerGrab, capabilitySweepBannerGrabAvailable) {
		t.Fatalf("banner grab capabilities missing available state: %#v", withBannerGrab)
	}
	if slices.Contains(withBannerGrab, capabilitySweepBannerGrabUnavailable) {
		t.Fatalf("banner grab capabilities should not advertise unavailable state: %#v", withBannerGrab)
	}

	withBPF := agentCapabilities(agentCapabilityOptions{enhancedBPF: true})
	if !slices.Contains(withBPF, remoteaccess.CapabilityRemoteAccessBPF) {
		t.Fatalf("BPF capabilities missing %q: %#v", remoteaccess.CapabilityRemoteAccessBPF, withBPF)
	}

	withRDP := agentCapabilities(agentCapabilityOptions{desktopRDP: true})
	for _, capability := range []string{
		remoteaccess.CapabilityRemoteAccessDesktop,
		remoteaccess.CapabilityRemoteAccessRDP,
	} {
		if !slices.Contains(withRDP, capability) {
			t.Fatalf("RDP capabilities missing %q: %#v", capability, withRDP)
		}
	}
}

func TestRemoteAccessRDPCapabilityRequiresConfigAndHelper(t *testing.T) {
	t.Parallel()

	enabled := true
	disabled := false
	dir := t.TempDir()
	adapterPath := filepath.Join(dir, remoteaccess.DefaultRDPAdapterBinary)
	if err := os.WriteFile(adapterPath, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatalf("WriteFile returned error: %v", err)
	}
	readyAdapterPath := filepath.Join(dir, "ready-"+remoteaccess.DefaultRDPAdapterBinary)
	readyScript := "#!/bin/sh\n" +
		"if [ \"$1\" = \"--capabilities\" ]; then\n" +
		"  echo '{\"schema\":\"serviceradar.rdp.helper.capabilities.v1\",\"protocol\":\"rdp\",\"helper_protocol_version\":1,\"ironrdp_backend_linked\":true,\"connector_ready\":true}'\n" +
		"  exit 0\n" +
		"fi\n" +
		"exit 0\n"
	if err := os.WriteFile(readyAdapterPath, []byte(readyScript), 0o755); err != nil {
		t.Fatalf("WriteFile returned error: %v", err)
	}

	cases := []struct {
		name string
		cfg  *ServerConfig
		want bool
	}{
		{name: "nil config", cfg: nil},
		{name: "default disabled", cfg: &ServerConfig{RemoteAccessRDPAdapterPath: adapterPath}},
		{name: "explicit disabled", cfg: &ServerConfig{RemoteAccessRDPEnabled: &disabled, RemoteAccessRDPAdapterPath: adapterPath}},
		{name: "enabled missing helper", cfg: &ServerConfig{RemoteAccessRDPEnabled: &enabled, RemoteAccessRDPAdapterPath: filepath.Join(dir, "missing")}},
		{name: "enabled executable helper without ready connector", cfg: &ServerConfig{RemoteAccessRDPEnabled: &enabled, RemoteAccessRDPAdapterPath: adapterPath}},
		{name: "enabled ready helper", cfg: &ServerConfig{RemoteAccessRDPEnabled: &enabled, RemoteAccessRDPAdapterPath: readyAdapterPath}, want: true},
	}
	for _, tc := range cases {
		if got := remoteAccessRDPCapabilityEnabled(tc.cfg); got != tc.want {
			t.Fatalf("%s: remoteAccessRDPCapabilityEnabled = %v, want %v", tc.name, got, tc.want)
		}
	}

	if !remoteAccessRDPCapabilityEnabledAtPath(&ServerConfig{RemoteAccessRDPEnabled: &enabled}, readyAdapterPath) {
		t.Fatal("expected staged RDP helper path to satisfy RDP capability when config enables RDP")
	}
}

func jsonConsoleFrame(t *testing.T, sessionID string, frameType string, payload any) *proto.ConsoleFrame {
	t.Helper()

	data, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("marshal payload: %v", err)
	}

	return &proto.ConsoleFrame{
		SessionId: sessionID,
		FrameType: frameType,
		Data:      data,
	}
}

func assertApplicationConsoleFrame(t *testing.T, req *proto.ControlStreamRequest, frameType string) *proto.ConsoleFrame {
	t.Helper()

	frame := req.GetConsoleFrame()
	if frame == nil {
		t.Fatal("expected console frame")
	}
	if frame.GetSessionId() != "app-session-1" {
		t.Fatalf("SessionId = %q, want app-session-1", frame.GetSessionId())
	}
	if frame.GetFrameType() != frameType {
		t.Fatalf("FrameType = %q, want %q", frame.GetFrameType(), frameType)
	}

	return frame
}

func testServerHostPort(t *testing.T, rawURL string) (string, int) {
	t.Helper()

	parsed, err := url.Parse(rawURL)
	if err != nil {
		t.Fatalf("parse server URL: %v", err)
	}

	return testNetHostPort(t, parsed.Host)
}

func testNetHostPort(t *testing.T, address string) (string, int) {
	t.Helper()

	host, portText, err := net.SplitHostPort(address)
	if err != nil {
		t.Fatalf("split host port: %v", err)
	}

	port, err := strconv.Atoi(portText)
	if err != nil {
		t.Fatalf("parse server port: %v", err)
	}

	return host, port
}

func waitForConsoleFrame(t *testing.T, stream *fakeControlStreamClient, frameType string) *proto.ConsoleFrame {
	t.Helper()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		for _, frame := range stream.consoleFrames() {
			if frame.GetFrameType() == frameType {
				return frame
			}
		}
		time.Sleep(10 * time.Millisecond)
	}

	t.Fatalf("timed out waiting for frame type %q; frames=%#v", frameType, stream.consoleFrames())
	return nil
}

func startAgentTCPEchoServer(t *testing.T) (string, func()) {
	t.Helper()

	listener, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen tcp: %v", err)
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer func() { _ = conn.Close() }()
				_, _ = io.Copy(conn, conn)
			}()
		}
	}()

	return listener.Addr().String(), func() {
		_ = listener.Close()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Fatal("tcp echo server did not stop")
		}
	}
}

func startAgentTCPReadCloseServer(t *testing.T) (string, func(), <-chan struct{}) {
	t.Helper()

	listener, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen tcp: %v", err)
	}

	accepted := make(chan net.Conn, 1)
	upstreamClosed := make(chan struct{})
	done := make(chan struct{})

	go func() {
		defer close(done)
		conn, err := listener.Accept()
		if err != nil {
			close(upstreamClosed)
			return
		}
		accepted <- conn
		_, _ = io.Copy(io.Discard, conn)
		_ = conn.Close()
		close(upstreamClosed)
	}()

	closeServer := func() {
		_ = listener.Close()
		select {
		case conn := <-accepted:
			_ = conn.Close()
		default:
		}
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Fatal("tcp read-close server did not stop")
		}
	}

	return listener.Addr().String(), closeServer, upstreamClosed
}

func TestOnDemandMtrOptions_TCPSynRetries(t *testing.T) {
	t.Parallel()

	zero := 0
	opts := onDemandMtrOptions(mtrRunPayload{Target: "192.0.2.10", Protocol: "tcp", TCPSynRetries: &zero})
	if opts.TCPSynRetries != 0 {
		t.Fatalf("expected an explicit 0 to disable retransmission, got %d", opts.TCPSynRetries)
	}

	opts = onDemandMtrOptions(mtrRunPayload{Target: "192.0.2.10", Protocol: "tcp"})
	if opts.TCPSynRetries != mtr.DefaultTCPSynRetries {
		t.Fatalf("expected the default retries when unset, got %d", opts.TCPSynRetries)
	}
}

func TestHandleManagedCertificateCommandsRejectUnsafePayloads(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, command, payload, message string }{
		{"prepare-id", "certificates.prepare", `{"request_id":"other-command"}`, "prepare request ID differs from command ID"},
		{"remote-private-key", "certificates.prepare", `{"private_key":"forbidden"}`, `json: unknown field "private_key"`},
		{"remote-path", "certificates.install", `{"path":"/tmp/forbidden"}`, `json: unknown field "path"`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			stream := &fakeControlStreamClient{}
			loop := &PushLoop{logger: logger.NewTestLogger()}
			loop.handleCommand(t.Context(), &proto.CommandRequest{CommandId: "synthetic-command", CommandType: tc.command, PayloadJson: []byte(tc.payload)}, newControlStreamSender(stream))
			result := waitForCommandResult(t, stream, "synthetic-command")
			if result.GetSuccess() || result.GetMessage() != tc.message {
				t.Fatalf("unsafe certificate command result: %v", result)
			}
		})
	}
}

func TestHandleMapperRunForwardsTriggerSource(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name    string
		payload string
		want    string
	}{
		{
			name:    "sweep promotion with override seeds",
			payload: `{"job_id":"uuid-1","job_name":"query","seeds":["192.0.2.99"],"config_hash":"cfg-1","trigger_source":"sweep"}`,
			want:    "sweep",
		},
		{
			name:    "manual run without override seeds",
			payload: `{"job_id":"uuid-2","job_name":"manual","config_hash":"cfg-1","trigger_source":"manual"}`,
			want:    "manual",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			stream := &fakeControlStreamClient{}
			sender := newControlStreamSender(stream)
			loop := &PushLoop{
				logger: logger.NewTestLogger(),
				server: &Server{config: &ServerConfig{AgentID: "agent-example"}},
			}
			t.Cleanup(func() {
				if loop.server.mapperService != nil {
					_ = loop.server.mapperService.Stop(context.Background())
				}
			})

			loop.applyMapperConfig([]byte(`{"mapper":{"workers":1,"config_hash":"cfg-1","scheduled_jobs":[
				{"name":"query","enabled":false,"interval":"1h","type":"basic","discovery_mode":"api","seeds":[],"options":{"mapper_job_id":"uuid-1"}},
				{"name":"manual","enabled":false,"interval":"1h","type":"basic","discovery_mode":"api","seeds":["192.0.2.10"],"options":{"mapper_job_id":"uuid-2"}}
			]}}`))

			loop.handleCommand(t.Context(), &proto.CommandRequest{
				CommandId:   "cmd-trigger-" + tc.want,
				CommandType: commandTypeMapperRun,
				PayloadJson: []byte(tc.payload),
			}, sender)

			result := waitForCommandResult(t, stream, "cmd-trigger-"+tc.want)
			if !result.GetSuccess() {
				t.Fatalf("mapper command failed: %s", result.GetMessage())
			}

			var resultMap map[string]any
			if err := json.Unmarshal(result.GetPayloadJson(), &resultMap); err != nil {
				t.Fatalf("decode command result payload: %v", err)
			}
			discoveryID, _ := resultMap["discovery_id"].(string)
			if discoveryID == "" {
				t.Fatalf("missing discovery_id in result: %v", resultMap)
			}

			deadline := time.Now().Add(5 * time.Second)
			for time.Now().Before(deadline) {
				reports := loop.server.mapperService.PeekRunReports()
				for _, report := range reports {
					if report.DiscoveryID == discoveryID {
						if report.TriggerSource != tc.want {
							t.Fatalf("report.TriggerSource = %q, want %q", report.TriggerSource, tc.want)
						}
						return
					}
				}
				time.Sleep(10 * time.Millisecond)
			}
			t.Fatalf("timed out waiting for run report for discovery_id=%s", discoveryID)
		})
	}
}
