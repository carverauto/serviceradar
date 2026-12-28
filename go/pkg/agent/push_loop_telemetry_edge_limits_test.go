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
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"testing"

	"github.com/stretchr/testify/require"
	otlp "go.opentelemetry.io/proto/otlp/common/v1"
	gproto "google.golang.org/protobuf/proto"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

func TestTelemetryBatchSkipsHeadThatFailsRecordValidation(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)
	// 256 KiB admits one row (projected write is 8192). The middle record's
	// batch stays under the 512 KiB payload cap and still cannot form a
	// part: its encoded edge record exceeds the whole-record bound.
	const writeCeiling = 256 * 1024
	capability := telemetryCapabilityLimits(t, loop, 4096, writeCeiling)

	smallA := ocsfTelemetryRecord(`{"class_uid":4003,"raw":"a"}`)
	smallB := ocsfTelemetryRecord(`{"class_uid":4003,"raw":"b"}`)
	head := &addonpb.TelemetryRecord{
		PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
		Metadata:    map[string]string{fieldsCodecKey: fieldsCodec},
		Payload:     incompressiblePayload(edgeTelemetryMaxPayloadBytes-700, 5),
	}
	batch := &addonpb.TelemetryBatch{
		Counters: &addonpb.TelemetryCounters{Received: 3},
		Records:  []*addonpb.TelemetryRecord{smallA, head, smallB},
	}
	stamped := gproto.Clone(batch).(*addonpb.TelemetryBatch)
	stamped.Source = &addonpb.TelemetrySource{Metadata: map[string]string{
		edgerecord.TelemetryProducerTypeMetadataKey: "addon",
		edgerecord.TelemetryProducerIDMetadataKey:   "powerdns",
	}}
	stamped.Records = []*addonpb.TelemetryRecord{head}
	raw, err := gproto.Marshal(stamped)
	require.NoError(t, err)
	require.LessOrEqual(t, len(raw), edgeTelemetryMaxPayloadBytes, "the head is not refused by the payload cap")

	loop.addonTelemetryEdge.enqueue([]telemetryEdgeItem{{
		producerType: "addon", producerID: "powerdns", batch: batch,
	}})

	require.True(t, loop.spoolTelemetry(edgeProducerAddonTelemetry, &loop.addonTelemetryEdge, capability))

	var spooled [][]byte
	parts := spooledTelemetryBatches(t, sp)
	require.GreaterOrEqual(t, len(parts), 1)
	for i, part := range parts {
		if i == 0 {
			require.EqualValues(t, 3, part.GetCounters().GetReceived())
		} else {
			require.Nil(t, part.GetCounters())
		}
		for _, record := range part.GetRecords() {
			spooled = append(spooled, record.GetPayload())
		}
	}
	require.Equal(t, [][]byte{smallA.GetPayload(), smallB.GetPayload()}, spooled)
	require.Equal(t, uint64(1), edgeDrops(loop, edgeProducerAddonTelemetry, edgeDropInvalidRecord))
}

func TestTelemetryBatchKeepsRecordsBesideOneThatCannotFormAPart(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)
	capability := telemetryCapability(t, loop)

	smallA := ocsfTelemetryRecord(`{"class_uid":4003,"raw":"a"}`)
	smallB := ocsfTelemetryRecord(`{"class_uid":4003,"raw":"b"}`)
	oversized := &addonpb.TelemetryRecord{
		PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
		Metadata:    map[string]string{fieldsCodecKey: fieldsCodec},
		Payload:     incompressiblePayload(edgeTelemetryMaxPayloadBytes+1, 9),
	}
	loop.addonTelemetryEdge.enqueue([]telemetryEdgeItem{{
		producerType: "addon", producerID: "powerdns",
		batch: &addonpb.TelemetryBatch{
			Counters: &addonpb.TelemetryCounters{Received: 4},
			Records: []*addonpb.TelemetryRecord{
				smallA, smallB, oversized,
				{PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OTLP_LOGS, Payload: []byte("relay")},
			},
		},
	}})

	require.True(t, loop.spoolTelemetry(edgeProducerAddonTelemetry, &loop.addonTelemetryEdge, capability))

	var spooled [][]byte
	for i, part := range spooledTelemetryBatches(t, sp) {
		if i == 0 {
			require.EqualValues(t, 4, part.GetCounters().GetReceived(), "counters ride the first part")
		} else {
			require.Nil(t, part.GetCounters(), "later parts carry no counters")
		}
		for _, record := range part.GetRecords() {
			spooled = append(spooled, record.GetPayload())
		}
	}
	require.Equal(t, [][]byte{smallA.GetPayload(), smallB.GetPayload()}, spooled)
	require.Equal(t, uint64(2), edgeDrops(loop, edgeProducerAddonTelemetry, edgeDropInvalidRecord),
		"the oversized record and the unrouted kind are each counted once")
	require.Zero(t, edgeDrops(loop, edgeProducerAddonTelemetry, edgeDropRetryBufferFull))
}

func TestTelemetryEnqueueKeepsABatchOverTheQueuedRecordCeiling(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)
	capability := telemetryCapability(t, loop)

	const recordsInBatch = maxEdgeTelemetryQueuedRecords + 1
	records := make([]*addonpb.TelemetryRecord, recordsInBatch)
	for i := range records {
		records[i] = ocsfTelemetryRecord(`{"class_uid":4003}`)
	}
	dropped := loop.addonTelemetryEdge.enqueue([]telemetryEdgeItem{{
		producerType: "addon", producerID: "powerdns",
		batch: &addonpb.TelemetryBatch{Records: records},
	}})
	require.Zero(t, dropped, "a single batch over the queue ceiling is admitted and packed, not deleted")

	require.True(t, loop.spoolTelemetry(edgeProducerAddonTelemetry, &loop.addonTelemetryEdge, capability))

	total := 0
	for _, part := range spooledTelemetryBatches(t, sp) {
		total += len(part.GetRecords())
	}
	require.Equal(t, recordsInBatch, total)
	require.Zero(t, edgeDrops(loop, edgeProducerAddonTelemetry, edgeDropRetryBufferFull))
	require.Zero(t, loop.addonTelemetryEdge.queuedRecords())
}

func TestPluginSignalWithAGrantSpoolsTheAssignmentStamp(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)
	telemetryCapability(t, loop)

	// The batch source claims an add-on. The host stamp comes from the
	// signal's assignment, so a guest cannot reattribute the record.
	forged := &addonpb.TelemetryBatch{
		Source: &addonpb.TelemetrySource{Metadata: map[string]string{
			edgerecord.TelemetryProducerTypeMetadataKey: "addon",
			edgerecord.TelemetryProducerIDMetadataKey:   "someone-else",
		}},
		Records: []*addonpb.TelemetryRecord{ocsfTelemetryRecord(`{"class_uid":4003}`)},
	}
	err := loop.admitPluginTelemetry(PluginSignalTelemetry{
		AssignmentID: "assignment-9",
		PluginID:     "plugin-9",
		Batch:        forged,
	})
	require.NoError(t, err)

	batches := spooledTelemetryBatches(t, sp)
	require.Len(t, batches, 1)
	producerType, producerID, ok := edgerecord.TelemetryBatchProducer(batches[0])
	require.True(t, ok)
	require.Equal(t, "plugin", producerType)
	require.Equal(t, "assignment-9", producerID)
}

func TestAddonTelemetryWithoutAGrantIsHeldAndCountedUntilAGrantIsHeld(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)

	// The older batch alone fills the queue's record bound; the newer one
	// pushes it out while no grant is held.
	older := make([]*addonpb.TelemetryRecord, maxEdgeTelemetryQueuedRecords)
	for i := range older {
		older[i] = ocsfTelemetryRecord(fmt.Sprintf(`{"class_uid":4003,"raw":"older-%d"}`, i))
	}
	newer := ocsfTelemetryRecord(`{"class_uid":4003,"raw":"newer"}`)

	loop.server.addonTelemetry.enqueue("powerdns", &addonpb.TelemetryBatch{Records: older})
	require.False(t, loop.pushAddonTelemetry(), "no grant: nothing is handed off")
	require.Equal(t, maxEdgeTelemetryQueuedRecords, loop.addonTelemetryEdge.queuedRecords(), "no grant: the batch is held")
	require.Empty(t, spooledTelemetryBatches(t, sp))

	loop.server.addonTelemetry.enqueue("powerdns", &addonpb.TelemetryBatch{Records: []*addonpb.TelemetryRecord{newer}})
	require.False(t, loop.pushAddonTelemetry())
	require.Equal(t, uint64(maxEdgeTelemetryQueuedRecords),
		edgeDrops(loop, edgeProducerAddonTelemetry, edgeDropAwaitingGrant),
		"overflow while waiting for a grant is counted, not silent")
	require.Zero(t, edgeDrops(loop, edgeProducerAddonTelemetry, edgeDropRetryBufferFull))
	require.Equal(t, uint64(2), loop.server.edgeProducerDrops.grantHolds[edgeProducerAddonTelemetry].Load())

	telemetryCapability(t, loop)
	require.True(t, loop.pushAddonTelemetry())
	require.Equal(t, [][]byte{newer.GetPayload()}, telemetryPayloads(spooledTelemetryBatches(t, sp)))
}

func TestPluginTelemetryExternalTopologySpoolsUnderPluginStamp(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop := telemetryLoop(t, sp)
	telemetryCapability(t, loop)

	snapshot := `{"schema_version":1,"generated_at":"2026-11-27T00:00:00Z","nodes":[{"id":"asn:64496","kind":"ASN"}],"edges":[]}`
	batch := &addonpb.TelemetryBatch{
		Records: []*addonpb.TelemetryRecord{
			{
				EventId:     "topo-shard-1",
				PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1,
				Payload:     []byte(snapshot),
			},
		},
	}

	err := loop.admitPluginTelemetry(PluginSignalTelemetry{
		AssignmentID: "assignment-horizon-1",
		PluginID:     "horizon-feed",
		Batch:        batch,
	})
	require.NoError(t, err)

	batches := spooledTelemetryBatches(t, sp)
	require.Len(t, batches, 1)
	producerType, producerID, ok := edgerecord.TelemetryBatchProducer(batches[0])
	require.True(t, ok)
	require.Equal(t, "plugin", producerType)
	require.Equal(t, "assignment-horizon-1", producerID)
	require.Len(t, batches[0].GetRecords(), 1)
	require.Equal(t, addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1, batches[0].GetRecords()[0].GetPayloadKind())
	require.Equal(t, []byte(snapshot), batches[0].GetRecords()[0].GetPayload())
}

func incompressiblePayload(size int, seed byte) []byte {
	out := make([]byte, 0, size)
	for len(out) < size {
		var counter [9]byte
		counter[0] = seed
		binary.BigEndian.PutUint64(counter[1:], uint64(len(out)/sha256.Size))
		block := sha256.Sum256(counter[:])
		out = append(out, block[:]...)
	}
	v := &otlp.AnyValue_BytesValue{BytesValue: out[:size]}
	list := &otlp.KeyValueList{Values: []*otlp.KeyValue{{Key: "raw", Value: &otlp.AnyValue{Value: v}}}}
	v.BytesValue = out[:size-(gproto.Size(list)-size)]
	frame, err := gproto.Marshal(list)
	if err != nil || len(frame) != size {
		panic("invalid synthetic frame size")
	}
	return frame
}
