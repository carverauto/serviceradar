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
	"errors"
	"strings"
	"time"
)

var errPluginTelemetryUnavailable = errors.New("plugin telemetry spool or grant unavailable")

// Return success to the guest only after every part has reached the durable lane.
// Guests may replay a partially admitted batch using their original event IDs.
func (p *PushLoop) admitPluginTelemetry(signal PluginSignalTelemetry) error {
	capability := p.edgeTelemetryCapability(time.Now())
	if capability == nil {
		return errPluginTelemetryUnavailable
	}
	item := telemetryEdgeItem{producerType: "plugin", producerID: pluginTelemetryProducerID(signal), batch: signal.Batch}
	built, filtered, err := buildTelemetryItem(item, capability)
	if err != nil {
		return err
	}
	if filtered != 0 {
		return errPluginTelemetryInvalidPayload
	}
	return p.appendTelemetryBuilt(built)
}

// pluginTelemetryProducerID is the host-stamped telemetry producer id of a
// signal: its assignment, else its plugin.
func pluginTelemetryProducerID(signal PluginSignalTelemetry) string {
	clean := strings.TrimSpace(signal.AssignmentID)
	if clean == "" {
		clean = strings.TrimSpace(signal.PluginID)
	}
	if clean == "" {
		clean = unknownTelemetrySource
	}
	return clean
}

// queueAndSpoolTelemetry queues drained telemetry items and spools the queue
// under the telemetry batch grant, or holds it until one is held.
func (p *PushLoop) queueAndSpoolTelemetry(producer edgeProducer, queue *telemetryEdgeQueue, items []telemetryEdgeItem) bool {
	capability := p.edgeTelemetryCapability(time.Now())
	reason := edgeDropRetryBufferFull
	if capability == nil {
		reason = edgeDropAwaitingGrant
	}
	if dropped := queue.enqueue(items); dropped > 0 {
		p.dropEdgeTelemetry(producer, reason, dropped)
	}
	if capability == nil {
		p.holdForGrant(producer)
		return false
	}
	return p.spoolTelemetry(producer, queue, capability)
}
