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
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"
)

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

func (c *SNMPCollector) fetchGetOIDs(
	ctx context.Context,
	oidConfigs []*OIDConfig,
) (*pendingGetResults, error) {
	now := time.Now()
	configured := c.configuredOIDSet()
	oids := make([]string, len(oidConfigs))
	overrides := make(map[string]*OIDConfig)

	for i, oidConfig := range oidConfigs {
		reqOID := oidConfig.OID
		if c.supportsHC() && oidConfig.DataType == TypeCounter && !c.hcFallbackActive(oidConfig.OID, now) {
			if hcOID, ok := preferredHCOID(oidConfig.OID); ok && !configured[normalizeOID(hcOID)] {
				reqOID = hcOID
				overrides[hcOID] = oidConfig
			}
		}
		oids[i] = reqOID
	}

	// Get SNMP data
	results, err := c.client.Get(oids)
	if results == nil {
		results = make(map[string]interface{})
	}

	if len(overrides) > 0 && (err == nil || len(results) > 0 || onlyGetPDUErrors(err)) && !c.speedProbeInterrupted(ctx) {
		fallbackOIDs := make([]string, 0, len(overrides))
		fellBack := make(map[string]bool)
		for hcOID, origCfg := range overrides {
			val, present := results[hcOID]
			if present && isCounter64Value(val) {
				c.clearHCFallback(origCfg.OID)
				continue
			}
			if present {
				delete(results, hcOID)
			}
			fallbackOIDs = append(fallbackOIDs, origCfg.OID)
			fellBack[hcOID] = true
			c.markHCFallback(origCfg.OID, now)
		}

		if len(fallbackOIDs) > 0 {
			sort.Strings(fallbackOIDs)
			fallbackResults, fallbackErr := c.client.Get(fallbackOIDs)
			for oid, val := range fallbackResults {
				results[oid] = val
			}
			resolved := make(map[string]bool)
			for hcOID := range fellBack {
				if _, ok := fallbackResults[overrides[hcOID].OID]; ok || fallbackErr == nil {
					resolved[hcOID] = true
				}
			}
			err = dropOIDErrors(err, resolved)
			if fallbackErr != nil {
				err = errors.Join(err, fallbackErr)
			}
		}
	}

	pending := &pendingGetResults{
		results:   results,
		overrides: overrides,
	}

	if err != nil {
		return pending, fmt.Errorf("%w - %w", ErrSNMPGet, err)
	}

	return pending, nil
}

func (c *SNMPCollector) processGetResults(
	ctx context.Context,
	pending *pendingGetResults,
	tracker *pollCounterTracker,
) {
	if pending == nil || len(pending.results) == 0 {
		return
	}

	c.logger.Debug().
		Str("target_name", c.target.Name).
		Int("result_count", len(pending.results)).
		Msg("Successfully polled target, processing results")

	for _, oid := range c.orderGetResultOIDs(pending.results, pending.overrides) {
		oidConfig := pending.overrides[oid]
		if oidConfig == nil {
			oidConfig = c.findOIDConfig(oid)
		}
		if oidConfig == nil {
			c.logger.Error().
				Err(fmt.Errorf("%w %s", ErrNoOIDConfig, oid)).
				Str("oid", oid).
				Msg("Error processing result for OID")
			continue
		}
		if procErr := c.processValue(ctx, oidConfig, oid, oidConfig.Name, "", pending.results[oid], tracker); procErr != nil {
			c.logger.Error().
				Err(procErr).
				Str("oid", oid).
				Msg("Error processing result for OID")
		}
	}
}

func (c *SNMPCollector) orderGetResultOIDs(results map[string]interface{}, overrides map[string]*OIDConfig) []string {
	type orderedOID struct {
		oid      string
		priority int
	}

	items := make([]orderedOID, 0, len(results))
	for oid := range results {
		priority := 2
		cfg := overrides[oid]
		if cfg == nil {
			cfg = c.findOIDConfig(oid)
		}
		if cfg != nil {
			if oidMatchesColumn(cfg.OID, oidSysUpTime) || oidMatchesColumn(cfg.OID, oidColIfCounterDiscontinuity) {
				priority = -1
			} else {
				switch classifySpeedOID(cfg) {
				case speedKindHigh:
					priority = 0
				case speedKindLow:
					priority = 1
				case speedKindNone:
					priority = 2
				}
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

// fetchWalkOID walks one OID subtree, preferring the 64-bit HC equivalent when
// available on SNMPv2c/v3 and falling back to the 32-bit column otherwise.
func (c *SNMPCollector) fetchWalkOID(
	ctx context.Context,
	oidConfig *OIDConfig,
) ([]WalkResult, error) {
	now := time.Now()
	if c.supportsHC() && oidConfig.DataType == TypeCounter && !c.hcFallbackActive(oidConfig.OID, now) {
		if hcOID, ok := preferredHCOID(oidConfig.OID); ok && !c.configuredOIDSet()[normalizeOID(hcOID)] {
			rows, err := c.client.Walk(hcOID, oidConfig.walkRowLimit(), oidConfig.walkTimeout())
			if err != nil && (!isWalkBoundError(err) || len(rows) == 0) {
				return nil, fmt.Errorf("%w - %w", ErrSNMPWalk, err)
			}
			if len(rows) > 0 && allCounter64Rows(rows) {
				c.clearHCFallback(oidConfig.OID)
				if err != nil {
					c.logger.Warn().
						Err(err).
						Str("target_name", c.target.Name).
						Str("oid", hcOID).
						Int("row_count", len(rows)).
						Msg("SNMP walk stopped at a configured bound, using partial results")
				}
				return rows, nil
			}
			c.markHCFallback(oidConfig.OID, now)
			if c.speedProbeInterrupted(ctx) {
				return nil, nil
			}
		}
	}

	rows, err := c.client.Walk(oidConfig.OID, oidConfig.walkRowLimit(), oidConfig.walkTimeout())
	if err != nil {
		if !isWalkBoundError(err) {
			return nil, fmt.Errorf("%w - %w", ErrSNMPWalk, err)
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

	return rows, nil
}

func (c *SNMPCollector) processWalkRows(
	ctx context.Context,
	oidConfig *OIDConfig,
	rows []WalkResult,
	tracker *pollCounterTracker,
) {
	if len(rows) == 0 {
		return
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
}

func (c *SNMPCollector) supportsHC() bool {
	return c.target == nil || c.target.Version != Version1
}

func (c *SNMPCollector) configuredOIDSet() map[string]bool {
	if c.target == nil {
		return nil
	}
	set := make(map[string]bool, len(c.target.OIDs))
	for i := range c.target.OIDs {
		set[normalizeOID(c.target.OIDs[i].OID)] = true
	}
	return set
}

func preferredHCOID(oid string) (string, bool) {
	trimmed := strings.TrimSpace(oid)
	hasLeadingDot := strings.HasPrefix(trimmed, ".")
	norm := normalizeOID(trimmed)
	if norm == "" {
		return "", false
	}

	for col32, col64 := range ifMIB32To64CounterColumns() {
		if norm == col32 {
			if hasLeadingDot {
				return "." + col64, true
			}
			return col64, true
		}
		if strings.HasPrefix(norm, col32+".") {
			suffix := strings.TrimPrefix(norm, col32+".")
			if parsePositiveIntToken(suffix) > 0 {
				mapped := col64 + "." + suffix
				if hasLeadingDot {
					return "." + mapped, true
				}
				return mapped, true
			}
		}
	}

	return "", false
}

func isCounter64Value(v interface{}) bool {
	cv, ok := v.(CounterValue)
	return ok && cv.Width == 64
}

func leafErrors(err error) []error {
	var joined interface{ Unwrap() []error }
	if errors.As(err, &joined) {
		return joined.Unwrap()
	}
	return []error{err}
}

func onlyGetPDUErrors(err error) bool {
	if err == nil {
		return false
	}
	for _, leaf := range leafErrors(err) {
		var snmpErr *SNMPError
		if !errors.As(leaf, &snmpErr) || snmpErr.OID == "" || !errors.Is(leaf, ErrSNMPGet) {
			return false
		}
	}
	return true
}

func dropOIDErrors(err error, oids map[string]bool) error {
	if err == nil || len(oids) == 0 {
		return err
	}
	leaves := leafErrors(err)
	kept := make([]error, 0, len(leaves))
	for _, leaf := range leaves {
		var snmpErr *SNMPError
		if errors.As(leaf, &snmpErr) && oids[snmpErr.OID] {
			continue
		}
		kept = append(kept, leaf)
	}
	return errors.Join(kept...)
}

func allCounter64Rows(rows []WalkResult) bool {
	for i := range rows {
		if !isCounter64Value(rows[i].Value) {
			return false
		}
	}
	return true
}

func (c *SNMPCollector) hcFallbackActive(oid string, now time.Time) bool {
	norm := normalizeOID(oid)
	c.mu.RLock()
	defer c.mu.RUnlock()
	until, ok := c.hcFallbackAfter[norm]
	return ok && now.Before(until)
}

func (c *SNMPCollector) markHCFallback(oid string, now time.Time) {
	norm := normalizeOID(oid)
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.hcFallbackAfter == nil {
		c.hcFallbackAfter = make(map[string]time.Time)
	}
	c.hcFallbackAfter[norm] = now.Add(speedProbeTTL)
}

func (c *SNMPCollector) clearHCFallback(oid string) {
	norm := normalizeOID(oid)
	c.mu.Lock()
	defer c.mu.Unlock()
	delete(c.hcFallbackAfter, norm)
}
