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
	"encoding/json"
	"fmt"
	"strings"

	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

const (
	MapperL2InventoryContractID                          = "serviceradar.mapper.l2_inventory.snapshot"
	MapperL2InventoryContractVersion              uint32 = 1
	MapperL2InventoryProjectedWriteBytesPerRecord        = 524_288

	MapperRoutingSnapshotContractID                          = "serviceradar.mapper.routing.snapshot"
	MapperRoutingSnapshotContractVersion              uint32 = 1
	MapperRoutingSnapshotProjectedWriteBytesPerRecord        = 524_288

	MapperL2InventoryEnvelopeKind     = "mapper_l2_inventory"
	MapperRoutingSnapshotEnvelopeKind = "mapper_routing_snapshot"
	MapperSnapshotEnvelopeVersion     = "1"
)

type mapperSnapshotHeader struct {
	DeviceUID  string `json:"device_uid"`
	Generation int64  `json:"generation"`
}

func validateMapperSnapshotEnvelope(rec *edgev1.AddonRecordV1, expectedKind string, requirePositiveGeneration bool) error {
	if rec == nil {
		return fmt.Errorf("%w: nil mapper snapshot envelope", ErrDiscoveryBatch)
	}
	if strings.TrimSpace(rec.GetAddonId()) != expectedKind {
		return fmt.Errorf("%w: unexpected snapshot kind %q", ErrDiscoveryBatch, rec.GetAddonId())
	}
	if strings.TrimSpace(rec.GetAddonVersion()) == "" {
		return fmt.Errorf("%w: snapshot version required", ErrDiscoveryBatch)
	}
	instance := strings.TrimSpace(rec.GetInstance())
	if instance == "" {
		return fmt.Errorf("%w: snapshot device_uid instance required", ErrDiscoveryBatch)
	}
	if rec.GetSeq() == 0 {
		return fmt.Errorf("%w: snapshot seq must be > 0", ErrDiscoveryBatch)
	}
	if len(rec.GetPayload()) == 0 {
		return fmt.Errorf("%w: snapshot payload required", ErrDiscoveryBatch)
	}
	var hdr mapperSnapshotHeader
	if err := json.Unmarshal(rec.GetPayload(), &hdr); err != nil {
		return fmt.Errorf("%w: snapshot payload is not valid JSON: %w", ErrDiscoveryBatch, err)
	}
	if strings.TrimSpace(hdr.DeviceUID) == "" {
		return fmt.Errorf("%w: snapshot payload missing device_uid", ErrDiscoveryBatch)
	}
	if strings.TrimSpace(hdr.DeviceUID) != instance {
		return fmt.Errorf("%w: snapshot device_uid %q does not match instance %q", ErrDiscoveryBatch, hdr.DeviceUID, instance)
	}
	if requirePositiveGeneration && hdr.Generation <= 0 {
		return fmt.Errorf("%w: L2 snapshot generation must be > 0", ErrDiscoveryBatch)
	}
	return nil
}

// ValidateMapperL2InventoryPayload enforces the L2 snapshot envelope rules.
func ValidateMapperL2InventoryPayload(rec *edgev1.AddonRecordV1) error {
	return validateMapperSnapshotEnvelope(rec, MapperL2InventoryEnvelopeKind, true)
}

// ValidateMapperL2InventoryRecord validates a standing-grant L2 snapshot edge record.
func ValidateMapperL2InventoryRecord(r *edgev1.EdgeRecordV1) error {
	var env edgev1.AddonRecordV1
	return validateDiscoveryRecord(
		r,
		contractRef{MapperL2InventoryContractID, MapperL2InventoryContractVersion},
		&env,
		func() (int, error) { return 1, ValidateMapperL2InventoryPayload(&env) },
	)
}

// ValidateMapperRoutingSnapshotPayload enforces the routing snapshot envelope rules.
func ValidateMapperRoutingSnapshotPayload(rec *edgev1.AddonRecordV1) error {
	return validateMapperSnapshotEnvelope(rec, MapperRoutingSnapshotEnvelopeKind, false)
}

// ValidateMapperRoutingSnapshotRecord validates a standing-grant routing snapshot edge record.
func ValidateMapperRoutingSnapshotRecord(r *edgev1.EdgeRecordV1) error {
	var env edgev1.AddonRecordV1
	return validateDiscoveryRecord(
		r,
		contractRef{MapperRoutingSnapshotContractID, MapperRoutingSnapshotContractVersion},
		&env,
		func() (int, error) { return 1, ValidateMapperRoutingSnapshotPayload(&env) },
	)
}
