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

func (c *SNMPCollector) hasCountersOrDelta() bool {
	if c.target == nil {
		return false
	}
	for i := range c.target.OIDs {
		if c.target.OIDs[i].DataType == TypeCounter || c.target.OIDs[i].Delta {
			return true
		}
	}
	return false
}

func (c *SNMPCollector) beginPollResetState() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.sysUpTimeReset = false
	c.sysUpTimeObserved = false
	clear(c.discontinuityResets)
	clear(c.discontinuityObserved)
}

func toUint32(v interface{}) (uint32, bool) {
	u, ok := toUint64(v)
	if !ok || u > math.MaxUint32 {
		return 0, false
	}
	return uint32(u), true
}

func (c *SNMPCollector) recordSysUpTime(raw interface{}, now time.Time) bool {
	ticks, ok := toUint32(raw)
	if !ok {
		return false
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	c.sysUpTimeObserved = true
	if !c.hasSysUpTime {
		c.hasSysUpTime = true
		c.lastSysUpTime = ticks
		c.sysUpTimeAnchor = now.Unix() - int64(ticks/100)
		c.sysUpTimeReset = false
		return true
	}

	if ticks < c.lastSysUpTime {
		newAnchor := now.Unix() - int64(ticks/100)
		if newAnchor == c.sysUpTimeAnchor {
			newAnchor++
		}
		c.sysUpTimeAnchor = newAnchor
		c.sysUpTimeReset = true
	}
	c.lastSysUpTime = ticks
	return true
}

func (c *SNMPCollector) recordDiscontinuityTime(ifIndex int, raw interface{}) bool {
	if ifIndex <= 0 {
		return false
	}
	ticks, ok := toUint32(raw)
	if !ok {
		return false
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	if c.discontinuityTimes == nil {
		c.discontinuityTimes = make(map[int]uint32)
	}
	if c.discontinuityResets == nil {
		c.discontinuityResets = make(map[int]bool)
	}
	if c.discontinuityObserved == nil {
		c.discontinuityObserved = make(map[int]bool)
	}

	if prev, exists := c.discontinuityTimes[ifIndex]; exists && ticks != prev {
		c.discontinuityResets[ifIndex] = true
	}
	c.discontinuityTimes[ifIndex] = ticks
	c.discontinuityObserved[ifIndex] = true
	return true
}

func (c *SNMPCollector) counterResetState(ifIndex int) (anchor string, sysUpTimePtr, discontPtr *uint32, resetDetected bool) {
	c.mu.RLock()
	defer c.mu.RUnlock()

	parts := make([]string, 0, 2)
	missing := false
	if c.hasSysUpTime {
		parts = append(parts, "sysUpTime:"+strconv.FormatInt(c.sysUpTimeAnchor, 10))
		if c.sysUpTimeObserved {
			val := c.lastSysUpTime
			sysUpTimePtr = &val
			resetDetected = c.sysUpTimeReset
		} else {
			missing = true
		}
	}
	if ifIndex > 0 {
		if val, ok := c.discontinuityTimes[ifIndex]; ok {
			parts = append(parts, "ifCounterDiscontinuityTime:"+strconv.FormatUint(uint64(val), 10))
			if c.discontinuityObserved[ifIndex] {
				v := val
				discontPtr = &v
				resetDetected = resetDetected || c.discontinuityResets[ifIndex]
			} else {
				missing = true
			}
		}
	}
	if len(parts) > 0 && (!missing || resetDetected) {
		anchor = strings.Join(parts, ";")
	}
	return anchor, sysUpTimePtr, discontPtr, resetDetected
}

func (c *SNMPCollector) recordExplicitResetAnchors(
	getPending *pendingGetResults,
	otherWalks []pendingWalkResults,
) (gotSysUpTime, gotWalkDiscont bool, explicitGetDiscont map[int]bool) {
	now := time.Now()
	explicitGetDiscont = make(map[int]bool)

	if getPending != nil {
		for oid, val := range getPending.results {
			if oidMatchesColumn(oid, oidSysUpTime) {
				c.recordSysUpTime(val, now)
				gotSysUpTime = true
			} else if ifIdx := parseOIDColumnIndex(oid, oidColIfCounterDiscontinuity); ifIdx > 0 {
				c.recordDiscontinuityTime(ifIdx, val)
				explicitGetDiscont[ifIdx] = true
			}
		}
	}

	for i := range otherWalks {
		if !oidMatchesColumn(otherWalks[i].oidConfig.OID, oidColIfCounterDiscontinuity) {
			continue
		}
		gotWalkDiscont = true
		for j := range otherWalks[i].rows {
			ifIdx := parsePositiveIntToken(otherWalks[i].rows[j].Index)
			if ifIdx == 0 {
				ifIdx = parseOIDColumnIndex(otherWalks[i].rows[j].OID, oidColIfCounterDiscontinuity)
			}
			if ifIdx > 0 {
				c.recordDiscontinuityTime(ifIdx, otherWalks[i].rows[j].Value)
			}
		}
	}

	return gotSysUpTime, gotWalkDiscont, explicitGetDiscont
}

func (c *SNMPCollector) shouldProbeSysUpTime(now time.Time) bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.sysUpTimeProbeAfter.IsZero() || !now.Before(c.sysUpTimeProbeAfter)
}

func (c *SNMPCollector) setSysUpTimeProbeBackoff(until time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.sysUpTimeProbeAfter = until
}

func (c *SNMPCollector) shouldProbeDiscontinuity(now time.Time) bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.discontinuityProbeAfter.IsZero() || !now.Before(c.discontinuityProbeAfter)
}

func (c *SNMPCollector) pollResetAnchors(
	ctx context.Context,
	getOIDs, walkOIDs []*OIDConfig,
	explicitSysUpTime, explicitWalkDiscont bool,
	explicitGetDiscont map[int]bool,
) {
	now := time.Now()
	targetName := ""
	if c.target != nil {
		targetName = c.target.Name
	}

	if !explicitSysUpTime && !c.speedProbeInterrupted(ctx) && c.shouldProbeSysUpTime(now) {
		c.probeSysUpTime(now, targetName)
	}

	if !c.supportsHC() || explicitWalkDiscont || c.speedProbeInterrupted(ctx) || !c.shouldProbeDiscontinuity(now) {
		return
	}

	if hasWalkInterfaceCounter(walkOIDs) {
		c.probeWalkDiscontinuity(now, targetName)
		return
	}

	c.probeGetDiscontinuity(getOIDs, explicitGetDiscont, now, targetName)
}

func (c *SNMPCollector) probeSysUpTime(now time.Time, targetName string) {
	results, err := c.client.Get([]string{"." + oidSysUpTime})
	if err != nil && c.logger != nil {
		c.logger.Debug().
			Err(err).
			Str("target_name", targetName).
			Msg("Best-effort sysUpTime probe failed")
	}
	found := false
	for oid, val := range results {
		if oidMatchesColumn(oid, oidSysUpTime) {
			found = c.recordSysUpTime(val, now)
			break
		}
	}
	switch {
	case found:
		c.setSysUpTimeProbeBackoff(time.Time{})
	case !c.sysUpTimeProven():
		c.setSysUpTimeProbeBackoff(now.Add(speedProbeTTL))
	}
}

func hasWalkInterfaceCounter(walkOIDs []*OIDConfig) bool {
	for _, oidConfig := range walkOIDs {
		if oidConfig.DataType != TypeCounter && !oidConfig.Delta {
			continue
		}
		if class, _ := classifyInterfaceCounter(oidConfig, ""); class != interfaceCounterNone {
			return true
		}
	}
	return false
}

func (c *SNMPCollector) probeWalkDiscontinuity(now time.Time, targetName string) {
	rows, err := c.client.Walk("."+oidColIfCounterDiscontinuity, defaultWalkMaxRows, defaultWalkTimeout)
	if err != nil && c.logger != nil {
		c.logger.Debug().
			Err(err).
			Str("target_name", targetName).
			Msg("Best-effort ifCounterDiscontinuityTime walk probe failed")
	}
	recorded := 0
	for i := range rows {
		ifIdx := parsePositiveIntToken(rows[i].Index)
		if ifIdx == 0 {
			ifIdx = parseOIDColumnIndex(rows[i].OID, oidColIfCounterDiscontinuity)
		}
		if c.recordDiscontinuityTime(ifIdx, rows[i].Value) {
			recorded++
		}
	}
	c.finishDiscontinuityProbe(recorded, now)
}

func (c *SNMPCollector) probeGetDiscontinuity(
	getOIDs []*OIDConfig,
	explicitGetDiscont map[int]bool,
	now time.Time,
	targetName string,
) {
	indexSet := make(map[int]struct{})
	for _, oidConfig := range getOIDs {
		if oidConfig.DataType != TypeCounter && !oidConfig.Delta {
			continue
		}
		class, ifIdx := classifyInterfaceCounter(oidConfig, "")
		if class != interfaceCounterNone && ifIdx > 0 && !explicitGetDiscont[ifIdx] {
			indexSet[ifIdx] = struct{}{}
		}
	}
	if len(indexSet) == 0 {
		return
	}

	indices := make([]int, 0, len(indexSet))
	for ifIdx := range indexSet {
		indices = append(indices, ifIdx)
	}
	sort.Ints(indices)

	discontOIDs := make([]string, len(indices))
	for i, ifIdx := range indices {
		discontOIDs[i] = "." + oidColIfCounterDiscontinuity + "." + strconv.Itoa(ifIdx)
	}

	results, err := c.client.Get(discontOIDs)
	if err != nil && c.logger != nil {
		c.logger.Debug().
			Err(err).
			Str("target_name", targetName).
			Msg("Best-effort ifCounterDiscontinuityTime get probe failed")
	}
	recorded := 0
	for oid, val := range results {
		if c.recordDiscontinuityTime(parseOIDColumnIndex(oid, oidColIfCounterDiscontinuity), val) {
			recorded++
		}
	}
	c.finishDiscontinuityProbe(recorded, now)
}

func (c *SNMPCollector) sysUpTimeProven() bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.hasSysUpTime
}

func (c *SNMPCollector) finishDiscontinuityProbe(recorded int, now time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	switch {
	case recorded > 0:
		c.discontinuityProbeAfter = time.Time{}
	case len(c.discontinuityTimes) == 0:
		c.discontinuityProbeAfter = now.Add(speedProbeTTL)
	}
}
