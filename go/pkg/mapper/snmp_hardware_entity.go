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
	"slices"
	"strconv"
	"strings"
)

// ResolveEntityInterfaceIndex walks the entPhysicalContainedIn parent chain
// from entityIndex until it reaches a mapped ifIndex (with cycle protection).
func ResolveEntityInterfaceIndex(entityIndex string, entities map[string]HardwareEntitySnapshot, entityToIfIndex map[string]int) (int, bool) {
	seen := make(map[string]struct{}, 8)
	cur := entityIndex
	for cur != "" && cur != "0" {
		if _, dup := seen[cur]; dup {
			return 0, false
		}
		seen[cur] = struct{}{}
		if ifIdx, ok := entityToIfIndex[cur]; ok && ifIdx > 0 {
			return ifIdx, true
		}
		ent, ok := entities[cur]
		if !ok {
			return 0, false
		}
		cur = ent.ParentIndex
	}
	return 0, false
}

// ParseEntityPhysicalTable converts walked ENTITY-MIB entries into snapshots.
func ParseEntityPhysicalTable(entries []SNMPWalkEntry) map[string]HardwareEntitySnapshot {
	out := make(map[string]HardwareEntitySnapshot)
	getOrCreate := func(idx string) HardwareEntitySnapshot {
		ent, ok := out[idx]
		if !ok {
			ent = HardwareEntitySnapshot{EntityIndex: idx, EntityClass: "other"}
		}
		return ent
	}

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		rest, ok := cutOIDPrefix(oid, oidEntPhysicalTable)
		if !ok {
			continue
		}
		col, idx, found := strings.Cut(rest, ".")
		if !found || idx == "" {
			continue
		}
		ent := getOrCreate(idx)
		switch col {
		case "2":
			ent.Description = strings.TrimSpace(e.Value)
		case "4":
			ent.ParentIndex = strings.TrimSpace(e.Value)
		case "5":
			ent.EntityClass = entityClassFromCode(parseIntDefault(e.Value, 0))
		case "7":
			ent.Name = strings.TrimSpace(e.Value)
		case "8":
			ent.HardwareRev = strings.TrimSpace(e.Value)
		case "9":
			ent.FirmwareRev = strings.TrimSpace(e.Value)
		case "10":
			ent.SoftwareRev = strings.TrimSpace(e.Value)
		case "11":
			ent.SerialNum = strings.TrimSpace(e.Value)
		case "12":
			ent.Vendor = strings.TrimSpace(e.Value)
		case "13":
			ent.ModelName = strings.TrimSpace(e.Value)
		case "16":
			ent.IsFRU = parseIntDefault(e.Value, 2) == 1
		default:
			continue
		}
		out[idx] = ent
	}

	for idx, ent := range out {
		if ent.Name == "" {
			if ent.Description != "" {
				ent.Name = ent.Description
			} else {
				ent.Name = "entity-" + idx
			}
			out[idx] = ent
		}
	}

	return out
}

type rawEntityThreshold struct {
	rawValue   float64
	severity   int
	relation   int
	evaluation int
	hasValue   bool
}

// rawEntitySensor orders pointer-bearing fields first for minimal GC ptrdata (32 B vs 80 B).
type rawEntitySensor struct {
	thresholds map[string]*rawEntityThreshold
	status     string
	unit       string
	rawValue   float64
	typeCode   int
	scaleCode  int
	precision  int
	hasValue   bool
}

func ensureEntitySensor(raw map[string]*rawEntitySensor, idx string) *rawEntitySensor {
	s, ok := raw[idx]
	if !ok {
		s = &rawEntitySensor{scaleCode: 9, status: sensorStatusUnknown}
		raw[idx] = s
	}
	return s
}

func ensureEntityThreshold(raw map[string]*rawEntitySensor, suffix string) *rawEntityThreshold {
	sensorIdx, thrIdx, ok := strings.Cut(suffix, ".")
	if !ok || sensorIdx == "" || thrIdx == "" {
		return nil
	}
	s := ensureEntitySensor(raw, sensorIdx)
	if s.thresholds == nil {
		s.thresholds = make(map[string]*rawEntityThreshold)
	}
	t, exists := s.thresholds[thrIdx]
	if !exists {
		t = &rawEntityThreshold{}
		s.thresholds[thrIdx] = t
	}
	return t
}

func applyEntitySensorEntry(raw map[string]*rawEntitySensor, oid, value string) bool {
	var rest string
	var ok bool
	isStd := false
	if rest, ok = cutOIDPrefix(oid, oidEntPhySensorTable); ok {
		isStd = true
	} else if rest, ok = cutOIDPrefix(oid, oidCiscoEntSensorTable); !ok {
		return false
	}
	col, idx, found := strings.Cut(rest, ".")
	if !found || idx == "" {
		return false
	}
	switch col {
	case "1":
		ensureEntitySensor(raw, idx).typeCode = parseIntDefault(value, 0)
	case "2":
		ensureEntitySensor(raw, idx).scaleCode = parseIntDefault(value, 9)
	case "3":
		ensureEntitySensor(raw, idx).precision = parseIntDefault(value, 0)
	case "4":
		if v, err := strconv.ParseFloat(strings.TrimSpace(value), 64); err == nil {
			s := ensureEntitySensor(raw, idx)
			s.rawValue = v
			s.hasValue = true
		}
	case "5":
		ensureEntitySensor(raw, idx).status = sensorStatusFromCode(parseIntDefault(value, 0))
	case "6":
		if !isStd {
			return false
		}
		ensureEntitySensor(raw, idx).unit = strings.TrimSpace(value)
	default:
		return false
	}
	return true
}

func applyEntityThresholdEntry(raw map[string]*rawEntitySensor, oid, value string) {
	rest, ok := cutOIDPrefix(oid, oidCiscoEntSensorThresholdTable)
	if !ok {
		return
	}
	col, suffix, found := strings.Cut(rest, ".")
	if !found || suffix == "" {
		return
	}
	switch col {
	case "2":
		if t := ensureEntityThreshold(raw, suffix); t != nil {
			t.severity = parseIntDefault(value, 0)
		}
	case "3":
		if t := ensureEntityThreshold(raw, suffix); t != nil {
			t.relation = parseIntDefault(value, 0)
		}
	case "4":
		if v, err := strconv.ParseFloat(strings.TrimSpace(value), 64); err == nil {
			if t := ensureEntityThreshold(raw, suffix); t != nil {
				t.rawValue = v
				t.hasValue = true
			}
		}
	case "5":
		if t := ensureEntityThreshold(raw, suffix); t != nil {
			t.evaluation = parseIntDefault(value, 0)
		}
	}
}

func applyEntityThresholds(sample *HardwareSensorSample, r *rawEntitySensor) (evalAlert, evalWarn bool) {
	for _, thr := range r.thresholds {
		isAlarm := thr.severity == 20 || thr.severity == 30
		isWarn := thr.severity == 10
		if thr.evaluation == 1 {
			evalAlert = evalAlert || isAlarm
			evalWarn = evalWarn || (!isAlarm && isWarn)
		}
		if !thr.hasValue {
			continue
		}
		scaled := ScaleEntitySensorValue(thr.rawValue, r.scaleCode, r.precision)
		updateSampleThreshold(sample, thr.relation, isWarn, isAlarm, scaled)
	}
	return evalAlert, evalWarn
}

func updateSampleThreshold(sample *HardwareSensorSample, relation int, isWarn, isAlarm bool, scaled float64) {
	isLow := relation == 1 || relation == 2
	isHigh := relation == 3 || relation == 4
	switch {
	case isLow && isWarn:
		if !sample.HasLowWarn || scaled > sample.LowWarn {
			sample.LowWarn = scaled
			sample.HasLowWarn = true
		}
	case isLow && isAlarm:
		if !sample.HasLowAlarm || scaled > sample.LowAlarm {
			sample.LowAlarm = scaled
			sample.HasLowAlarm = true
		}
	case isHigh && isWarn:
		if !sample.HasHighWarn || scaled < sample.HighWarn {
			sample.HighWarn = scaled
			sample.HasHighWarn = true
		}
	case isHigh && isAlarm:
		if !sample.HasHighAlarm || scaled < sample.HighAlarm {
			sample.HighAlarm = scaled
			sample.HasHighAlarm = true
		}
	}
}

func buildEntitySensorSample(
	idx string,
	r *rawEntitySensor,
	entities map[string]HardwareEntitySnapshot,
	entityToIfIndex map[string]int,
) HardwareSensorSample {
	class, defaultUnit := sensorClassFromCode(r.typeCode)
	unit := r.unit
	if unit == "" {
		unit = defaultUnit
	}
	name := "sensor-" + idx
	if ent, ok := entities[idx]; ok && ent.Name != "" {
		name = ent.Name
	}
	ifIdx, _ := ResolveEntityInterfaceIndex(idx, entities, entityToIfIndex)
	sample := HardwareSensorSample{
		SensorIndex: idx,
		EntityIndex: idx,
		IfIndex:     ifIdx,
		Name:        name,
		SensorClass: class,
		Value:       ScaleEntitySensorValue(r.rawValue, r.scaleCode, r.precision),
		Unit:        unit,
		Status:      r.status,
	}
	evalAlert, evalWarn := applyEntityThresholds(&sample, r)
	sample.Status = evaluateSensorStatus(sample, evalAlert, evalWarn)
	return sample
}

// ParseEntitySensorTable converts walked ENTITY-SENSOR-MIB or Cisco entity sensor
// entries into scaled HardwareSensorSample values correlated via entity hierarchy.
func ParseEntitySensorTable(
	entries []SNMPWalkEntry,
	entities map[string]HardwareEntitySnapshot,
	entityToIfIndex map[string]int,
) []HardwareSensorSample {
	raw := make(map[string]*rawEntitySensor)
	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		if !applyEntitySensorEntry(raw, oid, e.Value) {
			applyEntityThresholdEntry(raw, oid, e.Value)
		}
	}

	keys := slices.Sorted(maps.Keys(raw))
	samples := make([]HardwareSensorSample, 0, len(keys))
	for _, idx := range keys {
		r := raw[idx]
		if !r.hasValue {
			continue
		}
		samples = append(samples, buildEntitySensorSample(idx, r, entities, entityToIfIndex))
	}
	return samples
}

func evaluateSensorStatus(s HardwareSensorSample, evalAlert, evalWarn bool) string {
	if s.Status == sensorStatusAlert || evalAlert ||
		(s.HasHighAlarm && s.Value >= s.HighAlarm) ||
		(s.HasLowAlarm && s.Value <= s.LowAlarm) {
		return sensorStatusAlert
	}
	if s.Status == sensorStatusWarning || evalWarn ||
		(s.HasHighWarn && s.Value >= s.HighWarn) ||
		(s.HasLowWarn && s.Value <= s.LowWarn) {
		return sensorStatusWarning
	}
	return s.Status
}
