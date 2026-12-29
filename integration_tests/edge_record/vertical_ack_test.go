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

package verticalslice

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"

	"github.com/nats-io/nats.go/jetstream"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

// assertCumulativeDeliveryAck opens a real lane with a random session nonce,
// sends two fresh fixtures in one network scope on it, and checks each
// EdgeDeliveryAckV1 the gateway writes with edgerecord.ValidateAck, the
// agent's own check of the spool-ID/session-nonce binding and the cumulative
// watermark window. Each ack must resolve exactly through its frame's
// sequence as ACCEPTED_AUTHORITATIVE, and the record must already be stored
// in JetStream when the ack arrives. The first delivery of each
// record is held before commit, so the WorkQueue stream cannot have removed
// it yet when the check runs.
func (h *harness) assertCumulativeDeliveryAck(t *testing.T) {
	t.Helper()

	tlsCfg, err := h.certSet.AgentTLSConfig(h.gatewayServerName)
	if err != nil {
		t.Fatalf("agent tls config: %v", err)
	}
	spoolID, err := edgerecord.NewUUIDv7()
	if err != nil {
		t.Fatalf("spool id: %v", err)
	}
	nonce := make([]byte, 32)
	if _, err := rand.Read(nonce); err != nil {
		t.Fatalf("session nonce: %v", err)
	}

	conn, err := grpc.NewClient(h.gatewayAddr, grpc.WithTransportCredentials(credentials.NewTLS(tlsCfg)))
	if err != nil {
		t.Fatalf("dial gateway: %v", err)
	}
	defer func() { _ = conn.Close() }()

	ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
	defer cancel()
	stream, err := edgev1.NewEdgeRecordIngestServiceClient(conn).Stream(ctx)
	if err != nil {
		t.Fatalf("open stream: %v", err)
	}

	open := &edgev1.EdgeRecordLaneOpen{
		RouteProfile:            edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
		TrafficClass:            edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
		SpoolId:                 spoolID,
		SequenceBase:            1,
		FirstUnresolvedSequence: 1,
		SessionNonce:            nonce,
		RequestedByteCredits:    1 << 20,
		RequestedFrameCredits:   8,
	}
	if err := stream.Send(&edgev1.EdgeRecordClientMessage{Payload: &edgev1.EdgeRecordClientMessage_LaneOpen{LaneOpen: open}}); err != nil {
		t.Fatalf("send lane_open: %v", err)
	}
	openMsg, err := stream.Recv()
	if err != nil {
		t.Fatalf("recv lane_open_ack: %v", err)
	}
	if err := edgerecord.ValidateLaneOpenAck(openMsg.GetLaneOpenAck(), open); err != nil {
		t.Fatalf("lane_open_ack failed the agent's own validation: %v", err)
	}

	sess := edgerecord.Session{
		RouteProfile:    open.GetRouteProfile(),
		TrafficClass:    open.GetTrafficClass(),
		SpoolID:         spoolID,
		Nonce:           nonce,
		FirstUnresolved: 1,
		NextSequence:    1,
		SentEvents:      make(map[uint64][]byte),
	}

	// The gateway binds the lane to the first record's network scope, so the
	// second fixture shares it.
	first, err := BuildSweepFixture([]byte(h.certSet.AgentComponentID))
	if err != nil {
		t.Fatalf("build fixture 1: %v", err)
	}
	h.prepareFixture(t, first)
	second, err := BuildSweepFixtureInScope(first.NetworkScopeID, []byte(h.certSet.AgentComponentID))
	if err != nil {
		t.Fatalf("build fixture 2: %v", err)
	}
	h.prepareFixture(t, second)
	for i, fxN := range []*FixtureRecord{first, second} {
		seq := uint64(i + 1)
		h.armIngestProbe(t, fxN.EventID, probeBeforeCommit, 1, probeHold)
		frame := &edgev1.EdgeDeliveryFrameV1{
			SpoolId:      spoolID,
			Sequence:     seq,
			RecordSha256: fxN.RecordSHA256,
			RecordBytes:  fxN.RecordBytes,
		}
		if err := stream.Send(&edgev1.EdgeRecordClientMessage{Payload: &edgev1.EdgeRecordClientMessage_DeliveryFrame{DeliveryFrame: frame}}); err != nil {
			t.Fatalf("send delivery_frame %d: %v", seq, err)
		}
		sess.SentEvents[seq] = fxN.EventID
		sess.HighestSent = seq
		sess.NextSequence = seq + 1

		msg, err := stream.Recv()
		if err != nil {
			t.Fatalf("recv ack for sequence %d: %v", seq, err)
		}
		if err := edgerecord.ValidateAck(msg.GetAck(), sess, 0, 0); err != nil {
			t.Fatalf("gateway ack for sequence %d failed the agent's own ack validation: %v", seq, err)
		}
		requireAcceptedAck(t, msg, spoolID, seq)
		sess.ResolvedThrough = msg.GetAck().GetResolvedThroughSequence()

		h.waitIngestObservation(t, fxN.EventID, probeBeforeCommit, 1)
		h.requireOneStoredStateEdgePayload(t, fxN.RecordBytes)
		h.releaseIngestProbe(t, fxN.EventID, probeBeforeCommit, 1)
	}
	_ = stream.CloseSend()
}

// pipelineDiagnostics describes the edge-record pipeline at the moment a wait
// timed out: telemetry-writer readiness, core StateConsumer stats, and both
// TELEMETRY_EDGE_RECORD_V1_BULK and STATE_V1 stream/consumer state.
func (h *harness) pipelineDiagnostics(t *testing.T) string {
	t.Helper()
	var b strings.Builder

	if h.twProc != nil {
		client := &http.Client{Timeout: 2 * time.Second}
		diagCtx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		if resp, err := getHealth(diagCtx, client, h.twProc.HealthURL); err != nil {
			fmt.Fprintf(&b, "telemetry-writer readyz: unavailable: %v\n", err)
		} else {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
			_ = resp.Body.Close()
			fmt.Fprintf(&b, "telemetry-writer readyz (%d): %s\n", resp.StatusCode, strings.TrimSpace(string(body)))
		}
		cancel()
	}

	if out, err := h.coreProc.RPC(t.Context(), `IO.puts("state_consumer|" <> inspect(ServiceRadar.TelemetryWriter.StateConsumer.stats()))`, rpcTimeout); err != nil {
		fmt.Fprintf(&b, "core state_consumer: unavailable: %v\n", err)
	} else {
		for _, line := range strings.Split(out, "\n") {
			if strings.HasPrefix(strings.TrimSpace(line), "state_consumer|") {
				fmt.Fprintf(&b, "core %s\n", strings.TrimSpace(line))
			}
		}
	}

	if !h.nats.Server.JetStreamEnabled() {
		b.WriteString("jetstream: disabled\n")
		return b.String()
	}
	for _, sname := range []string{edgeRecordStreamName, stateStreamName} {
		ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
		stream, err := h.openStream(t, sname)
		if err != nil {
			cancel()
			fmt.Fprintf(&b, "stream %s: unavailable: %v\n", sname, err)
			continue
		}
		if si, err := stream.Info(ctx); err != nil {
			fmt.Fprintf(&b, "stream %s: info unavailable: %v\n", sname, err)
		} else {
			fmt.Fprintf(&b, "stream %s: msgs=%d first_seq=%d last_seq=%d consumers=%d\n",
				sname, si.State.Msgs, si.State.FirstSeq, si.State.LastSeq, si.State.Consumers)
		}
		lister := stream.ListConsumers(ctx)
		for ci := range lister.Info() {
			if sname == stateStreamName && ci.Name != stateEdgeLedgerDurableName {
				continue
			}
			fmt.Fprintf(&b, "consumer %s/%s: delivered_stream=%d ack_floor_stream=%d num_pending=%d num_ack_pending=%d num_redelivered=%d num_waiting=%d max_ack_pending=%d max_waiting=%d max_deliver=%d ack_wait=%s\n",
				sname, ci.Name, ci.Delivered.Stream, ci.AckFloor.Stream, ci.NumPending, ci.NumAckPending,
				ci.NumRedelivered, ci.NumWaiting, ci.Config.MaxAckPending, ci.Config.MaxWaiting,
				ci.Config.MaxDeliver, ci.Config.AckWait)
		}
		if err := lister.Err(); err != nil {
			fmt.Fprintf(&b, "list consumers %s: %v\n", sname, err)
		}
		cancel()
	}
	return b.String()
}

// edgeRecordAckFloor returns the STATE_V1 sequence through which Core's
// edge_record_ledger durable consumer has acknowledged every message.
func (h *harness) edgeRecordAckFloor(t *testing.T) uint64 {
	t.Helper()
	return h.edgeRecordConsumerInfo(t).AckFloor.Stream
}

func (h *harness) edgeRecordConsumerInfo(t *testing.T) *jetstream.ConsumerInfo {
	t.Helper()
	stream, err := h.stateStream(t)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
	defer cancel()

	consumer, err := stream.Consumer(ctx, stateEdgeLedgerDurableName)
	if err != nil {
		t.Fatalf("open consumer %s on %s: %v", stateEdgeLedgerDurableName, stateStreamName, err)
	}
	info, err := consumer.Info(ctx)
	if err != nil {
		t.Fatalf("consumer info %s on %s: %v", stateEdgeLedgerDurableName, stateStreamName, err)
	}
	return info
}

// requireJetStream fails t when the broker has JetStream off, which only a
// cut probe that stopped before re-enabling it leaves behind.
func (h *harness) requireJetStream(t *testing.T) {
	t.Helper()
	if !h.nats.Server.JetStreamEnabled() {
		t.Fatalf("JetStream is unavailable when %s runs -- NATSCutAfterSpoolCommit must re-enable it via NATSHarness.EnableJetStream; a missing JetStream must fail loudly, never skip", t.Name())
	}
}

// ---------------------------------------------------------------------------
// Agent sender log: the real agent's remote resolved prefix.
//
// go/pkg/edge/sender keeps the gateway-acknowledged prefix in memory only,
// and go/cmd/agent logs it (remote_resolved_through), with the highest
// sequence the run sent (highest_sent), once at the end of every sender run,
// successful or failed. The agent writes zerolog JSON, one object per line,
// to its stdout log.
// ---------------------------------------------------------------------------

const (
	agentSenderDrainedMessage = "Edge record sender drained spool lane"
	agentSenderFailedMessage  = "Edge record sender run failed"

	// natsCutTimeout bounds the JetStream outage's waits: for a failed sender
	// run that sent the withheld entry, and for that entry to land once
	// JetStream is back. A run whose publishes time out at the gateway takes
	// several seconds to fail.
	natsCutTimeout = 60 * time.Second
)

var (
	errAgentLogShorterThanOffset = errors.New("agent log is shorter than the requested offset")
	errSenderRunMissingPrefix    = errors.New("sender run line lacks highest_sent/remote_resolved_through")
)

// agentSenderRun is one sender run the agent logged when it ended.
type agentSenderRun struct {
	Failed                bool
	HighestSent           uint64
	RemoteResolvedThrough uint64
	Err                   string
}

// logOffset is the current size of the agent's stdout log.
func (p *AgentProcess) logOffset(t *testing.T) int64 {
	t.Helper()
	info, err := os.Stat(p.stdoutPath)
	if err != nil {
		t.Fatalf("stat agent log: %v", err)
	}
	return info.Size()
}

// senderRuns parses every sender run whose line the agent finished writing
// after offset. A run line without highest_sent or remote_resolved_through is
// an error: they are the observation, so an agent that stops logging them
// must fail the test rather than satisfy it vacuously.
func (p *AgentProcess) senderRuns(offset int64) ([]agentSenderRun, error) {
	data, err := os.ReadFile(p.stdoutPath)
	if err != nil {
		return nil, err
	}
	if offset > int64(len(data)) {
		return nil, fmt.Errorf("%w: %d bytes, offset %d", errAgentLogShorterThanOffset, len(data), offset)
	}
	data = data[offset:]
	data = data[:bytes.LastIndexByte(data, '\n')+1]

	var runs []agentSenderRun
	for _, line := range bytes.Split(data, []byte("\n")) {
		var entry struct {
			Message               string  `json:"message"`
			HighestSent           *uint64 `json:"highest_sent"`
			RemoteResolvedThrough *uint64 `json:"remote_resolved_through"`
			Error                 string  `json:"error"`
		}
		if json.Unmarshal(line, &entry) != nil {
			continue
		}
		if entry.Message != agentSenderDrainedMessage && entry.Message != agentSenderFailedMessage {
			continue
		}
		if entry.HighestSent == nil || entry.RemoteResolvedThrough == nil {
			return nil, fmt.Errorf("%w: %s", errSenderRunMissingPrefix, line)
		}
		runs = append(runs, agentSenderRun{
			Failed:                entry.Message == agentSenderFailedMessage,
			HighestSent:           *entry.HighestSent,
			RemoteResolvedThrough: *entry.RemoteResolvedThrough,
			Err:                   entry.Error,
		})
	}
	return runs, nil
}

func (h *harness) agentSenderRuns(t *testing.T, offset int64) []agentSenderRun {
	t.Helper()
	runs, err := h.agent.senderRuns(offset)
	if err != nil {
		t.Fatalf("read agent sender runs: %v", err)
	}
	return runs
}

// waitAgentSenderRuns polls the agent's log until done accepts the runs
// logged after offset, and fails t with what was seen if it never does.
func (h *harness) waitAgentSenderRuns(
	t *testing.T, offset int64, timeout time.Duration, what string, done func([]agentSenderRun) bool,
) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		runs := h.agentSenderRuns(t, offset)
		if done(runs) {
			return
		}
		if !time.Now().Before(deadline) {
			t.Fatalf("agent never logged %s within %s (runs after offset: %+v); see %s in this test's undeclared outputs",
				what, timeout, runs, h.preservedLogName(h.agent.stdoutPath))
		}
		time.Sleep(pollInterval)
	}
}
