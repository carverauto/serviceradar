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
	"context"
	"fmt"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/gosnmp/gosnmp"
)

const (
	sensorStatusUnknown = "unknown"
	sensorStatusAlert   = "alert"
	sensorStatusWarning = "warning"
	sensorClassFan      = "fan"
	sensorClassPower    = "power"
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
	OIDCiscoEntSensorType                = "1.3.6.1.4.1.9.9.91.1.1.1.1.1"
	OIDCiscoEntSensorScale               = "1.3.6.1.4.1.9.9.91.1.1.1.1.2"
	OIDCiscoEntSensorPrecision           = "1.3.6.1.4.1.9.9.91.1.1.1.1.3"
	OIDCiscoEntSensorValue               = "1.3.6.1.4.1.9.9.91.1.1.1.1.4"
	OIDCiscoEntSensorStatus              = "1.3.6.1.4.1.9.9.91.1.1.1.1.5"
	OIDCiscoEntSensorThresholdSeverity   = "1.3.6.1.4.1.9.9.91.1.2.1.1.2"
	OIDCiscoEntSensorThresholdRelation   = "1.3.6.1.4.1.9.9.91.1.2.1.1.3"
	OIDCiscoEntSensorThresholdValue      = "1.3.6.1.4.1.9.9.91.1.2.1.1.4"
	OIDCiscoEntSensorThresholdEvaluation = "1.3.6.1.4.1.9.9.91.1.2.1.1.5"

	// JUNIPER-DOM-MIB (jnxDomCurrentTable)
	OIDJnxDomRxPower     = "1.3.6.1.4.1.2636.3.60.1.1.1.1.5"
	OIDJnxDomTxBias      = "1.3.6.1.4.1.2636.3.60.1.1.1.1.6"
	OIDJnxDomTxPower     = "1.3.6.1.4.1.2636.3.60.1.1.1.1.7"
	OIDJnxDomModuleTemp  = "1.3.6.1.4.1.2636.3.60.1.1.1.1.8"
	OIDJnxDomRxHighAlarm = "1.3.6.1.4.1.2636.3.60.1.1.1.1.9"
	OIDJnxDomRxLowAlarm  = "1.3.6.1.4.1.2636.3.60.1.1.1.1.10"
	OIDJnxDomRxHighWarn  = "1.3.6.1.4.1.2636.3.60.1.1.1.1.11"
	OIDJnxDomRxLowWarn   = "1.3.6.1.4.1.2636.3.60.1.1.1.1.12"
	OIDJnxDomTxHighAlarm = "1.3.6.1.4.1.2636.3.60.1.1.1.1.13"
	OIDJnxDomTxLowAlarm  = "1.3.6.1.4.1.2636.3.60.1.1.1.1.14"
	OIDJnxDomTxHighWarn  = "1.3.6.1.4.1.2636.3.60.1.1.1.1.15"
	OIDJnxDomTxLowWarn   = "1.3.6.1.4.1.2636.3.60.1.1.1.1.16"
	OIDJnxDomModuleVolt  = "1.3.6.1.4.1.2636.3.60.1.1.1.1.25"

	// CISCO-MEMORY-POOL-MIB & CISCO-PROCESS-MIB
	OIDCiscoMemoryPoolName  = "1.3.6.1.4.1.9.9.48.1.1.1.2"
	OIDCiscoMemoryPoolUsed  = "1.3.6.1.4.1.9.9.48.1.1.1.5"
	OIDCiscoMemoryPoolFree  = "1.3.6.1.4.1.9.9.48.1.1.1.6"
	OIDCiscoCPUTotal5min    = "1.3.6.1.4.1.9.9.109.1.1.1.1.5"
	OIDCiscoCPUTotal5minRev = "1.3.6.1.4.1.9.9.109.1.1.1.1.8"

	// JUNIPER-MIB (jnxOperatingTable)
	OIDJnxOperatingDescr  = "1.3.6.1.4.1.2636.3.1.13.1.5"
	OIDJnxOperatingCPU    = "1.3.6.1.4.1.2636.3.1.13.1.8"
	OIDJnxOperatingBuffer = "1.3.6.1.4.1.2636.3.1.13.1.11"

	// ARISTA-HARDWARE-UTILIZATION-MIB (aristaHardwareUtilizationEntry columns 1..7)
	OIDAristaHWUtilResource          = "1.3.6.1.4.1.30065.3.22.1.1.1.1"
	OIDAristaHWUtilFeature           = "1.3.6.1.4.1.30065.3.22.1.1.1.2"
	OIDAristaHWUtilForwardingElement = "1.3.6.1.4.1.30065.3.22.1.1.1.3"
	OIDAristaHWUtilInUse             = "1.3.6.1.4.1.30065.3.22.1.1.1.4"
	OIDAristaHWUtilFree              = "1.3.6.1.4.1.30065.3.22.1.1.1.5"
	OIDAristaHWUtilMax               = "1.3.6.1.4.1.30065.3.22.1.1.1.7"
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
	SensorIndex  string  `json:"sensor_index"`
	EntityIndex  string  `json:"entity_index,omitempty"`
	IfIndex      int     `json:"if_index,omitempty"`
	Name         string  `json:"name"`
	SensorClass  string  `json:"sensor_class"`
	Value        float64 `json:"value"`
	Unit         string  `json:"unit"`
	Status       string  `json:"status"`
	LowWarn      float64 `json:"low_warn,omitempty"`
	HasLowWarn   bool    `json:"has_low_warn,omitempty"`
	LowAlarm     float64 `json:"low_alarm,omitempty"`
	HasLowAlarm  bool    `json:"has_low_alarm,omitempty"`
	HighWarn     float64 `json:"high_warn,omitempty"`
	HasHighWarn  bool    `json:"has_high_warn,omitempty"`
	HighAlarm    float64 `json:"high_alarm,omitempty"`
	HasHighAlarm bool    `json:"has_high_alarm,omitempty"`
}

// OpticalDOMSample models a transceiver optical reading destined for NATS JetStream.
type OpticalDOMSample struct {
	IfIndex        int     `json:"if_index"`
	IfName         string  `json:"if_name,omitempty"`
	FormFactor     string  `json:"form_factor,omitempty"`
	Vendor         string  `json:"vendor,omitempty"`
	PartNumber     string  `json:"part_number,omitempty"`
	SerialNumber   string  `json:"serial_number,omitempty"`
	RxPowerDBM     float64 `json:"rx_power_dbm"`
	HasRx          bool    `json:"has_rx"`
	TxPowerDBM     float64 `json:"tx_power_dbm"`
	HasTx          bool    `json:"has_tx"`
	BiasMA         float64 `json:"bias_ma"`
	HasBias        bool    `json:"has_bias"`
	TempC          float64 `json:"temp_c"`
	HasTemp        bool    `json:"has_temp"`
	VoltageV       float64 `json:"voltage_v"`
	HasVoltage     bool    `json:"has_voltage"`
	RxHighAlarmDBM float64 `json:"rx_high_alarm_dbm,omitempty"`
	HasRxHighAlarm bool    `json:"has_rx_high_alarm,omitempty"`
	RxLowAlarmDBM  float64 `json:"rx_low_alarm_dbm,omitempty"`
	HasRxLowAlarm  bool    `json:"has_rx_low_alarm,omitempty"`
	RxHighWarnDBM  float64 `json:"rx_high_warn_dbm,omitempty"`
	HasRxHighWarn  bool    `json:"has_rx_high_warn,omitempty"`
	RxLowWarnDBM   float64 `json:"rx_low_warn_dbm,omitempty"`
	HasRxLowWarn   bool    `json:"has_rx_low_warn,omitempty"`
	TxHighAlarmDBM float64 `json:"tx_high_alarm_dbm,omitempty"`
	HasTxHighAlarm bool    `json:"has_tx_high_alarm,omitempty"`
	TxLowAlarmDBM  float64 `json:"tx_low_alarm_dbm,omitempty"`
	HasTxLowAlarm  bool    `json:"has_tx_low_alarm,omitempty"`
	TxHighWarnDBM  float64 `json:"tx_high_warn_dbm,omitempty"`
	HasTxHighWarn  bool    `json:"has_tx_high_warn,omitempty"`
	TxLowWarnDBM   float64 `json:"tx_low_warn_dbm,omitempty"`
	HasTxLowWarn   bool    `json:"has_tx_low_warn,omitempty"`
	Source         string  `json:"source"`
}

// HardwareResourceSample models a TCAM/forwarding/storage utilization sample
// destined for NATS JetStream.
type HardwareResourceSample struct {
	ResourceKey    string  `json:"resource_key"`
	Name           string  `json:"name"`
	Category       string  `json:"category"`
	Used           float64 `json:"used"`
	HasUsed        bool    `json:"has_used,omitempty"`
	Limit          float64 `json:"limit_value"`
	HasLimit       bool    `json:"has_limit,omitempty"`
	UtilizationPct float64 `json:"utilization_pct"`
	HasUtilization bool    `json:"has_utilization,omitempty"`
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
	Subject      string            `json:"subject"`
	Metric       string            `json:"metric"`
	Value        float64           `json:"value"`
	ValueMissing bool              `json:"value_missing,omitempty"`
	Unit         string            `json:"unit"`
	ObservedAt   time.Time         `json:"observed_at,omitempty"`
	Tags         map[string]string `json:"tags"`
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

type rawEntityThreshold struct {
	severity   int
	relation   int
	rawValue   float64
	hasValue   bool
	evaluation int
}

type rawEntitySensor struct {
	typeCode   int
	scaleCode  int
	precision  int
	rawValue   float64
	hasValue   bool
	status     string
	unit       string
	thresholds map[string]*rawEntityThreshold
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
	switch {
	case hasOIDPrefix(oid, OIDEntPhySensorType):
		ensureEntitySensor(raw, oidSuffix(oid, OIDEntPhySensorType)).typeCode = parseIntDefault(value, 0)
	case hasOIDPrefix(oid, OIDCiscoEntSensorType):
		ensureEntitySensor(raw, oidSuffix(oid, OIDCiscoEntSensorType)).typeCode = parseIntDefault(value, 0)
	case hasOIDPrefix(oid, OIDEntPhySensorScale):
		ensureEntitySensor(raw, oidSuffix(oid, OIDEntPhySensorScale)).scaleCode = parseIntDefault(value, 9)
	case hasOIDPrefix(oid, OIDCiscoEntSensorScale):
		ensureEntitySensor(raw, oidSuffix(oid, OIDCiscoEntSensorScale)).scaleCode = parseIntDefault(value, 9)
	case hasOIDPrefix(oid, OIDEntPhySensorPrecision):
		ensureEntitySensor(raw, oidSuffix(oid, OIDEntPhySensorPrecision)).precision = parseIntDefault(value, 0)
	case hasOIDPrefix(oid, OIDCiscoEntSensorPrecision):
		ensureEntitySensor(raw, oidSuffix(oid, OIDCiscoEntSensorPrecision)).precision = parseIntDefault(value, 0)
	case hasOIDPrefix(oid, OIDEntPhySensorValue):
		setRawSensorValue(ensureEntitySensor(raw, oidSuffix(oid, OIDEntPhySensorValue)), value)
	case hasOIDPrefix(oid, OIDCiscoEntSensorValue):
		setRawSensorValue(ensureEntitySensor(raw, oidSuffix(oid, OIDCiscoEntSensorValue)), value)
	case hasOIDPrefix(oid, OIDEntPhySensorOperStatus):
		ensureEntitySensor(raw, oidSuffix(oid, OIDEntPhySensorOperStatus)).status = sensorStatusFromCode(parseIntDefault(value, 0))
	case hasOIDPrefix(oid, OIDCiscoEntSensorStatus):
		ensureEntitySensor(raw, oidSuffix(oid, OIDCiscoEntSensorStatus)).status = sensorStatusFromCode(parseIntDefault(value, 0))
	case hasOIDPrefix(oid, OIDEntPhySensorUnitsDisplay):
		ensureEntitySensor(raw, oidSuffix(oid, OIDEntPhySensorUnitsDisplay)).unit = strings.TrimSpace(value)
	default:
		return false
	}
	return true
}

func setRawSensorValue(s *rawEntitySensor, value string) {
	if v, err := strconv.ParseFloat(strings.TrimSpace(value), 64); err == nil {
		s.rawValue = v
		s.hasValue = true
	}
}

func applyEntityThresholdEntry(raw map[string]*rawEntitySensor, oid, value string) {
	switch {
	case hasOIDPrefix(oid, OIDCiscoEntSensorThresholdSeverity):
		if t := ensureEntityThreshold(raw, oidSuffix(oid, OIDCiscoEntSensorThresholdSeverity)); t != nil {
			t.severity = parseIntDefault(value, 0)
		}
	case hasOIDPrefix(oid, OIDCiscoEntSensorThresholdRelation):
		if t := ensureEntityThreshold(raw, oidSuffix(oid, OIDCiscoEntSensorThresholdRelation)); t != nil {
			t.relation = parseIntDefault(value, 0)
		}
	case hasOIDPrefix(oid, OIDCiscoEntSensorThresholdValue):
		if t := ensureEntityThreshold(raw, oidSuffix(oid, OIDCiscoEntSensorThresholdValue)); t != nil {
			if v, err := strconv.ParseFloat(strings.TrimSpace(value), 64); err == nil {
				t.rawValue = v
				t.hasValue = true
			}
		}
	case hasOIDPrefix(oid, OIDCiscoEntSensorThresholdEvaluation):
		if t := ensureEntityThreshold(raw, oidSuffix(oid, OIDCiscoEntSensorThresholdEvaluation)); t != nil {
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
				s.BiasMA = v * 0.001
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
		case hasOIDPrefix(oid, OIDJnxDomRxHighAlarm):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomRxHighAlarm), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.RxHighAlarmDBM = v * 0.01
				s.HasRxHighAlarm = true
			}
		case hasOIDPrefix(oid, OIDJnxDomRxLowAlarm):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomRxLowAlarm), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.RxLowAlarmDBM = v * 0.01
				s.HasRxLowAlarm = true
			}
		case hasOIDPrefix(oid, OIDJnxDomRxHighWarn):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomRxHighWarn), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.RxHighWarnDBM = v * 0.01
				s.HasRxHighWarn = true
			}
		case hasOIDPrefix(oid, OIDJnxDomRxLowWarn):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomRxLowWarn), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.RxLowWarnDBM = v * 0.01
				s.HasRxLowWarn = true
			}
		case hasOIDPrefix(oid, OIDJnxDomTxHighAlarm):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomTxHighAlarm), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.TxHighAlarmDBM = v * 0.01
				s.HasTxHighAlarm = true
			}
		case hasOIDPrefix(oid, OIDJnxDomTxLowAlarm):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomTxLowAlarm), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.TxLowAlarmDBM = v * 0.01
				s.HasTxLowAlarm = true
			}
		case hasOIDPrefix(oid, OIDJnxDomTxHighWarn):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomTxHighWarn), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.TxHighWarnDBM = v * 0.01
				s.HasTxHighWarn = true
			}
		case hasOIDPrefix(oid, OIDJnxDomTxLowWarn):
			ifIdx := parseIntDefault(oidSuffix(oid, OIDJnxDomTxLowWarn), 0)
			if ifIdx > 0 {
				s := ensure(ifIdx)
				s.TxLowWarnDBM = v * 0.01
				s.HasTxLowWarn = true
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

	return sortedDOMSamples(byIf)
}

func sortedDOMSamples(byIf map[int]*OpticalDOMSample) []OpticalDOMSample {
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
			HasUsed:        true,
			Limit:          100,
			HasLimit:       true,
			UtilizationPct: val,
			HasUtilization: true,
			Unit:           "%",
		})
	}
	return out
}

// ParseHostResourcesMemory parses HOST-RESOURCES-MIB hrStorageTable entries for
// RAM, buffers, cached, and swap memory pools into HardwareResourceSample values.
func ParseHostResourcesMemory(entries []SNMPWalkEntry) []HardwareResourceSample {
	type storageRow struct {
		descr string
		units float64
		size  float64
		used  float64
		hasU  bool
		hasS  bool
		hasUs bool
	}

	byIdx := make(map[string]*storageRow)
	ensure := func(idx string) *storageRow {
		r, ok := byIdx[idx]
		if !ok {
			r = &storageRow{units: 1}
			byIdx[idx] = r
		}
		return r
	}

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		switch {
		case hasOIDPrefix(oid, OIDHrStorageDescr):
			ensure(oidSuffix(oid, OIDHrStorageDescr)).descr = strings.TrimSpace(e.Value)
		case hasOIDPrefix(oid, OIDHrStorageAllocationUnits):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil && v > 0 {
				r := ensure(oidSuffix(oid, OIDHrStorageAllocationUnits))
				r.units = v
				r.hasU = true
			}
		case hasOIDPrefix(oid, OIDHrStorageSize):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				r := ensure(oidSuffix(oid, OIDHrStorageSize))
				r.size = v
				r.hasS = true
			}
		case hasOIDPrefix(oid, OIDHrStorageUsed):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				r := ensure(oidSuffix(oid, OIDHrStorageUsed))
				r.used = v
				r.hasUs = true
			}
		}
	}

	keys := make([]string, 0, len(byIdx))
	for k := range byIdx {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	var out []HardwareResourceSample
	for _, k := range keys {
		r := byIdx[k]
		lower := strings.ToLower(r.descr)
		if !strings.Contains(lower, "memory") && !strings.Contains(lower, "ram") &&
			!strings.Contains(lower, "swap") && !strings.Contains(lower, "buffer") &&
			!strings.Contains(lower, "cache") {
			continue
		}
		limitBytes := r.size * r.units
		usedBytes := r.used * r.units
		hasLimit := r.hasS && limitBytes > 0
		hasUtil := r.hasUs && hasLimit
		var pct float64
		if hasUtil {
			pct = math.Round((usedBytes/limitBytes)*10000) / 100
		}
		out = append(out, HardwareResourceSample{
			ResourceKey:    "hr_memory_" + k,
			Name:           r.descr,
			Category:       "memory",
			Used:           usedBytes,
			HasUsed:        r.hasUs,
			Limit:          limitBytes,
			HasLimit:       hasLimit,
			UtilizationPct: pct,
			HasUtilization: hasUtil,
			Unit:           "By",
		})
	}
	return out
}

// ParseVendorModuleResources parses per-module CPU and memory resources from
// CISCO-MEMORY-POOL-MIB, CISCO-PROCESS-MIB, and JUNIPER-MIB jnxOperatingTable.
func ParseVendorModuleResources(entries []SNMPWalkEntry) []HardwareResourceSample {
	type ciscoMem struct {
		name    string
		used    float64
		free    float64
		hasUsed bool
		hasFree bool
	}
	type jnxMod struct {
		descr  string
		cpu    float64
		hasCPU bool
		buf    float64
		hasBuf bool
	}

	ciscoMems := make(map[string]*ciscoMem)
	ciscoCPUs := make(map[string]float64)
	jnxMods := make(map[string]*jnxMod)

	ensureCiscoMem := func(idx string) *ciscoMem {
		r, ok := ciscoMems[idx]
		if !ok {
			r = &ciscoMem{}
			ciscoMems[idx] = r
		}
		return r
	}
	ensureJnxMod := func(idx string) *jnxMod {
		r, ok := jnxMods[idx]
		if !ok {
			r = &jnxMod{}
			jnxMods[idx] = r
		}
		return r
	}

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		switch {
		case hasOIDPrefix(oid, OIDCiscoMemoryPoolName):
			ensureCiscoMem(oidSuffix(oid, OIDCiscoMemoryPoolName)).name = strings.TrimSpace(e.Value)
		case hasOIDPrefix(oid, OIDCiscoMemoryPoolUsed):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				r := ensureCiscoMem(oidSuffix(oid, OIDCiscoMemoryPoolUsed))
				r.used = v
				r.hasUsed = true
			}
		case hasOIDPrefix(oid, OIDCiscoMemoryPoolFree):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				r := ensureCiscoMem(oidSuffix(oid, OIDCiscoMemoryPoolFree))
				r.free = v
				r.hasFree = true
			}
		case hasOIDPrefix(oid, OIDCiscoCPUTotal5minRev):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				ciscoCPUs[oidSuffix(oid, OIDCiscoCPUTotal5minRev)] = v
			}
		case hasOIDPrefix(oid, OIDCiscoCPUTotal5min):
			idx := oidSuffix(oid, OIDCiscoCPUTotal5min)
			if _, exists := ciscoCPUs[idx]; !exists {
				if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
					ciscoCPUs[idx] = v
				}
			}
		case hasOIDPrefix(oid, OIDJnxOperatingDescr):
			ensureJnxMod(oidSuffix(oid, OIDJnxOperatingDescr)).descr = strings.TrimSpace(e.Value)
		case hasOIDPrefix(oid, OIDJnxOperatingCPU):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				r := ensureJnxMod(oidSuffix(oid, OIDJnxOperatingCPU))
				r.cpu = v
				r.hasCPU = true
			}
		case hasOIDPrefix(oid, OIDJnxOperatingBuffer):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				r := ensureJnxMod(oidSuffix(oid, OIDJnxOperatingBuffer))
				r.buf = v
				r.hasBuf = true
			}
		}
	}

	var out []HardwareResourceSample

	ciscoMemKeys := make([]string, 0, len(ciscoMems))
	for k := range ciscoMems {
		ciscoMemKeys = append(ciscoMemKeys, k)
	}
	sort.Strings(ciscoMemKeys)
	for _, k := range ciscoMemKeys {
		r := ciscoMems[k]
		total := r.used + r.free
		hasLimit := r.hasUsed && r.hasFree && total > 0
		var pct float64
		if hasLimit {
			pct = math.Round((r.used/total)*10000) / 100
		}
		name := r.name
		if name == "" {
			name = "Memory Pool " + k
		}
		out = append(out, HardwareResourceSample{
			ResourceKey:    "cisco_mem_" + k,
			Name:           name,
			Category:       "memory",
			Used:           r.used,
			HasUsed:        r.hasUsed,
			Limit:          total,
			HasLimit:       hasLimit,
			UtilizationPct: pct,
			HasUtilization: hasLimit,
			Unit:           "By",
		})
	}

	ciscoCPUKeys := make([]string, 0, len(ciscoCPUs))
	for k := range ciscoCPUs {
		ciscoCPUKeys = append(ciscoCPUKeys, k)
	}
	sort.Strings(ciscoCPUKeys)
	for _, k := range ciscoCPUKeys {
		v := ciscoCPUs[k]
		out = append(out, HardwareResourceSample{
			ResourceKey:    "cisco_cpu_" + k,
			Name:           "CPU Module " + k,
			Category:       "cpu",
			Used:           v,
			HasUsed:        true,
			Limit:          100,
			HasLimit:       true,
			UtilizationPct: v,
			HasUtilization: true,
			Unit:           "%",
		})
	}

	jnxKeys := make([]string, 0, len(jnxMods))
	for k := range jnxMods {
		jnxKeys = append(jnxKeys, k)
	}
	sort.Strings(jnxKeys)
	for _, k := range jnxKeys {
		r := jnxMods[k]
		label := r.descr
		if label == "" {
			label = "Module " + k
		}
		if r.hasCPU {
			out = append(out, HardwareResourceSample{
				ResourceKey:    "jnx_cpu_" + k,
				Name:           label + " CPU",
				Category:       "cpu",
				Used:           r.cpu,
				HasUsed:        true,
				Limit:          100,
				HasLimit:       true,
				UtilizationPct: r.cpu,
				HasUtilization: true,
				Unit:           "%",
			})
		}
		if r.hasBuf {
			out = append(out, HardwareResourceSample{
				ResourceKey:    "jnx_mem_" + k,
				Name:           label + " Memory",
				Category:       "memory",
				Used:           r.buf,
				HasUsed:        true,
				Limit:          100,
				HasLimit:       true,
				UtilizationPct: r.buf,
				HasUtilization: true,
				Unit:           "%",
			})
		}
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
		ent := entities[sensor.EntityIndex]
		label := strings.ToLower(strings.TrimSpace(sensor.Name + " " + ent.Description))
		isRx := strings.Contains(label, "rx") || strings.Contains(label, "receive") || strings.Contains(label, "input")
		isTx := strings.Contains(label, "tx") || strings.Contains(label, "transmit") || strings.Contains(label, "output")
		isPower := sensor.Unit == "dBm" || sensor.SensorClass == sensorClassPower || strings.Contains(label, "power")
		isBias := strings.Contains(label, "bias") || sensor.SensorClass == "current"

		switch {
		case isPower && isRx:
			if dbm, ok := opticalPowerToDBM(sensor.Value, sensor.Unit); ok {
				s := ensure(sensor.IfIndex, sensor.EntityIndex)
				s.RxPowerDBM = dbm
				s.HasRx = true
				if sensor.HasLowAlarm {
					if v, ok := opticalPowerToDBM(sensor.LowAlarm, sensor.Unit); ok {
						s.RxLowAlarmDBM = v
						s.HasRxLowAlarm = true
					}
				}
				if sensor.HasLowWarn {
					if v, ok := opticalPowerToDBM(sensor.LowWarn, sensor.Unit); ok {
						s.RxLowWarnDBM = v
						s.HasRxLowWarn = true
					}
				}
				if sensor.HasHighWarn {
					if v, ok := opticalPowerToDBM(sensor.HighWarn, sensor.Unit); ok {
						s.RxHighWarnDBM = v
						s.HasRxHighWarn = true
					}
				}
				if sensor.HasHighAlarm {
					if v, ok := opticalPowerToDBM(sensor.HighAlarm, sensor.Unit); ok {
						s.RxHighAlarmDBM = v
						s.HasRxHighAlarm = true
					}
				}
			}
		case isPower && isTx:
			if dbm, ok := opticalPowerToDBM(sensor.Value, sensor.Unit); ok {
				s := ensure(sensor.IfIndex, sensor.EntityIndex)
				s.TxPowerDBM = dbm
				s.HasTx = true
				if sensor.HasLowAlarm {
					if v, ok := opticalPowerToDBM(sensor.LowAlarm, sensor.Unit); ok {
						s.TxLowAlarmDBM = v
						s.HasTxLowAlarm = true
					}
				}
				if sensor.HasLowWarn {
					if v, ok := opticalPowerToDBM(sensor.LowWarn, sensor.Unit); ok {
						s.TxLowWarnDBM = v
						s.HasTxLowWarn = true
					}
				}
				if sensor.HasHighWarn {
					if v, ok := opticalPowerToDBM(sensor.HighWarn, sensor.Unit); ok {
						s.TxHighWarnDBM = v
						s.HasTxHighWarn = true
					}
				}
				if sensor.HasHighAlarm {
					if v, ok := opticalPowerToDBM(sensor.HighAlarm, sensor.Unit); ok {
						s.TxHighAlarmDBM = v
						s.HasTxHighAlarm = true
					}
				}
			}
		case isBias:
			s := ensure(sensor.IfIndex, sensor.EntityIndex)
			val := sensor.Value
			if sensor.Unit == "A" {
				val *= 1000.0
			}
			s.BiasMA = val
			s.HasBias = true
		case sensor.SensorClass == "temperature":
			s := ensure(sensor.IfIndex, sensor.EntityIndex)
			s.TempC = sensor.Value
			s.HasTemp = true
		case sensor.SensorClass == "voltage":
			s := ensure(sensor.IfIndex, sensor.EntityIndex)
			s.VoltageV = sensor.Value
			s.HasVoltage = true
		}
	}

	return sortedDOMSamples(byIf)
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
	case "dBm", "":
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

// ParseAristaHardwareUtilTable parses ARISTA-HARDWARE-UTILIZATION-MIB entries.
func ParseAristaHardwareUtilTable(entries []SNMPWalkEntry) []HardwareResourceSample {
	type aristaRow struct {
		resource          string
		feature           string
		forwardingElement string
		inUse             float64
		free              float64
		maxEntries        float64
		hasInUse          bool
		hasFree           bool
		hasMax            bool
	}

	byKey := make(map[string]*aristaRow)
	ensure := func(idx string) *aristaRow {
		r, ok := byKey[idx]
		if !ok {
			r = &aristaRow{}
			byKey[idx] = r
		}
		return r
	}

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		switch {
		case hasOIDPrefix(oid, OIDAristaHWUtilResource):
			ensure(oidSuffix(oid, OIDAristaHWUtilResource)).resource = strings.TrimSpace(e.Value)
		case hasOIDPrefix(oid, OIDAristaHWUtilFeature):
			ensure(oidSuffix(oid, OIDAristaHWUtilFeature)).feature = strings.TrimSpace(e.Value)
		case hasOIDPrefix(oid, OIDAristaHWUtilForwardingElement):
			ensure(oidSuffix(oid, OIDAristaHWUtilForwardingElement)).forwardingElement = strings.TrimSpace(e.Value)
		case hasOIDPrefix(oid, OIDAristaHWUtilInUse):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				row := ensure(oidSuffix(oid, OIDAristaHWUtilInUse))
				row.inUse = v
				row.hasInUse = true
			}
		case hasOIDPrefix(oid, OIDAristaHWUtilFree):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				row := ensure(oidSuffix(oid, OIDAristaHWUtilFree))
				row.free = v
				row.hasFree = true
			}
		case hasOIDPrefix(oid, OIDAristaHWUtilMax):
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				row := ensure(oidSuffix(oid, OIDAristaHWUtilMax))
				row.maxEntries = v
				row.hasMax = true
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
		parts := make([]string, 0, 3)
		for _, p := range []string{r.resource, r.feature, r.forwardingElement} {
			if p != "" {
				parts = append(parts, p)
			}
		}
		name := strings.Join(parts, " / ")
		if name == "" {
			name = "arista_hw_" + k
		}
		var limit float64
		var hasLimit bool
		switch {
		case r.hasMax && r.maxEntries > 0:
			limit = r.maxEntries
			hasLimit = true
		case r.hasInUse && r.hasFree && (r.inUse+r.free) > 0:
			limit = r.inUse + r.free
			hasLimit = true
		}
		var pct float64
		hasUtil := r.hasInUse && hasLimit && limit > 0
		if hasUtil {
			pct = math.Round((r.inUse/limit)*10000) / 100
		}
		out = append(out, HardwareResourceSample{
			ResourceKey:    "arista_hw_" + k,
			Name:           name,
			Category:       "tcam",
			Used:           r.inUse,
			HasUsed:        r.hasInUse,
			Limit:          limit,
			HasLimit:       hasLimit,
			UtilizationPct: pct,
			HasUtilization: hasUtil,
			Unit:           "entries",
		})
	}
	return out
}

// BuildOpticalJetStreamEnvelopes converts optical DOM samples to canonical
// JetStream telemetry envelopes (never direct DB writes).
func BuildOpticalJetStreamEnvelopes(deviceUID string, samples []OpticalDOMSample) []HardwareMetricEnvelope {
	observedAt := time.Now().UTC()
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
			if s.FormFactor != "" {
				tags["form_factor"] = s.FormFactor
			}
			if s.Vendor != "" {
				tags["vendor"] = s.Vendor
			}
			if s.PartNumber != "" {
				tags["part_number"] = s.PartNumber
			}
			if s.SerialNumber != "" {
				tags["serial_number"] = s.SerialNumber
			}
			if s.HasRxLowAlarm {
				tags["rx_low_alarm_dbm"] = strconv.FormatFloat(s.RxLowAlarmDBM, 'f', -1, 64)
			}
			if s.HasRxLowWarn {
				tags["rx_low_warn_dbm"] = strconv.FormatFloat(s.RxLowWarnDBM, 'f', -1, 64)
			}
			if s.HasRxHighWarn {
				tags["rx_high_warn_dbm"] = strconv.FormatFloat(s.RxHighWarnDBM, 'f', -1, 64)
			}
			if s.HasRxHighAlarm {
				tags["rx_high_alarm_dbm"] = strconv.FormatFloat(s.RxHighAlarmDBM, 'f', -1, 64)
			}
			if s.HasTxLowAlarm {
				tags["tx_low_alarm_dbm"] = strconv.FormatFloat(s.TxLowAlarmDBM, 'f', -1, 64)
			}
			if s.HasTxLowWarn {
				tags["tx_low_warn_dbm"] = strconv.FormatFloat(s.TxLowWarnDBM, 'f', -1, 64)
			}
			if s.HasTxHighWarn {
				tags["tx_high_warn_dbm"] = strconv.FormatFloat(s.TxHighWarnDBM, 'f', -1, 64)
			}
			if s.HasTxHighAlarm {
				tags["tx_high_alarm_dbm"] = strconv.FormatFloat(s.TxHighAlarmDBM, 'f', -1, 64)
			}
			return tags
		}
		if s.HasRx {
			out = append(out, HardwareMetricEnvelope{
				Subject:    "metrics.optical.dom",
				Metric:     "transceiver.rx_power_dbm",
				Value:      s.RxPowerDBM,
				Unit:       "dBm",
				ObservedAt: observedAt,
				Tags:       baseTags(),
			})
		}
		if s.HasTx {
			out = append(out, HardwareMetricEnvelope{
				Subject:    "metrics.optical.dom",
				Metric:     "transceiver.tx_power_dbm",
				Value:      s.TxPowerDBM,
				Unit:       "dBm",
				ObservedAt: observedAt,
				Tags:       baseTags(),
			})
		}
		if s.HasBias {
			out = append(out, HardwareMetricEnvelope{
				Subject:    "metrics.optical.dom",
				Metric:     "transceiver.bias_ma",
				Value:      s.BiasMA,
				Unit:       "mA",
				ObservedAt: observedAt,
				Tags:       baseTags(),
			})
		}
		if s.HasTemp {
			out = append(out, HardwareMetricEnvelope{
				Subject:    "metrics.optical.dom",
				Metric:     "transceiver.temp_c",
				Value:      s.TempC,
				Unit:       "Cel",
				ObservedAt: observedAt,
				Tags:       baseTags(),
			})
		}
		if s.HasVoltage {
			out = append(out, HardwareMetricEnvelope{
				Subject:    "metrics.optical.dom",
				Metric:     "transceiver.voltage_v",
				Value:      s.VoltageV,
				Unit:       "V",
				ObservedAt: observedAt,
				Tags:       baseTags(),
			})
		}
	}
	return out
}

// BuildSensorJetStreamEnvelopes converts hardware environmental sensor samples
// into canonical JetStream envelopes on metrics.hardware.sensors.
func BuildSensorJetStreamEnvelopes(deviceUID string, samples []HardwareSensorSample) []HardwareMetricEnvelope {
	observedAt := time.Now().UTC()
	out := make([]HardwareMetricEnvelope, 0, len(samples))
	for _, s := range samples {
		tags := map[string]string{
			"device_uid":   deviceUID,
			"sensor_index": s.SensorIndex,
			"name":         s.Name,
			"sensor_class": s.SensorClass,
			"status":       s.Status,
			"source":       "snmp",
		}
		if s.EntityIndex != "" {
			tags["entity_index"] = s.EntityIndex
		}
		if s.IfIndex > 0 {
			tags["if_index"] = strconv.Itoa(s.IfIndex)
		}
		if s.HasLowWarn {
			tags["low_warn"] = strconv.FormatFloat(s.LowWarn, 'f', -1, 64)
		}
		if s.HasLowAlarm {
			tags["low_alarm"] = strconv.FormatFloat(s.LowAlarm, 'f', -1, 64)
		}
		if s.HasHighWarn {
			tags["high_warn"] = strconv.FormatFloat(s.HighWarn, 'f', -1, 64)
		}
		if s.HasHighAlarm {
			tags["high_alarm"] = strconv.FormatFloat(s.HighAlarm, 'f', -1, 64)
		}
		metricName := "hardware.sensor.value"
		switch s.SensorClass {
		case "temperature":
			metricName = "hardware.sensor.temperature"
		case sensorClassFan:
			metricName = "hardware.sensor.fan_rpm"
		case "voltage":
			metricName = "hardware.sensor.voltage"
		case "current":
			metricName = "hardware.sensor.current"
		case sensorClassPower:
			metricName = "hardware.sensor.power"
		}
		out = append(out, HardwareMetricEnvelope{
			Subject:    "metrics.hardware.sensors",
			Metric:     metricName,
			Value:      s.Value,
			Unit:       s.Unit,
			ObservedAt: observedAt,
			Tags:       tags,
		})
	}
	return out
}

// BuildResourceJetStreamEnvelopes converts hardware resource samples into
// canonical JetStream envelopes on metrics.hardware.resources.
func BuildResourceJetStreamEnvelopes(deviceUID string, samples []HardwareResourceSample) []HardwareMetricEnvelope {
	observedAt := time.Now().UTC()
	out := make([]HardwareMetricEnvelope, 0, len(samples))
	for _, r := range samples {
		tags := map[string]string{
			"device_uid":   deviceUID,
			"resource_key": r.ResourceKey,
			"name":         r.Name,
			"category":     r.Category,
			"source":       "snmp",
		}
		if r.Unit != "" {
			tags["unit"] = r.Unit
		}
		if r.HasUsed {
			tags["used"] = strconv.FormatFloat(r.Used, 'f', -1, 64)
		}
		if r.HasLimit && r.Limit > 0 {
			tags["limit_value"] = strconv.FormatFloat(r.Limit, 'f', -1, 64)
		}
		if !r.HasUtilization {
			tags["utilization_known"] = "false"
		}
		out = append(out, HardwareMetricEnvelope{
			Subject:      "metrics.hardware.resources",
			Metric:       "hardware.resource.utilization_pct",
			Value:        r.UtilizationPct,
			ValueMissing: !r.HasUtilization,
			Unit:         "%",
			ObservedAt:   observedAt,
			Tags:         tags,
		})
	}
	return out
}

// BuildEntityJetStreamEnvelopes converts ENTITY-MIB snapshots into canonical
// JetStream envelopes on metrics.hardware.resources for current-state projection.
func BuildEntityJetStreamEnvelopes(deviceUID string, entities map[string]HardwareEntitySnapshot) []HardwareMetricEnvelope {
	observedAt := time.Now().UTC()
	keys := make([]string, 0, len(entities))
	for k := range entities {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]HardwareMetricEnvelope, 0, len(keys))
	for _, k := range keys {
		ent := entities[k]
		tags := map[string]string{
			"device_uid":   deviceUID,
			"entity_index": ent.EntityIndex,
			"name":         ent.Name,
			"entity_class": ent.EntityClass,
			"is_fru":       strconv.FormatBool(ent.IsFRU),
			"source":       "snmp",
		}
		if ent.ParentIndex != "" {
			tags["parent_index"] = ent.ParentIndex
		}
		if ent.Description != "" {
			tags["description"] = ent.Description
		}
		if ent.Vendor != "" {
			tags["vendor"] = ent.Vendor
		}
		if ent.ModelName != "" {
			tags["model_name"] = ent.ModelName
		}
		if ent.SerialNum != "" {
			tags["serial_number"] = ent.SerialNum
		}
		if ent.HardwareRev != "" {
			tags["hardware_rev"] = ent.HardwareRev
		}
		if ent.FirmwareRev != "" {
			tags["firmware_rev"] = ent.FirmwareRev
		}
		if ent.SoftwareRev != "" {
			tags["software_rev"] = ent.SoftwareRev
		}
		out = append(out, HardwareMetricEnvelope{
			Subject:    "metrics.hardware.resources",
			Metric:     "hardware.entity.present",
			Value:      1,
			Unit:       "1",
			ObservedAt: observedAt,
			Tags:       tags,
		})
	}
	return out
}

// performHardwareDiscovery walks ENTITY-MIB, ENTITY-SENSOR-MIB, Cisco entity
// sensors, Juniper DOM, HOST-RESOURCES-MIB CPU, and Arista TCAM tables on a
// best-effort basis and publishes JetStream envelopes through
// HardwareTelemetryPublisher when supported by the engine's publisher.
func (e *DiscoveryEngine) performHardwareDiscovery(
	ctx context.Context, job *DiscoveryJob, client *gosnmp.GoSNMP, snmpTargetIP string,
) {
	hwPub, ok := e.publisher.(HardwareTelemetryPublisher)
	if !ok || client == nil {
		return
	}

	phase, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	client.Context = phase
	defer func() { client.Context = ctx }()

	deviceID := e.lookupLocalDeviceID(job, snmpTargetIP)
	if deviceID == "" {
		deviceID = snmpTargetIP
	}

	envelopes := e.collectHardwareEnvelopes(client, deviceID, snmpTargetIP, job)
	if len(envelopes) == 0 {
		return
	}

	if err := hwPub.PublishHardwareTelemetry(phase, envelopes); err != nil && e.logger != nil {
		e.logger.Debug().
			Str("job_id", job.ID).
			Str("target_ip", snmpTargetIP).
			Err(err).
			Msg("Failed to publish SNMP hardware telemetry envelopes")
	}
}

func (e *DiscoveryEngine) collectHardwareEnvelopes(
	client *gosnmp.GoSNMP, deviceID, snmpTargetIP string, job *DiscoveryJob,
) []HardwareMetricEnvelope {
	walk := func(root string) []SNMPWalkEntry {
		return walkHardwareTable(client, root)
	}

	entityEntries := walk("1.3.6.1.2.1.47.1.1.1.1")
	entities := ParseEntityPhysicalTable(entityEntries)

	ifNamesByIdx := make(map[int]string)
	entityToIfIndex := make(map[string]int)
	if job != nil {
		job.mu.RLock()
		for _, iface := range job.Results.Interfaces {
			if iface != nil && (iface.DeviceID == deviceID || iface.DeviceIP == snmpTargetIP) && iface.IfIndex > 0 {
				ifNamesByIdx[int(iface.IfIndex)] = iface.IfName
			}
		}
		job.mu.RUnlock()
	}
	for idx, ent := range entities {
		for ifIdx, name := range ifNamesByIdx {
			if name != "" && (ent.Name == name || ent.Description == name) {
				entityToIfIndex[idx] = ifIdx
				break
			}
		}
	}

	sensorEntries := walk("1.3.6.1.2.1.99.1.1.1")
	sensorEntries = append(sensorEntries, walk("1.3.6.1.4.1.9.9.91.1.1.1.1")...)
	sensorEntries = append(sensorEntries, walk("1.3.6.1.4.1.9.9.91.1.2.1.1")...)
	sensors := ParseEntitySensorTable(sensorEntries, entities, entityToIfIndex)

	domSamples := ParseJuniperDOMTable(walk("1.3.6.1.4.1.2636.3.60.1.1.1.1"))
	for i := range domSamples {
		if name, ok := ifNamesByIdx[domSamples[i].IfIndex]; ok {
			domSamples[i].IfName = name
		}
	}
	EnrichOpticalDOMFromEntities(domSamples, entities, entityToIfIndex)
	if len(domSamples) == 0 {
		domSamples = ExtractOpticalDOMFromEntitySensors(sensors, entities, ifNamesByIdx)
	} else {
		seenIf := make(map[int]struct{}, len(domSamples))
		for _, s := range domSamples {
			seenIf[s.IfIndex] = struct{}{}
		}
		for _, s := range ExtractOpticalDOMFromEntitySensors(sensors, entities, ifNamesByIdx) {
			if _, exists := seenIf[s.IfIndex]; !exists {
				domSamples = append(domSamples, s)
			}
		}
	}

	resources := ParseHostResourcesCPU(walk(OIDHrProcessorLoad))
	resources = append(resources, ParseHostResourcesMemory(walk("1.3.6.1.2.1.25.2.3.1"))...)
	vendorResEntries := walk("1.3.6.1.4.1.9.9.48.1.1.1")
	vendorResEntries = append(vendorResEntries, walk("1.3.6.1.4.1.9.9.109.1.1.1.1")...)
	vendorResEntries = append(vendorResEntries, walk("1.3.6.1.4.1.2636.3.1.13.1")...)
	resources = append(resources, ParseVendorModuleResources(vendorResEntries)...)
	resources = append(resources, ParseAristaHardwareUtilTable(walk("1.3.6.1.4.1.30065.3.22.1.1.1"))...)

	observedAt := time.Now().UTC()
	out := BuildEntityJetStreamEnvelopes(deviceID, entities)
	out = append(out, BuildSensorJetStreamEnvelopes(deviceID, sensors)...)
	out = append(out, BuildOpticalJetStreamEnvelopes(deviceID, domSamples)...)
	out = append(out, BuildResourceJetStreamEnvelopes(deviceID, resources)...)
	for i := range out {
		if out[i].Tags == nil {
			out[i].Tags = map[string]string{}
		}
		out[i].Tags["target_device_ip"] = snmpTargetIP
		out[i].ObservedAt = observedAt
	}
	return out
}

func walkHardwareTable(client *gosnmp.GoSNMP, rootOID string) []SNMPWalkEntry {
	var pdus []gosnmp.SnmpPDU
	var err error
	if client.Version == gosnmp.Version1 {
		pdus, err = client.WalkAll(rootOID)
	} else {
		pdus, err = client.BulkWalkAll(rootOID)
	}
	if err != nil || len(pdus) == 0 {
		return nil
	}
	entries := make([]SNMPWalkEntry, 0, len(pdus))
	for _, pdu := range pdus {
		if pdu.Type == gosnmp.NoSuchObject || pdu.Type == gosnmp.NoSuchInstance || pdu.Type == gosnmp.EndOfMibView {
			continue
		}
		entries = append(entries, SNMPWalkEntry{
			OID:   strings.TrimPrefix(strings.TrimSpace(pdu.Name), "."),
			Value: snmpPDUStringValue(pdu),
		})
	}
	return entries
}

func snmpPDUStringValue(pdu gosnmp.SnmpPDU) string {
	switch v := pdu.Value.(type) {
	case string:
		return strings.TrimSpace(v)
	case []byte:
		return strings.TrimSpace(string(v))
	case int:
		return strconv.Itoa(v)
	case int64:
		return strconv.FormatInt(v, 10)
	case uint:
		return strconv.FormatUint(uint64(v), 10)
	case uint32:
		return strconv.FormatUint(uint64(v), 10)
	case uint64:
		return strconv.FormatUint(v, 10)
	default:
		return strings.TrimSpace(fmt.Sprint(v))
	}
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
		return sensorClassFan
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
		return sensorClassPower, "W"
	case 8:
		return "temperature", "Cel"
	case 9:
		return "humidity", "%"
	case 10:
		return sensorClassFan, "rpm"
	case 14:
		return sensorClassPower, "dBm"
	default:
		return "other", ""
	}
}

func sensorStatusFromCode(code int) string {
	switch code {
	case 1:
		return "ok"
	case 3:
		return sensorStatusAlert
	default:
		return sensorStatusUnknown
	}
}
