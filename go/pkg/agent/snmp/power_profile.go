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

package snmp

import (
	"strconv"
	"strings"
)

// PowerReadingMetadata describes canonical datacenter power telemetry
// classification attached to SNMP metric metadata before JetStream publishing.
type PowerReadingMetadata struct {
	Vendor    string
	Subsystem string
	Phase     string
	Unit      string
	Scale     float64
}

type powerOIDRule struct {
	prefix    string
	vendor    string
	subsystem string
	unit      string
	scale     float64
	phased    bool
}

const totalPhase = "total"

// ClassifyPowerOID maps a numeric SNMP OID belonging to UPS-MIB (RFC 1628) or
// APC/Eaton/Vertiv/Raritan power MIBs into canonical power telemetry metadata.
func ClassifyPowerOID(oid string) (PowerReadingMetadata, bool) {
	normalized := strings.TrimPrefix(strings.TrimSpace(oid), ".")
	if normalized == "" {
		return PowerReadingMetadata{}, false
	}

	powerOIDRules := []powerOIDRule{
		// UPS-MIB (RFC 1628)
		{prefix: "1.3.6.1.2.1.33.1.2.1", vendor: "ups-mib", subsystem: "battery", unit: "enum", scale: 1.0},
		{prefix: "1.3.6.1.2.1.33.1.2.3", vendor: "ups-mib", subsystem: "battery", unit: "min", scale: 1.0},
		{prefix: "1.3.6.1.2.1.33.1.2.4", vendor: "ups-mib", subsystem: "battery", unit: "pct", scale: 1.0},
		{prefix: "1.3.6.1.2.1.33.1.2.5", vendor: "ups-mib", subsystem: "dc_bus", unit: "V", scale: 0.1},
		{prefix: "1.3.6.1.2.1.33.1.2.6", vendor: "ups-mib", subsystem: "dc_bus", unit: "A", scale: 0.1},
		{prefix: "1.3.6.1.2.1.33.1.2.7", vendor: "ups-mib", subsystem: "battery", unit: "C", scale: 1.0},
		{prefix: "1.3.6.1.2.1.33.1.3.1", vendor: "ups-mib", subsystem: "rectifier", unit: "count", scale: 1.0},
		{prefix: "1.3.6.1.2.1.33.1.3.2", vendor: "ups-mib", subsystem: "rectifier", unit: "count", scale: 1.0},
		{prefix: "1.3.6.1.2.1.33.1.3.3.1.2", vendor: "ups-mib", subsystem: "input", unit: "Hz", scale: 0.1, phased: true},
		{prefix: "1.3.6.1.2.1.33.1.3.3.1.3", vendor: "ups-mib", subsystem: "input", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.2.1.33.1.3.3.1.4", vendor: "ups-mib", subsystem: "input", unit: "A", scale: 0.1, phased: true},
		{prefix: "1.3.6.1.2.1.33.1.3.3.1.5", vendor: "ups-mib", subsystem: "input", unit: "W", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.2.1.33.1.4.1", vendor: "ups-mib", subsystem: "inverter", unit: "enum", scale: 1.0},
		{prefix: "1.3.6.1.2.1.33.1.4.2", vendor: "ups-mib", subsystem: "output", unit: "Hz", scale: 0.1},
		{prefix: "1.3.6.1.2.1.33.1.4.4.1.2", vendor: "ups-mib", subsystem: "output", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.2.1.33.1.4.4.1.3", vendor: "ups-mib", subsystem: "output", unit: "A", scale: 0.1, phased: true},
		{prefix: "1.3.6.1.2.1.33.1.4.4.1.4", vendor: "ups-mib", subsystem: "output", unit: "W", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.2.1.33.1.4.4.1.5", vendor: "ups-mib", subsystem: "output", unit: "pct", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.2.1.33.1.5.3.1.2", vendor: "ups-mib", subsystem: "bypass", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.2.1.33.1.5.3.1.3", vendor: "ups-mib", subsystem: "bypass", unit: "A", scale: 0.1, phased: true},
		{prefix: "1.3.6.1.2.1.33.1.5.3.1.4", vendor: "ups-mib", subsystem: "bypass", unit: "W", scale: 1.0, phased: true},

		// APC PowerNet-MIB (UPS + Rack PDU)
		{prefix: "1.3.6.1.4.1.318.1.1.1.2.2.1", vendor: "apc", subsystem: "battery", unit: "pct", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.2.2.2", vendor: "apc", subsystem: "battery", unit: "C", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.2.2.3", vendor: "apc", subsystem: "battery", unit: "s", scale: 0.01},
		{prefix: "1.3.6.1.4.1.318.1.1.1.2.2.8", vendor: "apc", subsystem: "dc_bus", unit: "V", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.3.2.1", vendor: "apc", subsystem: "input", unit: "V", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.3.2.4", vendor: "apc", subsystem: "input", unit: "Hz", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.3.2.5", vendor: "apc", subsystem: "rectifier", unit: "enum", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.4.1.1", vendor: "apc", subsystem: "inverter", unit: "enum", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.4.2.1", vendor: "apc", subsystem: "output", unit: "V", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.4.2.2", vendor: "apc", subsystem: "output", unit: "Hz", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.4.2.3", vendor: "apc", subsystem: "output", unit: "pct", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.4.2.4", vendor: "apc", subsystem: "output", unit: "A", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.4.2.8", vendor: "apc", subsystem: "output", unit: "W", scale: 1.0},
		{prefix: "1.3.6.1.4.1.318.1.1.1.9.2.3.1.3", vendor: "apc", subsystem: "input", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.1.9.2.3.1.6", vendor: "apc", subsystem: "input", unit: "A", scale: 0.1, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.1.9.3.3.1.3", vendor: "apc", subsystem: "output", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.1.9.3.3.1.4", vendor: "apc", subsystem: "output", unit: "A", scale: 0.1, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.1.9.3.3.1.7", vendor: "apc", subsystem: "output", unit: "pct", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.1.9.3.3.1.13", vendor: "apc", subsystem: "output", unit: "W", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.12.2.3.1.1.2", vendor: "apc", subsystem: "pdu_phase", unit: "A", scale: 0.1, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.26.6.3.1.5", vendor: "apc", subsystem: "pdu_phase", unit: "A", scale: 0.1, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.26.6.3.1.6", vendor: "apc", subsystem: "pdu_phase", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.26.6.3.1.7", vendor: "apc", subsystem: "pdu_phase", unit: "kW", scale: 0.01, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.26.6.3.1.8", vendor: "apc", subsystem: "pdu_phase", unit: "kVA", scale: 0.01, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.26.6.3.1.9", vendor: "apc", subsystem: "pdu_phase", unit: "pf", scale: 0.01, phased: true},
		{prefix: "1.3.6.1.4.1.318.1.1.26.4.3.1.5", vendor: "apc", subsystem: "output", unit: "kW", scale: 0.01},
		{prefix: "1.3.6.1.4.1.318.1.1.26.4.3.1.9", vendor: "apc", subsystem: "output", unit: "kWh", scale: 0.1},

		// Eaton XUPS-MIB
		{prefix: "1.3.6.1.4.1.534.1.2.1", vendor: "eaton", subsystem: "battery", unit: "s", scale: 1.0},
		{prefix: "1.3.6.1.4.1.534.1.2.2", vendor: "eaton", subsystem: "dc_bus", unit: "V", scale: 1.0},
		{prefix: "1.3.6.1.4.1.534.1.2.3", vendor: "eaton", subsystem: "dc_bus", unit: "A", scale: 1.0},
		{prefix: "1.3.6.1.4.1.534.1.2.4", vendor: "eaton", subsystem: "battery", unit: "pct", scale: 1.0},
		{prefix: "1.3.6.1.4.1.534.1.2.5", vendor: "eaton", subsystem: "rectifier", unit: "enum", scale: 1.0},
		{prefix: "1.3.6.1.4.1.534.1.3.1", vendor: "eaton", subsystem: "input", unit: "Hz", scale: 0.1},
		{prefix: "1.3.6.1.4.1.534.1.3.2", vendor: "eaton", subsystem: "rectifier", unit: "count", scale: 1.0},
		{prefix: "1.3.6.1.4.1.534.1.3.5", vendor: "eaton", subsystem: "rectifier", unit: "enum", scale: 1.0},
		{prefix: "1.3.6.1.4.1.534.1.3.4.1.2", vendor: "eaton", subsystem: "input", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.534.1.3.4.1.3", vendor: "eaton", subsystem: "input", unit: "A", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.534.1.4.1", vendor: "eaton", subsystem: "output", unit: "pct", scale: 1.0},
		{prefix: "1.3.6.1.4.1.534.1.4.2", vendor: "eaton", subsystem: "output", unit: "Hz", scale: 0.1},
		{prefix: "1.3.6.1.4.1.534.1.4.5", vendor: "eaton", subsystem: "inverter", unit: "enum", scale: 1.0},
		{prefix: "1.3.6.1.4.1.534.1.4.4.1.2", vendor: "eaton", subsystem: "output", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.534.1.4.4.1.3", vendor: "eaton", subsystem: "output", unit: "A", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.534.1.4.4.1.4", vendor: "eaton", subsystem: "output", unit: "W", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.534.1.5.3.1.2", vendor: "eaton", subsystem: "bypass", unit: "V", scale: 1.0, phased: true},

		// Vertiv / Liebert GP-POWER-MIB
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.1.18", vendor: "vertiv", subsystem: "battery", unit: "min", scale: 1.0},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.1.19", vendor: "vertiv", subsystem: "battery", unit: "pct", scale: 1.0},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.1.26", vendor: "vertiv", subsystem: "battery", unit: "enum", scale: 1.0},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.2.1.6", vendor: "vertiv", subsystem: "output", unit: "Hz", scale: 1.0},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.2.1.7", vendor: "vertiv", subsystem: "output", unit: "VA", scale: 1.0},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.2.1.8", vendor: "vertiv", subsystem: "output", unit: "W", scale: 1.0},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.2.1.9", vendor: "vertiv", subsystem: "output", unit: "pf", scale: 0.01},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.2.1.10", vendor: "vertiv", subsystem: "output", unit: "Wh", scale: 1.0},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.3.1.4", vendor: "vertiv", subsystem: "output", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.3.1.5", vendor: "vertiv", subsystem: "output", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.3.1.6", vendor: "vertiv", subsystem: "output", unit: "A", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.3.1.7", vendor: "vertiv", subsystem: "output", unit: "pct", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.3.1.8", vendor: "vertiv", subsystem: "output", unit: "VA", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.3.1.9", vendor: "vertiv", subsystem: "output", unit: "W", scale: 1.0, phased: true},
		{prefix: "1.3.6.1.4.1.476.1.42.3.5.2.4.1.4", vendor: "vertiv", subsystem: "dc_bus", unit: "V", scale: 1.0},
	}

	if meta, ok := classifyRaritanPDU2OID(normalized); ok {
		return meta, true
	}

	for _, rule := range powerOIDRules {
		if normalized == rule.prefix || strings.HasPrefix(normalized, rule.prefix+".") {
			phase := totalPhase
			if rule.phased && strings.HasPrefix(normalized, rule.prefix+".") {
				suffix := strings.TrimPrefix(normalized, rule.prefix+".")
				phase = phaseLabelFromIndex(suffix)
			}
			return PowerReadingMetadata{
				Vendor:    rule.vendor,
				Subsystem: rule.subsystem,
				Phase:     phase,
				Unit:      rule.unit,
				Scale:     rule.scale,
			}, true
		}
	}

	return PowerReadingMetadata{}, false
}

const (
	raritanInletSensorValuePrefix     = "1.3.6.1.4.1.13742.6.5.2.3.1.4."
	raritanInletPoleSensorValuePrefix = "1.3.6.1.4.1.13742.6.5.2.4.1.4."
)

func classifyRaritanPDU2OID(normalized string) (PowerReadingMetadata, bool) {
	switch {
	case strings.HasPrefix(normalized, raritanInletSensorValuePrefix):
		parts := strings.Split(strings.TrimPrefix(normalized, raritanInletSensorValuePrefix), ".")
		if len(parts) != 3 {
			return PowerReadingMetadata{}, false
		}
		unit, ok := raritanSensorTypeUnit(parts[2])
		if !ok {
			return PowerReadingMetadata{}, false
		}
		return PowerReadingMetadata{
			Vendor:    "raritan",
			Subsystem: "input",
			Phase:     totalPhase,
			Unit:      unit,
			Scale:     1.0,
		}, true

	case strings.HasPrefix(normalized, raritanInletPoleSensorValuePrefix):
		parts := strings.Split(strings.TrimPrefix(normalized, raritanInletPoleSensorValuePrefix), ".")
		if len(parts) != 4 {
			return PowerReadingMetadata{}, false
		}
		unit, ok := raritanSensorTypeUnit(parts[3])
		if !ok {
			return PowerReadingMetadata{}, false
		}
		return PowerReadingMetadata{
			Vendor:    "raritan",
			Subsystem: "input",
			Phase:     phaseLabelFromIndex(parts[2]),
			Unit:      unit,
			Scale:     1.0,
		}, true

	default:
		return PowerReadingMetadata{}, false
	}
}

func raritanSensorTypeUnit(raw string) (string, bool) {
	sensorType, err := strconv.Atoi(raw)
	if err != nil {
		return "", false
	}
	switch sensorType {
	case 1:
		return "A", true
	case 4:
		return "V", true
	case 5:
		return "W", true
	case 6:
		return "VA", true
	case 7:
		return "pf", true
	case 8:
		return "Wh", true
	default:
		return "", false
	}
}

func phaseLabelFromIndex(suffix string) string {
	parts := strings.Split(suffix, ".")
	last := parts[len(parts)-1]
	idx, err := strconv.Atoi(last)
	if err != nil {
		return totalPhase
	}
	switch idx {
	case 1:
		return "A"
	case 2:
		return "B"
	case 3:
		return "C"
	default:
		return totalPhase
	}
}
