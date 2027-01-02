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
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	gproto "google.golang.org/protobuf/proto"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/mapper"
	"github.com/carverauto/serviceradar/proto"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

func mapperSnapshotGrant(t *testing.T, contractID string, version uint32, bytesPerRow uint64) *proto.EdgeOutputGrant {
	t.Helper()
	_, key, err := ed25519.GenerateKey(nil)
	require.NoError(t, err)
	digest := sha256.Sum256([]byte("synthetic-" + contractID))
	now := time.Now()
	capability := &edgev1.EdgeSignedCapabilityV1{
		CapabilityVersion: 1,
		IssuerId:          []byte("test-issuer"),
		IssuerKeyId:       []byte("test-issuer-key-1"),
		Algorithm:         "ed25519",
		NotBeforeUnixNano: now.Add(-time.Hour).UnixNano(),
		ExpiresAtUnixNano: now.Add(8 * 24 * time.Hour).UnixNano(),
		Claims: &edgev1.EdgeSignedCapabilityV1_Production{Production: &edgev1.EdgeProductionClaimsV1{
			ContractId: contractID, ContractVersion: version,
			ContractBundleSha256: digest[:], RegistryEpoch: 1, RegistrySnapshotSha256: digest[:], EffectiveGrantSha256: digest[:],
			NetworkScopeId: testNetworkScopeID[:], ProducerAssignmentId: testAssignmentID[:], RunId: testAssignmentID[:],
			AuthorityEpoch: 1, ScopeId: testAssignmentID[:], ScopeSha256: digest[:],
			OriginKind: edgev1.EdgeOriginKind_EDGE_ORIGIN_KIND_AGENT, OriginPrincipalId: []byte(sysmonEdgeAgentID), ProducerInstanceId: []byte(sysmonEdgeAgentID),
			RouteProfile: edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
			TrafficClass: edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
			PackageId:    "serviceradar.agent.mapper", PackageSha256: digest[:], CostModelVersion: 1,
			MaxProjectedRowCount: 1, MaxProjectedWriteBytes: bytesPerRow,
		}},
	}
	edgerecord.SignCapability(capability, key)
	encoded, err := gproto.Marshal(capability)
	require.NoError(t, err)
	return &proto.EdgeOutputGrant{
		ContractId:           contractID,
		ContractVersion:      version,
		ProductionCapability: encoded,
	}
}

func TestPushLoopDeliversLargeL2AndRoutingSnapshotsViaDurableEdgeSpool(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := discoveryLoop(t, sp)
	pub := NewMapperResultPublisher()
	mapperSvc := &MapperService{publisher: pub}
	loop.server.mapperService = mapperSvc

	fdb := make([]mapper.FDBEntry, 0, 150)
	for i := 0; i < 150; i++ {
		fdb = append(fdb, mapper.FDBEntry{
			VLANID:      100,
			MACAddress:  fmt.Sprintf("02:00:5e:00:%02x:%02x", i/256, i%256),
			IfName:      fmt.Sprintf("Ethernet1/%d", (i%48)+1),
			EntryStatus: "learned",
		})
	}
	observedAt := time.Date(2026, 12, 31, 12, 0, 0, 0, time.UTC)
	l2Snap := &mapper.L2InventorySnapshot{
		DeviceUID:       "sr:sw-edge-1",
		Generation:      77,
		ObservedAt:      observedAt,
		Complete:        false,
		CompletedTables: []string{"vlans", "stp_ports", "arp_entries", "lag_members"},
		Truncated:       map[string]bool{"fdb_entries": true},
		FailedTables:    map[string]bool{},
		FDBEntries:      fdb,
	}
	routingSnap := &mapper.RoutingSnapshot{
		DeviceUID:  "sr:edge-1",
		ObservedAt: observedAt,
		BGPPeers: []mapper.BGPPeerSnapshot{
			{VRF: "default", PeerIP: "198.51.100.2", RemoteASN: 64500, State: "established", Source: "snmp"},
		},
	}

	require.NoError(t, pub.PublishL2Inventory(t.Context(), l2Snap))
	require.NoError(t, pub.PublishRoutingSnapshot(t.Context(), routingSnap))

	// Ephemeral status collection must NOT emit or acknowledge L2 or routing snapshots.
	statuses, acks := loop.collectAllStatusesWithMapperAcks(t.Context())
	for _, st := range statuses {
		require.NotEqual(t, "mapper_l2_inventory", st.GetServiceType())
		require.NotEqual(t, "mapper_routing_snapshot", st.GetServiceType())
	}
	loop.ackMapperStatusAcks(acks)
	require.Len(t, pub.PeekL2Snapshots(), 1)
	require.Len(t, pub.PeekRoutingSnapshots(), 1)

	// Without standing grants, snapshots remain held until grants arrive.
	require.False(t, loop.pushMapperL2Inventory())
	require.False(t, loop.pushMapperRoutingSnapshots())
	require.Len(t, pub.PeekL2Snapshots(), 1)
	require.Len(t, pub.PeekRoutingSnapshots(), 1)

	installTestEdgeGrants(t, loop, sysmonEdgeAgentID, []*proto.EdgeOutputGrant{
		mapperSnapshotGrant(t, edgerecord.MapperL2InventoryContractID, edgerecord.MapperL2InventoryContractVersion, edgerecord.MapperL2InventoryProjectedWriteBytesPerRecord),
		mapperSnapshotGrant(t, edgerecord.MapperRoutingSnapshotContractID, edgerecord.MapperRoutingSnapshotContractVersion, edgerecord.MapperRoutingSnapshotProjectedWriteBytesPerRecord),
	}, time.Now())

	require.True(t, loop.pushMapperL2Inventory())
	require.True(t, loop.pushMapperRoutingSnapshots())
	require.Empty(t, pub.PeekL2Snapshots())
	require.Empty(t, pub.PeekRoutingSnapshots())

	records := spooledRecords(t, sp)
	require.Len(t, records, 2)

	byContract := map[string]*edgev1.EdgeRecordV1{}
	for _, rec := range records {
		byContract[rec.GetOutputContract().GetContractId()] = rec
	}

	l2Rec := byContract[edgerecord.MapperL2InventoryContractID]
	require.NotNil(t, l2Rec)
	require.NoError(t, edgerecord.ValidateMapperL2InventoryRecord(l2Rec))
	l2Body := extractEdgePayloadForTest(t, l2Rec)
	var l2Env edgev1.AddonRecordV1
	require.NoError(t, gproto.Unmarshal(l2Body, &l2Env))
	require.Greater(t, len(l2Env.GetPayload()), 4096)
	var decodedL2 mapper.L2InventorySnapshot
	require.NoError(t, json.Unmarshal(l2Env.GetPayload(), &decodedL2))
	require.Equal(t, int64(77), decodedL2.Generation)
	require.False(t, decodedL2.Complete)
	require.Equal(t, []string{"vlans", "stp_ports", "arp_entries", "lag_members"}, decodedL2.CompletedTables)
	require.True(t, decodedL2.Truncated["fdb_entries"])
	require.Len(t, decodedL2.FDBEntries, 150)

	routingRec := byContract[edgerecord.MapperRoutingSnapshotContractID]
	require.NotNil(t, routingRec)
	require.NoError(t, edgerecord.ValidateMapperRoutingSnapshotRecord(routingRec))
	routingBody := extractEdgePayloadForTest(t, routingRec)
	var routingEnv edgev1.AddonRecordV1
	require.NoError(t, gproto.Unmarshal(routingBody, &routingEnv))
	var decodedRouting mapper.RoutingSnapshot
	require.NoError(t, json.Unmarshal(routingEnv.GetPayload(), &decodedRouting))
	require.Equal(t, "sr:edge-1", decodedRouting.DeviceUID)
	require.Len(t, decodedRouting.BGPPeers, 1)
}

func extractEdgePayloadForTest(t *testing.T, rec *edgev1.EdgeRecordV1) []byte {
	t.Helper()
	if rec.GetCompression() == edgev1.EdgeRecordCompression_EDGE_RECORD_COMPRESSION_ZSTD {
		body, err := edgerecord.DecompressZstdPayload(rec.GetPayload(), rec.GetUncompressedSize())
		require.NoError(t, err)
		return body
	}
	return rec.GetPayload()
}
