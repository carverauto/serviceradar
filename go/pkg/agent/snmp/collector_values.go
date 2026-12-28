/*
 * Copyright 2025 Carver Automation Corporation.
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

package snmp

import (
	"context"
	"fmt"
	"time"
)

// processResult handles a single OID result.
func (c *SNMPCollector) processResult(ctx context.Context, oid string, value interface{}) error {
	return c.processResultWithTracker(ctx, oid, value, nil)
}

func (c *SNMPCollector) processResultWithTracker(
	ctx context.Context,
	oid string,
	value interface{},
	tracker *pollCounterTracker,
) error {
	oidConfig := c.findOIDConfig(oid)
	if oidConfig == nil {
		return fmt.Errorf("%w %s", ErrNoOIDConfig, oid)
	}

	return c.processValue(ctx, oidConfig, oid, oidConfig.Name, "", value, tracker)
}

// processWalkResult handles a single row discovered by a walk. Each row becomes
// its own series - the shared OID config only supplies the conversion rules, so
// the row's index has to be part of the name to keep rows from colliding in the
// aggregator and in the OID status map.
func (c *SNMPCollector) processWalkResult(ctx context.Context, oidConfig *OIDConfig, row *WalkResult) error {
	return c.processWalkResultWithTracker(ctx, oidConfig, row, nil)
}

func (c *SNMPCollector) processWalkResultWithTracker(
	ctx context.Context,
	oidConfig *OIDConfig,
	row *WalkResult,
	tracker *pollCounterTracker,
) error {
	return c.processValue(ctx, oidConfig, row.OID, walkPointName(oidConfig.Name, row.Index), row.Index, row.Value, tracker)
}

// walkPointName names a walked row's series after the configured OID name plus
// its row index.
func walkPointName(name, index string) string {
	if index == "" {
		return name
	}

	return name + walkIndexSeparator + index
}

// recordObservedMetadata updates cached interface speed and reset-anchor state
// from an explicitly polled reading before value conversion.
func (c *SNMPCollector) recordObservedMetadata(oidConfig *OIDConfig, index string, value interface{}, now time.Time) {
	if kind, speedIdx := classifySpeedReading(oidConfig, index); kind != speedKindNone && speedIdx > 0 {
		c.recordInterfaceSpeed(speedIdx, kind, value)
	}
	if oidMatchesColumn(oidConfig.OID, oidSysUpTime) {
		c.recordSysUpTime(value, now)
		return
	}
	if oidMatchesColumn(oidConfig.OID, oidColIfCounterDiscontinuity) {
		ifIdx := parsePositiveIntToken(index)
		if ifIdx == 0 {
			ifIdx = parseOIDColumnIndex(oidConfig.OID, oidColIfCounterDiscontinuity)
		}
		if ifIdx > 0 {
			c.recordDiscontinuityTime(ifIdx, value)
		}
	}
}

func (c *SNMPCollector) evaluateDeltaValue(
	oidConfig *OIDConfig,
	name, index string,
	converted interface{},
	counterWidth int,
	now time.Time,
) (finalValue interface{}, resetAnchor string, sysUpTimePtr, discontinuityPtr *uint32, emit bool) {
	_, counterIfIndex := classifyInterfaceCounter(oidConfig, index)
	var resetDetected bool
	resetAnchor, sysUpTimePtr, discontinuityPtr, resetDetected = c.counterResetState(counterIfIndex)

	c.mu.RLock()
	prevStatus, exists := c.status.OIDStatus[name]
	c.mu.RUnlock()

	if resetDetected || (prevStatus.ResetAnchor != "" && resetAnchor != "" && prevStatus.ResetAnchor != resetAnchor) {
		c.updateOIDStatus(name, &DataPoint{
			Value:       converted,
			Timestamp:   now,
			ResetAnchor: resetAnchor,
		})
		return nil, "", nil, nil, false
	}

	if !exists || prevStatus.LastValue == nil || prevStatus.LastUpdate.IsZero() {
		// First sample, just store it and wait for next poll to calculate rate
		c.updateOIDStatus(name, &DataPoint{
			Value:       converted,
			Timestamp:   now,
			ResetAnchor: resetAnchor,
		})
		return nil, "", nil, nil, false
	}

	elapsed := now.Sub(prevStatus.LastUpdate).Seconds()
	if elapsed <= 0 {
		// Avoid division by zero or negative time
		return nil, "", nil, nil, false
	}

	delta, ok := calculateDelta(prevStatus.LastValue, converted, counterWidth)
	if !ok {
		c.updateOIDStatus(name, &DataPoint{
			Value:       converted,
			Timestamp:   now,
			ResetAnchor: resetAnchor,
		})
		return nil, "", nil, nil, false
	}

	// Calculate per-second rate
	return delta / elapsed, resetAnchor, sysUpTimePtr, discontinuityPtr, true
}

// processValue converts one collected value and emits it as a data point. name
// is the series name to publish under: the OID name for a GET, or the OID name
// plus the row index for a walked row.
func (c *SNMPCollector) processValue(
	ctx context.Context,
	oidConfig *OIDConfig,
	actualOID, name, index string,
	value interface{},
	tracker *pollCounterTracker,
) error {
	now := time.Now()
	c.recordObservedMetadata(oidConfig, index, value, now)

	converted, err := c.convertValue(value, oidConfig)
	if err != nil {
		return fmt.Errorf("%w - %w", ErrSNMPConvert, err)
	}

	finalValue := converted
	var rawValue interface{}
	dataType := oidConfig.DataType
	isDelta := oidConfig.Delta
	kind := ""
	temporality := ""
	isMonotonic := false
	wireCounterWidth := counterWidth(value)
	pointCounterWidth := 0

	// Counter classification is behavioral: a reading is treated as a counter only
	// when the SNMP wire type is actually Counter32/Counter64 (carried as a
	// CounterValue), not solely on operator DataType config. A Gauge32 (a bare
	// uint64) mislabeled as a counter would otherwise be differenced/wrapped,
	// feeding garbage rates to the anomaly detector. Downgrade to gauge + warn so
	// the misconfiguration is visible instead of silently corrupting the series.
	if _, isWireCounter := value.(CounterValue); dataType == TypeCounter && !isWireCounter {
		c.logger.Warn().
			Str("oid", oidConfig.OID).
			Str("name", oidConfig.Name).
			Msg("OID configured as counter but SNMP wire type is not Counter32/Counter64; treating as gauge")

		dataType = TypeGauge
		isDelta = false
	}

	var maxCounterRatePerSecond float64
	var counterClass interfaceCounterClass
	var counterIfIndex int
	var resetAnchor string
	var sysUpTimePtr *uint32
	var discontinuityPtr *uint32

	if dataType == TypeCounter {
		rawValue = converted
		kind = counterKindSum
		temporality = counterTemporalityCumulative
		isMonotonic = true
		isDelta = false
		pointCounterWidth = wireCounterWidth

		counterClass, counterIfIndex = classifyInterfaceCounter(oidConfig, index)
		if counterClass != interfaceCounterNone && counterIfIndex > 0 {
			if speedBps := c.lookupInterfaceSpeed(counterIfIndex); speedBps > 0 {
				maxCounterRatePerSecond = computeMaxCounterRatePerSecond(counterClass, speedBps)
			}
		}
		resetAnchor, sysUpTimePtr, discontinuityPtr, _ = c.counterResetState(counterIfIndex)
	} else if oidConfig.Delta {
		var emit bool
		finalValue, resetAnchor, sysUpTimePtr, discontinuityPtr, emit = c.evaluateDeltaValue(
			oidConfig, name, index, converted, wireCounterWidth, now,
		)
		if !emit {
			return nil
		}
	}

	// Apply scaling if configured. Counters keep the raw cumulative integer;
	// downstream consumers use scale only for display/query-time conversion.
	if dataType != TypeCounter && oidConfig.Scale != 0 && oidConfig.Scale != 1.0 {
		if val, ok := toFloat64(finalValue); ok {
			finalValue = val * oidConfig.Scale
		}
	}

	if oidConfig.Delta && dataType != TypeCounter {
		dataType = TypeFloat
		isDelta = false
	}

	point := DataPoint{
		OIDName:                    name,
		OID:                        actualOID,
		OIDIndex:                   index,
		Value:                      finalValue,
		RawValue:                   rawValue,
		Timestamp:                  now,
		DataType:                   dataType,
		Scale:                      oidConfig.Scale,
		Delta:                      isDelta,
		Kind:                       kind,
		Temporality:                temporality,
		IsMonotonic:                isMonotonic,
		CounterWidth:               pointCounterWidth,
		MaxCounterRatePerSecond:    maxCounterRatePerSecond,
		ResetAnchor:                resetAnchor,
		SysUpTime:                  sysUpTimePtr,
		IfCounterDiscontinuityTime: discontinuityPtr,
	}

	// Update OID status
	c.updateOIDStatus(name, &point)

	select {
	case c.dataChan <- point:
		if tracker != nil && counterClass != interfaceCounterNone && counterIfIndex > 0 {
			tracker.record(counterIfIndex, oidConfig.IsWalk())
		}
		return nil
	case <-ctx.Done():
		return ctx.Err()
	case <-c.done:
		return ErrCollectorStopped
	}
}
