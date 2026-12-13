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
	"errors"
	"fmt"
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

var errTestSupersededGrantRetried = errors.New("record built under the superseded grant was retried")

func refTestOrigin() agentaddon.RecordRelayOrigin {
	return agentaddon.RecordRelayOrigin{AddonID: "ref-addon", Version: "1.4.0", Instance: "ref-addon"}
}

// refusingAppender is the edge spool with injected refusals.
type refusingAppender struct {
	*RecordSpool
	prepare func(raw []byte) error
	sealed  func()
	append  func() error
}

func (a *refusingAppender) PrepareRecord(raw []byte) (*spool.AttributedAppend, error) {
	if a.prepare != nil {
		if err := a.prepare(raw); err != nil {
			return nil, err
		}
	}
	prepared, err := a.RecordSpool.PrepareRecord(raw)
	if err == nil && a.sealed != nil {
		a.sealed()
	}
	return prepared, err
}

func (a *refusingAppender) AppendPrepared(flow string, prepared *spool.AttributedAppend) (spool.Receipt, error) {
	if a.append != nil {
		if err := a.append(); err != nil {
			return spool.Receipt{}, err
		}
	}
	return a.RecordSpool.AppendPrepared(flow, prepared)
}

func addonRecordGrant(t *testing.T, sp *RecordSpool, maxWriteBytes uint64) *edgev1.EdgeSignedCapabilityV1 {
	t.Helper()
	now := time.Now()
	capability := addonRelayCapability(t, edgerecord.AddonRecordContractID,
		"serviceradar.agent.addon_record", now.Add(-time.Hour), now.Add(24*time.Hour), 1, maxWriteBytes)
	installTestCapability(t, sp, capability)
	return capability
}

// A record the spool permanently refuses at admission is held, not skipped:
// the add-on hears no ack for it, and the relay ends the stream so the record
// is re-delivered and rebuilt rather than deleted from the add-on's spool.
func TestAddonRecordRelayNeverAcksARecordTheSpoolRefused(t *testing.T) {
	sp := openTestEdgeSpool(t)
	capability := addonRecordGrant(t, sp, uint64(edgerecord.MaxRecordBytes))
	app := &refusingAppender{RecordSpool: sp, append: func() error { return spool.ErrScopeUnauthorized }}

	pump := &edgeRelayPump{
		addonID:             "ref-addon",
		retryBackoffInitial: time.Millisecond,
		retryBackoffMax:     time.Millisecond,
		edgeTarget: func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
			return app, capability
		},
	}

	frames := make(chan *addonpb.AddonRecordFrame, 1)
	acks := make(chan uint64, 1)
	frames <- &addonpb.AddonRecordFrame{Seq: 5, Payload: []byte("record")}
	done := make(chan struct{})
	go func() {
		defer close(done)
		runEdgeRelay(t.Context(), pump, frames, acks, recordRelayStream(refTestOrigin(), nil))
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

// The spool refuses a record before sealing it for reasons a new grant fixes
// (a stale epoch, a replaced trust snapshot, a removed key, a missing fence).
// When the grant the record was built under has been replaced, the relay
// reconnects without acking it and the add-on's re-delivery is rebuilt under
// the grant now held; while that grant is still the one held, the same record
// is retried on the open stream.
func TestAddonRecordRelayRebuildsARecordRefusedUnderASupersededGrant(t *testing.T) {
	refusals := map[string]error{
		"stale epoch":    edgerecord.ErrFenceStale,
		"trust replaced": edgerecord.ErrTrustMissing,
		"key removed":    edgerecord.ErrCapabilityKeyUnresolved,
		"fence missing":  edgerecord.ErrFenceNotReady,
	}
	for name, refusal := range refusals {
		for _, superseded := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s/superseded=%t", name, superseded), func(t *testing.T) {
				t.Parallel()
				sp := openTestEdgeSpool(t)
				first, second := addonRecordGrant(t, sp, uint64(edgerecord.MaxRecordBytes)-1), addonRecordGrant(t, sp, uint64(edgerecord.MaxRecordBytes))

				var refused atomic.Bool
				app := &refusingAppender{RecordSpool: sp, prepare: func(raw []byte) error {
					record, err := edgerecord.DecodeRecord(raw)
					if err != nil {
						return err
					}
					if gproto.Equal(record.GetProductionCapability(), first) && refused.CompareAndSwap(false, true) {
						return refusal
					}
					if gproto.Equal(record.GetProductionCapability(), first) && superseded {
						return errTestSupersededGrantRetried
					}
					return nil
				}}

				deps := newEdgeRelayDeps()
				deps.bindEdge(func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
					if superseded && refused.Load() {
						return app, second
					}
					return app, first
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
					server.runAddonRecordRelay(ctx, refTestOrigin(), client)
				}()

				select {
				case watermark := <-client.acked:
					require.Equal(t, uint64(9), watermark)
				case <-time.After(10 * time.Second):
					t.Fatal("the refused record was never delivered and acked")
				}
				records, _ := spooledEdgeRecordsWithBody(t, sp, edgerecord.ValidateAddonRecordRecord, func() *edgev1.AddonRecordV1 {
					return &edgev1.AddonRecordV1{}
				})
				cancel()
				<-done

				want, opens := first, int32(1)
				if superseded {
					want, opens = second, 2
				}
				require.Len(t, records, 1)
				require.True(t, gproto.Equal(want, records[0].GetProductionCapability()))
				require.Equal(t, opens, client.opens.Load())
			})
		}
	}
}

// streamingRecordRelayClient plays an add-on whose stream keeps offering
// records on an unbuffered channel, the way the SDK's receiver does, and
// reports each stream attempt whose receiver has exited.
type streamingRecordRelayClient struct {
	opens  atomic.Int32
	exited chan int32
}

func (c *streamingRecordRelayClient) RelayRecords(ctx context.Context) (<-chan *addonpb.AddonRecordFrame, chan<- uint64, error) {
	attempt := c.opens.Add(1)
	frames := make(chan *addonpb.AddonRecordFrame)
	acks := make(chan uint64)
	go func() {
		defer func() { c.exited <- attempt }()
		for seq := uint64(1); ; seq++ {
			select {
			case frames <- &addonpb.AddonRecordFrame{Seq: seq, Payload: []byte("record")}:
			case <-ctx.Done():
				return
			}
		}
	}()
	go func() {
		for range acks {
		}
	}()
	return frames, acks, nil
}

// A stream the relay abandons (here because the spool refuses its records) is
// closed before the next one opens: its receiver stops instead of staying
// blocked on a channel nobody reads until the add-on stops.
func TestAddonRecordRelayClosesAnAbandonedStream(t *testing.T) {
	sp := openTestEdgeSpool(t)
	capability := addonRecordGrant(t, sp, uint64(edgerecord.MaxRecordBytes))
	app := &refusingAppender{RecordSpool: sp, append: func() error { return spool.ErrScopeUnauthorized }}

	deps := newEdgeRelayDeps()
	deps.bindEdge(func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) { return app, capability }, nil, nil)
	server := &Server{addonRecordRelay: deps, logger: logger.NewTestLogger()}
	client := &streamingRecordRelayClient{exited: make(chan int32, 64)}

	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		defer close(done)
		server.runAddonRecordRelay(ctx, refTestOrigin(), client)
	}()
	defer func() {
		cancel()
		<-done
	}()

	select {
	case attempt := <-client.exited:
		require.Equal(t, int32(1), attempt)
	case <-time.After(5 * time.Second):
		t.Fatal("the abandoned stream's receiver is still running")
	}
	require.NoError(t, ctx.Err())
}

// A sealed record whose append is paused keeps its bytes for the retry, but the
// grant is withdrawn while the relay backs off: the retry must not admit those
// bytes, and the add-on hears no ack, so it re-delivers under the grant held.
func TestAddonRecordRelayNeverAdmitsASealedRecordWhoseGrantWasWithdrawnDuringBackoff(t *testing.T) {
	sp := openTestEdgeSpool(t)
	capability := addonRecordGrant(t, sp, uint64(edgerecord.MaxRecordBytes))

	var withdrawn atomic.Bool
	app := &refusingAppender{RecordSpool: sp, append: func() error {
		if withdrawn.CompareAndSwap(false, true) {
			return spool.ErrAdmissionPaused
		}
		return nil
	}}
	pump := &edgeRelayPump{
		addonID:             "ref-addon",
		flushInterval:       time.Hour,
		retryBackoffInitial: time.Millisecond,
		retryBackoffMax:     time.Millisecond,
		edgeTarget: func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
			if withdrawn.Load() {
				return app, nil
			}
			return app, capability
		},
	}

	frames := make(chan *addonpb.AddonRecordFrame, 1)
	acks := make(chan uint64, 1)
	frames <- &addonpb.AddonRecordFrame{Seq: 3, Payload: []byte("record")}
	close(frames)
	done := make(chan struct{})
	go func() {
		defer close(done)
		runEdgeRelay(t.Context(), pump, frames, acks, recordRelayStream(refTestOrigin(), nil))
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("the relay kept retrying a record whose grant was withdrawn")
	}

	require.True(t, withdrawn.Load())
	require.Empty(t, acks)
	stored, err := sp.Unresolved()
	require.NoError(t, err)
	require.Empty(t, stored)
}

// trustFencedAt returns the trust snapshot the agent installs when core raises
// the authority fence for capability's assignment to epoch, leaving the grant
// itself unchanged.
func trustFencedAt(t *testing.T, capability *edgev1.EdgeSignedCapabilityV1, epoch uint64) *edgerecord.TrustSnapshot {
	t.Helper()
	fenced := gproto.CloneOf(capability)
	fenced.GetProduction().AuthorityEpoch = epoch
	raw, err := gproto.Marshal(fenced)
	require.NoError(t, err)
	claims := fenced.GetProduction()
	loop := &PushLoop{}
	installTestEdgeGrants(t, loop, string(claims.GetOriginPrincipalId()), []*proto.EdgeOutputGrant{
		{ContractId: claims.GetContractId(), ContractVersion: claims.GetContractVersion(), ProductionCapability: raw},
	}, time.Now())
	return loop.EdgeRecordTrustSnapshot()
}

// A record sealed under one trust snapshot is appended only while that
// snapshot is still the one held. Here core raises the authority fence while
// the grant bytes stay the same, either while the record is being sealed or
// while a paused append backs off: the record sealed under the old epoch is
// neither spooled nor acked, and the relay ends the stream so the add-on
// re-delivers it.
func TestAddonRecordRelayNeverAdmitsARecordSealedBelowANewFence(t *testing.T) {
	for _, moment := range []string{"while sealing", "during backoff"} {
		t.Run(moment, func(t *testing.T) {
			sp := openTestEdgeSpool(t)
			capability := addonRecordGrant(t, sp, uint64(edgerecord.MaxRecordBytes))
			var trust atomic.Pointer[edgerecord.TrustSnapshot]
			trust.Store(trustFencedAt(t, capability, capability.GetProduction().GetAuthorityEpoch()))
			sp.SetTrustProvider(trust.Load)
			raised := trustFencedAt(t, capability, capability.GetProduction().GetAuthorityEpoch()+1)

			var fenced atomic.Bool
			raise := func() bool {
				if fenced.CompareAndSwap(false, true) {
					trust.Store(raised)
					return true
				}
				return false
			}
			app := &refusingAppender{RecordSpool: sp}
			if moment == "while sealing" {
				app.sealed = func() { raise() }
			} else {
				app.append = func() error {
					if raise() {
						return spool.ErrAdmissionPaused
					}
					return nil
				}
			}
			pump := &edgeRelayPump{
				addonID:             "ref-addon",
				flushInterval:       time.Hour,
				retryBackoffInitial: time.Millisecond,
				retryBackoffMax:     time.Millisecond,
				edgeTarget: func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
					return app, capability
				},
			}

			frames := make(chan *addonpb.AddonRecordFrame, 1)
			acks := make(chan uint64, 1)
			frames <- &addonpb.AddonRecordFrame{Seq: 6, Payload: []byte("record")}
			close(frames)
			done := make(chan struct{})
			go func() {
				defer close(done)
				runEdgeRelay(t.Context(), pump, frames, acks, recordRelayStream(refTestOrigin(), nil))
			}()
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				t.Fatal("the relay kept the stream open for a record sealed below the fence")
			}

			require.True(t, fenced.Load())
			require.Empty(t, acks)
			stored, err := sp.Unresolved()
			require.NoError(t, err)
			require.Empty(t, stored)
		})
	}
}

// A record relay cancelled while it appends one record of a window, as when
// the manager stops it because the assignment withdrew record-relay:v1,
// appends nothing further and acks nothing: the rest of the window stays in
// the add-on's spool.
func TestAddonRecordRelayStopsAppendingOnceCancelled(t *testing.T) {
	sp := openTestEdgeSpool(t)
	capability := addonRecordGrant(t, sp, uint64(edgerecord.MaxRecordBytes))
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()

	var appends atomic.Int32
	app := &refusingAppender{RecordSpool: sp, append: func() error {
		if appends.Add(1) == 1 {
			cancel()
		}
		return nil
	}}
	pump := &edgeRelayPump{
		addonID:       "ref-addon",
		flushInterval: time.Hour,
		edgeTarget: func(time.Time) (edgeMetricsAppender, *edgev1.EdgeSignedCapabilityV1) {
			return app, capability
		},
	}

	frames := make(chan *addonpb.AddonRecordFrame, 2)
	acks := make(chan uint64, 1)
	frames <- &addonpb.AddonRecordFrame{Seq: 1, Payload: []byte("first")}
	frames <- &addonpb.AddonRecordFrame{Seq: 2, Payload: []byte("second")}
	close(frames)
	runEdgeRelay(ctx, pump, frames, acks, recordRelayStream(refTestOrigin(), nil))

	require.Equal(t, int32(1), appends.Load())
	require.Empty(t, acks)
	_, bodies := spooledEdgeRecordsWithBody(t, sp, edgerecord.ValidateAddonRecordRecord, func() *edgev1.AddonRecordV1 {
		return &edgev1.AddonRecordV1{}
	})
	require.Len(t, bodies, 1)
	require.Equal(t, uint64(1), bodies[0].GetSeq())
}
