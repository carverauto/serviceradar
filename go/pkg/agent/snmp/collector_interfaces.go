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
	"math"
	"sort"
	"strconv"
	"strings"
	"time"
)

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
		case speedKindNone:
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

	return speedKindNone
}

func classifySpeedReading(oidConfig *OIDConfig, index string) (speedKind, int) {
	kind := classifySpeedOID(oidConfig)
	if kind == speedKindNone {
		return speedKindNone, 0
	}

	if index != "" {
		return kind, parsePositiveIntToken(index)
	}

	if kind == speedKindHigh {
		return kind, parseOIDColumnIndex(oidConfig.OID, oidColIfHighSpeed)
	}

	return kind, parseOIDColumnIndex(oidConfig.OID, oidColIfSpeed)
}

func classifyInterfaceCounter(oidConfig *OIDConfig, index string) (interfaceCounterClass, int) {
	if oidConfig == nil {
		return interfaceCounterNone, 0
	}

	for _, col := range ifMIBOctetCounterColumns() {
		if oidMatchesColumn(oidConfig.OID, col) {
			if index != "" {
				return interfaceCounterOctets, parsePositiveIntToken(index)
			}
			return interfaceCounterOctets, parseOIDColumnIndex(oidConfig.OID, col)
		}
	}

	for _, col := range ifMIBPacketCounterColumns() {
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
	case interfaceCounterNone:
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
	case speedKindNone:
		return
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
	if tracker == nil || len(tracker.byIndex) == 0 || c.speedProbeInterrupted(ctx) {
		return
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
		c.probeInterfaceSpeedByWalk(ctx, missing)
		return
	}

	c.probeInterfaceSpeedByGet(ctx, missing)
}

func (c *SNMPCollector) speedProbeInterrupted(ctx context.Context) bool {
	select {
	case <-ctx.Done():
		return true
	case <-c.done:
		return true
	default:
		return false
	}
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

func (c *SNMPCollector) probeInterfaceSpeedByWalk(ctx context.Context, missing []int) {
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
	if !needLowSpeed || c.speedProbeInterrupted(ctx) {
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

func (c *SNMPCollector) probeInterfaceSpeedByGet(ctx context.Context, missing []int) {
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
	if len(lowOIDs) == 0 || c.speedProbeInterrupted(ctx) {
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
