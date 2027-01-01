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

package mapper

import (
	"maps"
	"math"
	"slices"
	"strconv"
	"strings"
)

// ParseJuniperDOMTable parses JUNIPER-DOM-MIB (jnxDomCurrentTable) walk entries
// using a single table-prefix strip (zero heap allocations for prefix matching).
func ParseJuniperDOMTable(entries []SNMPWalkEntry) []OpticalDOMSample {
	byIf := make(map[int]*OpticalDOMSample)

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		rest, ok := cutOIDPrefix(oid, oidJnxDomCurrentTable)
		if !ok {
			continue
		}
		col, idxStr, found := strings.Cut(rest, ".")
		if !found {
			continue
		}
		ifIdx := parseIntDefault(idxStr, 0)
		if ifIdx <= 0 {
			continue
		}
		v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64)
		if err != nil {
			continue
		}
		applyJnxDomColumn(byIf, ifIdx, col, v)
	}

	return sortedDOMSamples(byIf)
}

func ensureDOMSample(byIf map[int]*OpticalDOMSample, ifIdx int) *OpticalDOMSample {
	s, ok := byIf[ifIdx]
	if !ok {
		s = &OpticalDOMSample{IfIndex: ifIdx, Source: "snmp"}
		byIf[ifIdx] = s
	}
	return s
}

func applyJnxDomColumn(byIf map[int]*OpticalDOMSample, ifIdx int, col string, v float64) {
	switch col {
	case "5":
		s := ensureDOMSample(byIf, ifIdx)
		s.RxPowerDBM, s.HasRx = v*0.01, true
	case "6":
		s := ensureDOMSample(byIf, ifIdx)
		s.BiasMA, s.HasBias = v*0.001, true
	case "7":
		s := ensureDOMSample(byIf, ifIdx)
		s.TxPowerDBM, s.HasTx = v*0.01, true
	case "8":
		s := ensureDOMSample(byIf, ifIdx)
		s.TempC, s.HasTemp = v, true
	case "9":
		s := ensureDOMSample(byIf, ifIdx)
		s.RxHighAlarmDBM, s.HasRxHighAlarm = v*0.01, true
	case "10":
		s := ensureDOMSample(byIf, ifIdx)
		s.RxLowAlarmDBM, s.HasRxLowAlarm = v*0.01, true
	case "11":
		s := ensureDOMSample(byIf, ifIdx)
		s.RxHighWarnDBM, s.HasRxHighWarn = v*0.01, true
	case "12":
		s := ensureDOMSample(byIf, ifIdx)
		s.RxLowWarnDBM, s.HasRxLowWarn = v*0.01, true
	case "13":
		s := ensureDOMSample(byIf, ifIdx)
		s.TxHighAlarmDBM, s.HasTxHighAlarm = v*0.01, true
	case "14":
		s := ensureDOMSample(byIf, ifIdx)
		s.TxLowAlarmDBM, s.HasTxLowAlarm = v*0.01, true
	case "15":
		s := ensureDOMSample(byIf, ifIdx)
		s.TxHighWarnDBM, s.HasTxHighWarn = v*0.01, true
	case "16":
		s := ensureDOMSample(byIf, ifIdx)
		s.TxLowWarnDBM, s.HasTxLowWarn = v*0.01, true
	case "25":
		s := ensureDOMSample(byIf, ifIdx)
		s.VoltageV, s.HasVoltage = v*0.001, true
	}
}

func sortedDOMSamples(byIf map[int]*OpticalDOMSample) []OpticalDOMSample {
	ifIDs := slices.Sorted(maps.Keys(byIf))
	out := make([]OpticalDOMSample, 0, len(ifIDs))
	for _, id := range ifIDs {
		out = append(out, *byIf[id])
	}
	return out
}

// ExtractOpticalDOMFromEntitySensors correlates Cisco / ENTITY-SENSOR-MIB
// optical transceiver sensors (RX/TX power, bias current, temperature, voltage)
// to their interface and optic identity metadata from ENTITY-MIB.
func ExtractOpticalDOMFromEntitySensors(
	sensors []HardwareSensorSample,
	entities map[string]HardwareEntitySnapshot,
	ifNamesByIdx map[int]string,
) []OpticalDOMSample {
	byIf := make(map[int]*OpticalDOMSample)
	ensure := func(ifIdx int, entIdx string) *OpticalDOMSample {
		s, ok := byIf[ifIdx]
		if !ok {
			ifName := ""
			if ifNamesByIdx != nil {
				ifName = ifNamesByIdx[ifIdx]
			}
			s = &OpticalDOMSample{IfIndex: ifIdx, IfName: ifName, Source: "snmp"}
			byIf[ifIdx] = s
		}
		applyEntityOpticIdentity(s, entIdx, entities)
		return s
	}

	for _, sensor := range sensors {
		if sensor.IfIndex <= 0 {
			continue
		}
		applyOpticalSensor(ensure, sensor, entities[sensor.EntityIndex])
	}

	return sortedDOMSamples(byIf)
}

func applyOpticalSensor(
	ensure func(int, string) *OpticalDOMSample,
	sensor HardwareSensorSample,
	ent HardwareEntitySnapshot,
) {
	label := strings.ToLower(strings.TrimSpace(sensor.Name + " " + ent.Description))
	isRx := strings.Contains(label, "rx") || strings.Contains(label, "receive") || strings.Contains(label, "input")
	isTx := strings.Contains(label, "tx") || strings.Contains(label, "transmit") || strings.Contains(label, "output")
	isPower := sensor.Unit == sensorUnitDBM || sensor.SensorClass == sensorClassPower || strings.Contains(label, "power")
	isBias := strings.Contains(label, "bias") || sensor.SensorClass == sensorClassCurrent

	switch {
	case isPower && (isRx || isTx):
		dbm, ok := opticalPowerToDBM(sensor.Value, sensor.Unit)
		if !ok {
			return
		}
		s := ensure(sensor.IfIndex, sensor.EntityIndex)
		applyOpticalPowerAndThresholds(s, sensor, dbm, isRx)
	case isBias:
		s := ensure(sensor.IfIndex, sensor.EntityIndex)
		val := sensor.Value
		if sensor.Unit == "A" {
			val *= 1000.0
		}
		s.BiasMA, s.HasBias = val, true
	case sensor.SensorClass == sensorClassTemperature:
		s := ensure(sensor.IfIndex, sensor.EntityIndex)
		s.TempC, s.HasTemp = sensor.Value, true
	case sensor.SensorClass == sensorClassVoltage:
		s := ensure(sensor.IfIndex, sensor.EntityIndex)
		s.VoltageV, s.HasVoltage = sensor.Value, true
	}
}

func applyOpticalPowerAndThresholds(s *OpticalDOMSample, sensor HardwareSensorSample, dbm float64, isRx bool) {
	setThreshold := func(value float64, present bool, dst *float64, has *bool) {
		if !present {
			return
		}
		if v, ok := opticalPowerToDBM(value, sensor.Unit); ok {
			*dst, *has = v, true
		}
	}
	if isRx {
		s.RxPowerDBM, s.HasRx = dbm, true
		setThreshold(sensor.LowAlarm, sensor.HasLowAlarm, &s.RxLowAlarmDBM, &s.HasRxLowAlarm)
		setThreshold(sensor.LowWarn, sensor.HasLowWarn, &s.RxLowWarnDBM, &s.HasRxLowWarn)
		setThreshold(sensor.HighWarn, sensor.HasHighWarn, &s.RxHighWarnDBM, &s.HasRxHighWarn)
		setThreshold(sensor.HighAlarm, sensor.HasHighAlarm, &s.RxHighAlarmDBM, &s.HasRxHighAlarm)
		return
	}
	s.TxPowerDBM, s.HasTx = dbm, true
	setThreshold(sensor.LowAlarm, sensor.HasLowAlarm, &s.TxLowAlarmDBM, &s.HasTxLowAlarm)
	setThreshold(sensor.LowWarn, sensor.HasLowWarn, &s.TxLowWarnDBM, &s.HasTxLowWarn)
	setThreshold(sensor.HighWarn, sensor.HasHighWarn, &s.TxHighWarnDBM, &s.HasTxHighWarn)
	setThreshold(sensor.HighAlarm, sensor.HasHighAlarm, &s.TxHighAlarmDBM, &s.HasTxHighAlarm)
}

// EnrichOpticalDOMFromEntities populates form_factor, vendor, part_number, and
// serial_number on optical samples from correlated ENTITY-MIB transceiver entries.
func EnrichOpticalDOMFromEntities(
	samples []OpticalDOMSample,
	entities map[string]HardwareEntitySnapshot,
	entityToIfIndex map[string]int,
) {
	if len(samples) == 0 || len(entities) == 0 {
		return
	}
	opticByIf := make(map[int]HardwareEntitySnapshot)
	for idx, ent := range entities {
		if !isTransceiverEntity(ent) {
			continue
		}
		if ifIdx, ok := ResolveEntityInterfaceIndex(idx, entities, entityToIfIndex); ok && ifIdx > 0 {
			opticByIf[ifIdx] = ent
		}
	}
	for i := range samples {
		if ent, ok := opticByIf[samples[i].IfIndex]; ok {
			copyOpticEntityFields(&samples[i], ent)
		}
	}
}

func opticalPowerToDBM(value float64, unit string) (float64, bool) {
	switch unit {
	case sensorUnitDBM, "":
		return value, true
	case "W":
		if value <= 0 {
			return 0, false
		}
		return math.Round(10.0*math.Log10(value*1000.0)*10000) / 10000, true
	case "mW":
		if value <= 0 {
			return 0, false
		}
		return math.Round(10.0*math.Log10(value)*10000) / 10000, true
	default:
		return value, true
	}
}

func applyEntityOpticIdentity(sample *OpticalDOMSample, entityIndex string, entities map[string]HardwareEntitySnapshot) {
	if len(entities) == 0 {
		return
	}
	seen := make(map[string]struct{}, 8)
	cur := entityIndex
	for cur != "" && cur != "0" {
		if _, dup := seen[cur]; dup {
			return
		}
		seen[cur] = struct{}{}
		ent, ok := entities[cur]
		if !ok {
			return
		}
		if isTransceiverEntity(ent) {
			copyOpticEntityFields(sample, ent)
			return
		}
		cur = ent.ParentIndex
	}
}

func isTransceiverEntity(ent HardwareEntitySnapshot) bool {
	text := strings.ToUpper(strings.TrimSpace(ent.Name + " " + ent.ModelName + " " + ent.Description))
	return ent.EntityClass == "module" &&
		(inferFormFactor(text) != "" || strings.Contains(text, "TRANSCEIVER") || strings.Contains(text, "OPTIC"))
}

func copyOpticEntityFields(sample *OpticalDOMSample, ent HardwareEntitySnapshot) {
	if sample.Vendor == "" && ent.Vendor != "" {
		sample.Vendor = ent.Vendor
	}
	if sample.PartNumber == "" {
		if ent.ModelName != "" {
			sample.PartNumber = ent.ModelName
		} else if ent.Name != "" {
			sample.PartNumber = ent.Name
		}
	}
	if sample.SerialNumber == "" && ent.SerialNum != "" {
		sample.SerialNumber = ent.SerialNum
	}
	if sample.FormFactor == "" {
		sample.FormFactor = inferFormFactor(ent.ModelName + " " + ent.Name + " " + ent.Description)
	}
}

func inferFormFactor(text string) string {
	upper := strings.ToUpper(text)
	for _, ff := range []string{"QSFP-DD", "QSFP28", "QSFP+", "QSFP", "SFP28", "SFP+", "SFP", "OSFP", "CFP4", "CFP2", "CFP", "XFP"} {
		if strings.Contains(upper, ff) {
			return ff
		}
	}
	return ""
}
