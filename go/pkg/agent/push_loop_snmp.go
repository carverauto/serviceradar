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

package agent

import (
	"context"
	"strconv"
	"strings"
	"time"

	snmpchecker "github.com/carverauto/serviceradar/go/pkg/agent/snmp"
)

type snmpMetricResult struct {
	Target   string
	Host     string
	HostName string
	Metric   string
	OID      string
	// A complete walk suffix, including every part of a composite index.
	// GETs have no walk index, even when the instance OID ends in a positive number.
	OIDIndex                   string
	Value                      interface{}
	RawValue                   interface{}
	Timestamp                  time.Time
	DataType                   string
	Scale                      float64
	Delta                      bool
	Kind                       string
	Temporality                string
	IsMonotonic                bool
	CounterWidth               int
	MaxCounterRatePerSecond    float64
	ResetAnchor                string
	SysUpTime                  *uint32
	IfCounterDiscontinuityTime *uint32
	IfIndex                    *int
	InterfaceUID               string
	// Collecting profile UUID, copied from the pushed SNMPConfig. Metadata
	// only: device_snmp_facts uses it for provenance, and it must not become a
	// series-key tag.
	ProfileID string
	// Poll failure of a target availability point, whole.
	Error string
}

// pushSNMPMetrics drains the SNMP readings onto the edge spool under the metrics
// grant, or holds them until one is held.
func (p *PushLoop) pushSNMPMetrics(ctx context.Context) bool {
	p.server.mu.RLock()
	snmpSvc := p.server.snmpService
	p.server.mu.RUnlock()

	if snmpSvc == nil || !snmpSvc.IsEnabled() {
		return false
	}

	// 1. Get metadata (HostIP, OID configs)
	statuses, err := snmpSvc.GetTargetStatuses(ctx)
	if err != nil {
		p.logger.Warn().Err(err).Msg("Failed to get SNMP target status for metadata")
		return false
	}

	// 2. Drain buffered metrics
	metrics, err := snmpSvc.DrainMetrics(ctx)
	if err != nil {
		p.logger.Warn().Err(err).Msg("Failed to drain SNMP metrics")
		return false
	}

	// 3. Build results for all drained points
	results := p.buildSNMPDrainedResults(statuses, metrics, snmpSvc.GetProfileID())

	capability := p.edgeMetricsCapability(time.Now())
	if capability == nil {
		holdEdgeMetrics(p, snmpEdgeMetrics(), &p.snmpEdge, results)
		return false
	}
	return spoolEdgeMetrics(p, snmpEdgeMetrics(), &p.snmpEdge, results, capability)
}

func (p *PushLoop) buildSNMPDrainedResults(
	statuses map[string]snmpchecker.TargetStatus,
	metrics map[string][]snmpchecker.DataPoint,
	profileID string,
) []snmpMetricResult {
	results := make([]snmpMetricResult, 0)

	for key, points := range metrics {
		parts := strings.SplitN(key, "|", 2)
		if len(parts) != 2 {
			continue
		}
		targetName := parts[0]
		oidName := parts[1]

		status, ok := statuses[targetName]
		if !ok {
			continue
		}

		oidConfigs := make(map[string]snmpchecker.OIDConfig)
		if status.Target != nil {
			for _, oid := range status.Target.OIDs {
				oidConfigs[oid.Name] = oid
			}
		}

		oidConfig, ok := lookupOIDConfig(oidConfigs, oidName)
		oidValue := ""
		dataType := ""
		scale := 1.0
		delta := false
		if ok {
			oidValue = oidConfig.OID
			dataType = string(oidConfig.DataType)
			scale = oidConfig.Scale
			delta = oidConfig.Delta
		}

		metricName, _, _ := strings.Cut(oidName, "::")

		for _, point := range points {
			pointDataType := dataType
			if point.DataType != "" {
				pointDataType = string(point.DataType)
			}

			pointScale := scale
			if point.Scale != 0 {
				pointScale = point.Scale
			}

			pointDelta := delta
			if !point.Delta {
				pointDelta = false
			}

			pointOID := strings.TrimSpace(point.OID)
			if pointOID == "" {
				pointOID = instanceOID(oidValue, point.OIDIndex)
			}
			ifIndex := ifIndexForSNMPPoint(pointOID, point.OIDIndex)

			result := snmpMetricResult{
				Target:                     targetName,
				Host:                       status.HostIP,
				HostName:                   status.HostName,
				Metric:                     metricName,
				OID:                        pointOID,
				OIDIndex:                   point.OIDIndex,
				Value:                      point.Value,
				RawValue:                   point.RawValue,
				Timestamp:                  point.Timestamp,
				DataType:                   pointDataType,
				Scale:                      pointScale,
				Delta:                      pointDelta,
				Kind:                       point.Kind,
				Temporality:                point.Temporality,
				IsMonotonic:                point.IsMonotonic,
				CounterWidth:               point.CounterWidth,
				MaxCounterRatePerSecond:    point.MaxCounterRatePerSecond,
				ResetAnchor:                point.ResetAnchor,
				SysUpTime:                  point.SysUpTime,
				IfCounterDiscontinuityTime: point.IfCounterDiscontinuityTime,
				ProfileID:                  profileID,
				Error:                      point.Error,
			}

			if ifIndex != nil {
				result.IfIndex = ifIndex
				result.InterfaceUID = "ifindex:" + strconv.Itoa(*ifIndex)
			}

			results = append(results, result)
		}
	}

	return results
}

func lookupOIDConfig(oidConfigs map[string]snmpchecker.OIDConfig, oidName string) (snmpchecker.OIDConfig, bool) {
	if cfg, ok := oidConfigs[oidName]; ok {
		return cfg, true
	}

	base, _, _ := strings.Cut(oidName, "::")
	if base != "" && base != oidName {
		if cfg, ok := oidConfigs[base]; ok {
			return cfg, true
		}
	}

	return snmpchecker.OIDConfig{}, false
}

func instanceOID(configOID, index string) string {
	configOID = strings.TrimSpace(configOID)
	index = strings.TrimSpace(index)

	if configOID == "" {
		return ""
	}

	if index == "" {
		return configOID
	}

	return strings.TrimSuffix(configOID, ".") + "." + strings.TrimPrefix(index, ".")
}

// Only an IF-MIB ifEntry or ifXEntry instance identifies an interface.
// A walk index on a storage table, or a numeric GET suffix, does not.
// RFC 2863 defines a single positive Integer32 index for both tables.
func ifIndexForSNMPPoint(instance, walkIndex string) *int {
	const (
		ifEntry  = "1.3.6.1.2.1.2.2.1."
		ifXEntry = "1.3.6.1.2.1.31.1.1.1."
	)
	oid := strings.TrimPrefix(strings.TrimSpace(instance), ".")
	suffix, ok := strings.CutPrefix(oid, ifEntry)
	maxColumn := 22
	if !ok {
		suffix, ok = strings.CutPrefix(oid, ifXEntry)
		if !ok {
			return nil
		}
		maxColumn = 19
	}
	column, index, found := strings.Cut(suffix, ".")
	if !found || (walkIndex != "" && walkIndex != index) {
		return nil
	}
	col, err := strconv.ParseUint(column, 10, 8)
	if err != nil || col == 0 || int(col) > maxColumn {
		return nil
	}
	value, err := strconv.ParseUint(index, 10, 31)
	if err != nil || value == 0 {
		return nil
	}
	idx := int(value)
	return &idx
}
