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
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/carverauto/serviceradar/go/pkg/addon/sdk"
	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	gproto "google.golang.org/protobuf/proto"
)

const relayReferenceDirEnv = "SERVICERADAR_TEST_RELAY_REFERENCE_DIR"

// serveRelayReferenceAddon serves the reference add-on when the test binary was
// started as one, and reports whether it did.
func serveRelayReferenceAddon() bool {
	dir := os.Getenv(relayReferenceDirEnv)
	if dir == "" {
		return false
	}
	sdk.Serve(relayReferenceAddon{dir: dir})
	return true
}

type relayReferenceAddon struct {
	dir string
}

func (relayReferenceAddon) Info(context.Context) (coreaddon.Info, error) {
	return coreaddon.Info{
		ID:           "ref-addon",
		Version:      "0.0.1",
		Capabilities: []string{coreaddon.CapabilityRecordRelayV1, coreaddon.CapabilityOtlpRelayV1},
	}, nil
}

func (relayReferenceAddon) Configure(context.Context, []byte) (coreaddon.ConfigureResult, error) {
	return coreaddon.ConfigureResult{Accepted: true}, nil
}

func (relayReferenceAddon) Health(context.Context) (coreaddon.Health, error) {
	return coreaddon.Health{Status: coreaddon.HealthHealthy}, nil
}

func (a relayReferenceAddon) RelayRecords(ctx context.Context, acks <-chan uint64) (<-chan *addonpb.AddonRecordFrame, error) {
	if err := os.WriteFile(filepath.Join(a.dir, "stream"), []byte(strconv.Itoa(os.Getpid())), 0o600); err != nil {
		return nil, err
	}
	frames := make(chan *addonpb.AddonRecordFrame, 2)
	frames <- &addonpb.AddonRecordFrame{Seq: 7, Payload: bytes.Repeat([]byte{0, 255}, 512)}
	frames <- &addonpb.AddonRecordFrame{Seq: 8, Payload: []byte("reference-record")}
	go a.saveAcks(ctx, acks, "ack", func() { close(frames) })
	return frames, nil
}

func (a relayReferenceAddon) RelayOtlp(ctx context.Context, acks <-chan uint64) (<-chan *addonpb.OtlpRelayFrame, error) {
	frames := make(chan *addonpb.OtlpRelayFrame, 2)
	for i, payload := range [][]byte{{0x0a, 0x00}, bytes.Repeat([]byte{0xff}, 513*1024)} {
		frames <- &addonpb.OtlpRelayFrame{
			RelayId: uint64(41 + i),
			Batch: &addonpb.TelemetryBatch{Records: []*addonpb.TelemetryRecord{{
				PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OTLP_TRACES,
				Payload:     payload,
			}}},
		}
	}
	go a.saveAcks(ctx, acks, "otlp-ack", func() { close(frames) })
	return frames, nil
}

func (a relayReferenceAddon) saveAcks(ctx context.Context, acks <-chan uint64, file string, cleanup func()) {
	defer cleanup()
	for {
		select {
		case <-ctx.Done():
			return
		case seq, ok := <-acks:
			if !ok {
				return
			}
			if err := os.WriteFile(filepath.Join(a.dir, file), []byte(strconv.FormatUint(seq, 10)), 0o600); err != nil {
				return
			}
		}
	}
}

// Drive the production manager, SDK gRPC transport, grant selection and spool
// together. The reference add-on records only watermarks received on the wire.
func TestAddonRecordRelayWithReferenceProcess(t *testing.T) {
	dir := t.TempDir()
	t.Setenv(relayReferenceDirEnv, dir)
	bin, err := os.Executable()
	require.NoError(t, err)
	runtimeDir, err := os.MkdirTemp("", "sr-relay-")
	require.NoError(t, err)
	t.Cleanup(func() { _ = os.RemoveAll(runtimeDir) })

	sp := openTestEdgeSpool(t)
	log := logger.NewTestLogger()
	server := &Server{addonRecordRelay: newEdgeRelayDeps(), addonOtlpRelay: newEdgeRelayDeps(), logger: log}
	loop := &PushLoop{server: server, edgeMetricsSpool: sp, logger: log}
	bindAddonRelayEdges(server, loop)
	grantEntry := func(grant *edgev1.EdgeSignedCapabilityV1) *proto.EdgeOutputGrant {
		t.Helper()
		raw, err := gproto.Marshal(grant)
		require.NoError(t, err)
		return &proto.EdgeOutputGrant{
			ContractId: grant.GetProduction().GetContractId(), ContractVersion: 1, ProductionCapability: raw,
		}
	}
	now := time.Now()
	recordGrant := func(maxWriteBytes uint64) *proto.EdgeOutputGrant {
		return grantEntry(addonRelayCapability(t, "serviceradar.addon.record",
			"serviceradar.agent.addon_record", now.Add(-time.Hour), now.Add(24*time.Hour), 1, maxWriteBytes))
	}
	narrow := recordGrant(64)
	wide := recordGrant(512 * 1024)
	otlp := grantEntry(otlpRelayCapability(t, now.Add(-time.Hour), now.Add(24*time.Hour), 1))
	require.Empty(t, installTestEdgeGrants(t, &PushLoop{}, sysmonEdgeAgentID, []*proto.EdgeOutputGrant{wide, otlp}, now))
	require.Empty(t, installTestEdgeGrants(t, loop, sysmonEdgeAgentID, []*proto.EdgeOutputGrant{narrow}, now))
	require.NotNil(t, loop.currentEdgeOutputGrant("serviceradar.addon.record", time.Now()))

	mgr := agentaddon.NewManager(agentaddon.Config{
		RuntimeDir:        runtimeDir,
		HealthInterval:    100 * time.Millisecond,
		RecordRelayRunner: server.runAddonRecordRelay,
		OtlpRelayRunner:   server.runAddonOtlpRelay,
		Logger:            log.WithComponent("agent.addon"),
	})
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		require.NoError(t, mgr.Stop(ctx))
	})
	spec := agentaddon.Spec{
		ID:             "ref-addon",
		Version:        "1.4.0",
		RecordInstance: "0190f3b2-7c1e-7a5d-9b3e-000000000001",
		BinaryPath:     bin,
		ConfigJSON:     []byte("{}"),
	}
	waitRunning := func(previousPID int) int {
		t.Helper()
		var pid int
		require.Eventually(t, func() bool {
			for _, status := range mgr.Status() {
				if status.State == agentaddon.StateRunning && status.PID > 0 && status.PID != previousPID {
					pid = status.PID
					return true
				}
			}
			return false
		}, 15*time.Second, 20*time.Millisecond)
		return pid
	}

	streamPath := filepath.Join(dir, "stream")
	ackPath := filepath.Join(dir, "ack")
	require.NoError(t, mgr.Apply(t.Context(), []agentaddon.Spec{spec}))
	pid := waitRunning(0)
	require.Never(t, func() bool {
		_, err := os.Stat(streamPath)
		return !os.IsNotExist(err)
	}, 400*time.Millisecond, 20*time.Millisecond)
	t.Log("running reference add-on advertised record relay without approval; no RelayRecords stream opened")

	spec.Capabilities = []string{coreaddon.CapabilityRecordRelayV1}
	require.NoError(t, mgr.Apply(t.Context(), []agentaddon.Spec{spec}))
	pid = waitRunning(pid)
	require.Eventually(t, func() bool {
		return server.edgeProducerDrops.grantHolds[edgeProducerAddonRecord].Load() > 0
	}, 15*time.Second, 20*time.Millisecond)
	require.NoFileExists(t, ackPath)
	pending, err := sp.Unresolved()
	require.NoError(t, err)
	require.Empty(t, pending)
	t.Log("64-byte grant held the 1,024-byte payload; spool empty and no wire acknowledgement")

	require.Empty(t, loop.edgeOutputGrants.replace(sysmonEdgeAgentID, []*proto.EdgeOutputGrant{wide}, time.Now()))
	require.Eventually(t, func() bool {
		raw, err := os.ReadFile(ackPath)
		return err == nil && string(raw) == "8"
	}, 15*time.Second, 20*time.Millisecond)
	records, bodies := spooledEdgeRecordsWithBody(t, sp, edgerecord.ValidateAddonRecordRecord, func() *edgev1.AddonRecordV1 {
		return &edgev1.AddonRecordV1{}
	})
	require.Len(t, records, 2)
	wantPayload := [][]byte{bytes.Repeat([]byte{0, 255}, 512), []byte("reference-record")}
	for i, body := range bodies {
		require.Equal(t, "serviceradar.addon.record", records[i].GetOutputContract().GetContractId())
		require.EqualValues(t, 1, records[i].GetOutputContract().GetContractVersion())
		require.Equal(t, sysmonEdgeAgentID, string(records[i].GetProducerContext().GetOriginPrincipalId()))
		require.Equal(t, spec.ID, body.GetAddonId())
		require.Equal(t, spec.Version, body.GetAddonVersion())
		require.Equal(t, spec.RecordInstance, body.GetInstance())
		require.Equal(t, uint64(7+i), body.GetSeq())
		require.Equal(t, wantPayload[i], body.GetPayload())
	}
	t.Log("wire received cumulative watermark 8; durable spool held seq 7 and 8 with exact payloads and assigned origin")

	require.NoError(t, os.Remove(streamPath))
	spec.Capabilities = nil
	require.NoError(t, mgr.Apply(t.Context(), []agentaddon.Spec{spec}))
	waitRunning(pid)
	require.Never(t, func() bool {
		_, err := os.Stat(streamPath)
		return !os.IsNotExist(err)
	}, 400*time.Millisecond, 20*time.Millisecond)
	t.Log("withdrawing approval restarted the reference process without reopening RelayRecords")

	require.Empty(t, loop.edgeOutputGrants.replace(sysmonEdgeAgentID, []*proto.EdgeOutputGrant{otlp}, time.Now()))
	require.Eventually(t, func() bool {
		raw, err := os.ReadFile(filepath.Join(dir, "otlp-ack"))
		return err == nil && string(raw) == "42"
	}, 15*time.Second, 20*time.Millisecond)
	pending, err = sp.Unresolved()
	require.NoError(t, err)
	require.Len(t, pending, 3)
	var otlpRecords int
	for _, item := range pending {
		var record edgev1.EdgeRecordV1
		require.NoError(t, gproto.Unmarshal(item.Body, &record))
		if record.GetOutputContract().GetContractId() == "serviceradar.addon.record" {
			continue
		}
		require.NoError(t, edgerecord.ValidateOtlpRelayRecord(&record))
		otlpRecords++
		var body addonpb.OtlpRelayFrame
		require.NoError(t, gproto.Unmarshal(recordBody(t, &record), &body))
		require.EqualValues(t, 41, body.GetRelayId())
		require.Len(t, body.GetBatch().GetRecords(), 1)
		require.Equal(t, []byte{0x0a, 0x00}, body.GetBatch().GetRecords()[0].GetPayload())
	}
	require.Equal(t, 1, otlpRecords)
	require.EqualValues(t, 1, server.edgeProducerDrops.dropped[edgeProducerOtlpRelay][edgeDropInvalidRecord].Load())
	t.Log("OTLP wire received watermark 42; spool contained frame 41 and counted one oversized record skipped")
}
