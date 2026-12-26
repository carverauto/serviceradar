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
	"bytes"
	"context"
	"encoding/json"
	"net"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
	"github.com/rs/zerolog"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type capturingTestLogger struct {
	mu  sync.Mutex
	buf bytes.Buffer
	log zerolog.Logger
}

func newCapturingTestLogger() *capturingTestLogger {
	c := &capturingTestLogger{}
	c.log = zerolog.New(c).Level(zerolog.DebugLevel)
	return c
}

func (c *capturingTestLogger) Write(p []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.buf.Write(p)
}

func (c *capturingTestLogger) Trace() *zerolog.Event { return c.log.Trace() }
func (c *capturingTestLogger) Debug() *zerolog.Event { return c.log.Debug() }
func (c *capturingTestLogger) Info() *zerolog.Event  { return c.log.Info() }
func (c *capturingTestLogger) Warn() *zerolog.Event  { return c.log.Warn() }
func (c *capturingTestLogger) Error() *zerolog.Event { return c.log.Error() }
func (c *capturingTestLogger) Fatal() *zerolog.Event { return c.log.Fatal() }
func (c *capturingTestLogger) Panic() *zerolog.Event { return c.log.Panic() }
func (c *capturingTestLogger) With() zerolog.Context { return c.log.With() }
func (c *capturingTestLogger) WithComponent(component string) zerolog.Logger {
	return c.log.With().Str("component", component).Logger()
}
func (c *capturingTestLogger) WithFields(fields map[string]interface{}) zerolog.Logger {
	return c.log.With().Fields(fields).Logger()
}
func (c *capturingTestLogger) SetLevel(level zerolog.Level) { c.log = c.log.Level(level) }
func (*capturingTestLogger) SetDebug(_ bool)                {}

func (c *capturingTestLogger) contains(message string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return strings.Contains(c.buf.String(), message)
}

func (c *capturingTestLogger) entriesAtLevel(t *testing.T, level string) []map[string]any {
	t.Helper()
	c.mu.Lock()
	raw := c.buf.String()
	c.mu.Unlock()

	var entries []map[string]any
	for _, line := range strings.Split(strings.TrimSpace(raw), "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		var entry map[string]any
		if err := json.Unmarshal([]byte(line), &entry); err != nil {
			t.Fatalf("decode log entry %q: %v", line, err)
		}
		if entry["level"] == level {
			entries = append(entries, entry)
		}
	}

	return entries
}

func (c *capturingTestLogger) messagesAtLevel(t *testing.T, level string) []string {
	t.Helper()
	entries := c.entriesAtLevel(t, level)
	messages := make([]string, 0, len(entries))
	for _, entry := range entries {
		msg, _ := entry["message"].(string)
		messages = append(messages, msg)
	}
	return messages
}

// transientPluginGateway fails the first status push and accepts the rest.
type transientPluginGateway struct {
	proto.UnimplementedAgentGatewayServiceServer

	mu             sync.Mutex
	pushCalls      int
	pushedRequests []*proto.GatewayStatusRequest
}

func (g *transientPluginGateway) Hello(context.Context, *proto.AgentHelloRequest) (*proto.AgentHelloResponse, error) {
	return &proto.AgentHelloResponse{Accepted: true, AgentId: "agent-1", GatewayId: "gw-plugin-test"}, nil
}

func (g *transientPluginGateway) PushStatus(
	_ context.Context,
	req *proto.GatewayStatusRequest,
) (*proto.GatewayStatusResponse, error) {
	g.mu.Lock()
	g.pushCalls++
	call := g.pushCalls
	if call > 1 {
		g.pushedRequests = append(g.pushedRequests, req)
	}
	g.mu.Unlock()

	if call == 1 {
		return nil, status.Error(codes.Unavailable, "gateway restarting")
	}

	return &proto.GatewayStatusResponse{Received: true}, nil
}

func TestPushPluginTelemetryTransientGatewayFailureLogsWarnAndDeliversOnNextCycle(t *testing.T) {
	t.Setenv("SR_ALLOW_INSECURE", "true")

	gw := &transientPluginGateway{}
	lis, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	grpcServer := grpc.NewServer()
	proto.RegisterAgentGatewayServiceServer(grpcServer, gw)
	go func() { _ = grpcServer.Serve(lis) }()
	t.Cleanup(func() {
		grpcServer.Stop()
		_ = lis.Close()
	})

	client := agentgateway.NewGatewayClient(lis.Addr().String(), nil, logger.NewTestLogger())
	if err := client.Connect(t.Context()); err != nil {
		t.Fatalf("connect gateway client: %v", err)
	}
	t.Cleanup(func() { _ = client.Disconnect() })

	manager := &PluginManager{
		stats: pluginEngineStats{
			assignmentsTotal:    1,
			assignmentsAdmitted: 1,
			execTotal:           3,
		},
	}

	logCapture := newCapturingTestLogger()
	loop := &PushLoop{
		server: &Server{
			config: &ServerConfig{
				AgentID:   "agent-1",
				Partition: "default",
				HostIP:    "192.0.2.10",
			},
			pluginManager: manager,
		},
		logger:  logCapture,
		gateway: client,
	}

	if _, err := client.Hello(t.Context(), &proto.AgentHelloRequest{AgentId: "agent-1"}); err != nil {
		t.Fatalf("hello: %v", err)
	}

	// Cycle 1: the gateway fails the status push once.
	if loop.pushPluginTelemetry(t.Context()) {
		t.Fatal("transient PushStatus failure must not report success")
	}
	if errMsgs := logCapture.messagesAtLevel(t, "error"); len(errMsgs) != 0 {
		t.Fatalf("transient plugin telemetry failure logged at error: %v, want warn only", errMsgs)
	}
	if warnMsgs := logCapture.messagesAtLevel(t, "warn"); len(warnMsgs) == 0 {
		t.Fatal("expected a warning log for the plugin telemetry retry")
	}

	// Cycle 2: the gateway recovers and the engine counters arrive.
	if err := client.Connect(t.Context()); err != nil {
		t.Fatalf("reconnect for second push cycle: %v", err)
	}
	if _, err := client.Hello(t.Context(), &proto.AgentHelloRequest{AgentId: "agent-1"}); err != nil {
		t.Fatalf("hello on reconnected client: %v", err)
	}
	if !loop.pushPluginTelemetry(t.Context()) {
		t.Fatal("second push cycle must deliver plugin telemetry")
	}

	gw.mu.Lock()
	gotRequests := append([]*proto.GatewayStatusRequest(nil), gw.pushedRequests...)
	gw.mu.Unlock()

	if len(gotRequests) != 1 || len(gotRequests[0].GetServices()) != 1 {
		t.Fatalf("delivered plugin telemetry requests = %#v, want 1 service status", gotRequests)
	}
	var telemetryPayload struct {
		Executions struct {
			Total uint64 `json:"total"`
		} `json:"executions"`
		Assignments struct {
			Admitted int `json:"admitted"`
		} `json:"assignments"`
	}
	if err := json.Unmarshal(gotRequests[0].GetServices()[0].GetMessage(), &telemetryPayload); err != nil {
		t.Fatalf("decode plugin telemetry payload: %v", err)
	}
	if telemetryPayload.Executions.Total != 3 || telemetryPayload.Assignments.Admitted != 1 {
		t.Fatalf("delivered plugin telemetry payload = %+v, want total=3 admitted=1", telemetryPayload)
	}
}

type heartbeatObservation struct {
	agentID     string
	gatewayID   string
	partition   string
	hasDeadline bool
	remaining   time.Duration
}

type blockingPushGateway struct {
	proto.UnimplementedAgentGatewayServiceServer

	pushStarted chan struct{}
	releasePush chan struct{}
	startOnce   sync.Once

	heartbeatCh chan heartbeatObservation
}

func (g *blockingPushGateway) Hello(
	_ context.Context,
	req *proto.AgentHelloRequest,
) (*proto.AgentHelloResponse, error) {
	return &proto.AgentHelloResponse{
		Accepted:  true,
		AgentId:   req.GetAgentId(),
		GatewayId: "gw-test",
	}, nil
}

func (g *blockingPushGateway) GetConfig(
	_ context.Context,
	req *proto.AgentConfigRequest,
) (*proto.AgentConfigResponse, error) {
	return &proto.AgentConfigResponse{
		NotModified:   true,
		ConfigVersion: req.GetConfigVersion(),
	}, nil
}

func (g *blockingPushGateway) PushStatus(
	ctx context.Context,
	req *proto.GatewayStatusRequest,
) (*proto.GatewayStatusResponse, error) {
	if len(req.GetServices()) == 0 {
		now := time.Now()
		dl, ok := ctx.Deadline()
		var rem time.Duration
		if ok {
			rem = dl.Sub(now)
		}
		select {
		case g.heartbeatCh <- heartbeatObservation{
			agentID:     req.GetAgentId(),
			gatewayID:   req.GetGatewayId(),
			partition:   req.GetPartition(),
			hasDeadline: ok,
			remaining:   rem,
		}:
		default:
		}
		return &proto.GatewayStatusResponse{Received: true}, nil
	}

	g.startOnce.Do(func() { close(g.pushStarted) })
	select {
	case <-g.releasePush:
		return &proto.GatewayStatusResponse{Received: true}, nil
	case <-ctx.Done():
		return nil, status.FromContextError(ctx.Err()).Err()
	}
}

func TestHeartbeatContinuesWhilePushPathBlocked(t *testing.T) {
	t.Setenv("SR_ALLOW_INSECURE", "true")

	gw := &blockingPushGateway{
		pushStarted: make(chan struct{}),
		releasePush: make(chan struct{}),
		heartbeatCh: make(chan heartbeatObservation, 32),
	}
	lis, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	grpcServer := grpc.NewServer()
	proto.RegisterAgentGatewayServiceServer(grpcServer, gw)
	go func() { _ = grpcServer.Serve(lis) }()
	t.Cleanup(func() {
		grpcServer.Stop()
		_ = lis.Close()
	})

	client := agentgateway.NewGatewayClient(lis.Addr().String(), nil, logger.NewTestLogger())
	t.Cleanup(func() { _ = client.Disconnect() })

	logCapture := newCapturingTestLogger()
	server := &Server{
		config: &ServerConfig{
			AgentID:   "agent-hb-test",
			Partition: "default",
			HostIP:    "192.0.2.20",
		},
	}

	const heartbeatInterval = 40 * time.Millisecond
	loop := newTestPushLoop(t, server, client, heartbeatInterval, logCapture)

	runCtx, cancel := context.WithCancel(t.Context())
	startDone := make(chan error, 1)
	go func() {
		startDone <- loop.Start(runCtx)
	}()
	t.Cleanup(func() {
		cancel()
		stopCtx, stopCancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer stopCancel()
		_ = loop.Stop(stopCtx)
		err := <-startDone
		_ = err
	})

	// Wait until the serial status push is in-flight and blocked on the gateway.
	select {
	case <-gw.pushStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for status push to enter blocked gateway handler")
	}

	// While the serial push path remains held for >3x the heartbeat interval,
	// independent liveness heartbeats must keep arriving on schedule with bounded deadlines.
	const wantHeartbeats = 3
	deadline := time.After(2 * time.Second)
	for i := 0; i < wantHeartbeats; i++ {
		select {
		case obs := <-gw.heartbeatCh:
			if obs.agentID != "agent-hb-test" || obs.gatewayID != "gw-test" || obs.partition != "default" {
				t.Fatalf("heartbeat %d metadata = (%q, %q, %q), want (agent-hb-test, gw-test, default)", i, obs.agentID, obs.gatewayID, obs.partition)
			}
			if !obs.hasDeadline || obs.remaining <= 0 || obs.remaining > defaultLivenessHeartbeatTimeout+time.Second {
				t.Fatalf("heartbeat %d RPC deadline = (present=%v, remaining=%v), want bounded within %v", i, obs.hasDeadline, obs.remaining, defaultLivenessHeartbeatTimeout)
			}
		case <-deadline:
			t.Fatalf("received only %d/%d liveness heartbeats while push path was blocked", i, wantHeartbeats)
		}
	}

	// Unblock the slow push and verify it completes cleanly and logs structured push lag.
	close(gw.releasePush)

	waitLag := time.After(2 * time.Second)
	for {
		var lagEntry map[string]any
		for _, entry := range logCapture.entriesAtLevel(t, "warn") {
			if msg, _ := entry["message"].(string); strings.Contains(msg, "Push cycle exceeded heartbeat interval") {
				lagEntry = entry
				break
			}
		}
		if lagEntry != nil {
			pushLag, okLag := lagEntry["push_lag"].(float64)
			pushDuration, okDur := lagEntry["push_duration"].(float64)
			intervalVal, okInt := lagEntry["interval"].(float64)
			if !okLag || !okDur || !okInt || pushLag <= 0 || intervalVal <= 0 || pushDuration <= intervalVal {
				t.Fatalf("unexpected structured push_lag fields in warn log: %+v", lagEntry)
			}
			break
		}
		select {
		case <-waitLag:
			t.Fatalf("expected push lag warning log after slow push completed; got warns=%v", logCapture.messagesAtLevel(t, "warn"))
		case <-time.After(10 * time.Millisecond):
		}
	}
}
