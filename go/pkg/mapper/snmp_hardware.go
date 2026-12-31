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
	"math"
	"sort"
	"strconv"
	"strings"
)

// Canonical SNMP OID prefixes for hardware inventory, environmental sensors,
// host resources, optical DOM, and vendor TCAM/forwarding utilization.
const (
	// ENTITY-MIB (RFC 6933) entPhysicalTable
	OIDEntPhysicalDescr       = "1.3.6.1.2.1.47.1.1.1.1.2"
	OIDEntPhysicalContainedIn = "1.3.6.1.2.1.47.1.1.1.1.4"
	OIDEntPhysicalClass       = "1.3.6.1.2.1.47.1.1.1.1.5"
	OIDEntPhysicalName        = "1.3.6.1.2.1.47.1.1.1.1.7"
	OIDEntPhysicalHardwareRev = "1.3.6.1.2.1.47.1.1.1.1.8"
	OIDEntPhysicalFirmwareRev = "1.3.6.1.2.1.47.1.1.1.1.9"
	OIDEntPhysicalSoftwareRev = "1.3.6.1.2.1.47.1.1.1.1.10"
	OIDEntPhysicalSerialNum   = "1.3.6.1.2.1.47.1.1.1.1.11"
	OIDEntPhysicalMfgName     = "1.3.6.1.2.1.47.1.1.1.1.12"
	OIDEntPhysicalModelName   = "1.3.6.1.2.1.47.1.1.1.1.13"
	OIDEntPhysicalIsFRU       = "1.3.6.1.2.1.47.1.1.1.1.16"

	// ENTITY-SENSOR-MIB (RFC 3433) entPhySensorTable
	OIDEntPhySensorType         = "1.3.6.1.2.1.99.1.1.1.1"
	OIDEntPhySensorScale        = "1.3.6.1.2.1.99.1.1.1.2"
	OIDEntPhySensorPrecision    = "1.3.6.1.2.1.99.1.1.1.3"
	OIDEntPhySensorValue        = "1.3.6.1.2.1.99.1.1.1.4"
	OIDEntPhySensorOperStatus   = "1.3.6.1.2.1.99.1.1.1.5"
	OIDEntPhySensorUnitsDisplay = "1.3.6.1.2.1.99.1.1.1.6"

	// HOST-RESOURCES-MIB (RFC 2790)
	OIDHrProcessorLoad          = "1.3.6.1.2.1.25.3.3.1.2"
	OIDHrStorageDescr           = "1.3.6.1.2.1.25.2.3.1.3"
	OIDHrStorageAllocationUnits = "1.3.6.1.2.1.25.2.3.1.4"
	OIDHrStorageSize            = "1.3.6.1.2.1.25.2.3.1.5"
	OIDHrStorageUsed            = "1.3.6.1.2.1.25.2.3.1.6"

	// CISCO-ENTITY-SENSOR-MIB
	OIDCiscoEntSensorType      = "1.3.6.1.4.1.9.9.91.1.1.1.1.1"
	OIDCiscoEntSensorScale     = "1.3.6.1.4.1.9.9.91.1.1.1.1.2"
	OIDCiscoEntSensorPrecision = "1.3.6.1.4.1.9.9.91.1.1.1.1.3"
	OIDCiscoEntSensorValue     = "1.3.6.1.4.1.9.9.91.1.1.1.1.4"
	OIDCiscoEntSensorStatus    = "1.3.6.1.4.1.9.9.91.1.1.1.1.5"

	// JUNIPER-DOM-MIB (jnxDomCurrentTable)
	OIDJnxDomRxPower    = "1.3.6.1.4.1.2636.3.60.1.1.1.1.5"
	OIDJnxDomTxBias     = "1.3.6.1.4.1.2636.3.60.1.1.1.1.6"
	OIDJnxDomTxPower    = "1.3.6.1.4.1.2636.3.60.1.1.1.1.7"
	OIDJnxDomModuleTemp = "1.3.6.1.4.1.2636.3.60.1.1.1.1.8"
	OIDJnxDomModuleVolt = "1.3.6.1.4.1.2636.3.60.1.1.1.1.9"

	// ARISTA-HARDWARE-UTILIZATION-MIB
	OIDAristaHWUtilName    = "1.3.6.1.4.1.30065.3.22.1.1.1.2"
	OIDAristaHWUtilInUse   = "1.3.6.1.4.1.30065.3.22.1.1.1.3"
	OIDAristaHWUtilMax     = "1.3.6.1.4.1.30065.3.22.1.1.1.4"
	OIDAristaHWUtilPercent = "1.3.6.1.4.1.30065.3.22.1.1.1.6"
)

// HardwareEntitySnapshot models an ENTITY-MIB physical component snapshot.
type HardwareEntitySnapshot struct {
	EntityIndex string `json:"entity_index"`
	ParentIndex string `json:"parent_index,omitempty"`
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
	EntityClass string `json:"entity_class"`
	Vendor      string `json:"vendor,omitempty"`
	ModelName   string `json:"model_name,omitempty"`
	SerialNum   string `json:"serial_number,omitempty"`
	HardwareRev string `json:"hardware_rev,omitempty"`
	FirmwareRev string `json:"firmware_rev,omitempty"`
	SoftwareRev string `json:"software_rev,omitempty"`
	IsFRU       bool   `json:"is_fru"`
}

// HardwareSensorSample models an ENTITY-SENSOR-MIB or vendor sensor reading
// destined for NATS JetStream (never direct DB writes).
type HardwareSensorSample struct {
	SensorIndex string  `json:"sensor_index"`
	EntityIndex string  `json:"entity_index,omitempty"`
	IfIndex     int     `json:"if_index,omitempty"`
	Name        string  `json:"name"`
	SensorClass string  `json:"sensor_class"`
	Value       float64 `json:"value"`
	Unit        string  `json:"unit"`
	Status      string  `json:"status"`
}

// OpticalDOMSample models a transceiver optical reading destined for NATS JetStream.
type OpticalDOMSample struct {
	IfIndex    int     `json:"if_index"`
	IfName     string  `json:"if_name,omitempty"`
	RxPowerDBM float64 `json:"rx_power_dbm"`
	HasRx      bool    `json:"has_rx"`
	TxPowerDBM float64 `json:"tx_power_dbm"`
	HasTx      bool    `json:"has_tx"`
	BiasMA     float64 `json:"bias_ma"`
	HasBias    bool    `json:"has_bias"`
	TempC      float64 `json:"temp_c"`
	HasTemp    bool    `json:"has_temp"`
	VoltageV   float64 `json:"voltage_v"`
	HasVoltage bool    `json:"has_voltage"`
	Source     string  `json:"source"`
}

// HardwareResourceSample models a TCAM/forwarding/storage utilization sample
// destined for NATS JetStream.
type HardwareResourceSample struct {
	ResourceKey    string  `json:"resource_key"`
	Name           string  `json:"name"`
	Category       string  `json:"category"`
	Used           float64 `json:"used"`
	Limit          float64 `json:"limit_value"`
	UtilizationPct float64 `json:"utilization_pct"`
	Unit           string  `json:"unit"`
}

// SNMPWalkEntry represents a single OID -> string value result from a table walk.
type SNMPWalkEntry struct {
	OID   string
	Value string
}

// HardwareMetricEnvelope is a canonical JetStream telemetry record produced by
// SNMP hardware/optical walkers.
type HardwareMetricEnvelope struct {
	Subject string            `json:"subject"`
	Metric  string            `json:"metric"`
	Value   float64           `json:"value"`
	Unit    string            `json:"unit"`
	Tags    map[string]string `json:"tags"`
}

// ScaleEntitySensorValue applies RFC 3433 EntitySensorDataScale and precision
// to a raw integer sensor reading.
func ScaleEntitySensorValue(raw float64, scaleCode int, precision int) float64 {
	// RFC 3433 EntitySensorDataScale:
	// 1=yocto(1e-24), 2=zepto(1e-21), 3=atto(1e-18), 4=femto(1e-15), 5=pico(1e-12),
	// 6=nano(1e-9), 7=micro(1e-6), 8=milli(1e-3), 9=units(1),
	// 10=kilo(1e3), 11=mega(1e6), 12=giga(1e9), 13=tera(1e12), 14=exa(1e18), 15=peta(1e15)
	scalePow := 0
	switch scaleCode {
	case 1:
		scalePow = -24
	case 2:
		scalePow = -21
	case 3:
		scalePow = -18
	case 4:
		scalePow = -15
	case 5:
		scalePow = -12
	case 6:
		scalePow = -9
	case 7:
		scalePow = -6
	case 8:
		scalePow = -3
	case 9:
		scalePow = 0
	case 10:
		scalePow = 3
	case 11:
		scalePow = 6
	case 12:
		scalePow = 9
	case 13:
		scalePow = 12
	case 14:
		scalePow = 18
	case 15:
		scalePow = 15
	}

	return raw * math.Pow10(scalePow-precision)
}

// MWToDBM converts optical power in milliwatts to dBm.
func MWToDBM(mw float64) (float64, bool) {
	if mw <= 0 || math.IsNaN(mw) || math.IsInf(mw, 0) {
		return 0, false
	}
	return math.Round(10.0*math.Log10(mw)*100) / 100, true
}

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
		switch {
		case hasOIDPrefix(oid, OIDEntPhysicalDescr):
			idx := oidSuffix(oid, OIDEntPhysicalDescr)
			ent := getOrCreate(idx)
			ent.Description = strings.TrimSpace(e.Value)
			out[idx] = ent
		case hasOIDPrefix(oid, OIDEntPhysicalContainedIn):
			idx := oidSuffix(oid, OIDEntPhysicalContainedIn)
			ent := getOrCreate(idx)
			ent.ParentIndex = strings.TrimSpace(e.Value)
			out[idx] = ent
		case hasOIDPrefix(oid, OIDEntPhysicalClass):
			idx := oidSuffix(oid, OIDEntPhysicalClass)
			ent := getOrCreate(idx)
			ent.EntityClass = entityClassFromCode(parseIntDefault(e.Value, 0))
			out[idx] = ent
		case hasOIDPrefix(oid, OIDEntPhysicalName):
			idx := oidSuffix(oid, OIDEntPhysicalName)
			ent := getOrCreate(idx)
			ent.Name = strings.TrimSpace(e.Value)
			out[idx] = ent
		case hasOIDPrefix(oid, OIDEntPhysicalHardwareRev):
			idx := oidSuffix(oid, OIDEntPhysicalHardwareRev)
			ent := getOrCreate(idx)
			ent.HardwareRev = strings.TrimSpace(e.Value)
			out[idx] = ent
		case hasOIDPrefix(oid, OIDEntPhysicalFirmwareRev):
			idx := oidSuffix(oid, OIDEntPhysicalFirmwareRev)
			ent := getOrCreate(idx)
			ent.FirmwareRev = strings.TrimSpace(e.Value)
			out[idx] = ent
		case hasOIDPrefix(oid, OIDEntPhysicalSoftwareRev):
			idx := oidSuffix(oid, OIDEntPhysicalSoftwareRev)
			ent := getOrCreate(idx)
			ent.SoftwareRev = strings.TrimSpace(e.Value)
			out[idx] = ent
		case hasOIDPrefix(oid, OIDEntPhysicalSerialNum):
			idx := oidSuffix(oid, OIDEntPhysicalSerialNum)
			ent := getOrCreate(idx)
			ent.SerialNum = strings.TrimSpace(e.Value)
			out[idx] = ent
		case hasOIDPrefix(oid, OIDEntPhysicalMfgName):
			idx := oidSuffix(oid, OIDEntPhysicalMfgName)
			ent := getOrCreate(idx)
			ent.Vendor = strings.TrimSpace(e.Value)
			out[idx] = ent
		case hasOIDPrefix(oid, OIDEntPhysicalModelName):
			idx := oidSuffix(oid, OIDEntPhysicalModelName)
			ent := getOrCreate(idx)
			ent.ModelName = strings.TrimSpace(e.Value)
			out[idx] = ent
		case hasOIDPrefix(oid, OIDEntPhysicalIsFRU):
			idx := oidSuffix(oid, OIDEntPhysicalIsFRU)
			ent := getOrCreate(idx)
			ent.IsFRU = parseIntDefault(e.Value, 2) == 1
			out[idx] = ent
		}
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

// ParseEntitySensorTable converts walked ENTITY-SENSOR-MIB or Cisco entity sensor
// entries into scaled HardwareSensorSample values correlated via entity hierarchy.
func ParseEntitySensorTable(
	entries []SNMPWalkEntry,
	entities map[string]HardwareEntitySnapshot,
	entityToIfIndex map[string]int,
) []HardwareSensorSample {
	type rawSensor struct {
		typeCode  int
		scaleCode int
		precision int
		rawValue  float64
		hasValue  bool
		status    string
		unit      string
	}
	raw := make(map[string]*rawSensor)
	ensure := func(idx string) *rawSensor {
		s, ok := raw[idx]
		if !ok {
			s = &rawSensor{scaleCode: 9, status: "unknown"}
			raw[idx] = s
		}
		return s
	}

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		switch {
		case hasOIDPrefix(oid, OIDEntPhySensorType):
			ensure(oidSuffix(oid, OIDEntPhySensorType)).typeCode = parseIntDefault(e.Value, 0)
		case hasOIDPrefix(oid, OIDCiscoEntSensorType):
			ensure(oidSuffix(oid, OIDCiscoEntSensorType)).typeCode = parseIntDefault(e.Value, 0)
		case hasOIDPrefix(oid, OIDEntPhySensorScale):
			ensure(oidSuffix(oid, OIDEntPhySensorScale)).scaleCode = parseIntDefault(e.Value, 9)
		case hasOIDPrefix(oid, OIDCiscoEntSensorScale):
			ensure(oidSuffix(oid, OIDCiscoEntSensorScale)).scaleCode = parseIntDefault(e.Value, 9)
		case hasOIDPrefix(oid, OIDEntPhySensorPrecision):
			ensure(oidSuffix(oid, OIDEntPhySensorPrecision)).precision = parseIntDefault(e.Value, 0)
		case hasOIDPrefix(oid, OIDCiscoEntSensorPrecision):
			ensure(oidSuffix(oid, OIDCiscoEntSensorPrecision)).precision = parseIntDefault(e.Value, 0)
		case hasOIDPrefix(oid, OIDEntPhySensorValue):
			s := ensure(oidSuffix(oid, OIDEntPhySensorValue))
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				s.rawValue = v
				s.hasValue = true
			}
		case hasOIDPrefix(oid, OIDCiscoEntSensorValue):
			s := ensure(oidSuffix(oid, OIDCiscoEntSensorValue))
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				s.rawValue = v
				s.hasValue = true
			}
		case hasOIDPrefix(oid, OIDEntPhySensorOperStatus):
			ensure(oidSuffix(oid, OIDEntPhySensorOperStatus)).status = sensorStatusFromCode(parseIntDefault(e.Value, 0))
		case hasOIDPrefix(oid, OIDCiscoEntSensorStatus):
			ensure(oidSuffix(oid, OIDCiscoEntSensorStatus)).status = sensorStatusFromCode(parseIntDefault(e.Value, 0))
		case hasOIDPrefix(oid, OIDEntPhySensorUnitsDisplay):
			ensure(oidSuffix(oid, OIDEntPhySensorUnitsDisplay)).unit = strings.TrimSpace(e.Value)
		}
	}

	keys := make([]string, 0, len(raw))
	for k := range raw {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	samples := make([]HardwareSensorSample, 0, len(keys))
	for _, idx := range keys {
		r := raw[idx]
		if !r.hasValue {
			continue
		}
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
		samples = append(samples, HardwareSensorSample{
			SensorIndex: idx,
			EntityIndex: idx,
			IfIndex:     ifIdx,
			Name:        name,
			SensorClass: class,
			Value:       ScaleEntitySensorValue(r.rawValue, r.scaleCode, r.precision),
			Unit:        unit,
			Status:      r.status,
		})
	}
	return samples
}

// ParseJuniperDOMTable parses JUNIPER-DOM-MIB (jnxDomCurrentTable) walk entries.
func ParseJuniperDOMTable(entries []SNMPWalkEntry) []OpticalDOMSample {
	byIf := make(map[int]*OpticalDOMSample)
	ensure := func(ifIdx int) *OpticalDOMSample {
		s, ok := byIf[ifIdx]
		if !ok {
			s = &OpticalDOMSample{IfIndex: ifIdx, Source: "snmp"}
			byIf[ifIdx] = s
		}
		return s
	}

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64)
		if err != nil {
			continue
		}
		switch {
		case hasOIDPrefix(oid, OIDJnxDomRxPower):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomRxPower), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.RxPowerDBM = v * 0.01
				s.HasRx = true
			}
		case hasOIDPrefix(oid, OIDJnxDomTxBias):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomTxBias), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.BiasMA = v * 0.002
				s.HasBias = true
			}
		case hasOIDPrefix(oid, OIDJnxDomTxPower):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomTxPower), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.TxPowerDBM = v * 0.01
				s.HasTx = true
			}
		case hasOIDPrefix(oid, OIDJnxDomModuleTemp):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomModuleTemp), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.TempC = v
				s.HasTemp = true
			}
		case hasOIDPrefix(oid, OIDJnxDomModuleVolt):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomModuleVolt), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.VoltageV = v * 0.001
				s.HasVoltage = true
			}
		}
	}

	ifIDs := make([]int, 0, len(byIf))
	for id := range byIf {
		ifIDs = append(ifIDs, id)
	}
	sort.Ints(ifIDs)

	out := make([]OpticalDOMSample, 0, len(ifIDs))
	for _, id := range ifIDs {
		out = append(out, *byIf[id])
	}
	return out
}

// ParseHostResourcesCPU parses HOST-RESOURCES-MIB hrProcessorLoad walk entries.
func ParseHostResourcesCPU(entries []SNMPWalkEntry) []HardwareResourceSample {
	var out []HardwareResourceSample
	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		if !hasOIDPrefix(oid, OIDHrProcessorLoad) {
			continue
		}
		idx := oidSuffix(oid, OIDHrProcessorLoad)
		val, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64)
		if err != nil {
			continue
		}
		out = append(out, HardwareResourceSample{
			ResourceKey:    "cpu_core_" + idx,
			Name:           "CPU Core " + idx,
			Category:       "cpu",
			Used:           val,
			Limit:          100,
			UtilizationPct: val,
			Unit:           "%",
		})
	}
	return out
}

// ParseAristaHardwareUtilTable parses ARISTA-HARDWARE-UTILIZATION-MIB entries.
func ParseAristaHardwareUtilTable(entries []SNMPWalkEntry) []HardwareResourceSample {
	byKey := make(map[string]*HardwareResourceSample)
	ensure := func(idx string) *HardwareResourceSample {
		r, ok := byKey[idx]
		if !ok {
			r = &HardwareResourceSample{
				ResourceKey: "arista_hw_" + idx,
				Category:    "tcam",
				Unit:        "entries",
			}
			byKey[idx] = r
		}
		return r
	}

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		switch {
		case hasOIDPrefix(oid, OIDAristaHWUtilName):
			idx := oidSuffix(oid, OIDAristaHWUtilName)
			ensure(idx).Name = strings.TrimSpace(e.Value)
		case hasOIDPrefix(oid, OIDAristaHWUtilInUse):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				ensure(oidSuffix(oid, OIDAristaHWUtilInUse)).Used = v
			}
		case hasOIDPrefix(oid, OIDAristaHWUtilMax):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				ensure(oidSuffix(oid, OIDAristaHWUtilMax)).Limit = v
			}
		case hasOIDPrefix(oid, OIDAristaHWUtilPercent):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				ensure(oidSuffix(oid, OIDAristaHWUtilPercent)).UtilizationPct = v
			}
		}
	}

	keys := make([]string, 0, len(byKey))
	for k := range byKey {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	out := make([]HardwareResourceSample, 0, len(keys))
	for _, k := range keys {
		r := byKey[k]
		if r.Name == "" {
			r.Name = r.ResourceKey
		}
		if r.UtilizationPct == 0 && r.Limit > 0 && r.Used > 0 {
			r.UtilizationPct = math.Round((r.Used/r.Limit)*10000) / 100
		}
		out = append(out, *r)
	}
	return out
}

// BuildOpticalJetStreamEnvelopes converts optical DOM samples to canonical
// JetStream telemetry envelopes (never direct DB writes).
func BuildOpticalJetStreamEnvelopes(deviceUID string, samples []OpticalDOMSample) []HardwareMetricEnvelope {
	var out []HardwareMetricEnvelope
	for _, s := range samples {
		baseTags := func() map[string]string {
			tags := map[string]string{
				"device_uid": deviceUID,
				"if_index":   strconv.Itoa(s.IfIndex),
				"source":     s.Source,
			}
			if s.IfName != "" {
				tags["if_name"] = s.IfName
			}
			return tags
		}
		if s.HasRx {
			out = append(out, HardwareMetricEnvelope{
				Subject: "metrics.optical.dom",
				Metric:  "transceiver.rx_power_dbm",
				Value:   s.RxPowerDBM,
				Unit:    "dBm",
				Tags:    baseTags(),
			})
		}
		if s.HasTx {
			out = append(out, HardwareMetricEnvelope{
				Subject: "metrics.optical.dom",
				Metric:  "transceiver.tx_power_dbm",
				Value:   s.TxPowerDBM,
				Unit:    "dBm",
				Tags:    baseTags(),
			})
		}
		if s.HasBias {
			out = append(out, HardwareMetricEnvelope{
				Subject: "metrics.optical.dom",
				Metric:  "transceiver.bias_ma",
				Value:   s.BiasMA,
				Unit:    "mA",
				Tags:    baseTags(),
			})
		}
		if s.HasTemp {
			out = append(out, HardwareMetricEnvelope{
				Subject: "metrics.optical.dom",
				Metric:  "transceiver.temp_c",
				Value:   s.TempC,
				Unit:    "Cel",
				Tags:    baseTags(),
			})
		}
		if s.HasVoltage {
			out = append(out, HardwareMetricEnvelope{
				Subject: "metrics.optical.dom",
				Metric:  "transceiver.voltage_v",
				Value:   s.VoltageV,
				Unit:    "V",
				Tags:    baseTags(),
			})
		}
	}
	return out
}

func hasOIDPrefix(oid, prefix string) bool {
	return strings.HasPrefix(oid, prefix+".")
}

func oidSuffix(oid, prefix string) string {
	return strings.TrimPrefix(oid, prefix+".")
}

func parseIntDefault(raw string, fallback int) int {
	v, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil {
		return fallback
	}
	return v
}

func entityClassFromCode(code int) string {
	switch code {
	case 3:
		return "chassis"
	case 4:
		return "backplane"
	case 6:
		return "power_supply"
	case 7:
		return "fan"
	case 8:
		return "sensor"
	case 9:
		return "module"
	case 10:
		return "port"
	case 11:
		return "stack"
	case 12:
		return "cpu"
	default:
		return "other"
	}
}

func sensorClassFromCode(code int) (string, string) {
	switch code {
	case 3, 4:
		return "voltage", "V"
	case 5:
		return "current", "A"
	case 6:
		return "power", "W"
	case 8:
		return "temperature", "Cel"
	case 9:
		return "humidity", "%"
	case 10:
		return "fan", "rpm"
	case 14:
		return "power", "dBm"
	default:
		return "other", ""
	}
}

func sensorStatusFromCode(code int) string {
	switch code {
	case 1:
		return "ok"
	case 2:
		return "unknown"
	case 3:
		return "alert"
	default:
		return "unknown"
	}
}
