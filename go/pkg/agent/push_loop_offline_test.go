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
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"google.golang.org/grpc"
	gproto "google.golang.org/protobuf/proto"

	agentgateway "github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/mapper"
	"github.com/carverauto/serviceradar/go/pkg/sysmon"
	"github.com/carverauto/serviceradar/proto"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
)

type offlineTestGateway struct {
	proto.UnimplementedAgentGatewayServiceServer

	pushCalls  atomic.Int32
	helloCalls atomic.Int32

	helloStartedOnce sync.Once
	helloStarted     chan struct{}
	releaseHello     chan struct{}
	rejectHello      bool
}

func (g *offlineTestGateway) Hello(context.Context, *proto.AgentHelloRequest) (*proto.AgentHelloResponse, error) {
	g.helloCalls.Add(1)
	if g.helloStarted != nil {
		g.helloStartedOnce.Do(func() { close(g.helloStarted) })
	}
	if g.releaseHello != nil {
		<-g.releaseHello
	}
	if g.rejectHello {
		return &proto.AgentHelloResponse{Accepted: false, Message: "synthetic rejection"}, nil
	}
	return &proto.AgentHelloResponse{
		Accepted:             true,
		AgentId:              sysmonEdgeAgentID,
		GatewayId:            "gw-offline-test",
		HeartbeatIntervalSec: 30,
	}, nil
}

func (g *offlineTestGateway) PushStatus(context.Context, *proto.GatewayStatusRequest) (*proto.GatewayStatusResponse, error) {
	g.pushCalls.Add(1)
	return &proto.GatewayStatusResponse{Received: true}, nil
}

func (g *offlineTestGateway) GetConfig(context.Context, *proto.AgentConfigRequest) (*proto.AgentConfigResponse, error) {
	return &proto.AgentConfigResponse{NotModified: true}, nil
}

func startOfflineTestGatewayServer(t *testing.T, gw *offlineTestGateway) string {
	t.Helper()
	t.Setenv("SR_ALLOW_INSECURE", "true")

	lis, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	require.NoError(t, err)

	srv := grpc.NewServer()
	proto.RegisterAgentGatewayServiceServer(srv, gw)
	go func() { _ = srv.Serve(lis) }()
	t.Cleanup(func() {
		srv.Stop()
		_ = lis.Close()
	})
	return lis.Addr().String()
}

type repeatingSysmonCollector struct {
	sysmon.Collector
}

func (c *repeatingSysmonCollector) Drain() []*sysmon.MetricSample {
	return syntheticSysmonSamples(1)
}

func decodeSpooledMetricAndTelemetrySources(t require.TestingT, sp *RecordSpool) (metricSources []string, telemetryProducers []string) {
	if h, ok := t.(interface{ Helper() }); ok {
		h.Helper()
	}
	stored, err := sp.Unresolved()
	require.NoError(t, err)
	for _, s := range stored {
		record := &edgev1.EdgeRecordV1{}
		require.NoError(t, gproto.Unmarshal(s.Body, record))
		switch record.GetOutputContract().GetContractId() {
		case edgerecord.MetricsBatchContractID:
			require.NoError(t, edgerecord.ValidateMetricBatchRecord(record))
			batch := &metricpb.MetricBatch{}
			require.NoError(t, gproto.Unmarshal(recordBody(t, record), batch))
			metricSources = append(metricSources, batch.GetIngestIdentity().GetSource())
		case edgerecord.TelemetryBatchContractID:
			require.NoError(t, edgerecord.ValidateTelemetryBatchRecord(record))
			batch := &addonpb.TelemetryBatch{}
			require.NoError(t, gproto.Unmarshal(recordBody(t, record), batch))
			if _, producerID, ok := edgerecord.TelemetryBatchProducer(batch); ok {
				telemetryProducers = append(telemetryProducers, producerID)
			}
		}
	}
	return metricSources, telemetryProducers
}

func countSysmonBatches(metricSources []string) int {
	n := 0
	for _, src := range metricSources {
		if src == "sysmon-metrics" {
			n++
		}
	}
	return n
}

func newOfflineTestLoop(
	t *testing.T,
	client *agentgateway.GatewayClient,
	collector sysmon.Collector,
	interval time.Duration,
) (*PushLoop, *RecordSpool, *MapperService) {
	t.Helper()
	sp := openTestEdgeSpool(t)

	mapperSvc, err := NewMapperService(&mapper.Config{Workers: 1, MaxActiveJobs: 1}, logger.NewTestLogger())
	require.NoError(t, err)
	require.NoError(t, mapperSvc.publisher.PublishRunReport(t.Context(), &mapper.RunReport{
		JobID:       "job-offline-1",
		DiscoveryID: "disc-offline-1",
		Status:      "success",
	}))

	server := &Server{
		config: &ServerConfig{
			AgentID:   sysmonEdgeAgentID,
			Partition: "default",
			HostIP:    "192.0.2.10",
		},
		sysmonService:  &SysmonService{collector: collector},
		services:       []Service{&fakeSweepSummaryService{payload: syntheticSweepSummary(1)}},
		addonTelemetry: newAddonTelemetryBuffer(16),
		mapperService:  mapperSvc,
	}

	loop := newTestPushLoop(t, server, client, interval, logger.NewTestLogger())
	loop.SetEdgeMetricsSpool(sp)
	loop.SetEdgeTelemetrySpool(sp)

	grants := []*proto.EdgeOutputGrant{
		currentMetricsGrant(t),
		telemetryGrantLimits(t, sysmonEdgeAgentID, 100, 1<<20),
	}
	for _, err := range installTestEdgeGrants(t, loop, sysmonEdgeAgentID, grants, time.Now()) {
		require.NoError(t, err)
	}
	return loop, sp, mapperSvc
}

func TestPushStatusSpoolsLocalProducersWhileGatewayDisconnected(t *testing.T) {
	gw := &offlineTestGateway{}
	addr := startOfflineTestGatewayServer(t, gw)

	client := agentgateway.NewGatewayClient(addr, nil, logger.NewTestLogger())
	require.NoError(t, client.Connect(t.Context()))

	collector := &fakeSysmonCollector{queued: syntheticSysmonSamples(2)}
	loop, sp, mapperSvc := newOfflineTestLoop(t, client, collector, 30*time.Second)
	loop.server.addonTelemetry.enqueue("dns-addon", &addonpb.TelemetryBatch{
		Records: []*addonpb.TelemetryRecord{ocsfTelemetryRecord(`{"synthetic":"offline-event"}`)},
	})

	// Simulate mid-run disconnect while holding valid standing grants.
	loop.setEnrolled(true)
	require.NoError(t, client.Disconnect())

	runCtx, cancel := context.WithCancel(t.Context())
	t.Cleanup(func() {
		cancel()
		loop.reconnectWG.Wait()
	})

	start := time.Now()
	loop.pushStatus(runCtx)
	elapsed := time.Since(start)

	require.Less(t, elapsed, time.Second, "pushStatus must not block on gateway ReconnectWithBackoff")
	require.False(t, loop.isEnrolled(), "disconnect must reset enrolled state so reconnect re-enrolls")

	loop.reconnectMu.Lock()
	inFlight := loop.reconnectInFlight
	loop.reconnectMu.Unlock()
	require.True(t, inFlight, "pushStatus should trigger background reconnect")

	require.Zero(t, gw.pushCalls.Load(), "PushStatus RPC must be skipped while disconnected")
	sig, lastPush := loop.getStatusTrackingState()
	require.Empty(t, sig, "status debounce signature must not advance while disconnected")
	require.True(t, lastPush.IsZero(), "lastStatusPush must not advance while disconnected")
	require.Len(t, mapperSvc.PeekRunReports(), 1, "mapper run report must remain unacked while disconnected")

	metricSources, telemetryProducers := decodeSpooledMetricAndTelemetrySources(t, sp)
	require.Contains(t, metricSources, "sysmon-metrics")
	require.Contains(t, metricSources, "sweep-metrics")
	require.Contains(t, telemetryProducers, "dns-addon")

	// A second tick while reconnect is still in flight must return promptly,
	// remain single-flight, and keep committing local samples to disk.
	collector.queued = syntheticSysmonSamples(1)
	start = time.Now()
	loop.pushStatus(runCtx)
	require.Less(t, time.Since(start), time.Second, "subsequent pushStatus must not block while reconnect is in flight")
	require.Zero(t, gw.pushCalls.Load())

	metricSources, _ = decodeSpooledMetricAndTelemetrySources(t, sp)
	require.Equal(t, 2, countSysmonBatches(metricSources), "both offline ticks must commit sysmon metrics to the disk spool")

	cancel()
	loop.reconnectWG.Wait()
	loop.reconnectMu.Lock()
	inFlight = loop.reconnectInFlight
	loop.reconnectMu.Unlock()
	require.False(t, inFlight, "background reconnect must clear in-flight flag on exit")
}

func TestPushStatusSkipsGatewayRPCsWhenConnectedButNotEnrolledThenResumes(t *testing.T) {
	gw := &offlineTestGateway{
		helloStarted: make(chan struct{}),
		releaseHello: make(chan struct{}),
	}
	addr := startOfflineTestGatewayServer(t, gw)

	client := agentgateway.NewGatewayClient(addr, nil, logger.NewTestLogger())
	require.NoError(t, client.Connect(t.Context()))
	t.Cleanup(func() { _ = client.Disconnect() })

	collector := &fakeSysmonCollector{queued: syntheticSysmonSamples(1)}
	loop, sp, mapperSvc := newOfflineTestLoop(t, client, collector, 30*time.Second)
	loop.server.addonTelemetry.enqueue("dns-addon", &addonpb.TelemetryBatch{
		Records: []*addonpb.TelemetryRecord{ocsfTelemetryRecord(`{"synthetic":"pre-enroll-event"}`)},
	})

	runCtx, cancel := context.WithCancel(t.Context())
	t.Cleanup(func() {
		cancel()
		loop.reconnectWG.Wait()
	})

	loop.pushStatus(runCtx)

	select {
	case <-gw.helloStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for background Hello enrollment attempt")
	}

	require.False(t, loop.isEnrolled())
	require.Zero(t, gw.pushCalls.Load(), "PushStatus RPC must be skipped until enrolled")
	sig, lastPush := loop.getStatusTrackingState()
	require.Empty(t, sig)
	require.True(t, lastPush.IsZero())
	require.Len(t, mapperSvc.PeekRunReports(), 1)

	metricSources, telemetryProducers := decodeSpooledMetricAndTelemetrySources(t, sp)
	require.Contains(t, metricSources, "sysmon-metrics")
	require.Contains(t, metricSources, "sweep-metrics")
	require.Contains(t, telemetryProducers, "dns-addon")

	// Allow Hello to complete and confirm normal status pushing resumes.
	close(gw.releaseHello)
	require.Eventually(t, loop.isEnrolled, 2*time.Second, 10*time.Millisecond)

	loop.pushStatus(runCtx)
	require.Equal(t, int32(1), gw.pushCalls.Load(), "PushStatus should resume once enrolled")
	sig, lastPush = loop.getStatusTrackingState()
	require.NotEmpty(t, sig)
	require.False(t, lastPush.IsZero())
	require.Empty(t, mapperSvc.PeekRunReports(), "mapper run report should ack once pushed")
}

func TestPushLoopStartContinuesSpoolingWhileGatewayUnreachable(t *testing.T) {
	// Insecure dialing makes the initial Connect perform a real dial against a
	// closed loopback port, which waits on gRPC readiness until cancelled.
	t.Setenv("SR_ALLOW_INSECURE", "true")
	lis, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	require.NoError(t, err)
	closedAddr := lis.Addr().String()
	require.NoError(t, lis.Close())

	client := agentgateway.NewGatewayClient(closedAddr, nil, logger.NewTestLogger())
	collector := &repeatingSysmonCollector{}
	loop, sp, mapperSvc := newOfflineTestLoop(t, client, collector, 40*time.Millisecond)

	runCtx, cancel := context.WithCancel(t.Context())
	startDone := make(chan error, 1)
	go func() {
		startDone <- loop.Start(runCtx)
	}()

	require.EventuallyWithT(t, func(c *assert.CollectT) {
		metricSources, _ := decodeSpooledMetricAndTelemetrySources(c, sp)
		assert.GreaterOrEqual(c, countSysmonBatches(metricSources), 2)
	}, 2*time.Second, 20*time.Millisecond, "push loop ticks must keep spooling metrics while the initial gateway dial is pending")

	require.False(t, loop.isEnrolled())
	require.Len(t, mapperSvc.PeekRunReports(), 1)

	stopStart := time.Now()
	cancel()
	stopCtx, stopCancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer stopCancel()
	require.NoError(t, loop.Stop(stopCtx))
	require.ErrorIs(t, <-startDone, context.Canceled)
	require.Less(t, time.Since(stopStart), 2*time.Second, "Stop must cancel the background dial without waiting for its timeout")
}

func TestControlStreamReconnectRequiresFreshEnrollmentBeforeStatusPush(t *testing.T) {
	gw := &offlineTestGateway{}
	addr := startOfflineTestGatewayServer(t, gw)

	client := agentgateway.NewGatewayClient(addr, nil, logger.NewTestLogger())
	require.NoError(t, client.Connect(t.Context()))
	t.Cleanup(func() { _ = client.Disconnect() })

	collector := &fakeSysmonCollector{queued: syntheticSysmonSamples(1)}
	loop, _, _ := newOfflineTestLoop(t, client, collector, 30*time.Second)

	// An enrolled agent whose control stream ended with a transport failure:
	// the connection is gone but the push loop has not ticked yet.
	loop.setEnrolled(true)
	require.NoError(t, client.Disconnect())

	runCtx, cancel := context.WithCancel(t.Context())
	controlDone := make(chan struct{})
	go func() {
		defer close(controlDone)
		loop.controlStreamLoop(runCtx)
	}()
	t.Cleanup(func() {
		cancel()
		<-controlDone
		loop.reconnectWG.Wait()
	})

	require.Eventually(t, func() bool { return !loop.isEnrolled() }, time.Second, 10*time.Millisecond,
		"control stream recovery must invalidate enrollment before reconnecting")

	require.Eventually(t, func() bool { return client.IsConnected() && loop.isEnrolled() }, 15*time.Second, 20*time.Millisecond,
		"control stream recovery must reconnect and re-enroll")
	require.Equal(t, int32(1), gw.helloCalls.Load(), "the replacement connection must carry a fresh Hello")

	loop.pushStatus(runCtx)
	require.Equal(t, int32(1), gw.pushCalls.Load())
}

func TestPushStatusRequiresHelloOnReplacementConnection(t *testing.T) {
	gw := &offlineTestGateway{releaseHello: make(chan struct{}, 2)}
	addr := startOfflineTestGatewayServer(t, gw)

	client := agentgateway.NewGatewayClient(addr, nil, logger.NewTestLogger())
	require.NoError(t, client.Connect(t.Context()))
	t.Cleanup(func() { _ = client.Disconnect() })

	collector := &fakeSysmonCollector{queued: syntheticSysmonSamples(1)}
	loop, _, _ := newOfflineTestLoop(t, client, collector, 30*time.Second)
	gw.releaseHello <- struct{}{}
	require.NoError(t, loop.enrollOnce(t.Context()))
	require.True(t, loop.gatewayReady())

	runCtx, cancel := context.WithCancel(t.Context())
	t.Cleanup(func() {
		cancel()
		loop.reconnectWG.Wait()
	})

	// The connection is replaced between ticks, as a certificate renewal does,
	// while the agent-side enrolled flag is still set.
	require.NoError(t, client.ReloadAndReconnect(t.Context()))
	require.True(t, client.IsConnected())
	require.True(t, loop.isEnrolled())

	loop.pushStatus(runCtx)
	require.Zero(t, gw.pushCalls.Load(), "a replacement connection must not carry status before its own Hello")

	require.Eventually(t, func() bool { return gw.helloCalls.Load() == 2 }, 2*time.Second, 10*time.Millisecond,
		"the replacement connection must be re-enrolled with a fresh Hello")
	require.False(t, loop.gatewayReady(), "readiness must wait for the pending Hello")

	gw.releaseHello <- struct{}{}
	require.Eventually(t, func() bool {
		loop.reconnectMu.Lock()
		defer loop.reconnectMu.Unlock()
		return loop.gatewayReady() && !loop.reconnectInFlight
	}, 2*time.Second, 10*time.Millisecond)

	loop.pushStatus(runCtx)
	require.Equal(t, int32(1), gw.pushCalls.Load(), "status resumes once the replacement connection is enrolled")
}

func TestPushTickDuringEnrollmentDoesNotRepeatRejectedHello(t *testing.T) {
	gw := &offlineTestGateway{releaseHello: make(chan struct{}, 2), rejectHello: true}
	addr := startOfflineTestGatewayServer(t, gw)

	client := agentgateway.NewGatewayClient(addr, nil, logger.NewTestLogger())
	require.NoError(t, client.Connect(t.Context()))
	t.Cleanup(func() { _ = client.Disconnect() })

	loop, _, _ := newOfflineTestLoop(t, client, &fakeSysmonCollector{}, 30*time.Second)

	runCtx, cancel := context.WithCancel(t.Context())
	t.Cleanup(func() {
		cancel()
		loop.reconnectWG.Wait()
	})

	loop.triggerConnectionAndEnrollment(runCtx, loop.reconnectGateway)
	require.Eventually(t, func() bool { return gw.helloCalls.Load() == 1 }, 2*time.Second, 10*time.Millisecond)

	// A push tick arrives while the first Hello is still pending.
	loop.pushStatus(runCtx)

	gw.releaseHello <- struct{}{}
	gw.releaseHello <- struct{}{}

	require.Eventually(t, func() bool {
		loop.reconnectMu.Lock()
		defer loop.reconnectMu.Unlock()
		return !loop.reconnectInFlight
	}, 2*time.Second, 10*time.Millisecond)
	require.Equal(t, int32(1), gw.helloCalls.Load(), "a rejected Hello must not be repeated because a tick overlapped it")
	require.False(t, loop.gatewayReady())
}

func TestDisconnectDuringInitialConfigReconnectsAndReenrolls(t *testing.T) {
	gw := &offlineTestGateway{}
	addr := startOfflineTestGatewayServer(t, gw)

	clientLog := newCapturingTestLogger()
	client := agentgateway.NewGatewayClient(addr, nil, clientLog)
	require.NoError(t, client.Connect(t.Context()))
	t.Cleanup(func() { _ = client.Disconnect() })

	loop, _, _ := newOfflineTestLoop(t, client, &fakeSysmonCollector{}, 30*time.Second)

	runCtx, cancel := context.WithCancel(t.Context())
	t.Cleanup(func() {
		cancel()
		loop.reconnectWG.Wait()
	})

	// Hold the owner in its initial config apply after an accepted Hello.
	loop.configApplyMu.Lock()
	applyHeld := true
	t.Cleanup(func() {
		if applyHeld {
			loop.configApplyMu.Unlock()
		}
	})

	loop.triggerConnectionAndEnrollment(runCtx, loop.reconnectGateway)
	require.Eventually(t, func() bool { return clientLog.contains("Agent config not modified") }, 2*time.Second, 10*time.Millisecond)
	require.Equal(t, int32(1), gw.helloCalls.Load())

	// The connection drops and a push tick notices it while the owner is busy.
	require.NoError(t, client.Disconnect())
	loop.pushStatus(runCtx)

	applyHeld = false
	loop.configApplyMu.Unlock()

	require.Eventually(t, func() bool {
		loop.reconnectMu.Lock()
		defer loop.reconnectMu.Unlock()
		return loop.gatewayReady() && !loop.reconnectInFlight
	}, 15*time.Second, 20*time.Millisecond, "the owner must reconnect and re-enroll after a disconnect during its own enrollment")
	require.Equal(t, int32(2), gw.helloCalls.Load())
}

func TestTransientDisconnectDuringInitialConfigStillReenrolls(t *testing.T) {
	gw := &offlineTestGateway{}
	addr := startOfflineTestGatewayServer(t, gw)

	clientLog := newCapturingTestLogger()
	client := agentgateway.NewGatewayClient(addr, nil, clientLog)
	require.NoError(t, client.Connect(t.Context()))
	t.Cleanup(func() { _ = client.Disconnect() })

	loop, _, _ := newOfflineTestLoop(t, client, &fakeSysmonCollector{}, 30*time.Second)

	runCtx, cancel := context.WithCancel(t.Context())
	t.Cleanup(func() {
		cancel()
		loop.reconnectWG.Wait()
	})

	loop.configApplyMu.Lock()
	applyHeld := true
	t.Cleanup(func() {
		if applyHeld {
			loop.configApplyMu.Unlock()
		}
	})

	loop.triggerConnectionAndEnrollment(runCtx, loop.reconnectGateway)
	require.Eventually(t, func() bool { return clientLog.contains("Agent config not modified") }, 2*time.Second, 10*time.Millisecond)
	require.Equal(t, int32(1), gw.helloCalls.Load())

	// A tick observes a disconnect, then transport recovers before the owner
	// finishes its initial config apply.
	require.NoError(t, client.Disconnect())
	loop.pushStatus(runCtx)
	require.False(t, loop.isEnrolled())
	require.NoError(t, client.Connect(t.Context()))

	applyHeld = false
	loop.configApplyMu.Unlock()

	require.Eventually(t, func() bool {
		loop.reconnectMu.Lock()
		defer loop.reconnectMu.Unlock()
		return loop.gatewayReady() && !loop.reconnectInFlight
	}, 5*time.Second, 10*time.Millisecond, "the recovered connection must carry a fresh Hello")
	require.Equal(t, int32(2), gw.helloCalls.Load())
}
