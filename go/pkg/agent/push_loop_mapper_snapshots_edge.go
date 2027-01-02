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
	"encoding/json"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

type mapperSnapshotPending struct {
	prepared edgePreparedRecord
	record   *edgev1.EdgeRecordV1
	body     []byte
	ack      SnapshotAck
}

type mapperSnapshotEdgeQueue struct {
	pending *mapperSnapshotPending
}

type mapperSnapshotItem struct {
	deviceUID string
	seq       uint64
	ackGen    int64
	payload   []byte
}

type mapperSnapshotSpec struct {
	contractID  string
	envelopeID  string
	bytesPerRow uint64
	validate    func(*edgev1.EdgeRecordV1) error
	ack         func(*MapperService, []SnapshotAck)
}

func (p *PushLoop) pushMapperL2Inventory() bool {
	if p == nil || p.server == nil {
		return false
	}
	p.server.mu.RLock()
	mapperSvc := p.server.mapperService
	p.server.mu.RUnlock()
	if mapperSvc == nil {
		return false
	}

	spec := mapperSnapshotSpec{
		contractID:  edgerecord.MapperL2InventoryContractID,
		envelopeID:  edgerecord.MapperL2InventoryEnvelopeKind,
		bytesPerRow: edgerecord.MapperL2InventoryProjectedWriteBytesPerRecord,
		validate:    edgerecord.ValidateMapperL2InventoryRecord,
		ack:         func(svc *MapperService, acks []SnapshotAck) { svc.AckL2Snapshots(acks) },
	}

	return p.pushMapperSnapshotFamily(&p.mapperL2InventoryEdge, mapperSvc, spec, func() []mapperSnapshotItem {
		snapshots := mapperSvc.PeekL2Snapshots()
		items := make([]mapperSnapshotItem, 0, len(snapshots))
		for _, snap := range snapshots {
			if snap == nil || strings.TrimSpace(snap.DeviceUID) == "" {
				continue
			}
			raw, err := json.Marshal(snap)
			if err != nil {
				p.logger.Warn().Err(err).Str("device_uid", snap.DeviceUID).Msg("Failed to marshal mapper L2 snapshot")
				continue
			}
			var seq uint64
			if snap.Generation > 0 {
				seq = uint64(snap.Generation)
			}
			items = append(items, mapperSnapshotItem{
				deviceUID: strings.TrimSpace(snap.DeviceUID),
				seq:       seq,
				ackGen:    snap.Generation,
				payload:   raw,
			})
		}
		return items
	})
}

func (p *PushLoop) pushMapperRoutingSnapshots() bool {
	if p == nil || p.server == nil {
		return false
	}
	p.server.mu.RLock()
	mapperSvc := p.server.mapperService
	p.server.mu.RUnlock()
	if mapperSvc == nil {
		return false
	}

	spec := mapperSnapshotSpec{
		contractID:  edgerecord.MapperRoutingSnapshotContractID,
		envelopeID:  edgerecord.MapperRoutingSnapshotEnvelopeKind,
		bytesPerRow: edgerecord.MapperRoutingSnapshotProjectedWriteBytesPerRecord,
		validate:    edgerecord.ValidateMapperRoutingSnapshotRecord,
		ack:         func(svc *MapperService, acks []SnapshotAck) { svc.AckRoutingSnapshots(acks) },
	}

	return p.pushMapperSnapshotFamily(&p.mapperRoutingSnapshotsEdge, mapperSvc, spec, func() []mapperSnapshotItem {
		snapshots := mapperSvc.PeekRoutingSnapshots()
		items := make([]mapperSnapshotItem, 0, len(snapshots))
		for _, snap := range snapshots {
			if snap == nil || strings.TrimSpace(snap.DeviceUID) == "" {
				continue
			}
			raw, err := json.Marshal(snap)
			if err != nil {
				p.logger.Warn().Err(err).Str("device_uid", snap.DeviceUID).Msg("Failed to marshal mapper routing snapshot")
				continue
			}
			ackGen := snap.ObservedAt.UnixNano()
			seq := uint64(1)
			if ackGen > 0 {
				seq = uint64(ackGen)
			}
			items = append(items, mapperSnapshotItem{
				deviceUID: strings.TrimSpace(snap.DeviceUID),
				seq:       seq,
				ackGen:    ackGen,
				payload:   raw,
			})
		}
		return items
	})
}

func (p *PushLoop) pushMapperSnapshotFamily(
	q *mapperSnapshotEdgeQueue,
	mapperSvc *MapperService,
	spec mapperSnapshotSpec,
	peek func() []mapperSnapshotItem,
) bool {
	sent := false
	if q.pending != nil {
		if p.edgeDiscoverySpool == nil {
			return false
		}
		if err := q.pending.prepared.append(p.edgeDiscoverySpool, q.pending.record, q.pending.body); err != nil {
			if permanentSpoolRefusal(err) {
				p.dropEdgeMetrics(edgeProducerMapper, edgeDropRefused, 1, err)
				spec.ack(mapperSvc, []SnapshotAck{q.pending.ack})
				q.pending = nil
			} else {
				p.logger.Warn().Err(err).Str("contract", spec.contractID).Msg("Failed to spool pending mapper snapshot; will retry")
				return false
			}
		} else {
			spec.ack(mapperSvc, []SnapshotAck{q.pending.ack})
			q.pending = nil
			sent = true
		}
	}

	if p.edgeDiscoverySpool == nil {
		return sent
	}
	capability := p.currentEdgeOutputGrant(spec.contractID, time.Now())
	if capability == nil {
		p.holdForGrant(edgeProducerMapper)
		return sent
	}

	items := peek()
	if len(items) == 0 {
		return sent
	}

	claims := capability.GetProduction()
	maxRows := min(
		uint64(claims.GetMaxProjectedRowCount()),
		claims.GetMaxProjectedWriteBytes()/spec.bytesPerRow,
	)

	for _, item := range items {
		ack := SnapshotAck{DeviceUID: item.deviceUID, Generation: item.ackGen}
		envelope := &edgev1.AddonRecordV1{
			AddonId:      spec.envelopeID,
			AddonVersion: edgerecord.MapperSnapshotEnvelopeVersion,
			Instance:     item.deviceUID,
			Seq:          item.seq,
			Payload:      item.payload,
		}
		record, body, _, err := edgeBatchRecordWithin(
			edgerecord.MaxUncompressedBytes,
			envelope,
			capability,
			1,
			maxRows,
			spec.bytesPerRow,
			errDiscoveryRecordTooLarge,
			spec.validate,
		)
		if err != nil {
			p.dropEdgeMetrics(edgeProducerMapper, edgeDropInvalidRecord, 1, err)
			spec.ack(mapperSvc, []SnapshotAck{ack})
			continue
		}

		var prepared edgePreparedRecord
		if err := prepared.append(p.edgeDiscoverySpool, record, body); err != nil {
			if permanentSpoolRefusal(err) {
				p.dropEdgeMetrics(edgeProducerMapper, edgeDropRefused, 1, err)
				spec.ack(mapperSvc, []SnapshotAck{ack})
				continue
			}
			q.pending = &mapperSnapshotPending{
				prepared: prepared,
				record:   record,
				body:     body,
				ack:      ack,
			}
			p.logger.Warn().Err(err).Str("contract", spec.contractID).Msg("Failed to spool mapper snapshot; retaining for retry")
			return sent
		}

		spec.ack(mapperSvc, []SnapshotAck{ack})
		sent = true
	}

	return sent
}
