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

package edgerecord

import (
	"errors"
	"testing"

	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

func TestMapperSnapshotRecordValidation(t *testing.T) {
	l2Payload := &edgev1.AddonRecordV1{
		AddonId:      MapperL2InventoryEnvelopeKind,
		AddonVersion: MapperSnapshotEnvelopeVersion,
		Instance:     "sr:sw-1",
		Seq:          42,
		Payload:      []byte(`{"device_uid":"sr:sw-1","generation":42,"complete":true,"vlans":[]}`),
	}
	l2Rec := discoveryRecord(
		t,
		contractRef{MapperL2InventoryContractID, MapperL2InventoryContractVersion},
		MapperL2InventoryProjectedWriteBytesPerRecord,
		l2Payload,
		1,
	)
	if err := ValidateMapperL2InventoryRecord(l2Rec); err != nil {
		t.Fatalf("valid L2 snapshot record rejected: %v", err)
	}

	routingPayload := &edgev1.AddonRecordV1{
		AddonId:      MapperRoutingSnapshotEnvelopeKind,
		AddonVersion: MapperSnapshotEnvelopeVersion,
		Instance:     "sr:edge-1",
		Seq:          1,
		Payload:      []byte(`{"device_uid":"sr:edge-1","bgp_peers":[]}`),
	}
	routingRec := discoveryRecord(
		t,
		contractRef{MapperRoutingSnapshotContractID, MapperRoutingSnapshotContractVersion},
		MapperRoutingSnapshotProjectedWriteBytesPerRecord,
		routingPayload,
		1,
	)
	if err := ValidateMapperRoutingSnapshotRecord(routingRec); err != nil {
		t.Fatalf("valid routing snapshot record rejected: %v", err)
	}

	badGen := &edgev1.AddonRecordV1{
		AddonId:      MapperL2InventoryEnvelopeKind,
		AddonVersion: MapperSnapshotEnvelopeVersion,
		Instance:     "sr:sw-1",
		Seq:          1,
		Payload:      []byte(`{"device_uid":"sr:sw-1","generation":0}`),
	}
	if err := ValidateMapperL2InventoryPayload(badGen); !errors.Is(err, ErrDiscoveryBatch) {
		t.Fatalf("expected ErrDiscoveryBatch for non-positive L2 generation, got %v", err)
	}

	mismatch := &edgev1.AddonRecordV1{
		AddonId:      MapperRoutingSnapshotEnvelopeKind,
		AddonVersion: MapperSnapshotEnvelopeVersion,
		Instance:     "sr:edge-1",
		Seq:          1,
		Payload:      []byte(`{"device_uid":"sr:edge-2"}`),
	}
	if err := ValidateMapperRoutingSnapshotPayload(mismatch); !errors.Is(err, ErrDiscoveryBatch) {
		t.Fatalf("expected ErrDiscoveryBatch for mismatched device_uid, got %v", err)
	}

	wrongRows := discoveryRecord(
		t,
		contractRef{MapperL2InventoryContractID, MapperL2InventoryContractVersion},
		MapperL2InventoryProjectedWriteBytesPerRecord,
		l2Payload,
		2,
	)
	if err := ValidateMapperL2InventoryRecord(wrongRows); !errors.Is(err, ErrDiscoveryBatch) {
		t.Fatalf("expected ErrDiscoveryBatch for projected_row_count != 1, got %v", err)
	}
}
