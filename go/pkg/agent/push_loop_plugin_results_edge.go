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
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
)

// Wasm plugin results ride one standing-grant contract
// (serviceradar.plugin_results.batch) through this producer. Results are
// grouped by their host-stamped provenance into one batch per assignment run
// set; the provenance comes from the host's assignment record and loaded
// module bytes, never from the guest payload, so core can key the result to
// its assignment's own service identity. A result stays queued until the
// spool has admitted every part that formed a valid record; built parts keep
// the event ids they were first built with across spool retries.

const (
	// maxEdgePluginQueuedResults bounds the plugin-results retry queue, in
	// results across its queued batches. A batch already admitted (the head,
	// or the only pending item) is kept when it alone exceeds the bound; the
	// bound drops the oldest backlog behind that batch.
	maxEdgePluginQueuedResults = 8192
	// edgePluginResultsMaxPayloadBytes caps one spooled batch part, like a
	// telemetry batch record body.
	edgePluginResultsMaxPayloadBytes = edgeMetricsMaxPayloadBytes
)

var errPluginResultTooLarge = errors.New("plugin result exceeds the durable record body bound")

// SetEdgePluginResultSpool connects the plugin-results producer to the
// shared attributed lane owner. Call before Start; with a nil spool plugin results
// are held as they are without a grant.
func (p *PushLoop) SetEdgePluginResultSpool(sp *RecordSpool) {
	if sp != nil {
		sp.SetTrustProvider(p.EdgeRecordTrustSnapshot)
	}
	if p.server != nil && p.server.pluginManager != nil {
		p.server.pluginManager.admitInventoryBatch = p.admitPluginInventoryBatch
	}
	if sp == nil {
		p.edgePluginResultSpool = nil
		return
	}
	p.edgePluginResultSpool = sp
}

// admitPluginInventoryBatch durably spools one plugin-emitted camera/inventory
// descriptor batch under the serviceradar.plugin_results.batch standing grant.
// Return success to the guest only after every record part has reached the
// durable spool. Provenance and agent identity are exclusively host-stamped.
func (p *PushLoop) admitPluginInventoryBatch(signal PluginSignalInventoryBatch) error {
	capability := p.edgePluginResultsCapability(time.Now())
	if capability == nil {
		return errPluginInventoryBatchUnavailable
	}

	assignmentID := strings.TrimSpace(signal.AssignmentID)
	if assignmentID == "" || len(signal.CameraDescriptors) == 0 {
		return errPluginInventoryInvalidPayload
	}

	var agentID, partition string
	if p.server != nil && p.server.config != nil {
		agentID = strings.TrimSpace(p.server.config.AgentID)
		partition = strings.TrimSpace(p.server.config.Partition)
	}

	provenance := &edgev1.PluginResultProvenanceV1{
		AssignmentId:    assignmentID,
		PluginId:        strings.TrimSpace(signal.PluginID),
		PluginPackageId: strings.TrimSpace(signal.PackageID),
		PluginVersion:   strings.TrimSpace(signal.PackageVersion),
		ContentHash:     strings.TrimSpace(signal.ContentHash),
	}

	labels := map[string]string{
		"assignment_id": assignmentID,
	}
	if provenance.GetPluginId() != "" {
		labels["plugin_id"] = provenance.GetPluginId()
	}
	if name := strings.TrimSpace(signal.PluginName); name != "" {
		labels["plugin_name"] = name
	}
	if gen := strings.TrimSpace(signal.Generation); gen != "" {
		labels["generation"] = gen
	}
	if agentID != "" {
		labels["agent_id"] = agentID
	}
	if partition != "" {
		labels["partition"] = partition
	}

	schema := strings.TrimSpace(signal.Schema)
	if schema == "" {
		schema = pluginInventoryCameraDescriptorSchema
	}

	descriptors := make([]*edgev1.PluginContractPayloadV1, 0, len(signal.CameraDescriptors))
	for _, raw := range signal.CameraDescriptors {
		descriptors = append(descriptors, &edgev1.PluginContractPayloadV1{
			Schema:        schema,
			SchemaVersion: 1,
			PayloadJson:   append([]byte(nil), raw...),
		})
	}

	serviceName := firstNonEmptyPluginTelemetry(signal.PluginName, signal.PluginID, assignmentID, "plugin")
	observedAt := signal.ObservedAt
	if observedAt.IsZero() {
		observedAt = time.Now().UTC()
	}

	records, bodies, err := buildPluginInventoryBatchParts(
		provenance,
		descriptors,
		labels,
		serviceName,
		observedAt,
		capability,
	)
	if err != nil {
		return err
	}

	var prepared []edgePreparedRecord
	if err := prepareRecordParts(p.edgePluginResultSpool, records, bodies, &prepared); err != nil {
		return err
	}
	for i, record := range records {
		if err := prepared[i].append(p.edgePluginResultSpool, record, bodies[i]); err != nil {
			return err
		}
	}
	return nil
}

func buildPluginInventoryBatchParts(
	provenance *edgev1.PluginResultProvenanceV1,
	descriptors []*edgev1.PluginContractPayloadV1,
	labels map[string]string,
	serviceName string,
	observedAt time.Time,
	capability *edgev1.EdgeSignedCapabilityV1,
) ([]*edgev1.EdgeRecordV1, [][]byte, error) {
	var records []*edgev1.EdgeRecordV1
	var bodies [][]byte

	remaining := descriptors
	for len(remaining) > 0 {
		n, record, body, err := longestPluginInventoryDescriptorPrefix(
			provenance,
			remaining,
			labels,
			serviceName,
			observedAt,
			capability,
		)
		if err != nil {
			return nil, nil, err
		}
		if n == 0 {
			return nil, nil, errPluginInventoryBatchTooLarge
		}
		records = append(records, record)
		bodies = append(bodies, body)
		remaining = remaining[n:]
	}

	return records, bodies, nil
}

func longestPluginInventoryDescriptorPrefix(
	provenance *edgev1.PluginResultProvenanceV1,
	descriptors []*edgev1.PluginContractPayloadV1,
	labels map[string]string,
	serviceName string,
	observedAt time.Time,
	capability *edgev1.EdgeSignedCapabilityV1,
) (int, *edgev1.EdgeRecordV1, []byte, error) {
	limit := len(descriptors)
	// Fast upper bound estimate from raw JSON lengths so normal batches succeed
	// on the first encode without unnecessary bisection.
	budget := edgePluginResultsMaxPayloadBytes
	for i, d := range descriptors {
		budget -= len(d.GetPayloadJson()) + 64
		if budget < 0 {
			if i == 0 {
				limit = 1
			} else {
				limit = i
			}
			break
		}
	}

	bestN := 0
	var bestRecord *edgev1.EdgeRecordV1
	var bestBody []byte
	var lastErr error

	lo, hi := 1, limit
	for mid := limit; lo <= hi; mid = lo + (hi-lo)/2 {
		chunk := descriptors[:mid]
		item := &edgev1.WasmPluginResultItemV1{
			SchemaVersion:      1,
			Status:             edgev1.PluginResultStatus_PLUGIN_RESULT_STATUS_OK,
			Summary:            fmt.Sprintf("inventory batch (%d camera descriptors)", len(chunk)),
			Labels:             labels,
			ObservedAtUnixNano: observedAt.UnixNano(),
			ServiceName:        serviceName,
			ServiceType:        pluginInventoryBatchServiceType,
			CameraDescriptors:  chunk,
		}
		batch := &edgev1.WasmPluginResultBatchV1{
			Provenance: provenance,
			Results:    []*edgev1.WasmPluginResultItemV1{item},
		}
		record, body, err := pluginResultEdgeRecord(batch, capability)
		if err == nil {
			bestN, bestRecord, bestBody = mid, record, body
			lo = mid + 1
			continue
		}
		lastErr = err
		hi = mid - 1
	}

	if bestN == 0 {
		if lastErr != nil && !pluginResultHeadMiss(lastErr) {
			return 0, nil, nil, lastErr
		}
		return 0, nil, nil, errPluginInventoryBatchTooLarge
	}
	return bestN, bestRecord, bestBody, nil
}

// edgePluginResultsCapability is the current standing grant for the plugin
// results batch contract, or nil when plugin results must be held this cycle.
func (p *PushLoop) edgePluginResultsCapability(now time.Time) *edgev1.EdgeSignedCapabilityV1 {
	if p == nil || p.edgePluginResultSpool == nil {
		return nil
	}
	return p.currentEdgeOutputGrant(edgerecord.PluginResultsContractID, now)
}

// pluginResultEdgeItem is one provenance group of drained plugin results
// awaiting the spool.
type pluginResultEdgeItem struct {
	provenance  *edgev1.PluginResultProvenanceV1
	serviceName string
	results     []PluginResult
}

func (item pluginResultEdgeItem) count() int { return len(item.results) }

// pluginResultBuiltItem is one item expanded into its spooled parts.
type pluginResultBuiltItem struct {
	prepared []edgePreparedRecord
	item     pluginResultEdgeItem
	records  []*edgev1.EdgeRecordV1
	bodies   [][]byte
	next     int
}

// pluginResultEdgeQueue is the plugin-results bounded retry queue. Only the
// push loop goroutine touches it.
type pluginResultEdgeQueue struct {
	pending []pluginResultEdgeItem
	built   *pluginResultBuiltItem
}

func (q *pluginResultEdgeQueue) queuedResults() int {
	total := 0
	for _, item := range q.pending {
		total += item.count()
	}
	if q.built != nil {
		total += q.built.item.count()
	}
	return total
}

// enqueue adds items behind anything already queued, dropping the oldest
// backlog past the bound. The head item is never dropped for exceeding the
// bound on its own. It returns how many results the bound dropped.
func (q *pluginResultEdgeQueue) enqueue(items []pluginResultEdgeItem) (dropped int) {
	q.pending = append(q.pending, items...)
	for q.queuedResults() > maxEdgePluginQueuedResults && len(q.pending) > 1 {
		dropped += q.pending[0].count()
		q.pending = q.pending[1:]
	}
	return dropped
}

// spoolPluginResults packs and appends queued plugin results under capability
// until the queue drains or the spool refuses a part. It reports whether the
// spool admitted anything this cycle.
func (p *PushLoop) spoolPluginResults(capability *edgev1.EdgeSignedCapabilityV1, agentID, partition string) bool {
	q := &p.pluginResultsEdge
	sent := false
	for {
		if q.built == nil {
			if len(q.pending) == 0 {
				return sent
			}
			item := q.pending[0]
			built, dropped, err := p.buildPluginResultItem(item, capability, agentID, partition)
			p.dropEdgeTelemetry(edgeProducerPluginResults, edgeDropInvalidRecord, dropped)
			if err != nil {
				p.logger.Warn().Err(err).Str("assignment_id", item.provenance.GetAssignmentId()).
					Msg("Dropping plugin results that cannot form an edge record")
				if built == nil || len(built.records) == 0 {
					q.pending = q.pending[1:]
					continue
				}
			}
			q.pending = q.pending[1:]
			q.built = built
		}
		if !p.appendPluginResultBuilt(q.built) {
			return sent
		}
		sent = true
		q.built = nil
	}
}

// appendPluginResultBuilt appends a built item's remaining parts in order,
// stopping at the first refusal so a retry resumes at the same part under its
// original event id.
func (p *PushLoop) appendPluginResultBuilt(built *pluginResultBuiltItem) bool {
	if err := prepareRecordParts(p.edgePluginResultSpool, built.records, built.bodies, &built.prepared); err != nil {
		p.logger.Warn().Err(err).Msg("Record attribution unavailable; retaining pending records")
		return false
	}
	for built.next < len(built.records) {
		record := built.records[built.next]
		if err := built.prepared[built.next].append(p.edgePluginResultSpool, record, built.bodies[built.next]); err != nil {
			p.logger.Warn().Err(err).Msg("Failed to spool plugin result part; will retry")
			return false
		}
		built.next++
	}
	return true
}

// buildPluginResultItem converts one provenance group's host results into
// typed items and packs them into valid records. A result whose payload does
// not normalize becomes an UNKNOWN error result.
// A head result that cannot form a valid part for a size, row-ceiling, or
// record-bound reason is dropped alone (counted in dropped) and packing
// continues. A semantic batch refusal stops the group: parts already packed
// are returned so they spool, and the unpacked remainder is counted in dropped.
func (p *PushLoop) buildPluginResultItem(
	item pluginResultEdgeItem,
	capability *edgev1.EdgeSignedCapabilityV1,
	agentID string,
	partition string,
) (built *pluginResultBuiltItem, dropped int, err error) {
	converted := make([]*edgev1.WasmPluginResultItemV1, 0, len(item.results))
	for _, result := range item.results {
		converted = append(converted, p.convertPluginResult(result, agentID, partition))
	}

	built = &pluginResultBuiltItem{item: item}
	for len(converted) > 0 {
		n, record, body, packErr := longestPluginResultPrefix(item.provenance, converted, capability)
		if packErr != nil {
			dropped += len(converted)
			if len(built.records) == 0 {
				return nil, dropped, packErr
			}
			return built, dropped, packErr
		}
		if n == 0 {
			dropped++
			converted = converted[1:]
			continue
		}
		built.records = append(built.records, record)
		built.bodies = append(built.bodies, body)
		converted = converted[n:]
	}
	return built, dropped, nil
}

// longestPluginResultPrefix packs the longest prefix of results that forms
// one valid plugin results record under capability. A prefix of length zero
// and a nil error means the head result alone cannot form a part for a size,
// row-ceiling, or record-bound reason. Any other refusal, including a
// semantic batch refusal, is returned.
func longestPluginResultPrefix(
	provenance *edgev1.PluginResultProvenanceV1,
	results []*edgev1.WasmPluginResultItemV1,
	capability *edgev1.EdgeSignedCapabilityV1,
) (int, *edgev1.EdgeRecordV1, []byte, error) {
	limit := len(results)
	if maxRows := pluginResultMaxRows(capability); uint64(limit) > maxRows {
		limit = int(maxRows)
	}

	bestN := 0
	var bestRecord *edgev1.EdgeRecordV1
	var bestBody []byte
	var lastErr error
	lo, hi := 1, limit
	for lo <= hi {
		mid := lo + (hi-lo)/2
		batch := &edgev1.WasmPluginResultBatchV1{
			Provenance: provenance,
			Results:    results[:mid],
		}
		record, body, err := pluginResultEdgeRecord(batch, capability)
		if err == nil {
			bestN, bestRecord, bestBody = mid, record, body
			lo = mid + 1
			continue
		}
		lastErr = err
		hi = mid - 1
	}
	if bestN == 0 && lastErr != nil && !pluginResultHeadMiss(lastErr) {
		return 0, nil, nil, lastErr
	}
	return bestN, bestRecord, bestBody, nil
}

// pluginResultHeadMiss reports that the head result alone cannot form a part,
// so the caller drops it and keeps packing. Semantic refusals from
// ValidatePluginResultBatch are not misses: they fail the rest of the group.
func pluginResultHeadMiss(err error) bool {
	return errors.Is(err, errPluginResultTooLarge) ||
		errors.Is(err, edgerecord.ErrRecordTooLarge) ||
		errors.Is(err, edgerecord.ErrPayloadTooLarge)
}

func pluginResultMaxRows(capability *edgev1.EdgeSignedCapabilityV1) uint64 {
	claims := capability.GetProduction()
	return min(uint64(claims.GetMaxProjectedRowCount()),
		claims.GetMaxProjectedWriteBytes()/edgerecord.PluginResultsProjectedWriteBytesPerRecord)
}

func pluginResultEdgeRecord(
	batch *edgev1.WasmPluginResultBatchV1,
	capability *edgev1.EdgeSignedCapabilityV1,
) (*edgev1.EdgeRecordV1, []byte, error) {
	record, body, _, err := edgeBatchRecord(
		batch, capability, len(batch.GetResults()), pluginResultMaxRows(capability),
		edgerecord.PluginResultsProjectedWriteBytesPerRecord, errPluginResultTooLarge,
		edgerecord.ValidatePluginResultRecord,
	)
	return record, body, err
}

// groupPluginResults groups drained host results by their host-stamped
// provenance, preserving drain order within and across groups.
func groupPluginResults(results []PluginResult) []pluginResultEdgeItem {
	var items []pluginResultEdgeItem
	index := map[string]int{}
	for _, result := range results {
		provenance := &edgev1.PluginResultProvenanceV1{
			AssignmentId:    result.AssignmentID,
			PluginId:        result.PluginID,
			PluginPackageId: result.PackageID,
			PluginVersion:   result.PackageVersion,
			ContentHash:     result.ContentHash,
		}
		key := strings.Join([]string{
			provenance.GetAssignmentId(), provenance.GetPluginId(),
			provenance.GetPluginPackageId(), provenance.GetPluginVersion(),
			provenance.GetContentHash(), pluginServiceName(result),
		}, "\x00")
		if i, ok := index[key]; ok {
			items[i].results = append(items[i].results, result)
			continue
		}
		index[key] = len(items)
		items = append(items, pluginResultEdgeItem{
			provenance:  provenance,
			serviceName: pluginServiceName(result),
			results:     []PluginResult{result},
		})
	}
	return items
}

// convertPluginResult turns one host result into its typed item, starting
// from its normalized payload (host labels and acknowledgement list stamped,
// any embedded pre-cutover metrics dropped). A payload that does not
// normalize becomes an UNKNOWN error result.
func (p *PushLoop) convertPluginResult(
	result PluginResult,
	agentID string,
	partition string,
) *edgev1.WasmPluginResultItemV1 {
	payload, _, err := p.normalizePluginPayloadMap(result, agentID, partition)
	if err != nil {
		payload = decodePluginPayloadMap(p.buildPluginErrorPayload(result, err, agentID, partition))
	}
	return pluginResultItemFromPayload(payload, result)
}

func decodePluginPayloadMap(data []byte) map[string]interface{} {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	var payload map[string]interface{}
	if err := decoder.Decode(&payload); err != nil {
		return map[string]interface{}{"status": "UNKNOWN", "summary": "plugin result invalid"}
	}
	return payload
}
