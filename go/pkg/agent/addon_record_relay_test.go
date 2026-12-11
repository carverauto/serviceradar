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
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	gproto "google.golang.org/protobuf/proto"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

// fakeRecordRelayClient plays the add-on's side of one RelayRecords stream:
// it offers its frames, then reports every ack watermark the agent sends.
type fakeRecordRelayClient struct {
	frames []*addonpb.AddonRecordFrame
	acked  chan uint64
}

func (c *fakeRecordRelayClient) RelayRecords(ctx context.Context) (<-chan *addonpb.AddonRecordFrame, chan<- uint64, error) {
	frames := make(chan *addonpb.AddonRecordFrame, len(c.frames))
	for _, frame := range c.frames {
		frames <- frame
	}
	acks := make(chan uint64)
	go func() {
		for watermark := range acks {
			c.acked <- watermark
		}
	}()
	return frames, acks, nil
}

// A relayed record reaches the edge spool as one serviceradar.addon.record
// edge record: the payload byte for byte, the seq the add-on gave it, and the
// add-on identity the agent runs, not one the add-on chose. The add-on hears
// the ack only once the record is in the spool.
func TestAddonRecordRelaySpoolsRecordsUnderTheAgentsIdentityBeforeAcking(t *testing.T) {
	sp := openTestEdgeSpool(t)
	now := time.Now()
	capability := addonRelayCapability(t, edgerecord.AddonRecordContractID, edgerecord.AddonRecordContractVersion,
		"serviceradar.agent.addon_record", now.Add(-time.Hour), now.Add(24*time.Hour), 1, uint64(edgerecord.MaxRecordBytes))
	installTestCapability(t, sp, capability)

	deps := newEdgeRelayDeps()
	deps.bindEdge(func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) { return sp, capability }, nil, nil)
	server := &Server{addonRecordRelay: deps, logger: logger.NewTestLogger()}

	payloads := [][]byte{{0x00, 0xff, 0x0a, 0x00}, []byte(`{"opaque":"record"}`)}
	client := &fakeRecordRelayClient{
		frames: []*addonpb.AddonRecordFrame{{Seq: 7, Payload: payloads[0]}, {Seq: 8, Payload: payloads[1]}},
		acked:  make(chan uint64, 4),
	}
	origin := agentaddon.RecordRelayOrigin{
		AddonID: "ref-addon", Version: "1.4.0", Instance: "0190f3b2-7c1e-7a5d-9b3e-2f6a8c4d1e0f",
	}

	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		defer close(done)
		server.runAddonRecordRelay(ctx, origin, client)
	}()

	var watermark uint64
	for watermark < 8 {
		select {
		case watermark = <-client.acked:
		case <-time.After(5 * time.Second):
			t.Fatalf("no ack for seq 8; last watermark %d", watermark)
		}
	}
	records, bodies := spooledEdgeRecordsWithBody(t, sp, edgerecord.ValidateAddonRecordRecord, func() *edgev1.AddonRecordV1 {
		return &edgev1.AddonRecordV1{}
	})
	cancel()
	<-done

	require.Len(t, records, 2)
	for i, body := range bodies {
		require.Equal(t, edgerecord.AddonRecordContractID, records[i].GetOutputContract().GetContractId())
		require.Equal(t, origin.AddonID, body.GetAddonId())
		require.Equal(t, origin.Version, body.GetAddonVersion())
		require.Equal(t, origin.Instance, body.GetInstance())
		require.Equal(t, uint64(7+i), body.GetSeq())
		require.Equal(t, payloads[i], body.GetPayload())
	}
}

// A record the current grant cannot carry is held, never dropped: the add-on
// hears no ack for it, so it stays in the add-on's durable spool, and it is
// spooled and acked once a grant that can carry it is held.
func TestAddonRecordRelayHoldsARecordTheGrantCannotCarry(t *testing.T) {
	sp := openTestEdgeSpool(t)
	now := time.Now()
	grant := func(maxWriteBytes uint64) *edgev1.EdgeSignedCapabilityV1 {
		capability := addonRelayCapability(t, edgerecord.AddonRecordContractID, edgerecord.AddonRecordContractVersion,
			"serviceradar.agent.addon_record", now.Add(-time.Hour), now.Add(24*time.Hour), 1, maxWriteBytes)
		installTestCapability(t, sp, capability)
		return capability
	}
	undersized, sized := grant(64), grant(uint64(edgerecord.MaxRecordBytes))

	var grantSized atomic.Bool
	holds := make(chan struct{}, 64)
	pump := &edgeRelayPump{
		addonID:             "ref-addon",
		retryBackoffInitial: time.Millisecond,
		retryBackoffMax:     time.Millisecond,
		edgeTarget: func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
			if grantSized.Load() {
				return sp, sized
			}
			return sp, undersized
		},
		recordHold: func() {
			select {
			case holds <- struct{}{}:
			default:
			}
		},
	}
	origin := agentaddon.RecordRelayOrigin{AddonID: "ref-addon", Version: "1.4.0", Instance: "ref-addon"}

	frames := make(chan *addonpb.AddonRecordFrame, 1)
	acks := make(chan uint64, 1)
	frames <- &addonpb.AddonRecordFrame{Seq: 3, Payload: make([]byte, 1024)}
	done := make(chan struct{})
	go func() {
		defer close(done)
		runEdgeRelay(t.Context(), pump, frames, acks, recordRelayStream(origin, nil))
	}()

	for range 3 {
		select {
		case <-holds:
		case <-time.After(5 * time.Second):
			t.Fatal("the pump never held the record")
		}
	}
	select {
	case watermark := <-acks:
		t.Fatalf("acked seq %d that was never spooled", watermark)
	default:
	}
	stored, err := sp.Unresolved()
	require.NoError(t, err)
	require.Empty(t, stored)

	grantSized.Store(true)
	select {
	case watermark := <-acks:
		require.Equal(t, uint64(3), watermark)
	case <-time.After(5 * time.Second):
		t.Fatal("the held record was not delivered once a sized grant was held")
	}
	close(frames)
	<-done

	_, bodies := spooledEdgeRecordsWithBody(t, sp, edgerecord.ValidateAddonRecordRecord, func() *edgev1.AddonRecordV1 {
		return &edgev1.AddonRecordV1{}
	})
	require.Len(t, bodies, 1)
	require.Equal(t, uint64(3), bodies[0].GetSeq())
}

// An assigned sidecar's records carry the control-plane assignment ID core
// delivered as their instance; only an add-on core sent none for (a required
// add-on, or an older core) falls back to its add-on ID.
func TestSidecarSpecCarriesTheDeliveredAssignment(t *testing.T) {
	const assignmentID = "0190f3b2-7c1e-7a5d-9b3e-2f6a8c4d1e0f"
	cases := map[string]struct{ delivered, want string }{
		"assigned":   {delivered: assignmentID, want: assignmentID},
		"unassigned": {delivered: "", want: "ref-addon"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			pl := &PushLoop{logger: logger.NewTestLogger()}
			spec, ok, _ := pl.buildSidecarAddonSpec(t.Context(), &proto.AddonAssignmentConfig{
				AddonId:      "ref-addon",
				Version:      "1.4.0",
				BinaryPath:   "/opt/ref-addon/bin/ref-addon",
				Delivery:     "os_package",
				AssignmentId: tc.delivered,
			}, "os_package", time.Now())
			require.True(t, ok)
			require.Equal(t, tc.want, spec.AssignmentID)
		})
	}
}

// refusingAppender is the edge spool with injected refusals.
type refusingAppender struct {
	*RecordSpool
	prepare func(raw []byte) error
	append  func() error
}

func (a *refusingAppender) PrepareRecord(raw []byte) (*spool.AttributedAppend, error) {
	if a.prepare != nil {
		if err := a.prepare(raw); err != nil {
			return nil, err
		}
	}
	return a.RecordSpool.PrepareRecord(raw)
}

func (a *refusingAppender) AppendPrepared(flow string, prepared *spool.AttributedAppend) (spool.Receipt, error) {
	if a.append != nil {
		if err := a.append(); err != nil {
			return spool.Receipt{}, err
		}
	}
	return a.RecordSpool.AppendPrepared(flow, prepared)
}

// A record the spool permanently refuses at admission is held, not skipped:
// the add-on hears no ack for it, and the relay ends the stream so the record
// is re-delivered and rebuilt rather than deleted from the add-on's spool.
func TestAddonRecordRelayNeverAcksARecordTheSpoolRefused(t *testing.T) {
	sp := openTestEdgeSpool(t)
	now := time.Now()
	capability := addonRelayCapability(t, edgerecord.AddonRecordContractID, edgerecord.AddonRecordContractVersion,
		"serviceradar.agent.addon_record", now.Add(-time.Hour), now.Add(24*time.Hour), 1, uint64(edgerecord.MaxRecordBytes))
	installTestCapability(t, sp, capability)
	app := &refusingAppender{RecordSpool: sp, append: func() error { return spool.ErrScopeUnauthorized }}

	pump := &edgeRelayPump{
		addonID:             "ref-addon",
		retryBackoffInitial: time.Millisecond,
		retryBackoffMax:     time.Millisecond,
		edgeTarget: func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
			return app, capability
		},
	}
	origin := agentaddon.RecordRelayOrigin{AddonID: "ref-addon", Version: "1.4.0", Instance: "ref-addon"}

	frames := make(chan *addonpb.AddonRecordFrame, 1)
	acks := make(chan uint64, 1)
	frames <- &addonpb.AddonRecordFrame{Seq: 5, Payload: []byte("record")}
	done := make(chan struct{})
	go func() {
		defer close(done)
		runEdgeRelay(t.Context(), pump, frames, acks, recordRelayStream(origin, nil))
	}()

	select {
	case <-done:
	case watermark := <-acks:
		t.Fatalf("acked seq %d that the spool refused", watermark)
	case <-time.After(5 * time.Second):
		t.Fatal("the relay neither ended the stream nor acked")
	}
	require.Empty(t, acks)
}

// A record built under a grant that is superseded before the spool seals it
// is not retried under the stale authority forever: the relay reconnects
// without acking it, and the add-on's re-delivery is rebuilt under the grant
// now held.
func TestAddonRecordRelayRebuildsARecordWhoseGrantWasSuperseded(t *testing.T) {
	sp := openTestEdgeSpool(t)
	now := time.Now()
	grant := func(maxWriteBytes uint64) *edgev1.EdgeSignedCapabilityV1 {
		capability := addonRelayCapability(t, edgerecord.AddonRecordContractID, edgerecord.AddonRecordContractVersion,
			"serviceradar.agent.addon_record", now.Add(-time.Hour), now.Add(24*time.Hour), 1, maxWriteBytes)
		installTestCapability(t, sp, capability)
		return capability
	}
	superseded, current := grant(uint64(edgerecord.MaxRecordBytes)-1), grant(uint64(edgerecord.MaxRecordBytes))

	var replaced atomic.Bool
	app := &refusingAppender{RecordSpool: sp, prepare: func(raw []byte) error {
		record, err := edgerecord.DecodeRecord(raw)
		if err != nil {
			return err
		}
		if gproto.Equal(record.GetProductionCapability(), superseded) {
			replaced.Store(true)
			return edgerecord.ErrFenceStale
		}
		return nil
	}}

	deps := newEdgeRelayDeps()
	deps.bindEdge(func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
		if replaced.Load() {
			return app, current
		}
		return app, superseded
	}, nil, nil)
	server := &Server{addonRecordRelay: deps, logger: logger.NewTestLogger()}
	client := &fakeRecordRelayClient{
		frames: []*addonpb.AddonRecordFrame{{Seq: 9, Payload: []byte("record")}},
		acked:  make(chan uint64, 4),
	}

	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		defer close(done)
		server.runAddonRecordRelay(ctx, agentaddon.RecordRelayOrigin{AddonID: "ref-addon", Version: "1.4.0", Instance: "ref-addon"}, client)
	}()

	select {
	case watermark := <-client.acked:
		require.Equal(t, uint64(9), watermark)
	case <-time.After(10 * time.Second):
		t.Fatal("the record built under the superseded grant was never rebuilt and acked")
	}
	records, _ := spooledEdgeRecordsWithBody(t, sp, edgerecord.ValidateAddonRecordRecord, func() *edgev1.AddonRecordV1 {
		return &edgev1.AddonRecordV1{}
	})
	cancel()
	<-done

	require.True(t, replaced.Load())
	require.Len(t, records, 1)
	require.True(t, gproto.Equal(current, records[0].GetProductionCapability()))
}
