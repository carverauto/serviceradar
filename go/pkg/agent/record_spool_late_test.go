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
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"google.golang.org/grpc"
	gproto "google.golang.org/protobuf/proto"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/edge/sender"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

// All fixtures here are invented: a synthetic agent id, scope and assignment, and
// an OTLP relay frame whose bytes mean nothing.

const lateTestIssuer, lateTestIssuerKey = "late-test-issuer", "late-test-key-1"

// uuidV7At builds an RFC 9562 UUIDv7 for an instant, the way an agent stamped the
// event id when it produced the record.
func uuidV7At(t *testing.T, at time.Time) []byte {
	t.Helper()
	id := make([]byte, 16)
	binary.BigEndian.PutUint64(id[:8], uint64(at.UnixMilli())<<16)
	id[6], id[7] = 0x70, 0x01
	id[8] = 0x80
	copy(id[9:], []byte{1, 2, 3, 4, 5, 6, 7})
	require.NoError(t, edgerecord.ValidateUUIDv7(id))
	return id
}

// daysOldRelayRecord is an OTLP relay record produced at producedAt under a standing
// grant that was valid then and has since expired, at authority epoch 1.
func daysOldRelayRecord(t *testing.T, producedAt time.Time) []byte {
	t.Helper()
	return daysOldRelayRecordFrom(t, producedAt, sysmonEdgeAgentID)
}

// daysOldRelayRecordFrom is daysOldRelayRecord produced by origin.
func daysOldRelayRecordFrom(t *testing.T, producedAt time.Time, origin string) []byte {
	t.Helper()
	return daysOldRelayRecordIn(t, producedAt, origin, testNetworkScopeID[:])
}

// daysOldRelayRecordIn is daysOldRelayRecordFrom in network scope scope.
func daysOldRelayRecordIn(t *testing.T, producedAt time.Time, origin string, scope []byte) []byte {
	t.Helper()
	return daysOldRelayRecordSized(t, producedAt, origin, scope, []byte{0x0a, 0x04, 's', 'p', 'a', 'n'})
}

// lateTestOtherScope returns a second invented network scope the test agent serves.
func lateTestOtherScope() []byte {
	return []byte{0x5c, 0x0f, 0xe0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x86, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11}
}

// daysOldRelayRecordSized is daysOldRelayRecordIn carrying payload as its relayed span.
func daysOldRelayRecordSized(t *testing.T, producedAt time.Time, origin string, scope, payload []byte) []byte {
	t.Helper()
	digest := sha256.Sum256([]byte("synthetic-otlp-relay-contract"))
	capability := &edgev1.EdgeSignedCapabilityV1{
		CapabilityVersion: 1, IssuerId: []byte(lateTestIssuer), IssuerKeyId: []byte(lateTestIssuerKey), Algorithm: "ed25519",
		NotBeforeUnixNano: producedAt.Add(-24 * time.Hour).UnixNano(), ExpiresAtUnixNano: producedAt.Add(24 * time.Hour).UnixNano(),
		Claims: &edgev1.EdgeSignedCapabilityV1_Production{Production: &edgev1.EdgeProductionClaimsV1{
			ContractId: edgerecord.OtlpRelayContractID, ContractVersion: edgerecord.OtlpRelayContractVersion,
			ContractBundleSha256: digest[:], RegistryEpoch: 1, RegistrySnapshotSha256: digest[:], EffectiveGrantSha256: digest[:],
			NetworkScopeId: scope, ProducerAssignmentId: testAssignmentID[:], RunId: testAssignmentID[:],
			AuthorityEpoch: 1, ScopeId: testAssignmentID[:], ScopeSha256: digest[:],
			OriginKind: edgev1.EdgeOriginKind_EDGE_ORIGIN_KIND_AGENT, OriginPrincipalId: []byte(origin),
			ProducerInstanceId: []byte(origin),
			RouteProfile:       edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
			TrafficClass:       edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
			PackageId:          "serviceradar.agent.otlp_relay", PackageSha256: digest[:], CostModelVersion: 1,
			MaxProjectedRowCount: 1024, MaxProjectedWriteBytes: uint64(edgerecord.MaxRecordBytes),
		}},
	}
	edgerecord.SignCapability(capability, testIssuerPrivateKey())
	frame := &addonpb.OtlpRelayFrame{RelayId: 42, Batch: &addonpb.TelemetryBatch{
		Counters: &addonpb.TelemetryCounters{Received: 1, Emitted: 1},
		Records: []*addonpb.TelemetryRecord{{
			EventId:     "01950000-0000-7000-8000-000000000001",
			PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OTLP_TRACES,
			Payload:     payload,
		}},
	}}
	payload, err := gproto.MarshalOptions{Deterministic: true}.Marshal(frame)
	require.NoError(t, err)
	record, err := newEdgeRecord(capability, nil, payload, 1, uint64(len(payload)))
	require.NoError(t, err)
	record.EventId = uuidV7At(t, producedAt)
	record.SemanticEnvelopeSha256 = edgerecord.SemanticEnvelopeDigest(record)
	raw, err := edgerecord.CanonicalRecordBytes(record)
	require.NoError(t, err)
	return raw
}

// lateTrust is the agent's installed trust document: the issuer key with the given
// status, a fence that has since moved to epoch 2, and the agent's scope binding.
func lateTrust(t *testing.T, keyStatus string) *edgerecord.TrustSnapshot {
	t.Helper()
	return lateTrustAs(t, keyStatus, sysmonEdgeAgentID)
}

// lateTrustAs is lateTrust installed for authenticated agent agentID, bound to
// the same scopes as the test agent.
func lateTrustAs(t *testing.T, keyStatus, agentID string) *edgerecord.TrustSnapshot {
	t.Helper()
	raw, err := json.Marshal(map[string]any{
		"keys": []any{map[string]any{
			"issuer_id": []byte(lateTestIssuer), "issuer_key_id": []byte(lateTestIssuerKey),
			"public_key": []byte(testIssuerPrivateKey().Public().(ed25519.PublicKey)),
			"purposes":   []string{"production", "source", "delivery"}, "status": keyStatus,
		}},
		"fences": []any{map[string]any{"network_scope_id": testNetworkScopeID[:], "producer_assignment_id": testAssignmentID[:], "run_shard": 0, "authority_epoch": 2}},
		"scopes": []any{map[string]any{"agent_id": agentID, "network_scope_ids": [][]byte{testNetworkScopeID[:], lateTestOtherScope()}}},
	})
	require.NoError(t, err)
	snapshot, err := edgerecord.ParseTrustDocument(raw, []byte(agentID), 1)
	require.NoError(t, err)
	return snapshot
}

// writeFlatSpoolTail lays out what a pre-lane agent left behind when an upgrade
// stopped it right after it committed records: a flat spool holding them unresolved.
func writeFlatSpoolTail(t *testing.T, root string, records ...[]byte) {
	t.Helper()
	flat, err := spool.Open(root)
	require.NoError(t, err)
	for _, raw := range records {
		record, decodeErr := edgerecord.DecodeRecord(raw)
		require.NoError(t, decodeErr)
		_, err = flat.Append(record.GetEventId(), raw)
		require.NoError(t, err)
	}
	require.NoError(t, flat.Close())
}

// coreLateDecisions stands in for core's IssueEdgeLateAdmissionGrants: it signs the
// production-time decision core's authority history would reach for each record.
type coreLateDecisions struct{ publication edgev1.EdgeLatePublication }

func (c coreLateDecisions) RenewDeliveryGrants(_ context.Context, spoolID []byte, records []spool.Record) (map[uint64]*edgev1.EdgeSignedCapabilityV1, error) {
	reason := edgev1.EdgeLateDecisionReason_EDGE_LATE_DECISION_REASON_ADMITTED
	if c.publication == edgev1.EdgeLatePublication_EDGE_LATE_PUBLICATION_AUDIT {
		reason = edgev1.EdgeLateDecisionReason_EDGE_LATE_DECISION_REASON_FENCED_AT_PRODUCTION
	}
	now := time.Now()
	out := make(map[uint64]*edgev1.EdgeSignedCapabilityV1, len(records))
	for _, rec := range records {
		record, err := edgerecord.DecodeRecord(rec.Body)
		if err != nil {
			return nil, err
		}
		producedAt, err := edgerecord.ProducedAtUnixNano(record)
		if err != nil {
			return nil, err
		}
		sum := sha256.Sum256(rec.Body)
		grant := &edgev1.EdgeSignedCapabilityV1{
			CapabilityVersion: 1, IssuerId: []byte(lateTestIssuer), IssuerKeyId: []byte(lateTestIssuerKey), Algorithm: "ed25519",
			NotBeforeUnixNano: now.Add(-time.Minute).UnixNano(), ExpiresAtUnixNano: now.Add(15 * time.Minute).UnixNano(),
			Claims: &edgev1.EdgeSignedCapabilityV1_Delivery{Delivery: &edgev1.EdgeDeliveryClaimsV1{
				EventId: record.GetEventId(), RecordSha256: sum[:], SpoolId: spoolID, Sequence: rec.Sequence,
				Transition: &edgev1.EdgeDeliveryClaimsV1_LateAdmission{LateAdmission: &edgev1.EdgeDeliveryLateAdmissionV1{
					ProducedAtUnixNano: producedAt, AuthorityEpoch: record.GetProducerContext().GetAuthorityEpoch(),
					Publication: c.publication, Reason: reason,
				}},
			}},
		}
		edgerecord.SignCapability(grant, testIssuerPrivateKey())
		out[rec.Sequence] = grant
	}
	return out, nil
}

// lateGateway is a LATE-session gateway whose every decision is the Go oracle of
// the gateway late path (edgerecord.ValidateLateFrameSigned) over its trust snapshot.
type lateGateway struct {
	trust *edgerecord.TrustSnapshot

	mu        sync.Mutex
	open      *edgev1.EdgeRecordLaneOpen
	decisions []edgerecord.FrameDecision
	pending   []*edgev1.EdgeRecordDisposition
	out       chan *edgev1.EdgeRecordServerMessage
}

func (g *lateGateway) Stream(ctx context.Context, _ ...grpc.CallOption) (grpc.BidiStreamingClient[edgev1.EdgeRecordClientMessage, edgev1.EdgeRecordServerMessage], error) {
	g.out = make(chan *edgev1.EdgeRecordServerMessage, 4)
	return &lateGatewayStream{gateway: g, ctx: ctx}, nil
}

type lateGatewayStream struct {
	grpc.ClientStream
	gateway *lateGateway
	ctx     context.Context
}

func (s *lateGatewayStream) Context() context.Context { return s.ctx }

func (s *lateGatewayStream) Send(msg *edgev1.EdgeRecordClientMessage) error {
	g := s.gateway
	g.mu.Lock()
	defer g.mu.Unlock()
	if open := msg.GetLaneOpen(); open != nil {
		g.open = open
		g.out <- &edgev1.EdgeRecordServerMessage{Payload: &edgev1.EdgeRecordServerMessage_LaneOpenAck{LaneOpenAck: &edgev1.EdgeRecordLaneOpenAck{
			SpoolId: open.GetSpoolId(), SessionNonce: open.GetSessionNonce(),
			GrantedByteCredits: open.GetRequestedByteCredits(), GrantedFrameCredits: open.GetRequestedFrameCredits(),
			RouteProfile: open.GetRouteProfile(), TrafficClass: open.GetTrafficClass(),
		}}}
		return nil
	}
	frame := msg.GetDeliveryFrame()
	record, err := edgerecord.DecodeRecord(frame.GetRecordBytes())
	if err != nil {
		return err
	}
	policy, err := g.trust.LatePolicyFor(record, time.Now().UnixNano())
	if err != nil {
		return err
	}
	decision, err := edgerecord.ValidateLateFrameSigned(frame, []byte(sysmonEdgeAgentID), policy)
	kind := edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_REJECTED_RETRYABLE
	switch {
	case err != nil:
	case decision.Publication == edgerecord.FramePublicationPrimary:
		kind = edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE
	case decision.Publication == edgerecord.FramePublicationAudit:
		kind = edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUDIT_ONLY
	case decision.Publication == edgerecord.FramePublicationSecurityQuarantine:
		kind = edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_QUARANTINE
	}
	g.decisions = append(g.decisions, decision)
	g.pending = append(g.pending, &edgev1.EdgeRecordDisposition{Sequence: frame.GetSequence(), EventId: record.GetEventId(), Kind: kind})
	return nil
}

func (s *lateGatewayStream) CloseSend() error {
	g := s.gateway
	g.mu.Lock()
	defer g.mu.Unlock()
	through := g.open.GetFirstUnresolvedSequence() - 1
	for _, d := range g.pending {
		if d.GetKind() == edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_REJECTED_RETRYABLE {
			break
		}
		through = d.GetSequence()
	}
	g.out <- &edgev1.EdgeRecordServerMessage{Payload: &edgev1.EdgeRecordServerMessage_Ack{Ack: &edgev1.EdgeDeliveryAckV1{
		SpoolId: g.open.GetSpoolId(), ResolvedThroughSequence: through, Dispositions: g.pending, SessionNonce: g.open.GetSessionNonce(),
	}}}
	return nil
}

func (s *lateGatewayStream) Recv() (*edgev1.EdgeRecordServerMessage, error) {
	select {
	case msg := <-s.gateway.out:
		return msg, nil
	case <-s.ctx.Done():
		return nil, s.ctx.Err()
	}
}

// handOffAndDeliver opens the agent's spool over a flat tail, hands it off, and
// delivers the late generation on a LATE session.
func handOffAndDeliver(t *testing.T, root string, trust *edgerecord.TrustSnapshot, core coreLateDecisions) (*RecordSpool, *lateGateway, LegacyHandoff) {
	t.Helper()
	sp, err := openTestRecordSpool(t, root)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })

	report, err := sp.HandOffLegacy()
	require.NoError(t, err)
	sources := sp.LateSources()
	require.Len(t, sources, 1)

	gateway := &lateGateway{trust: trust}
	source := sources[0]
	run, err := sender.New(source.Source, gateway, sender.Config{
		SpoolID: source.Identity.SpoolID, RouteProfile: source.Identity.Lane.RouteProfile, TrafficClass: source.Identity.Lane.TrafficClass,
		RequestedByteCredits: 1 << 20, RequestedFrameCredits: 64, PersistAcknowledgements: true,
		LateAdmission: true, LateAdmissionProtocolVersion: edgerecord.LateAdmissionProtocolVersion,
		Grants: core,
	})
	require.NoError(t, err)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	_, err = run.RunOnce(ctx)
	require.NoError(t, err)
	return sp, gateway, report
}

// The 1.5.1 -> 1.5.2 upgrade left records in the pre-lane flat spool that lane
// admission refuses for good, because their production grant expired and their
// fence moved on. Under the production-time rule the new agent hands that tail to
// a late generation, the flat spool is retired, and the record is delivered on a
// LATE session where core's history decides it PRIMARY.
func TestDaysOldFlatSpoolRecordIsRedeliveredThroughTheLateLane(t *testing.T) {
	root := t.TempDir()
	raw := daysOldRelayRecord(t, time.Now().Add(-6*24*time.Hour))
	writeFlatSpoolTail(t, root, raw)
	trust := lateTrust(t, "valid")

	// The dead end this change removes: live admission refuses the record.
	probe, err := openTestRecordSpool(t, t.TempDir())
	require.NoError(t, err)
	probe.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })
	_, err = probe.PrepareRecord(raw)
	require.ErrorIs(t, err, edgerecord.ErrAuthorityExpired)
	require.NoError(t, probe.Close())

	sp, gateway, report := handOffAndDeliver(t, root, trust, coreLateDecisions{publication: edgev1.EdgeLatePublication_EDGE_LATE_PUBLICATION_PRIMARY})

	require.Equal(t, 1, report.HandedOff)
	require.Zero(t, report.Rejected)
	require.Zero(t, sp.RetainedLegacyBytes(), "the flat spool is retired once its tail is handed off")
	_, statErr := os.Lstat(filepath.Join(root, "lane.seg"))
	require.ErrorIs(t, statErr, os.ErrNotExist)

	require.Len(t, gateway.decisions, 1)
	require.Equal(t, edgerecord.FramePublicationPrimary, gateway.decisions[0].Publication)
	require.Equal(t, edgerecord.FrameDeliveryModeLateAdmission, gateway.decisions[0].DeliveryMode)
	require.True(t, gateway.open.GetLateAdmission())
	require.Zero(t, sp.LatePending(), "the late record is resolved by the gateway's acknowledgement")
}

// A record signed by a compromise-revoked key still leaves the edge -- nothing is
// stranded -- but only to security quarantine, even though core would grant PRIMARY
// for its interval: a revoked key can never backfill.
func TestRevokedKeyFlatSpoolRecordIsQuarantinedNeverProjected(t *testing.T) {
	root := t.TempDir()
	raw := daysOldRelayRecord(t, time.Now().Add(-6*24*time.Hour))
	writeFlatSpoolTail(t, root, raw)
	trust := lateTrust(t, "historically_revoked")

	sp, gateway, report := handOffAndDeliver(t, root, trust, coreLateDecisions{publication: edgev1.EdgeLatePublication_EDGE_LATE_PUBLICATION_PRIMARY})

	require.Equal(t, 1, report.HandedOff)
	require.Len(t, gateway.decisions, 1)
	require.Equal(t, edgerecord.FramePublicationSecurityQuarantine, gateway.decisions[0].Publication)
	require.NotEqual(t, edgerecord.FramePublicationPrimary, gateway.decisions[0].Publication)
	require.Zero(t, sp.LatePending())
}

// A missing trust snapshot is the one condition that pauses the handoff: nothing is
// appended, resolved or retired, and the next pass picks the tail up in order.
func TestLegacyHandoffWaitsForTrustWithoutTouchingTheTail(t *testing.T) {
	root := t.TempDir()
	raw := daysOldRelayRecord(t, time.Now().Add(-6*24*time.Hour))
	writeFlatSpoolTail(t, root, raw)
	before, err := os.ReadFile(filepath.Join(root, "lane.seg"))
	require.NoError(t, err)

	sp, err := openTestRecordSpool(t, root)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return nil })

	report, err := sp.HandOffLegacy()
	require.ErrorIs(t, err, edgerecord.ErrTrustMissing)
	require.Equal(t, uint64(1), report.Pending)
	require.Empty(t, sp.LateSources())
	after, err := os.ReadFile(filepath.Join(root, "lane.seg"))
	require.NoError(t, err)
	require.Equal(t, before, after)

	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return lateTrust(t, "valid") })
	report, err = sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, 1, report.HandedOff)
}

// The producer admission gate pauses new live records while the bulk backlog
// sits above its low water. Handing off the flat tail is that backlog draining,
// so a paused gate must not hold it: the tail moves to late storage, the flat
// spool is retired, and its retained charge is released.
func TestLegacyHandoffDrainsWhileTheAdmissionGateIsPaused(t *testing.T) {
	root := t.TempDir()
	raws := [][]byte{
		daysOldRelayRecord(t, time.Now().Add(-6*24*time.Hour)),
		daysOldRelayRecord(t, time.Now().Add(-5*24*time.Hour)),
	}
	writeFlatSpoolTail(t, root, raws...)

	allocator, err := spool.NewAllocator(spool.AllocatorConfig{Capacity: 1 << 30, MinFree: 1 << 20, MaxConcurrentRecoveries: 1, Recovery: spool.DefaultRecoveryFootprint()})
	require.NoError(t, err)
	paused := func(string, uint64) bool { return false }
	sp, err := OpenRecordSpool(root, allocator, spool.WithAdmissionGate(paused))
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	trust := lateTrust(t, "valid")
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })
	require.NotZero(t, sp.RetainedLegacyBytes())

	report, err := sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, len(raws), report.HandedOff)
	require.Zero(t, report.Pending)
	require.Equal(t, uint64(len(raws)), sp.LatePending())
	require.Zero(t, sp.RetainedLegacyBytes())
	_, statErr := os.Lstat(filepath.Join(root, "lane.seg"))
	require.ErrorIs(t, statErr, os.ErrNotExist)
}

// leaveOrdinaryRoom applies a spool budget, through the runtime path core's
// edge_spool_max_bytes takes, that leaves exactly free ordinary bytes.
func leaveOrdinaryRoom(t *testing.T, allocator *spool.Allocator, free uint64) {
	t.Helper()
	usage := allocator.Usage()
	require.NoError(t, allocator.SetCapacity(usage.Floor+usage.OrdinaryUsed+free))
	usage = allocator.Usage()
	require.Equal(t, free, usage.OrdinaryCeiling-usage.OrdinaryUsed)
}

// handoffNeed is the bound a handoff pass reserves for raws, none of them already
// in late storage: each append plus one new generation, since any append may
// rotate.
func handoffNeed(raws [][]byte) uint64 {
	var needed uint64
	for _, raw := range raws {
		needed += spool.AttributedAppendCharge(len(raw)) + spool.GenerationMetadataCharge
	}
	return needed
}

func lateTail(t *testing.T, n int) ([][]byte, uint64) {
	t.Helper()
	raws := make([][]byte, 0, n)
	needed := uint64(spool.GenerationMetadataCharge)
	for i := range n {
		raw := daysOldRelayRecord(t, time.Now().Add(-time.Duration(6*24-i)*time.Hour))
		raws = append(raws, raw)
		needed += spool.AttributedAppendCharge(len(raw))
	}
	return raws, needed
}

// A flat tail is reclaimed only after every record is resolved, so a pass must
// hold two copies at once. When the budget cannot, the pass copies nothing and
// says how much room it needs; once core raises the budget the next pass hands
// the whole tail off.
func TestLegacyHandoffWaitsForCapacityWithoutAPartialCopy(t *testing.T) {
	root := t.TempDir()
	raws, _ := lateTail(t, 3)
	needed := handoffNeed(raws)
	var bodies uint64
	for _, raw := range raws {
		bodies += uint64(len(raw))
	}
	require.Greater(t, needed, bodies, "a copy charges more than its bodies")
	writeFlatSpoolTail(t, root, raws...)
	segment := filepath.Join(root, "lane.seg")
	before, err := os.ReadFile(segment)
	require.NoError(t, err)

	allocator, err := spool.NewAllocator(spool.AllocatorConfig{Capacity: 1 << 30, MinFree: 1 << 20, MaxConcurrentRecoveries: 1, Recovery: spool.DefaultRecoveryFootprint()})
	require.NoError(t, err)
	sp, err := OpenRecordSpool(root, allocator)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	trust := lateTrust(t, "valid")
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })
	leaveOrdinaryRoom(t, allocator, needed-1)

	report, err := sp.HandOffLegacy()
	require.ErrorIs(t, err, ErrLegacyHandoffInsufficientCapacity)
	require.Equal(t, "insufficient_capacity", report.Reason)
	require.Equal(t, needed, report.CapacityNeeded)
	require.Equal(t, uint64(len(raws)), report.Pending)
	require.Zero(t, report.HandedOff)
	require.Empty(t, sp.LateSources(), "no partial copy")
	after, err := os.ReadFile(segment)
	require.NoError(t, err)
	require.Equal(t, before, after)
	status, ok := sp.LegacyHandoffStatus()
	require.True(t, ok)
	require.Equal(t, "insufficient_capacity", status.Reason)

	leaveOrdinaryRoom(t, allocator, needed)
	report, err = sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, len(raws), report.HandedOff)
	require.Equal(t, uint64(len(raws)), sp.LatePending())
	require.Zero(t, sp.RetainedLegacyBytes())
	_, statErr := os.Lstat(segment)
	require.ErrorIs(t, statErr, os.ErrNotExist)
}

// A pass that stopped part-way resumes in the room the rest of the tail still
// needs. Here a crash left three records in late storage, across the host's own
// lane and another principal's hold, before the flat spool resolved any of them:
// they need only their flat resolution, the hold's generation is not billed
// again, and only the last record is appended.
func TestLegacyHandoffResumesInTheRoomTheSuffixNeeds(t *testing.T) {
	root := t.TempDir()
	const otherPrincipal = "agent-superseded-0001"
	base := time.Now().Add(-6 * 24 * time.Hour)
	raws := [][]byte{
		daysOldRelayRecord(t, base),
		daysOldRelayRecord(t, base.Add(time.Hour)),
		daysOldRelayRecordFrom(t, base.Add(2*time.Hour), otherPrincipal),
		daysOldRelayRecordFrom(t, base.Add(3*time.Hour), otherPrincipal),
	}
	writeFlatSpoolTail(t, root, raws...)

	allocator, err := spool.NewAllocator(spool.AllocatorConfig{Capacity: 1 << 30, MinFree: 1 << 20, MaxConcurrentRecoveries: 1, Recovery: spool.DefaultRecoveryFootprint()})
	require.NoError(t, err)
	sp, err := OpenRecordSpool(root, allocator)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	trust := lateTrust(t, "valid")
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })

	for _, raw := range raws[:3] {
		_, err = sp.AdmitLate(raw)
		require.NoError(t, err)
	}
	held := sp.LatePending()
	require.Equal(t, uint64(3), held)

	leaveOrdinaryRoom(t, allocator, handoffNeed(raws[3:]))
	report, err := sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, len(raws), report.HandedOff)
	require.Equal(t, uint64(len(raws)), sp.LatePending(), "one late copy of each record")
	require.Zero(t, sp.RetainedLegacyBytes())
	_, statErr := os.Lstat(filepath.Join(root, "lane.seg"))
	require.ErrorIs(t, statErr, os.ErrNotExist)
}

// Two records of one lane under different network scopes cannot share a frozen
// generation: the second opens a successor. The bound bills both generations, so a
// budget one generation short copies nothing and reports the whole need, and
// raising the budget to the reported need hands the tail off.
func TestLegacyHandoffBillsASuccessorGenerationForAnotherScope(t *testing.T) {
	root := t.TempDir()
	base := time.Now().Add(-6 * 24 * time.Hour)
	raws := [][]byte{
		daysOldRelayRecordIn(t, base, sysmonEdgeAgentID, testNetworkScopeID[:]),
		daysOldRelayRecordIn(t, base.Add(time.Hour), sysmonEdgeAgentID, lateTestOtherScope()),
	}
	writeFlatSpoolTail(t, root, raws...)

	allocator, err := spool.NewAllocator(spool.AllocatorConfig{Capacity: 1 << 30, MinFree: 1 << 20, MaxConcurrentRecoveries: 1, Recovery: spool.DefaultRecoveryFootprint()})
	require.NoError(t, err)
	sp, err := OpenRecordSpool(root, allocator)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	trust := lateTrust(t, "valid")
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })

	appends := spool.AttributedAppendCharge(len(raws[0])) + spool.AttributedAppendCharge(len(raws[1]))
	leaveOrdinaryRoom(t, allocator, spool.GenerationMetadataCharge+appends)
	report, err := sp.HandOffLegacy()
	require.ErrorIs(t, err, ErrLegacyHandoffInsufficientCapacity)
	require.Equal(t, "insufficient_capacity", report.Reason)
	require.Equal(t, 2*spool.GenerationMetadataCharge+appends, report.CapacityNeeded)
	require.Equal(t, handoffNeed(raws), report.CapacityNeeded)
	require.Empty(t, sp.LateSources(), "no partial copy")

	leaveOrdinaryRoom(t, allocator, report.CapacityNeeded)
	report, err = sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, len(raws), report.HandedOff)
	require.Equal(t, uint64(len(raws)), sp.LatePending())
	_, statErr := os.Lstat(filepath.Join(root, "lane.seg"))
	require.ErrorIs(t, statErr, os.ErrNotExist)
}

// A crash after the late append leaves the record in the host's own late lane.
// If the agent re-enrolls before the retry, the same bytes would now go to a hold,
// but they are already in late storage: the retry finds that copy, records its
// generation as custody and appends nothing, so it needs no free room at all.
func TestLegacyHandoffAfterReenrollmentKeepsTheExistingCopy(t *testing.T) {
	root := t.TempDir()
	raw := daysOldRelayRecord(t, time.Now().Add(-6*24*time.Hour))
	writeFlatSpoolTail(t, root, raw)

	allocator, err := spool.NewAllocator(spool.AllocatorConfig{Capacity: 1 << 30, MinFree: 1 << 20, MaxConcurrentRecoveries: 1, Recovery: spool.DefaultRecoveryFootprint()})
	require.NoError(t, err)
	sp, err := OpenRecordSpool(root, allocator)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	before := lateTrust(t, "valid")
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return before })
	landed, err := sp.AdmitLate(raw)
	require.NoError(t, err)
	require.Equal(t, LateDestinationOwn, landed.Destination)

	after := lateTrustAs(t, "valid", "agent-reenrolled-02")
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return after })
	leaveOrdinaryRoom(t, allocator, 0)

	custody, err := sp.admitLate(raw, true)
	require.NoError(t, err)
	require.Equal(t, landed.Receipt.Generation.SpoolID, custody.Receipt.Generation.SpoolID)
	require.Equal(t, landed.Receipt.Sequence, custody.Receipt.Sequence)

	report, err := sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, 1, report.HandedOff)
	require.Equal(t, uint64(1), sp.LatePending(), "no second copy")
	_, statErr := os.Lstat(filepath.Join(root, "lane.seg"))
	require.ErrorIs(t, statErr, os.ErrNotExist)
}

// Large records fill a late generation's recovery destination segment (8 MiB in
// the default footprint) long before its key bound, so the small record after them
// opens a successor generation. Free room equal to the reported need is enough to
// hand the whole tail off.
func TestLegacyHandoffFillsADestinationSegmentWithinTheReportedNeed(t *testing.T) {
	root := t.TempDir()
	base := time.Now().Add(-6 * 24 * time.Hour)
	payload := make([]byte, 400<<10)
	for i := range payload {
		payload[i] = byte(i)
	}
	var raws [][]byte
	var segment uint64
	for i := 0; segment <= spool.DefaultRecoveryFootprint().DestinationSegment; i++ {
		raw := daysOldRelayRecordSized(t, base.Add(time.Duration(i)*time.Minute), sysmonEdgeAgentID, testNetworkScopeID[:], payload)
		raws = append(raws, raw)
		segment += uint64(len(raw))
	}
	raws = append(raws, daysOldRelayRecord(t, base.Add(time.Hour)))
	writeFlatSpoolTail(t, root, raws...)

	allocator, err := spool.NewAllocator(spool.AllocatorConfig{Capacity: 1 << 30, MinFree: 1 << 20, MaxConcurrentRecoveries: 1, Recovery: spool.DefaultRecoveryFootprint()})
	require.NoError(t, err)
	sp, err := OpenRecordSpool(root, allocator)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	trust := lateTrust(t, "valid")
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })

	leaveOrdinaryRoom(t, allocator, 0)
	report, err := sp.HandOffLegacy()
	require.ErrorIs(t, err, ErrLegacyHandoffInsufficientCapacity)
	require.Empty(t, sp.LateSources(), "no partial copy")

	leaveOrdinaryRoom(t, allocator, report.CapacityNeeded)
	report, err = sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, len(raws), report.HandedOff)
	require.Equal(t, uint64(len(raws)), sp.LatePending())
	require.Greater(t, len(sp.LateSources()), 1, "the tail spans more than one late generation")
	_, statErr := os.Lstat(filepath.Join(root, "lane.seg"))
	require.ErrorIs(t, statErr, os.ErrNotExist)
}

// The handoff and live relocation admit concurrently into the same late LaneSet,
// which holds one session at a time. Records of two network scopes admitted at
// once must each land under their own scope.
func TestConcurrentLateAdmissionsOfTwoScopesAllLand(t *testing.T) {
	sp, err := openTestRecordSpool(t, t.TempDir())
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	trust := lateTrust(t, "valid")
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })

	const perScope = 8
	base := time.Now().Add(-6 * 24 * time.Hour)
	scopes := [][]byte{testNetworkScopeID[:], lateTestOtherScope()}
	errs := make(chan error, len(scopes)*perScope)
	var wg sync.WaitGroup
	for s, scope := range scopes {
		raws := make([][]byte, perScope)
		for i := range raws {
			raws[i] = daysOldRelayRecordIn(t, base.Add(time.Duration(s*perScope+i)*time.Minute), sysmonEdgeAgentID, scope)
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			for _, raw := range raws {
				_, admitErr := sp.AdmitLate(raw)
				errs <- admitErr
			}
		}()
	}
	wg.Wait()
	close(errs)
	for admitErr := range errs {
		require.NoError(t, admitErr)
	}
	require.Equal(t, uint64(len(scopes)*perScope), sp.LatePending())
}

// A late session carries one network scope, as the gateway's pipeline lane requires
// (design Decision 2): late records of two scopes, even interleaved, land in late
// generations each frozen to one scope, and the sender opens one session per source.
func TestLateRecordsOfTwoScopesAreDeliveredOnSeparateSessions(t *testing.T) {
	sp, err := openTestRecordSpool(t, t.TempDir())
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	trust := lateTrust(t, "valid")
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })

	base := time.Now().Add(-6 * 24 * time.Hour)
	first, second := testNetworkScopeID[:], lateTestOtherScope()
	for i, scope := range [][]byte{first, second, first} {
		_, err = sp.AdmitLate(daysOldRelayRecordIn(t, base.Add(time.Duration(i)*time.Minute), sysmonEdgeAgentID, scope))
		require.NoError(t, err)
	}

	seen := map[string]bool{}
	for _, source := range sp.LateSources() {
		scope := source.Identity.Identity.NetworkScopeID
		require.True(t, bytes.Equal(scope, first) || bytes.Equal(scope, second), "a late source names one of the scopes")
		seen[string(scope)] = true
	}
	require.Len(t, seen, 2, "each scope drains on its own late session")
	require.Equal(t, uint64(3), sp.LatePending())
}

// A LATE_ADMISSION_REQUIRED acknowledgement relocates at most one credit window
// of records, each charged no more than spool.AttributedAppendCharge (plus the
// late generation they open), so a window relocates into exactly that much room
// and charges no more.
func TestRelocatingACreditWindowStaysWithinItsBound(t *testing.T) {
	raws, needed := lateTail(t, 4)
	allocator, err := spool.NewAllocator(spool.AllocatorConfig{Capacity: 1 << 30, MinFree: 1 << 20, MaxConcurrentRecoveries: 1, Recovery: spool.DefaultRecoveryFootprint()})
	require.NoError(t, err)
	sp, err := OpenRecordSpool(t.TempDir(), allocator)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	trust := lateTrust(t, "valid")
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })
	leaveOrdinaryRoom(t, allocator, needed)
	used := allocator.Usage().OrdinaryUsed

	for i, raw := range raws {
		record, decodeErr := edgerecord.DecodeRecord(raw)
		require.NoError(t, decodeErr)
		require.NoError(t, sp.RelocateLate(spool.Record{Sequence: uint64(i + 1), EventID: record.GetEventId(), Body: raw}))
	}
	require.Equal(t, uint64(len(raws)), sp.LatePending())
	require.LessOrEqual(t, allocator.Usage().OrdinaryUsed-used, needed)
}

// A crash after the late append and before the flat spool recorded the handoff
// leaves the record in both; the next pass recognizes it and keeps one copy.
func TestLegacyHandoffAfterACrashKeepsOneCopy(t *testing.T) {
	root := t.TempDir()
	raw := daysOldRelayRecord(t, time.Now().Add(-6*24*time.Hour))
	writeFlatSpoolTail(t, root, raw)
	trust := lateTrust(t, "valid")

	sp, err := openTestRecordSpool(t, root)
	require.NoError(t, err)
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })
	landed, err := sp.AdmitLate(raw) // the append that landed before the crash
	require.NoError(t, err)
	require.NotEmpty(t, landed.Receipt.Generation.SpoolID)
	require.NoError(t, sp.Close())

	sp, err = openTestRecordSpool(t, root)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return trust })

	// The recognized copy is the custody the flat spool records: its own
	// generation and slot, never an empty spool id.
	existing, err := sp.admitLate(raw, true)
	require.NoError(t, err)
	require.Equal(t, landed.Receipt.Generation.SpoolID, existing.Receipt.Generation.SpoolID)
	require.Equal(t, landed.Receipt.Sequence, existing.Receipt.Sequence)
	require.Equal(t, uint64(1), sp.LatePending())

	report, err := sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, 1, report.HandedOff)
	require.Equal(t, uint64(1), sp.LatePending())
}

// A legacy record whose origin principal is not the authenticated agent is routed
// to its per-principal hold (<root>/late/hold/<origin principal hex>/...), marked
// Hold=true and LateAdmissibleSecurity, while the host's own record lands under
// <root>/late/own/ and the flat spool still retires cleanly.
func TestForeignPrincipalRecordIsRoutedToItsHold(t *testing.T) {
	root := t.TempDir()
	const predecessor = "agent-predecessor-001"
	base := time.Now().Add(-6 * 24 * time.Hour)
	ownRaw := daysOldRelayRecord(t, base)
	foreignRaw := daysOldRelayRecordFrom(t, base.Add(time.Minute), predecessor)
	writeFlatSpoolTail(t, root, ownRaw, foreignRaw)

	sp, err := openTestRecordSpool(t, root)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return lateTrust(t, "valid") })

	report, err := sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, 2, report.HandedOff)
	require.Zero(t, report.Rejected)
	require.Zero(t, sp.RetainedLegacyBytes())

	holdDir := filepath.Join(root, spool.LateRootEntry, lateHoldEntry, hex.EncodeToString([]byte(predecessor)))
	holdEntries, err := os.ReadDir(holdDir)
	require.NoError(t, err)
	require.NotEmpty(t, holdEntries, "foreign-origin record must land in its per-principal hold directory")

	sources := sp.LateSources()
	require.Len(t, sources, 2)
	var sawOwn, sawHold bool
	for _, src := range sources {
		if src.Hold {
			require.Equal(t, []byte(predecessor), src.Identity.Identity.AgentID)
			sawHold = true
		} else {
			require.Equal(t, []byte(sysmonEdgeAgentID), src.Identity.Identity.AgentID)
			sawOwn = true
		}
	}
	require.True(t, sawOwn && sawHold, "expected one own source and one hold source")

	// Direct AdmitLate also classifies foreign origin as Hold + security quarantine only.
	receipt, err := sp.AdmitLate(daysOldRelayRecordFrom(t, base.Add(2*time.Minute), predecessor))
	require.NoError(t, err)
	require.Equal(t, LateDestinationHold, receipt.Destination)
	require.Equal(t, edgerecord.LateAdmissibleSecurity, receipt.Outcome)
}

// invalidKeyLegacyRecord returns a structurally valid record whose production
// capability signature does not verify against the installed issuer key.
func invalidKeyLegacyRecord(t *testing.T, producedAt time.Time) []byte {
	t.Helper()
	raw := daysOldRelayRecord(t, producedAt)
	record, err := edgerecord.DecodeRecord(raw)
	require.NoError(t, err)
	sig := record.GetProductionCapability().GetSignature()
	require.NotEmpty(t, sig)
	sig[0] ^= 0xff
	tampered, err := edgerecord.CanonicalRecordBytes(record)
	require.NoError(t, err)
	return tampered
}

// A legacy record with an INVALID signature/key cannot be admitted late: handoff
// writes it to rejection evidence with magic SRLR0001 and resolves the flat slot
// so the tail still retires without stranding records behind it.
func TestInvalidKeyLegacyRecordIsWrittenToRejectionEvidence(t *testing.T) {
	root := t.TempDir()
	bad := invalidKeyLegacyRecord(t, time.Now().Add(-6*24*time.Hour))
	good := daysOldRelayRecord(t, time.Now().Add(-5*24*time.Hour))
	writeFlatSpoolTail(t, root, bad, good)

	sp, err := openTestRecordSpool(t, root)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return lateTrust(t, "valid") })

	report, err := sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, 1, report.Rejected)
	require.Equal(t, 1, report.HandedOff)
	require.Zero(t, report.Pending)
	require.Zero(t, sp.RetainedLegacyBytes())
	require.Equal(t, uint64(1), sp.LatePending())

	rejectedDir := filepath.Join(root, spool.LateRootEntry, rejectionEvidenceDir)
	entries, err := os.ReadDir(rejectedDir)
	require.NoError(t, err)
	require.Len(t, entries, 1)
	evidence, err := os.ReadFile(filepath.Join(rejectedDir, entries[0].Name()))
	require.NoError(t, err)
	require.True(t, bytes.HasPrefix(evidence, []byte(rejectionEvidenceMagic)))
	reasonLen := binary.LittleEndian.Uint32(evidence[len(rejectionEvidenceMagic) : len(rejectionEvidenceMagic)+4])
	bodyStart := len(rejectionEvidenceMagic) + 4 + int(reasonLen)
	require.Equal(t, bad, evidence[bodyStart:len(evidence)-sha256.Size])
}

// A refused rejection-evidence write (here, because the evidence store is full)
// is retryable: the legacy record stays unresolved in the flat spool until room
// is freed, and nothing is evicted.
func TestRefusedEvidenceWriteLeavesLegacyRecordUnresolved(t *testing.T) {
	root := t.TempDir()
	bad := invalidKeyLegacyRecord(t, time.Now().Add(-6*24*time.Hour))
	writeFlatSpoolTail(t, root, bad)
	segment := filepath.Join(root, "lane.seg")
	before, err := os.ReadFile(segment)
	require.NoError(t, err)

	rejectedDir := filepath.Join(root, spool.LateRootEntry, rejectionEvidenceDir)
	require.NoError(t, os.MkdirAll(rejectedDir, 0o700))
	filler := filepath.Join(rejectedDir, "existing-evidence.pb")
	require.NoError(t, os.WriteFile(filler, make([]byte, rejectionEvidenceMaxBytes), 0o600))

	sp, err := openTestRecordSpool(t, root)
	require.NoError(t, err)
	t.Cleanup(func() { _ = sp.Close() })
	sp.SetTrustProvider(func() *edgerecord.TrustSnapshot { return lateTrust(t, "valid") })

	report, err := sp.HandOffLegacy()
	require.ErrorIs(t, err, ErrRejectionEvidenceFull)
	require.Equal(t, uint64(1), report.Pending)
	require.Zero(t, report.Rejected)
	require.Equal(t, ErrRejectionEvidenceFull.Error(), report.Reason)
	after, err := os.ReadFile(segment)
	require.NoError(t, err)
	require.Equal(t, before, after, "legacy record must stay unresolved when evidence write is refused")
	_, statErr := os.Stat(filler)
	require.NoError(t, statErr, "full evidence store must never evict existing entries")

	// Once room is available, the retry writes evidence and retires the flat spool.
	require.NoError(t, os.Remove(filler))
	report, err = sp.HandOffLegacy()
	require.NoError(t, err)
	require.Equal(t, 1, report.Rejected)
	require.Zero(t, report.Pending)
	require.Zero(t, sp.RetainedLegacyBytes())
	_, statErr = os.Lstat(segment)
	require.ErrorIs(t, statErr, os.ErrNotExist)
}
