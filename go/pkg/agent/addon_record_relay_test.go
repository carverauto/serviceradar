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
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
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
	opens  atomic.Int32
}

func (c *fakeRecordRelayClient) RelayRecords(ctx context.Context) (<-chan *addonpb.AddonRecordFrame, chan<- uint64, error) {
	c.opens.Add(1)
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

// An assigned sidecar's record relay gets the control-plane assignment ID core
// delivered, also when a local override pins only its binary; with none (a
// required add-on, or an older core) it is empty and the relay falls back to
// the add-on ID. Artifact uploads keep the add-on ID as their scope either
// way, so their storage keys do not move.
func TestSidecarSpecCarriesTheDeliveredAssignment(t *testing.T) {
	const assignmentID = "0190f3b2-7c1e-7a5d-9b3e-2f6a8c4d1e0f"
	cases := map[string]string{"assigned": assignmentID, "unassigned": ""}
	for name, deliveredID := range cases {
		t.Run(name, func(t *testing.T) {
			delivered := &proto.AddonAssignmentConfig{
				AddonId:      "ref-addon",
				Version:      "1.4.0",
				BinaryPath:   "/opt/ref-addon/bin/ref-addon",
				Delivery:     "os_package",
				AssignmentId: deliveredID,
			}
			override := filepath.Join(t.TempDir(), addonLocalOverrideFile)
			require.NoError(t, os.WriteFile(override,
				[]byte(`{"addons":[{"addon_id":"ref-addon","binary_path":"/opt/ref-addon/dev/ref-addon"}]}`), 0o600))
			merged, err := applyLocalAddonOverrides([]*proto.AddonAssignmentConfig{delivered}, override)
			require.NoError(t, err)
			require.Len(t, merged, 1)

			for via, a := range map[string]*proto.AddonAssignmentConfig{"delivered": delivered, "overridden": merged[0]} {
				pl := &PushLoop{logger: logger.NewTestLogger()}
				spec, ok, _ := pl.buildSidecarAddonSpec(t.Context(), a, a.GetDelivery(), time.Now())
				require.True(t, ok, via)
				require.Equal(t, deliveredID, spec.RecordInstance, via)
				require.Equal(t, "ref-addon", spec.AssignmentID, via)
			}
		})
	}
}

// replayingRecordRelayClient plays an add-on that keeps every record it has
// not heard acked. Its first stream ends right after one valid record and
// the ack sent on it is lost; on the next stream it re-sends that record,
// reporting how many records the agent's spool held when it reconnected.
type replayingRecordRelayClient struct {
	spool           *RecordSpool
	frame           *addonpb.AddonRecordFrame
	opens           atomic.Int32
	spooledAtReopen chan int
	acked           chan uint64
}

func (c *replayingRecordRelayClient) RelayRecords(ctx context.Context) (<-chan *addonpb.AddonRecordFrame, chan<- uint64, error) {
	frames := make(chan *addonpb.AddonRecordFrame, 1)
	frames <- c.frame
	if c.opens.Add(1) == 1 {
		close(frames)
		return frames, make(chan uint64, 1), nil
	}
	stored, err := c.spool.Unresolved()
	if err != nil {
		return nil, nil, err
	}
	c.spooledAtReopen <- len(stored)
	acks := make(chan uint64)
	go func() {
		for watermark := range acks {
			c.acked <- watermark
		}
	}()
	return frames, acks, nil
}

// An add-on stream can end right after valid records, for example when the
// add-on refuses the frame after them. Those records are already in the spool
// when the relay reconnects, so a stream that always ends the same way still
// delivers them; an ack lost with the stream only makes the add-on re-send
// them, and the re-sent record is acked on the new stream.
func TestAddonRecordRelaySpoolsTheRecordsPulledBeforeTheStreamEnded(t *testing.T) {
	sp := openTestEdgeSpool(t)
	capability := addonRecordGrant(t, sp, uint64(edgerecord.MaxRecordBytes))

	deps := newEdgeRelayDeps()
	deps.bindEdge(func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) { return sp, capability }, nil, nil)
	server := &Server{addonRecordRelay: deps, logger: logger.NewTestLogger()}
	client := &replayingRecordRelayClient{
		spool:           sp,
		frame:           &addonpb.AddonRecordFrame{Seq: 4, Payload: []byte("record")},
		spooledAtReopen: make(chan int, 1),
		acked:           make(chan uint64, 4),
	}

	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		defer close(done)
		server.runAddonRecordRelay(ctx, refTestOrigin, client)
	}()
	defer func() {
		cancel()
		<-done
	}()

	select {
	case spooled := <-client.spooledAtReopen:
		require.Equal(t, 1, spooled, "the record pulled before the stream ended was not spooled before the relay reconnected")
	case <-time.After(10 * time.Second):
		t.Fatal("the relay never reconnected after the stream ended")
	}
	select {
	case watermark := <-client.acked:
		require.Equal(t, uint64(4), watermark)
	case <-time.After(10 * time.Second):
		t.Fatal("the re-sent record was never acked")
	}
	_, bodies := spooledEdgeRecordsWithBody(t, sp, edgerecord.ValidateAddonRecordRecord, func() *edgev1.AddonRecordV1 {
		return &edgev1.AddonRecordV1{}
	})
	require.NotEmpty(t, bodies)
	for _, body := range bodies {
		require.Equal(t, uint64(4), body.GetSeq())
		require.Equal(t, []byte("record"), body.GetPayload())
	}
}

// A record pulled under a grant the agent stops holding before the record is
// sealed is neither spooled nor acked, even though the spool would still
// accept the grant's signature: the relay ends the stream so the add-on
// re-delivers it under whatever grant is held then.
func TestAddonRecordRelayNeverSealsARecordWhoseGrantWasWithdrawn(t *testing.T) {
	sp := openTestEdgeSpool(t)
	now := time.Now()
	capability := addonRelayCapability(t, edgerecord.AddonRecordContractID, edgerecord.AddonRecordContractVersion,
		"serviceradar.agent.addon_record", now.Add(-time.Hour), now.Add(24*time.Hour), 1, uint64(edgerecord.MaxRecordBytes))
	installTestCapability(t, sp, capability)

	var lookups atomic.Int32
	pump := &edgeRelayPump{
		addonID:       "ref-addon",
		flushInterval: time.Hour,
		edgeTarget: func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
			if lookups.Add(1) == 1 {
				return sp, capability
			}
			return sp, nil
		},
	}
	origin := agentaddon.RecordRelayOrigin{AddonID: "ref-addon", Version: "1.4.0", Instance: "ref-addon"}

	frames := make(chan *addonpb.AddonRecordFrame, 1)
	acks := make(chan uint64, 1)
	frames <- &addonpb.AddonRecordFrame{Seq: 7, Payload: []byte("record")}
	close(frames)
	runEdgeRelay(t.Context(), pump, frames, acks, recordRelayStream(origin, nil))

	require.Empty(t, acks)
	stored, err := sp.Unresolved()
	require.NoError(t, err)
	require.Empty(t, stored)
}

// A grant withdrawn while the record is being sealed (after the relay looked
// the grant up, before the sealed record is admitted) still keeps the record
// out of the spool and unacked, though the spool's trust would accept the
// signature: the relay ends the stream so the add-on re-delivers it.
func TestAddonRecordRelayNeverAdmitsARecordWhoseGrantWasWithdrawnWhileSealing(t *testing.T) {
	sp := openTestEdgeSpool(t)
	now := time.Now()
	capability := addonRelayCapability(t, edgerecord.AddonRecordContractID, edgerecord.AddonRecordContractVersion,
		"serviceradar.agent.addon_record", now.Add(-time.Hour), now.Add(24*time.Hour), 1, uint64(edgerecord.MaxRecordBytes))
	installTestCapability(t, sp, capability)

	var withdrawn atomic.Bool
	app := &refusingAppender{RecordSpool: sp, prepare: func([]byte) error {
		withdrawn.Store(true)
		return nil
	}}
	pump := &edgeRelayPump{
		addonID:       "ref-addon",
		flushInterval: time.Hour,
		edgeTarget: func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
			if withdrawn.Load() {
				return app, nil
			}
			return app, capability
		},
	}
	origin := agentaddon.RecordRelayOrigin{AddonID: "ref-addon", Version: "1.4.0", Instance: "ref-addon"}

	frames := make(chan *addonpb.AddonRecordFrame, 1)
	acks := make(chan uint64, 1)
	frames <- &addonpb.AddonRecordFrame{Seq: 8, Payload: []byte("record")}
	close(frames)
	runEdgeRelay(t.Context(), pump, frames, acks, recordRelayStream(origin, nil))

	require.True(t, withdrawn.Load())
	require.Empty(t, acks)
	stored, err := sp.Unresolved()
	require.NoError(t, err)
	require.Empty(t, stored)
}
