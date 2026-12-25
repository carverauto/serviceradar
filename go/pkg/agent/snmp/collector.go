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

// Package snmp pkg/agent/snmp/collector.go

package snmp

import (
	"context"
	"errors"
	"fmt"
	"math"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

const (
	defaultByteBuffer               = 1024
	defaultDataChanBufferMultiplier = 2
	// defaultWalkChanBufferRows is the results-channel budget for a walked OID.
	// A GET contributes one value per poll, a walk one per discovered row.
	defaultWalkChanBufferRows    = 64
	counterKindSum               = "sum"
	counterTemporalityCumulative = "cumulative"
	maxCounter32                 = uint64(1<<32 - 1)
	// TargetAvailableMetric is the point each poll emits for its target: 1 when
	// every OID was polled, 0 with the poll's error when one failed.
	TargetAvailableMetric = "snmp_target_available"
	// walkIndexSeparator suffixes a walked row's OID index onto the configured
	// OID name. It reuses the existing "name::label" series-identity convention
	// (see ifHCInOctets::ifindex:7), so every row of a table gets its own series
	// and the index survives into the metric envelope as a tag.
	walkIndexSeparator = "::index:"
	// maxOpenSessions bounds how many targets of one service hold an open SNMP
	// session at once. A session is a UDP socket on an ephemeral port plus
	// gosnmp's 64 KiB receive buffer, and it is open only while its target is
	// being polled. The bound keeps a burst of polls, or many unresponsive
	// targets waiting out their retries, well inside a stock Linux ephemeral
	// port range (32768-60999); polls past it wait for a free session.
	maxOpenSessions = 8192

	oidColIfSpeed                     = "1.3.6.1.2.1.2.2.1.5"
	oidColIfHighSpeed                 = "1.3.6.1.2.1.31.1.1.1.15"
	ifSpeed32Sentinel                 = uint64(0xFFFFFFFF)
	speedProbeTTL                     = 15 * time.Minute
	rateHeadroomMultiplier            = 1.25
	bitsPerByte                       = 8.0
	minPacketBits                     = 512.0
	mbpsToBps                         = uint64(1_000_000)
	maxConsecutivePollGetLeafFailures = 2
)

type speedKind uint8

const (
	speedKindNone speedKind = iota
	speedKindLow
	speedKindHigh
)

type interfaceCounterClass uint8

const (
	interfaceCounterNone interfaceCounterClass = iota
	interfaceCounterOctets
	interfaceCounterPackets
)

var ifMIBOctetCounterColumns = []string{
	"1.3.6.1.2.1.2.2.1.10",    // ifInOctets
	"1.3.6.1.2.1.2.2.1.16",    // ifOutOctets
	"1.3.6.1.2.1.31.1.1.1.6",  // ifHCInOctets
	"1.3.6.1.2.1.31.1.1.1.10", // ifHCOutOctets
}

var ifMIBPacketCounterColumns = []string{
	"1.3.6.1.2.1.2.2.1.11",    // ifInUcastPkts
	"1.3.6.1.2.1.2.2.1.12",    // ifInNUcastPkts
	"1.3.6.1.2.1.2.2.1.13",    // ifInDiscards
	"1.3.6.1.2.1.2.2.1.14",    // ifInErrors
	"1.3.6.1.2.1.2.2.1.15",    // ifInUnknownProtos
	"1.3.6.1.2.1.2.2.1.17",    // ifOutUcastPkts
	"1.3.6.1.2.1.2.2.1.18",    // ifOutNUcastPkts
	"1.3.6.1.2.1.2.2.1.19",    // ifOutDiscards
	"1.3.6.1.2.1.2.2.1.20",    // ifOutErrors
	"1.3.6.1.2.1.31.1.1.1.2",  // ifInMulticastPkts
	"1.3.6.1.2.1.31.1.1.1.3",  // ifInBroadcastPkts
	"1.3.6.1.2.1.31.1.1.1.4",  // ifOutMulticastPkts
	"1.3.6.1.2.1.31.1.1.1.5",  // ifOutBroadcastPkts
	"1.3.6.1.2.1.31.1.1.1.7",  // ifHCInUcastPkts
	"1.3.6.1.2.1.31.1.1.1.8",  // ifHCInMulticastPkts
	"1.3.6.1.2.1.31.1.1.1.9",  // ifHCInBroadcastPkts
	"1.3.6.1.2.1.31.1.1.1.11", // ifHCOutUcastPkts
	"1.3.6.1.2.1.31.1.1.1.12", // ifHCOutMulticastPkts
	"1.3.6.1.2.1.31.1.1.1.13", // ifHCOutBroadcastPkts
}

// sessionSlots bounds the SNMP sessions open at once across the collectors that
// share it. A nil sessionSlots does not bound.
type sessionSlots chan struct{}

func newSessionSlots(n int) sessionSlots {
	return make(sessionSlots, n)
}

// acquire waits for a free session and reports false if ctx or done ends first.
func (s sessionSlots) acquire(ctx context.Context, done <-chan struct{}) bool {
	if s == nil {
		return true
	}

	select {
	case s <- struct{}{}:
		return true
	case <-ctx.Done():
		return false
	case <-done:
		return false
	}
}

func (s sessionSlots) release() {
	if s != nil {
		<-s
	}
}

// newCollector creates a new SNMP collector for a target. sessions bounds the
// sessions it may hold open together with the other collectors sharing it.
func newCollector(target *Target, log logger.Logger, sessions sessionSlots) (Collector, error) {
	if err := validateTarget(target); err != nil {
		return nil, fmt.Errorf("%w %w", ErrInvalidTargetConfig, err)
	}

	client, err := newSNMPClient(target)
	if err != nil {
		return nil, fmt.Errorf("%w %w", ErrSNMPConnect, err)
	}

	collector := &SNMPCollector{
		target:   target,
		client:   client,
		sessions: sessions,
		dataChan: make(chan DataPoint, dataChanBuffer(target)),
		done:     make(chan struct{}),
		status: TargetStatus{
			OIDStatus: make(map[string]OIDStatus),
		},
		interfaceSpeeds:     make(map[int]interfaceSpeedEntry),
		probeInterfaceSpeed: true,
		bufferPool: &sync.Pool{
			New: func() interface{} {
				return make([]byte, 0, defaultByteBuffer)
			},
		},
		logger: log,
	}

	return collector, nil
}

// dataChanBuffer sizes the results channel for a target. A GET-mode OID yields a
// single value per poll, while a walked OID yields one per discovered row, so a
// walk is budgeted a larger share to keep the poll loop from stalling on a full
// channel between drains. Get-only targets keep their previous buffer size.
func dataChanBuffer(target *Target) int {
	buffer := 1

	for i := range target.OIDs {
		if target.OIDs[i].IsWalk() {
			buffer += defaultWalkChanBufferRows

			continue
		}

		buffer += defaultDataChanBufferMultiplier
	}

	return buffer
}

// Start implements the Collector interface. It opens nothing: each poll opens
// the target's SNMP session and closes it when the poll ends, so a target holds
// a socket only while it is being polled.
func (c *SNMPCollector) Start(ctx context.Context) error {
	go c.collect(ctx)

	return nil
}

// Stop implements the Collector interface.
func (c *SNMPCollector) Stop() error {
	c.closeOnce.Do(func() {
		close(c.done)

		if err := c.client.Close(); err != nil {
			c.logger.Error().
				Err(err).
				Str("target_name", c.target.Name).
				Msg("Error closing SNMP client")
		}
	})

	return nil
}

// GetResults implements the Collector interface.
func (c *SNMPCollector) GetResults() <-chan DataPoint {
	return c.dataChan
}

// collect runs the main collection loop.
func (c *SNMPCollector) collect(ctx context.Context) {
	ticker := time.NewTicker(time.Duration(c.target.Interval))
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-c.done:
			return
		case <-ticker.C:
			if err := c.pollTarget(ctx); err != nil {
				c.logger.Error().
					Err(err).
					Str("target_name", c.target.Name).
					Msg("Error collecting from target")
			}
		}
	}
}

// pollTarget performs a single poll of all OIDs for the target. The target's
// SNMP session is open only for the duration of the poll.
func (c *SNMPCollector) pollTarget(ctx context.Context) error {
	if !c.sessions.acquire(ctx, c.done) {
		return nil
	}
	defer c.sessions.release()
	defer c.closeSession()

	getOIDs, walkOIDs := c.partitionOIDs()

	c.logger.Debug().
		Str("target_name", c.target.Name).
		Str("target_host", c.target.Host).
		Int("oid_count", len(c.target.OIDs)).
		Int("walk_oid_count", len(walkOIDs)).
		Msg("Polling target")

	var errs []error
	tracker := newPollCounterTracker()

	walkHighSpeed, walkLowSpeed, walkOther := partitionWalkSpeedOIDs(walkOIDs)

	for _, oidConfig := range walkHighSpeed {
		if err := c.pollWalkOIDWithTracker(ctx, oidConfig, tracker); err != nil {
			errs = append(errs, err)
		}
	}

	for _, oidConfig := range walkLowSpeed {
		if err := c.pollWalkOIDWithTracker(ctx, oidConfig, tracker); err != nil {
			errs = append(errs, err)
		}
	}

	if len(getOIDs) > 0 {
		if err := c.pollGetOIDsWithTracker(ctx, getOIDs, tracker); err != nil {
			errs = append(errs, err)
		}
	}

	for _, oidConfig := range walkOther {
		if err := c.pollWalkOIDWithTracker(ctx, oidConfig, tracker); err != nil {
			errs = append(errs, err)
		}
	}

	c.maybeProbeInterfaceSpeed(ctx, tracker)

	if len(errs) > 0 {
		err := errors.Join(errs...)
		c.updateStatus(false, err.Error())

		return errors.Join(err, c.emitAvailability(ctx, false, err.Error()))
	}

	c.updateStatus(true, "")

	return c.emitAvailability(ctx, true, "")
}

// emitAvailability sends the poll's TargetAvailableMetric point, so a failed
// poll's error reaches the edge records with the target's other readings.
func (c *SNMPCollector) emitAvailability(ctx context.Context, available bool, errorMsg string) error {
	value := 0.0
	if available {
		value = 1.0
	}

	point := DataPoint{
		OIDName:   TargetAvailableMetric,
		Value:     value,
		RawValue:  available,
		Timestamp: time.Now(),
		DataType:  TypeBoolean,
		Scale:     1,
		Kind:      "gauge",
		Error:     errorMsg,
	}

	select {
	case c.dataChan <- point:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	case <-c.done:
		return ErrCollectorStopped
	}
}

// partitionOIDs splits the target's OIDs into the ones fetched in a single GET
// batch and the ones walked individually.
func (c *SNMPCollector) partitionOIDs() (getOIDs, walkOIDs []*OIDConfig) {
	getOIDs = make([]*OIDConfig, 0, len(c.target.OIDs))
	walkOIDs = make([]*OIDConfig, 0, len(c.target.OIDs))

	for i := range c.target.OIDs {
		oidConfig := &c.target.OIDs[i]

		if oidConfig.IsWalk() {
			walkOIDs = append(walkOIDs, oidConfig)

			continue
		}

		getOIDs = append(getOIDs, oidConfig)
	}

	return getOIDs, walkOIDs
}

// pollGetOIDs retrieves every GET-mode OID for the target.
func (c *SNMPCollector) pollGetOIDs(ctx context.Context, oidConfigs []*OIDConfig) error {
	return c.pollGetOIDsWithTracker(ctx, oidConfigs, nil)
}

func (c *SNMPCollector) pollGetOIDsWithTracker(
	ctx context.Context,
	oidConfigs []*OIDConfig,
	tracker *pollCounterTracker,
) error {
	oids := make([]string, len(oidConfigs))
	for i, oidConfig := range oidConfigs {
		oids[i] = oidConfig.OID
	}

	// Get SNMP data
	results, err := c.client.Get(oids)
	if err != nil && len(results) == 0 && len(oids) > 1 {
		if _, isImpl := c.client.(*SNMPClientImpl); !isImpl {
			results, err = c.pollGetSplitFallback(ctx, oids, err)
		}
	}

	if len(results) > 0 {
		c.logger.Debug().
			Str("target_name", c.target.Name).
			Int("result_count", len(results)).
			Msg("Successfully polled target, processing results")

		for _, oid := range c.orderGetResultOIDs(results) {
			if procErr := c.processResultWithTracker(ctx, oid, results[oid], tracker); procErr != nil {
				c.logger.Error().
					Err(procErr).
					Str("oid", oid).
					Msg("Error processing result for OID")
			}
		}
	}

	if err != nil {
		return fmt.Errorf("%w - %w", ErrSNMPGet, err)
	}

	return nil
}

func (c *SNMPCollector) pollGetSplitFallback(
	ctx context.Context,
	oids []string,
	initialErr error,
) (map[string]interface{}, error) {
	allResults := make(map[string]interface{})
	var errs []error
	consecutiveLeafFailures := 0
	aborted := false

	var splitAndFetch func(subOIDs []string)
	var fetchHalf func(subOIDs []string)

	fetchHalf = func(subOIDs []string) {
		if len(subOIDs) == 0 || aborted {
			return
		}

		select {
		case <-ctx.Done():
			errs = append(errs, ctx.Err())
			aborted = true
			return
		case <-c.done:
			errs = append(errs, ErrCollectorStopped)
			aborted = true
			return
		default:
		}

		res, subErr := c.client.Get(subOIDs)
		if len(res) > 0 {
			for oid, val := range res {
				allResults[oid] = val
			}
			consecutiveLeafFailures = 0
		}

		if subErr == nil {
			if len(res) == 0 {
				consecutiveLeafFailures = 0
			}
			return
		}

		if len(res) > 0 {
			errs = append(errs, subErr)
			return
		}

		if len(subOIDs) == 1 {
			errs = append(errs, subErr)
			if len(allResults) == 0 {
				consecutiveLeafFailures++
				if consecutiveLeafFailures >= maxConsecutivePollGetLeafFailures {
					aborted = true
				}
			}
			return
		}

		splitAndFetch(subOIDs)
	}

	splitAndFetch = func(subOIDs []string) {
		mid := len(subOIDs) / 2
		fetchHalf(subOIDs[:mid])
		if !aborted {
			fetchHalf(subOIDs[mid:])
		}
	}

	splitAndFetch(oids)

	if len(errs) > 0 {
		joined := errors.Join(errs...)
		if len(allResults) == 0 {
			return nil, joined
		}
		return allResults, joined
	}

	if len(allResults) == 0 {
		return nil, initialErr
	}

	return allResults, nil
}

func (c *SNMPCollector) orderGetResultOIDs(results map[string]interface{}) []string {
	type orderedOID struct {
		oid      string
		priority int
	}

	items := make([]orderedOID, 0, len(results))
	for oid := range results {
		priority := 2
		if cfg := c.findOIDConfig(oid); cfg != nil {
			switch classifySpeedOID(cfg) {
			case speedKindHigh:
				priority = 0
			case speedKindLow:
				priority = 1
			}
		}
		items = append(items, orderedOID{oid: oid, priority: priority})
	}

	sort.Slice(items, func(i, j int) bool {
		if items[i].priority != items[j].priority {
			return items[i].priority < items[j].priority
		}
		return items[i].oid < items[j].oid
	})

	ordered := make([]string, len(items))
	for i := range items {
		ordered[i] = items[i].oid
	}
	return ordered
}

// pollWalkOID walks one OID subtree and emits a data point per discovered row.
func (c *SNMPCollector) pollWalkOID(ctx context.Context, oidConfig *OIDConfig) error {
	return c.pollWalkOIDWithTracker(ctx, oidConfig, nil)
}

func (c *SNMPCollector) pollWalkOIDWithTracker(
	ctx context.Context,
	oidConfig *OIDConfig,
	tracker *pollCounterTracker,
) error {
	rows, err := c.client.Walk(oidConfig.OID, oidConfig.walkRowLimit(), oidConfig.walkTimeout())
	if err != nil {
		if !isWalkBoundError(err) {
			return fmt.Errorf("%w - %w", ErrSNMPWalk, err)
		}

		// The walk stopped at one of its bounds; the rows it did collect are
		// still valid, so report the truncation and keep them.
		c.logger.Warn().
			Err(err).
			Str("target_name", c.target.Name).
			Str("oid", oidConfig.OID).
			Int("row_count", len(rows)).
			Msg("SNMP walk stopped at a configured bound, using partial results")
	}

	c.logger.Debug().
		Str("target_name", c.target.Name).
		Str("oid", oidConfig.OID).
		Int("row_count", len(rows)).
		Msg("Successfully walked target OID, processing rows")

	// Process each row
	for i := range rows {
		if err := c.processWalkResultWithTracker(ctx, oidConfig, &rows[i], tracker); err != nil {
			c.logger.Error().
				Err(err).
				Str("oid", rows[i].OID).
				Msg("Error processing result for OID")
		}
	}

	return nil
}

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

	return c.processValueWithTracker(ctx, oidConfig, oidConfig.Name, "", value, tracker)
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
	return c.processValueWithTracker(ctx, oidConfig, walkPointName(oidConfig.Name, row.Index), row.Index, row.Value, tracker)
}

// walkPointName names a walked row's series after the configured OID name plus
// its row index.
func walkPointName(name, index string) string {
	if index == "" {
		return name
	}

	return name + walkIndexSeparator + index
}

// processValue converts one collected value and emits it as a data point. name
// is the series name to publish under: the OID name for a GET, or the OID name
// plus the row index for a walked row.
func (c *SNMPCollector) processValue(
	ctx context.Context, oidConfig *OIDConfig, name, index string, value interface{}) error {
	return c.processValueWithTracker(ctx, oidConfig, name, index, value, nil)
}

func (c *SNMPCollector) processValueWithTracker(
	ctx context.Context,
	oidConfig *OIDConfig,
	name, index string,
	value interface{},
	tracker *pollCounterTracker,
) error {
	if kind, speedIdx := classifySpeedReading(oidConfig, index); kind != speedKindNone && speedIdx > 0 {
		c.recordInterfaceSpeed(speedIdx, kind, value)
	}

	converted, err := c.convertValue(value, oidConfig)
	if err != nil {
		return fmt.Errorf("%w - %w", ErrSNMPConvert, err)
	}

	now := time.Now()
	finalValue := converted
	var rawValue interface{}
	dataType := oidConfig.DataType
	isDelta := oidConfig.Delta
	kind := ""
	temporality := ""
	isMonotonic := false
	counterWidth := counterWidth(value)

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

	if dataType == TypeCounter {
		rawValue = converted
		kind = counterKindSum
		temporality = counterTemporalityCumulative
		isMonotonic = true
		isDelta = false

		counterClass, counterIfIndex = classifyInterfaceCounter(oidConfig, index)
		if counterClass != interfaceCounterNone && counterIfIndex > 0 {
			if speedBps := c.lookupInterfaceSpeed(counterIfIndex); speedBps > 0 {
				maxCounterRatePerSecond = computeMaxCounterRatePerSecond(counterClass, speedBps)
			}
		}
	} else if oidConfig.Delta {
		c.mu.RLock()
		prevStatus, exists := c.status.OIDStatus[name]
		c.mu.RUnlock()

		if exists && prevStatus.LastValue != nil && !prevStatus.LastUpdate.IsZero() {
			elapsed := now.Sub(prevStatus.LastUpdate).Seconds()
			if elapsed > 0 {
				delta, ok := calculateDelta(prevStatus.LastValue, converted, counterWidth)
				if !ok {
					c.updateOIDStatus(name, &DataPoint{
						Value:     converted,
						Timestamp: now,
					})

					return nil
				}

				// Calculate per-second rate
				finalValue = delta / elapsed
			} else {
				// Avoid division by zero or negative time
				return nil
			}
		} else {
			// First sample, just store it and wait for next poll to calculate rate
			c.updateOIDStatus(name, &DataPoint{
				Value:     converted,
				Timestamp: now,
			})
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
		OIDName:                 name,
		OIDIndex:                index,
		Value:                   finalValue,
		RawValue:                rawValue,
		Timestamp:               now,
		DataType:                dataType,
		Scale:                   oidConfig.Scale,
		Delta:                   isDelta,
		Kind:                    kind,
		Temporality:             temporality,
		IsMonotonic:             isMonotonic,
		CounterWidth:            counterWidth,
		MaxCounterRatePerSecond: maxCounterRatePerSecond,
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

func calculateDelta(prev, current interface{}, width int) (float64, bool) {
	p, okP := toUint64(prev)
	c, okC := toUint64(current)
	if !okP || !okC {
		return 0, false
	}

	if c >= p {
		return float64(c - p), true
	}

	if width == 32 && p <= maxCounter32 {
		return float64((maxCounter32 - p) + c + 1), true
	}

	return 0, false
}

func toFloat64(v interface{}) (float64, bool) {
	switch val := v.(type) {
	case CounterValue:
		return float64(val.Value), true
	case float64:
		return val, true
	case uint64:
		return float64(val), true
	case int64:
		return float64(val), true
	case uint32:
		return float64(val), true
	case int32:
		return float64(val), true
	case int:
		return float64(val), true
	default:
		return 0, false
	}
}

func toUint64(v interface{}) (uint64, bool) {
	switch val := v.(type) {
	case CounterValue:
		return val.Value, true
	case uint64:
		return val, true
	case uint32:
		return uint64(val), true
	case int64:
		if val < 0 {
			return 0, false
		}

		return uint64(val), true
	case int32:
		if val < 0 {
			return 0, false
		}

		return uint64(val), true
	case int:
		if val < 0 {
			return 0, false
		}

		return uint64(val), true
	case float64:
		if val < 0 || val != float64(uint64(val)) {
			return 0, false
		}

		return uint64(val), true
	default:
		return 0, false
	}
}

func counterWidth(v interface{}) int {
	if counter, ok := v.(CounterValue); ok {
		return counter.Width
	}

	return 0
}

// convertValue converts an SNMP value based on the OID configuration.
func (c *SNMPCollector) convertValue(value interface{}, config *OIDConfig) (interface{}, error) {
	switch config.DataType {
	case TypeCounter:
		return c.convertCounter(value)
	case TypeGauge:
		return c.convertGauge(value)
	case TypeBoolean:
		return c.convertBoolean(value)
	case TypeBytes:
		return c.convertBytes(value)
	case TypeString:
		return c.convertString(value)
	case TypeFloat:
		return c.convertFloat(value)
	default:
		return nil, fmt.Errorf("%w %v", ErrUnsupportedDataType, config.DataType)
	}
}

// closeSession closes the poll's SNMP session.
func (c *SNMPCollector) closeSession() {
	if err := c.client.Close(); err != nil {
		c.logger.Debug().
			Err(err).
			Str("target_name", c.target.Name).
			Msg("Error closing SNMP session")
	}
}

// updateStatus updates the collector's status.
func (c *SNMPCollector) updateStatus(available bool, errorMsg string) {
	c.mu.Lock()
	defer c.mu.Unlock()

	c.status.Available = available
	c.status.LastPoll = time.Now()
	c.status.Error = errorMsg
}

// updateOIDStatus updates the status for a specific OID.
func (c *SNMPCollector) updateOIDStatus(oidName string, point *DataPoint) {
	c.mu.Lock()
	defer c.mu.Unlock()

	status := c.status.OIDStatus[oidName]
	status.LastValue = point.Value
	status.LastUpdate = point.Timestamp

	c.status.OIDStatus[oidName] = status
}

// GetStatus returns the current status of the collector.
func (c *SNMPCollector) GetStatus() TargetStatus {
	c.mu.RLock()
	defer c.mu.RUnlock()

	return c.status
}

// convertCounter converts a counter value to a uint64.
func (*SNMPCollector) convertCounter(value interface{}) (uint64, error) {
	switch v := value.(type) {
	case CounterValue:
		return v.Value, nil
	case uint64:
		return v, nil
	case uint32:
		return uint64(v), nil
	case int64:
		if v < 0 {
			return 0, fmt.Errorf("%w: negative value", ErrInvalidCounterType)
		}

		return uint64(v), nil
	case int32:
		if v < 0 {
			return 0, fmt.Errorf("%w: negative value", ErrInvalidCounterType)
		}

		return uint64(v), nil
	case float64:
		if v < 0 {
			return 0, fmt.Errorf("%w: negative value", ErrInvalidCounterType)
		}

		return uint64(v), nil
	default:
		return 0, fmt.Errorf("%w: %T", ErrInvalidCounterType, value)
	}
}

func (*SNMPCollector) convertFloat(value interface{}) (float64, error) {
	switch v := value.(type) {
	case float64:
		return v, nil
	case float32:
		return float64(v), nil
	case int64:
		return float64(v), nil
	case int32:
		return float64(v), nil
	case uint64:
		return float64(v), nil
	case uint32:
		return float64(v), nil
	default:
		return 0, fmt.Errorf("%w: %T", ErrInvalidFloatType, value)
	}
}

func (c *SNMPCollector) findOIDConfig(oid string) *OIDConfig {
	for _, cfg := range c.target.OIDs {
		if cfg.OID == oid {
			return &cfg
		}
	}

	return nil
}

// convertGauge converts a gauge value to a float64.
func (*SNMPCollector) convertGauge(value interface{}) (float64, error) {
	switch v := value.(type) {
	case uint64:
		return float64(v), nil
	case int64:
		return float64(v), nil
	case float64:
		return v, nil
	case uint32:
		return float64(v), nil
	case int32:
		return float64(v), nil
	case int:
		return float64(v), nil
	default:
		return 0, fmt.Errorf("%w %T", ErrInvalidGaugeType, value)
	}
}

// convertBoolean converts a boolean value to a bool.
func (*SNMPCollector) convertBoolean(value interface{}) (bool, error) {
	switch v := value.(type) {
	case int:
		return v != 0, nil
	case bool:
		return v, nil
	default:
		return false, fmt.Errorf("%w %T", ErrInvalidBooleanType, value)
	}
}

// convertBytes converts a byte value to a uint64.

func (*SNMPCollector) convertBytes(value interface{}) (uint64, error) {
	switch v := value.(type) {
	case uint64:
		return v, nil
	case uint32:
		return uint64(v), nil
	case int64:
		if v < 0 {
			return 0, fmt.Errorf("%w: negative value", ErrInvalidBytesType)
		}

		return uint64(v), nil
	default:
		return 0, fmt.Errorf("%w %T", ErrInvalidBytesType, value)
	}
}

// convertString converts a string value to a string.
func (*SNMPCollector) convertString(value interface{}) (string, error) {
	switch v := value.(type) {
	case []byte:
		return string(v), nil
	case string:
		return v, nil
	default:
		return "", fmt.Errorf("%w %T", ErrInvalidStringType, value)
	}
}

type pollCounterTracker struct {
	byIndex map[int]bool // true if any counter for this ifIndex came from ModeWalk
}

func newPollCounterTracker() *pollCounterTracker {
	return &pollCounterTracker{
		byIndex: make(map[int]bool),
	}
}

func (t *pollCounterTracker) record(ifIndex int, fromWalk bool) {
	if t == nil || ifIndex <= 0 {
		return
	}
	if existing, ok := t.byIndex[ifIndex]; !ok || (fromWalk && !existing) {
		t.byIndex[ifIndex] = fromWalk
	}
}

func partitionWalkSpeedOIDs(walkOIDs []*OIDConfig) (highSpeed, lowSpeed, other []*OIDConfig) {
	for _, oidConfig := range walkOIDs {
		switch classifySpeedOID(oidConfig) {
		case speedKindHigh:
			highSpeed = append(highSpeed, oidConfig)
		case speedKindLow:
			lowSpeed = append(lowSpeed, oidConfig)
		default:
			other = append(other, oidConfig)
		}
	}
	return highSpeed, lowSpeed, other
}

func normalizeOID(oid string) string {
	return strings.TrimPrefix(strings.TrimSpace(oid), ".")
}

func oidMatchesColumn(oid, column string) bool {
	normOID := normalizeOID(oid)
	normCol := normalizeOID(column)
	if normOID == "" || normCol == "" {
		return false
	}
	return normOID == normCol || strings.HasPrefix(normOID, normCol+".")
}

func classifySpeedOID(oidConfig *OIDConfig) speedKind {
	if oidConfig == nil {
		return speedKindNone
	}

	if oidMatchesColumn(oidConfig.OID, oidColIfHighSpeed) {
		return speedKindHigh
	}
	if oidMatchesColumn(oidConfig.OID, oidColIfSpeed) {
		return speedKindLow
	}

	if class, _ := classifyInterfaceCounter(oidConfig, ""); class != interfaceCounterNone {
		return speedKindNone
	}

	baseName := oidConfig.Name
	if idx := strings.Index(baseName, "::"); idx >= 0 {
		baseName = baseName[:idx]
	}
	switch baseName {
	case "ifHighSpeed":
		return speedKindHigh
	case "ifSpeed":
		return speedKindLow
	default:
		return speedKindNone
	}
}

func classifySpeedReading(oidConfig *OIDConfig, index string) (speedKind, int) {
	kind := classifySpeedOID(oidConfig)
	if kind == speedKindNone {
		return speedKindNone, 0
	}

	if index != "" {
		return kind, parsePositiveIntToken(index)
	}

	switch kind {
	case speedKindHigh:
		if oidMatchesColumn(oidConfig.OID, oidColIfHighSpeed) {
			return kind, parseOIDColumnIndex(oidConfig.OID, oidColIfHighSpeed)
		}
	case speedKindLow:
		if oidMatchesColumn(oidConfig.OID, oidColIfSpeed) {
			return kind, parseOIDColumnIndex(oidConfig.OID, oidColIfSpeed)
		}
	}

	if ifIdx := parseIfIndexFromName(oidConfig.Name); ifIdx > 0 {
		return kind, ifIdx
	}

	return kind, parseLastArcPositiveInt(oidConfig.OID)
}

func classifyInterfaceCounter(oidConfig *OIDConfig, index string) (interfaceCounterClass, int) {
	if oidConfig == nil {
		return interfaceCounterNone, 0
	}

	for _, col := range ifMIBOctetCounterColumns {
		if oidMatchesColumn(oidConfig.OID, col) {
			if index != "" {
				return interfaceCounterOctets, parsePositiveIntToken(index)
			}
			return interfaceCounterOctets, parseOIDColumnIndex(oidConfig.OID, col)
		}
	}

	for _, col := range ifMIBPacketCounterColumns {
		if oidMatchesColumn(oidConfig.OID, col) {
			if index != "" {
				return interfaceCounterPackets, parsePositiveIntToken(index)
			}
			return interfaceCounterPackets, parseOIDColumnIndex(oidConfig.OID, col)
		}
	}

	return interfaceCounterNone, 0
}

func computeMaxCounterRatePerSecond(class interfaceCounterClass, speedBps uint64) float64 {
	if speedBps == 0 {
		return 0
	}

	var rate float64
	switch class {
	case interfaceCounterOctets:
		rate = (float64(speedBps) / bitsPerByte) * rateHeadroomMultiplier
	case interfaceCounterPackets:
		rate = (float64(speedBps) / minPacketBits) * rateHeadroomMultiplier
	default:
		return 0
	}

	if math.IsNaN(rate) || math.IsInf(rate, 0) || rate <= 0 {
		return 0
	}

	return rate
}

func (c *SNMPCollector) recordInterfaceSpeed(ifIndex int, kind speedKind, rawValue interface{}) {
	if ifIndex <= 0 || kind == speedKindNone {
		return
	}

	rawVal, ok := toUint64(rawValue)
	if !ok || rawVal == 0 {
		return
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	if c.interfaceSpeeds == nil {
		c.interfaceSpeeds = make(map[int]interfaceSpeedEntry)
	}

	entry := c.interfaceSpeeds[ifIndex]
	switch kind {
	case speedKindHigh:
		if rawVal > math.MaxUint64/mbpsToBps {
			entry.highSpeedBps = math.MaxUint64
		} else {
			entry.highSpeedBps = rawVal * mbpsToBps
		}
	case speedKindLow:
		if rawVal >= ifSpeed32Sentinel {
			return
		}
		entry.speedBps = rawVal
	}

	c.interfaceSpeeds[ifIndex] = entry
}

func (c *SNMPCollector) lookupInterfaceSpeed(ifIndex int) uint64 {
	if ifIndex <= 0 {
		return 0
	}

	c.mu.RLock()
	defer c.mu.RUnlock()

	entry, ok := c.interfaceSpeeds[ifIndex]
	if !ok {
		return 0
	}

	if entry.highSpeedBps > 0 {
		return entry.highSpeedBps
	}

	return entry.speedBps
}

func (c *SNMPCollector) hasPositiveHighSpeed(ifIndex int) bool {
	if ifIndex <= 0 {
		return false
	}

	c.mu.RLock()
	defer c.mu.RUnlock()

	entry, ok := c.interfaceSpeeds[ifIndex]
	return ok && entry.highSpeedBps > 0
}

func (c *SNMPCollector) maybeProbeInterfaceSpeed(ctx context.Context, tracker *pollCounterTracker) {
	if !c.probeInterfaceSpeed || tracker == nil || len(tracker.byIndex) == 0 {
		return
	}

	select {
	case <-ctx.Done():
		return
	case <-c.done:
		return
	default:
	}

	missing := make([]int, 0, len(tracker.byIndex))
	anyWalkMissing := false
	for ifIdx, fromWalk := range tracker.byIndex {
		if c.lookupInterfaceSpeed(ifIdx) == 0 {
			missing = append(missing, ifIdx)
			if fromWalk {
				anyWalkMissing = true
			}
		}
	}
	if len(missing) == 0 {
		return
	}
	sort.Ints(missing)

	if !c.claimSpeedProbeSlot(time.Now()) {
		return
	}

	if anyWalkMissing {
		c.probeInterfaceSpeedByWalk(missing)
		return
	}

	c.probeInterfaceSpeedByGet(missing)
}

func (c *SNMPCollector) claimSpeedProbeSlot(now time.Time) bool {
	c.mu.Lock()
	defer c.mu.Unlock()

	if !c.lastSpeedProbeAt.IsZero() && now.Sub(c.lastSpeedProbeAt) < speedProbeTTL {
		return false
	}

	c.lastSpeedProbeAt = now
	return true
}

func (c *SNMPCollector) probeInterfaceSpeedByWalk(missing []int) {
	targetName := ""
	var version SNMPVersion
	if c.target != nil {
		targetName = c.target.Name
		version = c.target.Version
	}

	if version != Version1 {
		rows, err := c.client.Walk("."+oidColIfHighSpeed, defaultWalkMaxRows, defaultWalkTimeout)
		if err != nil && c.logger != nil {
			c.logger.Debug().
				Err(err).
				Str("target_name", targetName).
				Msg("Best-effort ifHighSpeed walk probe failed")
		}
		for i := range rows {
			ifIdx := parsePositiveIntToken(rows[i].Index)
			if ifIdx == 0 {
				ifIdx = parseOIDColumnIndex(rows[i].OID, oidColIfHighSpeed)
			}
			if ifIdx > 0 {
				c.recordInterfaceSpeed(ifIdx, speedKindHigh, rows[i].Value)
			}
		}
	}

	needLowSpeed := false
	for _, ifIdx := range missing {
		if !c.hasPositiveHighSpeed(ifIdx) {
			needLowSpeed = true
			break
		}
	}
	if !needLowSpeed {
		return
	}

	rows, err := c.client.Walk("."+oidColIfSpeed, defaultWalkMaxRows, defaultWalkTimeout)
	if err != nil && c.logger != nil {
		c.logger.Debug().
			Err(err).
			Str("target_name", targetName).
			Msg("Best-effort ifSpeed walk probe failed")
	}
	for i := range rows {
		ifIdx := parsePositiveIntToken(rows[i].Index)
		if ifIdx == 0 {
			ifIdx = parseOIDColumnIndex(rows[i].OID, oidColIfSpeed)
		}
		if ifIdx > 0 {
			c.recordInterfaceSpeed(ifIdx, speedKindLow, rows[i].Value)
		}
	}
}

func (c *SNMPCollector) probeInterfaceSpeedByGet(missing []int) {
	targetName := ""
	var version SNMPVersion
	if c.target != nil {
		targetName = c.target.Name
		version = c.target.Version
	}

	if version != Version1 {
		highOIDs := make([]string, len(missing))
		for i, ifIdx := range missing {
			highOIDs[i] = "." + oidColIfHighSpeed + "." + strconv.Itoa(ifIdx)
		}
		results, err := c.client.Get(highOIDs)
		if err != nil && c.logger != nil {
			c.logger.Debug().
				Err(err).
				Str("target_name", targetName).
				Msg("Best-effort ifHighSpeed get probe failed")
		}
		for oid, val := range results {
			if ifIdx := parseOIDColumnIndex(oid, oidColIfHighSpeed); ifIdx > 0 {
				c.recordInterfaceSpeed(ifIdx, speedKindHigh, val)
			}
		}
	}

	lowOIDs := make([]string, 0, len(missing))
	for _, ifIdx := range missing {
		if !c.hasPositiveHighSpeed(ifIdx) {
			lowOIDs = append(lowOIDs, "."+oidColIfSpeed+"."+strconv.Itoa(ifIdx))
		}
	}
	if len(lowOIDs) == 0 {
		return
	}

	results, err := c.client.Get(lowOIDs)
	if err != nil && c.logger != nil {
		c.logger.Debug().
			Err(err).
			Str("target_name", targetName).
			Msg("Best-effort ifSpeed get probe failed")
	}
	for oid, val := range results {
		if ifIdx := parseOIDColumnIndex(oid, oidColIfSpeed); ifIdx > 0 {
			c.recordInterfaceSpeed(ifIdx, speedKindLow, val)
		}
	}
}

func parsePositiveIntToken(token string) int {
	token = strings.TrimSpace(token)
	if token == "" || strings.Contains(token, ".") {
		return 0
	}
	val, err := strconv.Atoi(token)
	if err != nil || val <= 0 {
		return 0
	}
	return val
}

func parseOIDColumnIndex(oid, column string) int {
	normOID := normalizeOID(oid)
	normCol := normalizeOID(column)
	if !strings.HasPrefix(normOID, normCol+".") {
		return 0
	}
	suffix := strings.TrimPrefix(normOID, normCol+".")
	return parsePositiveIntToken(suffix)
}

func parseIfIndexFromName(name string) int {
	idx := strings.Index(name, "::")
	if idx < 0 {
		return 0
	}
	suffix := name[idx+2:]
	for _, prefix := range []string{"ifindex:", "index:"} {
		if rest, ok := strings.CutPrefix(suffix, prefix); ok {
			return parsePositiveIntToken(rest)
		}
	}
	return 0
}

func parseLastArcPositiveInt(oid string) int {
	norm := normalizeOID(oid)
	if norm == "" {
		return 0
	}
	lastDot := strings.LastIndexByte(norm, '.')
	if lastDot < 0 {
		return parsePositiveIntToken(norm)
	}
	return parsePositiveIntToken(norm[lastDot+1:])
}
