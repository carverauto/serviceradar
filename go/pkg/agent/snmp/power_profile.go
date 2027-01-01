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

import "strings"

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

const (
	totalPhase        = "total"
	snmpRootPrefix    = "1.3.6.1."
	upsMIBPrefix      = "2.1.33.1."
	apcSubtreePrefix  = "4.1.318.1.1."
	eatonPrefix       = "4.1.534.1."
	vertivPrefix      = "4.1.476.1.42.3.5."
	raritanPDU2Prefix = "4.1.13742.6.5.2."

	raritanInletSensorValueSubPrefix     = "3.1.4."
	raritanInletPoleSensorValueSubPrefix = "4.1.4."
)

// Rule prefixes are relative to each subtree prefix above to keep linear scans
// short and avoid heap-allocating concatenated "prefix." strings at runtime.
func matchUPSMIB(sub string) (PowerReadingMetadata, bool) {
	return matchRules(sub, []powerOIDRule{
		{prefix: "2.1", vendor: "ups-mib", subsystem: "battery", unit: "enum", scale: 1.0},
		{prefix: "2.3", vendor: "ups-mib", subsystem: "battery", unit: "min", scale: 1.0},
		{prefix: "2.4", vendor: "ups-mib", subsystem: "battery", unit: "pct", scale: 1.0},
		{prefix: "2.5", vendor: "ups-mib", subsystem: "dc_bus", unit: "V", scale: 0.1},
		{prefix: "2.6", vendor: "ups-mib", subsystem: "dc_bus", unit: "A", scale: 0.1},
		{prefix: "2.7", vendor: "ups-mib", subsystem: "battery", unit: "C", scale: 1.0},
		{prefix: "3.1", vendor: "ups-mib", subsystem: "rectifier", unit: "count", scale: 1.0},
		{prefix: "3.2", vendor: "ups-mib", subsystem: "rectifier", unit: "count", scale: 1.0},
		{prefix: "3.3.1.2", vendor: "ups-mib", subsystem: "input", unit: "Hz", scale: 0.1, phased: true},
		{prefix: "3.3.1.3", vendor: "ups-mib", subsystem: "input", unit: "V", scale: 1.0, phased: true},
		{prefix: "3.3.1.4", vendor: "ups-mib", subsystem: "input", unit: "A", scale: 0.1, phased: true},
		{prefix: "3.3.1.5", vendor: "ups-mib", subsystem: "input", unit: "W", scale: 1.0, phased: true},
		{prefix: "4.1", vendor: "ups-mib", subsystem: "inverter", unit: "enum", scale: 1.0},
		{prefix: "4.2", vendor: "ups-mib", subsystem: "output", unit: "Hz", scale: 0.1},
		{prefix: "4.4.1.2", vendor: "ups-mib", subsystem: "output", unit: "V", scale: 1.0, phased: true},
		{prefix: "4.4.1.3", vendor: "ups-mib", subsystem: "output", unit: "A", scale: 0.1, phased: true},
		{prefix: "4.4.1.4", vendor: "ups-mib", subsystem: "output", unit: "W", scale: 1.0, phased: true},
		{prefix: "4.4.1.5", vendor: "ups-mib", subsystem: "output", unit: "pct", scale: 1.0, phased: true},
		{prefix: "5.3.1.2", vendor: "ups-mib", subsystem: "bypass", unit: "V", scale: 1.0, phased: true},
		{prefix: "5.3.1.3", vendor: "ups-mib", subsystem: "bypass", unit: "A", scale: 0.1, phased: true},
		{prefix: "5.3.1.4", vendor: "ups-mib", subsystem: "bypass", unit: "W", scale: 1.0, phased: true},
	})
}

func matchAPC(sub string) (PowerReadingMetadata, bool) {
	return matchRules(sub, []powerOIDRule{
		{prefix: "1.2.2.1", vendor: "apc", subsystem: "battery", unit: "pct", scale: 1.0},
		{prefix: "1.2.2.2", vendor: "apc", subsystem: "battery", unit: "C", scale: 1.0},
		{prefix: "1.2.2.3", vendor: "apc", subsystem: "battery", unit: "s", scale: 0.01},
		{prefix: "1.2.2.8", vendor: "apc", subsystem: "dc_bus", unit: "V", scale: 1.0},
		{prefix: "1.3.2.1", vendor: "apc", subsystem: "input", unit: "V", scale: 1.0},
		{prefix: "1.3.2.4", vendor: "apc", subsystem: "input", unit: "Hz", scale: 1.0},
		{prefix: "1.3.2.5", vendor: "apc", subsystem: "rectifier", unit: "enum", scale: 1.0},
		{prefix: "1.4.1.1", vendor: "apc", subsystem: "inverter", unit: "enum", scale: 1.0},
		{prefix: "1.4.2.1", vendor: "apc", subsystem: "output", unit: "V", scale: 1.0},
		{prefix: "1.4.2.2", vendor: "apc", subsystem: "output", unit: "Hz", scale: 1.0},
		{prefix: "1.4.2.3", vendor: "apc", subsystem: "output", unit: "pct", scale: 1.0},
		{prefix: "1.4.2.4", vendor: "apc", subsystem: "output", unit: "A", scale: 1.0},
		{prefix: "1.4.2.8", vendor: "apc", subsystem: "output", unit: "W", scale: 1.0},
		{prefix: "1.9.2.3.1.3", vendor: "apc", subsystem: "input", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.9.2.3.1.6", vendor: "apc", subsystem: "input", unit: "A", scale: 0.1, phased: true},
		{prefix: "1.9.3.3.1.3", vendor: "apc", subsystem: "output", unit: "V", scale: 1.0, phased: true},
		{prefix: "1.9.3.3.1.4", vendor: "apc", subsystem: "output", unit: "A", scale: 0.1, phased: true},
		{prefix: "1.9.3.3.1.7", vendor: "apc", subsystem: "output", unit: "pct", scale: 1.0, phased: true},
		{prefix: "1.9.3.3.1.13", vendor: "apc", subsystem: "output", unit: "W", scale: 1.0, phased: true},
		{prefix: "12.2.3.1.1.2", vendor: "apc", subsystem: "pdu_phase", unit: "A", scale: 0.1, phased: true},
		{prefix: "26.6.3.1.5", vendor: "apc", subsystem: "pdu_phase", unit: "A", scale: 0.1, phased: true},
		{prefix: "26.6.3.1.6", vendor: "apc", subsystem: "pdu_phase", unit: "V", scale: 1.0, phased: true},
		{prefix: "26.6.3.1.7", vendor: "apc", subsystem: "pdu_phase", unit: "kW", scale: 0.01, phased: true},
		{prefix: "26.6.3.1.8", vendor: "apc", subsystem: "pdu_phase", unit: "kVA", scale: 0.01, phased: true},
		{prefix: "26.6.3.1.9", vendor: "apc", subsystem: "pdu_phase", unit: "pf", scale: 0.01, phased: true},
		{prefix: "26.4.3.1.5", vendor: "apc", subsystem: "output", unit: "kW", scale: 0.01},
		{prefix: "26.4.3.1.9", vendor: "apc", subsystem: "output", unit: "kWh", scale: 0.1},
	})
}

func matchEaton(sub string) (PowerReadingMetadata, bool) {
	return matchRules(sub, []powerOIDRule{
		{prefix: "2.1", vendor: "eaton", subsystem: "battery", unit: "s", scale: 1.0},
		{prefix: "2.2", vendor: "eaton", subsystem: "dc_bus", unit: "V", scale: 1.0},
		{prefix: "2.3", vendor: "eaton", subsystem: "dc_bus", unit: "A", scale: 1.0},
		{prefix: "2.4", vendor: "eaton", subsystem: "battery", unit: "pct", scale: 1.0},
		{prefix: "2.5", vendor: "eaton", subsystem: "rectifier", unit: "enum", scale: 1.0},
		{prefix: "3.1", vendor: "eaton", subsystem: "input", unit: "Hz", scale: 0.1},
		{prefix: "3.2", vendor: "eaton", subsystem: "rectifier", unit: "count", scale: 1.0},
		{prefix: "3.5", vendor: "eaton", subsystem: "rectifier", unit: "enum", scale: 1.0},
		{prefix: "3.4.1.2", vendor: "eaton", subsystem: "input", unit: "V", scale: 1.0, phased: true},
		{prefix: "3.4.1.3", vendor: "eaton", subsystem: "input", unit: "A", scale: 1.0, phased: true},
		{prefix: "4.1", vendor: "eaton", subsystem: "output", unit: "pct", scale: 1.0},
		{prefix: "4.2", vendor: "eaton", subsystem: "output", unit: "Hz", scale: 0.1},
		{prefix: "4.5", vendor: "eaton", subsystem: "inverter", unit: "enum", scale: 1.0},
		{prefix: "4.4.1.2", vendor: "eaton", subsystem: "output", unit: "V", scale: 1.0, phased: true},
		{prefix: "4.4.1.3", vendor: "eaton", subsystem: "output", unit: "A", scale: 1.0, phased: true},
		{prefix: "4.4.1.4", vendor: "eaton", subsystem: "output", unit: "W", scale: 1.0, phased: true},
		{prefix: "5.3.1.2", vendor: "eaton", subsystem: "bypass", unit: "V", scale: 1.0, phased: true},
	})
}

func matchVertiv(sub string) (PowerReadingMetadata, bool) {
	return matchRules(sub, []powerOIDRule{
		{prefix: "1.18", vendor: "vertiv", subsystem: "battery", unit: "min", scale: 1.0},
		{prefix: "1.19", vendor: "vertiv", subsystem: "battery", unit: "pct", scale: 1.0},
		{prefix: "1.26", vendor: "vertiv", subsystem: "battery", unit: "enum", scale: 1.0},
		{prefix: "2.2.1.6", vendor: "vertiv", subsystem: "output", unit: "Hz", scale: 1.0},
		{prefix: "2.2.1.7", vendor: "vertiv", subsystem: "output", unit: "VA", scale: 1.0},
		{prefix: "2.2.1.8", vendor: "vertiv", subsystem: "output", unit: "W", scale: 1.0},
		{prefix: "2.2.1.9", vendor: "vertiv", subsystem: "output", unit: "pf", scale: 0.01},
		{prefix: "2.2.1.10", vendor: "vertiv", subsystem: "output", unit: "Wh", scale: 1.0},
		{prefix: "2.3.1.4", vendor: "vertiv", subsystem: "output", unit: "V", scale: 1.0, phased: true},
		{prefix: "2.3.1.5", vendor: "vertiv", subsystem: "output", unit: "V", scale: 1.0, phased: true},
		{prefix: "2.3.1.6", vendor: "vertiv", subsystem: "output", unit: "A", scale: 1.0, phased: true},
		{prefix: "2.3.1.7", vendor: "vertiv", subsystem: "output", unit: "pct", scale: 1.0, phased: true},
		{prefix: "2.3.1.8", vendor: "vertiv", subsystem: "output", unit: "VA", scale: 1.0, phased: true},
		{prefix: "2.3.1.9", vendor: "vertiv", subsystem: "output", unit: "W", scale: 1.0, phased: true},
		{prefix: "2.4.1.4", vendor: "vertiv", subsystem: "dc_bus", unit: "V", scale: 1.0},
	})
}

// ClassifyPowerOID maps a numeric SNMP OID belonging to UPS-MIB (RFC 1628) or
// APC/Eaton/Vertiv/Raritan power MIBs into canonical power telemetry metadata.
// Zero-allocation on both fast-reject and matching paths.
func ClassifyPowerOID(oid string) (PowerReadingMetadata, bool) {
	normalized := strings.TrimPrefix(strings.TrimSpace(oid), ".")
	if !strings.HasPrefix(normalized, snmpRootPrefix) {
		return PowerReadingMetadata{}, false
	}

	rest := normalized[len(snmpRootPrefix):]
	switch {
	case strings.HasPrefix(rest, upsMIBPrefix):
		return matchUPSMIB(rest[len(upsMIBPrefix):])
	case strings.HasPrefix(rest, apcSubtreePrefix):
		return matchAPC(rest[len(apcSubtreePrefix):])
	case strings.HasPrefix(rest, eatonPrefix):
		return matchEaton(rest[len(eatonPrefix):])
	case strings.HasPrefix(rest, vertivPrefix):
		return matchVertiv(rest[len(vertivPrefix):])
	case strings.HasPrefix(rest, raritanPDU2Prefix):
		return classifyRaritanPDU2OID(rest[len(raritanPDU2Prefix):])
	default:
		return PowerReadingMetadata{}, false
	}
}

func matchRules(sub string, rules []powerOIDRule) (PowerReadingMetadata, bool) {
	for i := range rules {
		rule := &rules[i]
		p := rule.prefix
		if len(sub) < len(p) || !strings.HasPrefix(sub, p) {
			continue
		}
		var suffix string
		if len(sub) > len(p) {
			if sub[len(p)] != '.' {
				continue
			}
			suffix = sub[len(p)+1:]
		}
		phase := totalPhase
		if rule.phased && suffix != "" {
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
	return PowerReadingMetadata{}, false
}

func classifyRaritanPDU2OID(sub string) (PowerReadingMetadata, bool) {
	switch {
	case strings.HasPrefix(sub, raritanInletSensorValueSubPrefix):
		tail := sub[len(raritanInletSensorValueSubPrefix):]
		_, _, typeSeg, ok := split3Dots(tail)
		if !ok {
			return PowerReadingMetadata{}, false
		}
		unit, ok := raritanSensorTypeUnit(typeSeg)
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

	case strings.HasPrefix(sub, raritanInletPoleSensorValueSubPrefix):
		tail := sub[len(raritanInletPoleSensorValueSubPrefix):]
		_, _, poleSeg, typeSeg, ok := split4Dots(tail)
		if !ok {
			return PowerReadingMetadata{}, false
		}
		unit, ok := raritanSensorTypeUnit(typeSeg)
		if !ok {
			return PowerReadingMetadata{}, false
		}
		return PowerReadingMetadata{
			Vendor:    "raritan",
			Subsystem: "input",
			Phase:     phaseLabelFromIndex(poleSeg),
			Unit:      unit,
			Scale:     1.0,
		}, true

	default:
		return PowerReadingMetadata{}, false
	}
}

func split3Dots(s string) (a, b, c string, ok bool) {
	a, rest, ok := strings.Cut(s, ".")
	if !ok {
		return "", "", "", false
	}
	b, c, ok = strings.Cut(rest, ".")
	if !ok || strings.IndexByte(c, '.') >= 0 {
		return "", "", "", false
	}
	return a, b, c, true
}

func split4Dots(s string) (a, b, c, d string, ok bool) {
	a, rest, ok := strings.Cut(s, ".")
	if !ok {
		return "", "", "", "", false
	}
	b, rest, ok = strings.Cut(rest, ".")
	if !ok {
		return "", "", "", "", false
	}
	c, d, ok = strings.Cut(rest, ".")
	if !ok || strings.IndexByte(d, '.') >= 0 {
		return "", "", "", "", false
	}
	return a, b, c, d, true
}

func parseOIDDecimal(raw string) (int, bool) {
	if len(raw) == 0 {
		return 0, false
	}
	if raw[0] == '+' {
		raw = raw[1:]
		if len(raw) == 0 {
			return 0, false
		}
	}
	n := 0
	for i := 0; i < len(raw); i++ {
		c := raw[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		if n < 1000 {
			n = n*10 + int(c-'0')
		}
	}
	return n, true
}

func raritanSensorTypeUnit(raw string) (string, bool) {
	sensorType, ok := parseOIDDecimal(raw)
	if !ok {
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
	last := suffix
	if i := strings.LastIndexByte(suffix, '.'); i >= 0 {
		last = suffix[i+1:]
	}
	idx, ok := parseOIDDecimal(last)
	if !ok {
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
