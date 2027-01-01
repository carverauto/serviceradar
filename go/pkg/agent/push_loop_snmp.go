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
	"github.com/carverauto/serviceradar/go/pkg/mapper"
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
	SensorIndex                string
	// Collecting profile UUID, copied from the pushed SNMPConfig. Metadata
	// only: device_snmp_facts uses it for provenance, and it must not become a
	// series-key tag.
	ProfileID string
	// Poll failure of a target availability point, whole.
	Error string
	// Optional canonical unit and structured hardware/DOM telemetry metadata.
	Unit          string
	ExtraMetadata map[string]string
}

// pushSNMPMetrics drains the SNMP readings onto the edge spool under the metrics
// grant, or holds them until one is held.
func (p *PushLoop) pushSNMPMetrics(ctx context.Context) bool {
	p.server.mu.RLock()
	snmpSvc := p.server.snmpService
	mapperSvc := p.server.mapperService
	p.server.mu.RUnlock()

	var results []snmpMetricResult

	if snmpSvc != nil && snmpSvc.IsEnabled() {
		statuses, err := snmpSvc.GetTargetStatuses(ctx)
		if err != nil {
			p.logger.Warn().Err(err).Msg("Failed to get SNMP target status for metadata")
		} else {
			metrics, err := snmpSvc.DrainMetrics(ctx)
			if err != nil {
				p.logger.Warn().Err(err).Msg("Failed to drain SNMP metrics")
			} else {
				results = append(results, p.buildSNMPDrainedResults(statuses, metrics, snmpSvc.GetProfileID())...)
			}
		}
	}

	if mapperSvc != nil {
		if envelopes, ok := mapperSvc.DrainHardwareTelemetry(1000); ok && len(envelopes) > 0 {
			results = append(results, buildMapperHardwareMetricResults(envelopes)...)
		}
	}

	snmpEnabled := snmpSvc != nil && snmpSvc.IsEnabled()
	if !snmpEnabled && len(results) == 0 {
		return false
	}

	capability := p.edgeMetricsCapability(time.Now())
	if capability == nil {
		holdEdgeMetrics(p, snmpEdgeMetrics(), &p.snmpEdge, results)
		return false
	}
	return spoolEdgeMetrics(p, snmpEdgeMetrics(), &p.snmpEdge, results, capability)
}

func buildMapperHardwareMetricResults(envelopes []mapper.HardwareMetricEnvelope) []snmpMetricResult {
	now := time.Now().UTC()
	out := make([]snmpMetricResult, 0, len(envelopes))
	for _, env := range envelopes {
		targetIP := env.Tags["target_device_ip"]
		deviceUID := env.Tags["device_uid"]
		host := targetIP
		if host == "" {
			host = deviceUID
		}
		meta := make(map[string]string, len(env.Tags)+3)
		for k, v := range env.Tags {
			meta[k] = v
		}
		meta["telemetry_subject"] = env.Subject
		if env.Unit != "" && meta["unit"] == "" {
			meta["unit"] = env.Unit
		}
		oidIndex := env.Tags["sensor_index"]
		if oidIndex == "" {
			oidIndex = env.Tags["resource_key"]
		}
		if oidIndex == "" {
			oidIndex = env.Tags["entity_index"]
		}
		if oidIndex == "" {
			oidIndex = env.Tags["if_index"]
		}
		observedAt := env.ObservedAt
		if observedAt.IsZero() {
			observedAt = now
		}
		var value interface{} = env.Value
		var rawValue interface{} = strconv.FormatFloat(env.Value, 'f', -1, 64)
		dataType := "gauge"
		if env.ValueMissing {
			value = "unknown"
			rawValue = value
			dataType = "string"
			meta["utilization_known"] = "false"
		}
		res := snmpMetricResult{
			Target:        deviceUID,
			Host:          host,
			Metric:        env.Metric,
			OID:           env.Subject + ":" + env.Metric,
			OIDIndex:      oidIndex,
			SensorIndex:   env.Tags["sensor_index"],
			Value:         value,
			RawValue:      rawValue,
			Timestamp:     observedAt,
			DataType:      dataType,
			Scale:         1.0,
			Kind:          "gauge",
			Unit:          env.Unit,
			ExtraMetadata: meta,
		}
		if ifIdxStr := env.Tags["if_index"]; ifIdxStr != "" {
			if parsed, err := strconv.Atoi(ifIdxStr); err == nil && parsed > 0 {
				idx := parsed
				res.IfIndex = &idx
				res.InterfaceUID = "ifindex:" + strconv.Itoa(idx)
			}
		}
		out = append(out, res)
	}
	return out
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
			pointMetric := metricName
			pointUnit := ""
			pointValue := point.Value
			pointRawValue := point.RawValue
			ifIndex := ifIndexForSNMPPoint(pointOID)
			if domMetric, domUnit, domScale, domIfIdx, ok := normalizeJuniperDOMPoint(pointOID); ok {
				if domMetric != "" {
					pointMetric = domMetric
					pointUnit = domUnit
					if domScale != 1.0 && (pointScale == 0 || pointScale == 1.0) {
						if fv, num := numericMetricValue(pointValue); num {
							pointValue = fv * domScale
						}
					}
					pointRawValue = nil
					pointScale = 1.0
				}
				if ifIndex == nil {
					ifIndex = domIfIdx
				}
			}

			result := snmpMetricResult{
				Target:                     targetName,
				Host:                       status.HostIP,
				HostName:                   status.HostName,
				Metric:                     pointMetric,
				OID:                        pointOID,
				OIDIndex:                   point.OIDIndex,
				Value:                      pointValue,
				RawValue:                   pointRawValue,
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
				Unit:                       pointUnit,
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
func ifIndexForSNMPPoint(instance string) *int {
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
	if !found {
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

func normalizeJuniperDOMPoint(instance string) (string, string, float64, *int, bool) {
	const jnxDomEntry = "1.3.6.1.4.1.2636.3.60.1.1.1.1."
	oid := strings.TrimPrefix(strings.TrimSpace(instance), ".")
	suffix, ok := strings.CutPrefix(oid, jnxDomEntry)
	if !ok {
		return "", "", 1.0, nil, false
	}
	column, index, found := strings.Cut(suffix, ".")
	if !found {
		return "", "", 1.0, nil, false
	}
	value, err := strconv.ParseUint(index, 10, 31)
	if err != nil || value == 0 {
		return "", "", 1.0, nil, false
	}
	idx := int(value)
	switch column {
	case "5":
		return "transceiver.rx_power_dbm", "dBm", 0.01, &idx, true
	case "6":
		return "transceiver.bias_ma", "mA", 0.001, &idx, true
	case "7":
		return "transceiver.tx_power_dbm", "dBm", 0.01, &idx, true
	case "8":
		return "transceiver.temp_c", "Cel", 1.0, &idx, true
	case "25":
		return "transceiver.voltage_v", "V", 0.001, &idx, true
	case "9", "10", "11", "12", "13", "14", "15", "16":
		return "", "", 0.01, &idx, true
	default:
		return "", "", 1.0, nil, false
	}
}
