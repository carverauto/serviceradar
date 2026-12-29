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
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/rs/zerolog"
	"github.com/stretchr/testify/require"
	gproto "google.golang.org/protobuf/proto"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

func telemetryGrantLimits(tb testing.TB, agentID string, maxRows uint32, maxWriteBytes uint64) *proto.EdgeOutputGrant {
	tb.Helper()
	_, key, err := ed25519.GenerateKey(nil)
	require.NoError(tb, err)
	digest := sha256.Sum256([]byte("synthetic-telemetry-contract"))
	now := time.Now()
	capability := &edgev1.EdgeSignedCapabilityV1{
		CapabilityVersion: 1,
		IssuerId:          []byte("test-issuer"),
		IssuerKeyId:       []byte("test-issuer-key-1"),
		Algorithm:         "ed25519",
		NotBeforeUnixNano: now.Add(-time.Hour).UnixNano(),
		ExpiresAtUnixNano: now.Add(8 * 24 * time.Hour).UnixNano(),
		Claims: &edgev1.EdgeSignedCapabilityV1_Production{Production: &edgev1.EdgeProductionClaimsV1{
			ContractId: edgerecord.TelemetryBatchContractID, ContractVersion: edgerecord.TelemetryBatchContractVersion,
			ContractBundleSha256: digest[:], RegistryEpoch: 1, RegistrySnapshotSha256: digest[:], EffectiveGrantSha256: digest[:],
			NetworkScopeId: testNetworkScopeID[:], ProducerAssignmentId: testAssignmentID[:], RunId: testAssignmentID[:],
			AuthorityEpoch: 1, ScopeId: testAssignmentID[:], ScopeSha256: digest[:],
			OriginKind: edgev1.EdgeOriginKind_EDGE_ORIGIN_KIND_AGENT, OriginPrincipalId: []byte(agentID), ProducerInstanceId: []byte(agentID),
			RouteProfile: edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
			TrafficClass: edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
			PackageId:    "serviceradar.agent.telemetry", PackageSha256: digest[:], CostModelVersion: 1,
			MaxProjectedRowCount: maxRows, MaxProjectedWriteBytes: maxWriteBytes,
		}},
	}
	edgerecord.SignCapability(capability, key)
	encoded, err := gproto.Marshal(capability)
	require.NoError(tb, err)
	return &proto.EdgeOutputGrant{
		ContractId:           edgerecord.TelemetryBatchContractID,
		ContractVersion:      edgerecord.TelemetryBatchContractVersion,
		ProductionCapability: encoded,
	}
}

func telemetryCapability(t *testing.T, loop *PushLoop) *edgev1.EdgeSignedCapabilityV1 {
	t.Helper()
	return telemetryCapabilityMaxRows(t, loop, 10_000)
}

func telemetryCapabilityMaxRows(t *testing.T, loop *PushLoop, maxRows uint32) *edgev1.EdgeSignedCapabilityV1 {
	t.Helper()
	return telemetryCapabilityLimits(t, loop, maxRows, uint64(maxRows)*edgerecord.TelemetryProjectedWriteBytesPerRecord)
}

func telemetryCapabilityLimits(t *testing.T, loop *PushLoop, maxRows uint32, maxWriteBytes uint64) *edgev1.EdgeSignedCapabilityV1 {
	t.Helper()
	installTestEdgeGrants(t, loop, sysmonEdgeAgentID, []*proto.EdgeOutputGrant{telemetryGrantLimits(t, sysmonEdgeAgentID, maxRows, maxWriteBytes)}, time.Now())
	capability := loop.edgeTelemetryCapability(time.Now())
	require.NotNil(t, capability)
	return capability
}

func telemetryLoop(t *testing.T, sp *RecordSpool) *PushLoop {
	t.Helper()
	loop := &PushLoop{
		server: &Server{
			config:         &ServerConfig{AgentID: sysmonEdgeAgentID, Partition: "default"},
			addonTelemetry: newAddonTelemetryBuffer(16),
		},
		logger: logger.NewTestLogger(),
	}
	loop.SetEdgeTelemetrySpool(sp)
	return loop
}

func spooledTelemetryBatches(t *testing.T, sp *RecordSpool) []*addonpb.TelemetryBatch {
	t.Helper()
	stored, err := sp.Unresolved()
	require.NoError(t, err)
	batches := make([]*addonpb.TelemetryBatch, 0, len(stored))
	for _, s := range stored {
		record := &edgev1.EdgeRecordV1{}
		require.NoError(t, gproto.Unmarshal(s.Body, record))
		require.NoError(t, edgerecord.ValidateTelemetryBatchRecord(record))
		require.Nil(t, record.GetSourceAuthorization())
		batch := &addonpb.TelemetryBatch{}
		require.NoError(t, gproto.Unmarshal(recordBody(t, record), batch))
		batches = append(batches, batch)
	}
	return batches
}

func ocsfTelemetryRecord(payload string) *addonpb.TelemetryRecord {
	r := &addonpb.TelemetryRecord{
		PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
		Payload:     []byte(payload),
	}
	if !encodeTelemetryFields(r) {
		panic("invalid test event")
	}
	return r
}

func TestAddonTelemetryWithAGrantGoesOnlyToTheEdgeSpool(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)
	telemetryCapability(t, loop)

	// The batch source claims another producer entirely; the host stamp
	// overwrites it from the envelope's add-on, so the spooled batch cannot
	// reattribute the telemetry.
	forged := &addonpb.TelemetryBatch{
		Source: &addonpb.TelemetrySource{Metadata: map[string]string{
			edgerecord.TelemetryProducerTypeMetadataKey: "plugin",
			edgerecord.TelemetryProducerIDMetadataKey:   "someone-else",
		}},
		Records: []*addonpb.TelemetryRecord{ocsfTelemetryRecord(`{"class_uid":4003}`)},
	}
	loop.server.addonTelemetry.enqueue("powerdns", forged)

	require.True(t, loop.pushAddonTelemetry())

	batches := spooledTelemetryBatches(t, sp)
	require.Len(t, batches, 1)
	producerType, producerID, ok := edgerecord.TelemetryBatchProducer(batches[0])
	require.True(t, ok)
	require.Equal(t, "addon", producerType)
	require.Equal(t, "powerdns", producerID)
}

func TestPushAddonTelemetryCoalescesDrainedEnvelopesIntoOneRecord(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)
	loop.server.addonTelemetry = newAddonTelemetryBuffer(addonTelemetryMaxDrainPerPush)
	telemetryCapability(t, loop)

	const count = addonTelemetryMaxDrainPerPush
	firstBatch := &addonpb.TelemetryBatch{
		Source:   &addonpb.TelemetrySource{SourceType: "powerdns", SourceInstance: "recursor"},
		Counters: &addonpb.TelemetryCounters{Received: 1, Filtered: 0, Emitted: 1, Dropped: 0, QueueDepth: 99},
		Records:  []*addonpb.TelemetryRecord{ocsfTelemetryRecord(`{"class_uid":4003,"seq":0}`)},
	}
	loop.server.addonTelemetry.enqueue("powerdns", firstBatch)
	for i := 1; i < count; i++ {
		loop.server.addonTelemetry.enqueue("powerdns", &addonpb.TelemetryBatch{
			Source:   &addonpb.TelemetrySource{SourceType: "powerdns", SourceInstance: "recursor"},
			Counters: &addonpb.TelemetryCounters{Received: 1, Filtered: uint64(i % 2), Emitted: 1, Dropped: uint64(i % 3), QueueDepth: uint64(i)},
			Records:  []*addonpb.TelemetryRecord{ocsfTelemetryRecord(fmt.Sprintf(`{"class_uid":4003,"seq":%d}`, i))},
		})
	}

	require.True(t, loop.pushAddonTelemetry())

	batches := spooledTelemetryBatches(t, sp)
	require.Len(t, batches, 1, "1,024 matching envelopes should coalesce into a single spooled EdgeRecordV1")
	require.Len(t, batches[0].GetRecords(), count)
	for i, rec := range batches[0].GetRecords() {
		want := ocsfTelemetryRecord(fmt.Sprintf(`{"class_uid":4003,"seq":%d}`, i))
		require.Equal(t, want.GetPayload(), rec.GetPayload())
	}
	var wantFiltered, wantDropped uint64
	for i := 1; i < count; i++ {
		wantFiltered += uint64(i % 2)
		wantDropped += uint64(i % 3)
	}
	require.EqualValues(t, count, batches[0].GetCounters().GetReceived())
	require.EqualValues(t, wantFiltered, batches[0].GetCounters().GetFiltered())
	require.EqualValues(t, count, batches[0].GetCounters().GetEmitted())
	require.EqualValues(t, wantDropped, batches[0].GetCounters().GetDropped())
	require.EqualValues(t, count-1, batches[0].GetCounters().GetQueueDepth(), "queue_depth keeps the latest gauge value")

	// Input batch must not have been mutated by coalescing.
	require.Len(t, firstBatch.GetRecords(), 1)
	require.EqualValues(t, 1, firstBatch.GetCounters().GetReceived())
	require.EqualValues(t, 99, firstBatch.GetCounters().GetQueueDepth())
}

func TestCoalesceTelemetryItemsSeparatesIdentityAndPreservesOrder(t *testing.T) {
	rec := func(id string) *addonpb.TelemetryRecord {
		return ocsfTelemetryRecord(fmt.Sprintf(`{"class_uid":4003,"id":%q}`, id))
	}
	srcA := &addonpb.TelemetrySource{SourceType: "powerdns", SourceInstance: "a", Metadata: map[string]string{"env": "lab"}}
	srcB := &addonpb.TelemetrySource{SourceType: "powerdns", SourceInstance: "b", Metadata: map[string]string{"env": "lab"}}
	srcAMeta := &addonpb.TelemetrySource{SourceType: "powerdns", SourceInstance: "a", Metadata: map[string]string{"env": "prod"}}

	items := []telemetryEdgeItem{
		{producerType: "addon", producerID: "pdns-1", batch: &addonpb.TelemetryBatch{Source: srcA, Records: []*addonpb.TelemetryRecord{rec("1")}, Counters: &addonpb.TelemetryCounters{Received: 1}}},
		{producerType: "addon", producerID: "pdns-1", batch: &addonpb.TelemetryBatch{Source: srcB, Records: []*addonpb.TelemetryRecord{rec("2")}}},
		{producerType: "addon", producerID: "pdns-2", batch: &addonpb.TelemetryBatch{Source: srcA, Records: []*addonpb.TelemetryRecord{rec("3")}}},
		{producerType: "addon", producerID: "pdns-1", batch: &addonpb.TelemetryBatch{Source: srcAMeta, Records: []*addonpb.TelemetryRecord{rec("4")}}},
		{producerType: "addon", producerID: "pdns-1", batch: &addonpb.TelemetryBatch{Source: srcA, Records: []*addonpb.TelemetryRecord{rec("5")}, Counters: &addonpb.TelemetryCounters{Received: 2, Dropped: 1}}},
		{producerType: "addon", producerID: "pdns-1", batch: nil},
		{producerType: "addon", producerID: "pdns-1", batch: &addonpb.TelemetryBatch{Source: srcA, Counters: &addonpb.TelemetryCounters{Received: 3}}},
		{producerType: "plugin", producerID: "pdns-1", batch: &addonpb.TelemetryBatch{Source: srcA, Records: []*addonpb.TelemetryRecord{rec("6")}}},
	}

	got := coalesceTelemetryItems(items)
	require.Len(t, got, 6)

	require.Equal(t, "addon", got[0].producerType)
	require.Equal(t, "pdns-1", got[0].producerID)
	require.Equal(t, "a", got[0].batch.GetSource().GetSourceInstance())
	require.Equal(t, "lab", got[0].batch.GetSource().GetMetadata()["env"])
	require.Equal(t, [][]byte{rec("1").GetPayload(), rec("5").GetPayload()}, telemetryPayloads([]*addonpb.TelemetryBatch{got[0].batch}))
	require.EqualValues(t, 6, got[0].batch.GetCounters().GetReceived(), "counter-only batch still merges counters")
	require.EqualValues(t, 1, got[0].batch.GetCounters().GetDropped())

	require.Equal(t, "b", got[1].batch.GetSource().GetSourceInstance())
	require.Equal(t, "pdns-2", got[2].producerID)
	require.Equal(t, "prod", got[3].batch.GetSource().GetMetadata()["env"])
	require.Nil(t, got[4].batch)
	require.Equal(t, "plugin", got[5].producerType)

	// Input slice and batch remain untouched.
	require.Len(t, items[0].batch.GetRecords(), 1)
	require.EqualValues(t, 1, items[0].batch.GetCounters().GetReceived())
}

func TestCoalesceTelemetryItemsRespectsQueueBoundForShedding(t *testing.T) {
	older := make([]*addonpb.TelemetryRecord, maxEdgeTelemetryQueuedRecords)
	for i := range older {
		older[i] = ocsfTelemetryRecord(`{"class_uid":4003}`)
	}
	newer := ocsfTelemetryRecord(`{"class_uid":4003,"raw":"newest"}`)

	items := coalesceTelemetryItems([]telemetryEdgeItem{
		{producerType: "addon", producerID: "powerdns", batch: &addonpb.TelemetryBatch{Records: older}},
		{producerType: "addon", producerID: "powerdns", batch: &addonpb.TelemetryBatch{Records: []*addonpb.TelemetryRecord{newer}}},
	})
	require.Len(t, items, 2, "coalescing must not fuse batches past maxEdgeTelemetryQueuedRecords")

	var queue telemetryEdgeQueue
	dropped := queue.enqueue(items)
	require.Equal(t, maxEdgeTelemetryQueuedRecords, dropped)
	require.Len(t, queue.pending, 1)
	require.Equal(t, [][]byte{newer.GetPayload()}, telemetryPayloads([]*addonpb.TelemetryBatch{queue.pending[0].batch}))
}

func TestTelemetrySpoolRetryKeepsOriginalEventIDs(t *testing.T) {
	inner := openTestEdgeSpool(t)
	script := &appendScript{inner: inner, refuseAfter: 0}
	loop := telemetryLoop(t, nil)
	loop.edgeTelemetrySpool = script
	capability := telemetryCapability(t, loop)

	loop.server.addonTelemetry.enqueue("powerdns", &addonpb.TelemetryBatch{
		Records: []*addonpb.TelemetryRecord{ocsfTelemetryRecord(`{"class_uid":4003}`)},
	})
	envelopes, _, _ := loop.server.addonTelemetry.drain(10)
	require.Len(t, envelopes, 1)
	loop.addonTelemetryEdge.enqueue([]telemetryEdgeItem{{
		producerType: "addon", producerID: "powerdns",
		batch: envelopes[0].batch,
	}})

	require.False(t, loop.spoolTelemetry(edgeProducerAddonTelemetry, &loop.addonTelemetryEdge, capability),
		"a refusing spool reports nothing handed off")
	firstIDs := append([][]byte{}, script.ids...)
	require.NotEmpty(t, firstIDs)

	script.admitAll()
	require.True(t, loop.spoolTelemetry(edgeProducerAddonTelemetry, &loop.addonTelemetryEdge, capability))
	require.Equal(t, firstIDs, script.ids, "a retry appends the same records under their original event ids")
	require.Len(t, spooledTelemetryBatches(t, inner), 1)
}

func TestTelemetryBatchSplitsOversizedBatchesAndFiltersRelayKinds(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)
	capability := telemetryCapability(t, loop)

	large := `{"body":"` + strings.Repeat("x", 200<<10) + `"}`
	batch := &addonpb.TelemetryBatch{
		Counters: &addonpb.TelemetryCounters{Received: 4},
		Records: []*addonpb.TelemetryRecord{
			ocsfTelemetryRecord(large), ocsfTelemetryRecord(large), ocsfTelemetryRecord(large), ocsfTelemetryRecord(large),
			{PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OTLP_LOGS, Payload: []byte("relay")},
		},
	}
	loop.addonTelemetryEdge.enqueue([]telemetryEdgeItem{{
		producerType: "addon", producerID: "powerdns", batch: batch,
	}})

	require.True(t, loop.spoolTelemetry(edgeProducerAddonTelemetry, &loop.addonTelemetryEdge, capability))

	batches := spooledTelemetryBatches(t, sp)
	require.Greater(t, len(batches), 1, "an over-cap batch splits into parts")
	total := 0
	for i, part := range batches {
		total += len(part.GetRecords())
		if i == 0 {
			require.EqualValues(t, 4, part.GetCounters().GetReceived(), "counters ride the first part")
		} else {
			require.Nil(t, part.GetCounters(), "later parts carry no counters")
		}
		for _, record := range part.GetRecords() {
			require.Equal(t, addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OCSF_EVENT, record.GetPayloadKind())
		}
	}
	require.Equal(t, 4, total, "the relay-kind record is filtered, the routed records all land")
}

func BenchmarkBuildTelemetryItem(b *testing.B) {
	const count = 256
	grant := telemetryGrantLimits(b, sysmonEdgeAgentID, count, count*edgerecord.TelemetryProjectedWriteBytesPerRecord)
	capability := &edgev1.EdgeSignedCapabilityV1{}
	require.NoError(b, gproto.Unmarshal(grant.ProductionCapability, capability))

	for _, payloadBytes := range []int{1024, 3072} {
		b.Run(fmt.Sprintf("%d_bytes", payloadBytes), func(b *testing.B) {
			rows := make([]*addonpb.TelemetryRecord, count)
			for i := range rows {
				rows[i] = ocsfTelemetryRecord(fmt.Sprintf(`{"class_uid":4003,"sequence":%d,"message":"%s"}`, i, strings.Repeat("a", payloadBytes)))
			}
			item := telemetryEdgeItem{producerType: "plugin", producerID: "bench", batch: &addonpb.TelemetryBatch{Records: rows}}
			b.ReportAllocs()
			for b.Loop() {
				built, skipped, err := buildTelemetryItem(item, capability)
				if err != nil || skipped != 0 || len(built.records) == 0 {
					b.Fatalf("failed to pack batch: skipped=%d err=%v", skipped, err)
				}
			}
		})
	}
}

func TestTelemetryBatchSplitsAtGrantRowCeiling(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)
	capability := telemetryCapabilityMaxRows(t, loop, 2)

	records := make([]*addonpb.TelemetryRecord, 0, 5)
	for range 5 {
		records = append(records, ocsfTelemetryRecord(`{"class_uid":4003}`))
	}
	loop.addonTelemetryEdge.enqueue([]telemetryEdgeItem{{
		producerType: "addon", producerID: "powerdns",
		batch: &addonpb.TelemetryBatch{Records: records},
	}})

	require.True(t, loop.spoolTelemetry(edgeProducerAddonTelemetry, &loop.addonTelemetryEdge, capability))

	batches := spooledTelemetryBatches(t, sp)
	require.Len(t, batches, 3, "five records under a two-row grant split into three records")
	total := 0
	for _, part := range batches {
		require.LessOrEqual(t, len(part.GetRecords()), 2)
		total += len(part.GetRecords())
	}
	require.Equal(t, 5, total)
}

func TestTelemetryBatchSplitAccountsForWholeRecordBound(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)
	capability := telemetryCapability(t, loop)

	records := make([]*addonpb.TelemetryRecord, 0, 3)
	for seed := byte(1); seed <= 3; seed++ {
		records = append(records, &addonpb.TelemetryRecord{
			PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
			Metadata:    map[string]string{fieldsCodecKey: fieldsCodec},
			Payload:     incompressiblePayload(174_700, seed),
		})
	}
	loop.addonTelemetryEdge.enqueue([]telemetryEdgeItem{{
		producerType: "addon", producerID: "powerdns",
		batch: &addonpb.TelemetryBatch{Records: records},
	}})

	require.True(t, loop.spoolTelemetry(edgeProducerAddonTelemetry, &loop.addonTelemetryEdge, capability))

	batches := spooledTelemetryBatches(t, sp)
	require.Greater(t, len(batches), 1, "parts near the payload cap still fit the whole-record bound")
	total := 0
	for _, part := range batches {
		total += len(part.GetRecords())
	}
	require.Equal(t, 3, total)
}

// warnCaptureLogger records Warn events and discards every other level.
type warnCaptureLogger struct {
	logger.Logger
	output zerolog.Logger
}

func (l warnCaptureLogger) Warn() *zerolog.Event { return l.output.Warn() }

func TestAddonTelemetryGrantReportsBufferDrops(t *testing.T) {
	sp := openTestEdgeSpool(t)
	var output bytes.Buffer
	loop := &PushLoop{
		server: &Server{
			config:         &ServerConfig{AgentID: sysmonEdgeAgentID, Partition: "default"},
			addonTelemetry: newAddonTelemetryBuffer(1),
		},
		logger: warnCaptureLogger{Logger: logger.NewTestLogger(), output: zerolog.New(&output)},
	}
	loop.SetEdgeTelemetrySpool(sp)
	telemetryCapability(t, loop)

	kept := ocsfTelemetryRecord(`{"class_uid":4003,"raw":"kept"}`)
	discarded := ocsfTelemetryRecord(`{"class_uid":4003,"raw":"discarded"}`)
	loop.server.addonTelemetry.enqueue("powerdns", &addonpb.TelemetryBatch{Records: []*addonpb.TelemetryRecord{kept}})
	loop.server.addonTelemetry.enqueue("powerdns", &addonpb.TelemetryBatch{Records: []*addonpb.TelemetryRecord{discarded}})

	require.True(t, loop.pushAddonTelemetry())

	batches := spooledTelemetryBatches(t, sp)
	require.Len(t, batches, 1)
	require.Equal(t, [][]byte{kept.GetPayload()}, telemetryPayloads(batches))

	reports := addonTelemetryDropReports(t, output.String())
	require.Len(t, reports, 1)
	require.EqualValues(t, 1, reports[0]["dropped_since_last"])
	require.EqualValues(t, 1, reports[0]["dropped_total"])
	require.Zero(t, edgeDrops(loop, edgeProducerAddonTelemetry, edgeDropRetryBufferFull))
	require.Zero(t, edgeDrops(loop, edgeProducerAddonTelemetry, edgeDropInvalidRecord))

	output.Reset()
	require.False(t, loop.pushAddonTelemetry())
	require.Empty(t, addonTelemetryDropReports(t, output.String()))
}

func telemetryPayloads(batches []*addonpb.TelemetryBatch) [][]byte {
	payloads := make([][]byte, 0, len(batches))
	for _, batch := range batches {
		for _, record := range batch.GetRecords() {
			payloads = append(payloads, record.GetPayload())
		}
	}
	return payloads
}

func addonTelemetryDropReports(t *testing.T, logged string) []map[string]any {
	t.Helper()
	var reports []map[string]any
	for _, line := range strings.Split(logged, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		var event map[string]any
		require.NoError(t, json.Unmarshal([]byte(line), &event))
		if event["message"] == "Dropped add-on telemetry before push" {
			reports = append(reports, event)
		}
	}
	return reports
}
