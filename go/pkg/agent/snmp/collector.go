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

	oidSysUpTime                 = "1.3.6.1.2.1.1.3.0"
	oidColIfSpeed                = "1.3.6.1.2.1.2.2.1.5"
	oidColIfHighSpeed            = "1.3.6.1.2.1.31.1.1.1.15"
	oidColIfCounterDiscontinuity = "1.3.6.1.2.1.31.1.1.1.19"
	ifSpeed32Sentinel            = uint64(0xFFFFFFFF)
	speedProbeTTL                = 15 * time.Minute
	rateHeadroomMultiplier       = 1.25
	bitsPerByte                  = 8.0
	minPacketBits                = 512.0
	mbpsToBps                    = uint64(1_000_000)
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

func ifMIBOctetCounterColumns() [4]string {
	return [4]string{
		"1.3.6.1.2.1.2.2.1.10",    // ifInOctets
		"1.3.6.1.2.1.2.2.1.16",    // ifOutOctets
		"1.3.6.1.2.1.31.1.1.1.6",  // ifHCInOctets
		"1.3.6.1.2.1.31.1.1.1.10", // ifHCOutOctets
	}
}

func ifMIB32To64CounterColumns() map[string]string {
	return map[string]string{
		"1.3.6.1.2.1.2.2.1.10":   "1.3.6.1.2.1.31.1.1.1.6",  // ifInOctets -> ifHCInOctets
		"1.3.6.1.2.1.2.2.1.16":   "1.3.6.1.2.1.31.1.1.1.10", // ifOutOctets -> ifHCOutOctets
		"1.3.6.1.2.1.2.2.1.11":   "1.3.6.1.2.1.31.1.1.1.7",  // ifInUcastPkts -> ifHCInUcastPkts
		"1.3.6.1.2.1.2.2.1.17":   "1.3.6.1.2.1.31.1.1.1.11", // ifOutUcastPkts -> ifHCOutUcastPkts
		"1.3.6.1.2.1.31.1.1.1.2": "1.3.6.1.2.1.31.1.1.1.8",  // ifInMulticastPkts -> ifHCInMulticastPkts
		"1.3.6.1.2.1.31.1.1.1.4": "1.3.6.1.2.1.31.1.1.1.12", // ifOutMulticastPkts -> ifHCOutMulticastPkts
		"1.3.6.1.2.1.31.1.1.1.3": "1.3.6.1.2.1.31.1.1.1.9",  // ifInBroadcastPkts -> ifHCInBroadcastPkts
		"1.3.6.1.2.1.31.1.1.1.5": "1.3.6.1.2.1.31.1.1.1.13", // ifOutBroadcastPkts -> ifHCOutBroadcastPkts
	}
}

func ifMIBPacketCounterColumns() [19]string {
	return [19]string{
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
		discontinuityTimes:  make(map[int]uint32),
		discontinuityResets: make(map[int]bool),
		hcFallbackAfter:     make(map[string]time.Time),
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

type pendingGetResults struct {
	results   map[string]interface{}
	overrides map[string]*OIDConfig
}

type pendingWalkResults struct {
	oidConfig *OIDConfig
	rows      []WalkResult
}

// pollTarget performs a single poll of all OIDs for the target. The target's
// SNMP session is open only for the duration of the poll.
func (c *SNMPCollector) pollTarget(ctx context.Context) error {
	if !c.sessions.acquire(ctx, c.done) {
		return nil
	}
	defer c.sessions.release()
	defer c.closeSession()

	c.beginPollResetState()

	getOIDs, walkOIDs := c.partitionOIDs()

	c.logger.Debug().
		Str("target_name", c.target.Name).
		Str("target_host", c.target.Host).
		Int("oid_count", len(c.target.OIDs)).
		Int("walk_oid_count", len(walkOIDs)).
		Msg("Polling target")

	var errs []error
	tracker := newPollCounterTracker()
	anySuccess := false

	walkHighSpeed, walkLowSpeed, walkOther := partitionWalkSpeedOIDs(walkOIDs)

	for _, oidConfig := range walkHighSpeed {
		rows, err := c.fetchWalkOID(ctx, oidConfig)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		if len(rows) > 0 {
			anySuccess = true
		}
		c.processWalkRows(ctx, oidConfig, rows, tracker)
	}

	for _, oidConfig := range walkLowSpeed {
		rows, err := c.fetchWalkOID(ctx, oidConfig)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		if len(rows) > 0 {
			anySuccess = true
		}
		c.processWalkRows(ctx, oidConfig, rows, tracker)
	}

	var getPending *pendingGetResults
	if len(getOIDs) > 0 {
		fetched, err := c.fetchGetOIDs(ctx, getOIDs)
		if fetched != nil && len(fetched.results) > 0 {
			anySuccess = true
			getPending = fetched
		}
		if err != nil {
			errs = append(errs, err)
		}
	}

	otherWalks := make([]pendingWalkResults, 0, len(walkOther))
	for _, oidConfig := range walkOther {
		rows, err := c.fetchWalkOID(ctx, oidConfig)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		if len(rows) > 0 {
			anySuccess = true
			otherWalks = append(otherWalks, pendingWalkResults{oidConfig: oidConfig, rows: rows})
		}
	}

	if anySuccess && !c.speedProbeInterrupted(ctx) && c.hasCountersOrDelta() {
		explicitSysUpTime, explicitWalkDiscont, explicitGetDiscont := c.recordExplicitResetAnchors(getPending, otherWalks)
		c.pollResetAnchors(ctx, getOIDs, walkOIDs, explicitSysUpTime, explicitWalkDiscont, explicitGetDiscont)
	}

	if getPending != nil {
		c.processGetResults(ctx, getPending, tracker)
	}

	for i := range otherWalks {
		c.processWalkRows(ctx, otherWalks[i].oidConfig, otherWalks[i].rows, tracker)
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
	if point.ResetAnchor != "" {
		status.ResetAnchor = point.ResetAnchor
	}

	c.status.OIDStatus[oidName] = status
}

// GetStatus returns the current status of the collector.
func (c *SNMPCollector) GetStatus() TargetStatus {
	c.mu.RLock()
	defer c.mu.RUnlock()

	return c.status
}

func (c *SNMPCollector) findOIDConfig(oid string) *OIDConfig {
	for _, cfg := range c.target.OIDs {
		if cfg.OID == oid {
			return &cfg
		}
	}

	return nil
}
