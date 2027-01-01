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
	"strconv"
	"strings"
	"time"
)

const (
	sensorStatusUnknown    = "unknown"
	sensorStatusAlert      = "alert"
	sensorStatusWarning    = "warning"
	sensorClassFan         = "fan"
	sensorClassPower       = "power"
	sensorClassVoltage     = "voltage"
	sensorClassTemperature = "temperature"
	sensorClassCurrent     = "current"
	sensorUnitDBM          = "dBm"

	maxHardwareWalkEntries = 4096
)

// Canonical SNMP OID prefixes for hardware inventory, environmental sensors,
// host resources, optical DOM, and vendor TCAM/forwarding utilization.
const (
	// ENTITY-MIB (RFC 6933) entPhysicalTable
	oidEntPhysicalTable       = "1.3.6.1.2.1.47.1.1.1.1"
	OIDEntPhysicalDescr       = oidEntPhysicalTable + ".2"
	OIDEntPhysicalContainedIn = oidEntPhysicalTable + ".4"
	OIDEntPhysicalClass       = oidEntPhysicalTable + ".5"
	OIDEntPhysicalName        = oidEntPhysicalTable + ".7"
	OIDEntPhysicalHardwareRev = oidEntPhysicalTable + ".8"
	OIDEntPhysicalFirmwareRev = oidEntPhysicalTable + ".9"
	OIDEntPhysicalSoftwareRev = oidEntPhysicalTable + ".10"
	OIDEntPhysicalSerialNum   = oidEntPhysicalTable + ".11"
	OIDEntPhysicalMfgName     = oidEntPhysicalTable + ".12"
	OIDEntPhysicalModelName   = oidEntPhysicalTable + ".13"
	OIDEntPhysicalIsFRU       = oidEntPhysicalTable + ".16"

	// ENTITY-SENSOR-MIB (RFC 3433) entPhySensorTable
	oidEntPhySensorTable        = "1.3.6.1.2.1.99.1.1.1"
	OIDEntPhySensorType         = oidEntPhySensorTable + ".1"
	OIDEntPhySensorScale        = oidEntPhySensorTable + ".2"
	OIDEntPhySensorPrecision    = oidEntPhySensorTable + ".3"
	OIDEntPhySensorValue        = oidEntPhySensorTable + ".4"
	OIDEntPhySensorOperStatus   = oidEntPhySensorTable + ".5"
	OIDEntPhySensorUnitsDisplay = oidEntPhySensorTable + ".6"

	// HOST-RESOURCES-MIB (RFC 2790)
	OIDHrProcessorLoad          = "1.3.6.1.2.1.25.3.3.1.2"
	oidHrStorageTable           = "1.3.6.1.2.1.25.2.3.1"
	OIDHrStorageDescr           = oidHrStorageTable + ".3"
	OIDHrStorageAllocationUnits = oidHrStorageTable + ".4"
	OIDHrStorageSize            = oidHrStorageTable + ".5"
	OIDHrStorageUsed            = oidHrStorageTable + ".6"

	// CISCO-ENTITY-SENSOR-MIB
	oidCiscoEntSensorTable               = "1.3.6.1.4.1.9.9.91.1.1.1.1"
	OIDCiscoEntSensorType                = oidCiscoEntSensorTable + ".1"
	OIDCiscoEntSensorScale               = oidCiscoEntSensorTable + ".2"
	OIDCiscoEntSensorPrecision           = oidCiscoEntSensorTable + ".3"
	OIDCiscoEntSensorValue               = oidCiscoEntSensorTable + ".4"
	OIDCiscoEntSensorStatus              = oidCiscoEntSensorTable + ".5"
	oidCiscoEntSensorThresholdTable      = "1.3.6.1.4.1.9.9.91.1.2.1.1"
	OIDCiscoEntSensorThresholdSeverity   = oidCiscoEntSensorThresholdTable + ".2"
	OIDCiscoEntSensorThresholdRelation   = oidCiscoEntSensorThresholdTable + ".3"
	OIDCiscoEntSensorThresholdValue      = oidCiscoEntSensorThresholdTable + ".4"
	OIDCiscoEntSensorThresholdEvaluation = oidCiscoEntSensorThresholdTable + ".5"

	// JUNIPER-DOM-MIB (jnxDomCurrentTable)
	oidJnxDomCurrentTable = "1.3.6.1.4.1.2636.3.60.1.1.1.1"
	OIDJnxDomRxPower      = oidJnxDomCurrentTable + ".5"
	OIDJnxDomTxBias       = oidJnxDomCurrentTable + ".6"
	OIDJnxDomTxPower      = oidJnxDomCurrentTable + ".7"
	OIDJnxDomModuleTemp   = oidJnxDomCurrentTable + ".8"
	OIDJnxDomRxHighAlarm  = oidJnxDomCurrentTable + ".9"
	OIDJnxDomRxLowAlarm   = oidJnxDomCurrentTable + ".10"
	OIDJnxDomRxHighWarn   = oidJnxDomCurrentTable + ".11"
	OIDJnxDomRxLowWarn    = oidJnxDomCurrentTable + ".12"
	OIDJnxDomTxHighAlarm  = oidJnxDomCurrentTable + ".13"
	OIDJnxDomTxLowAlarm   = oidJnxDomCurrentTable + ".14"
	OIDJnxDomTxHighWarn   = oidJnxDomCurrentTable + ".15"
	OIDJnxDomTxLowWarn    = oidJnxDomCurrentTable + ".16"
	OIDJnxDomModuleVolt   = oidJnxDomCurrentTable + ".25"

	// CISCO-MEMORY-POOL-MIB & CISCO-PROCESS-MIB
	oidCiscoMemoryPoolTable = "1.3.6.1.4.1.9.9.48.1.1.1"
	OIDCiscoMemoryPoolName  = oidCiscoMemoryPoolTable + ".2"
	OIDCiscoMemoryPoolUsed  = oidCiscoMemoryPoolTable + ".5"
	OIDCiscoMemoryPoolFree  = oidCiscoMemoryPoolTable + ".6"
	oidCiscoCPUTotalTable   = "1.3.6.1.4.1.9.9.109.1.1.1.1"
	OIDCiscoCPUTotal5min    = oidCiscoCPUTotalTable + ".5"
	OIDCiscoCPUTotal5minRev = oidCiscoCPUTotalTable + ".8"

	// JUNIPER-MIB (jnxOperatingTable)
	oidJnxOperatingTable  = "1.3.6.1.4.1.2636.3.1.13.1"
	OIDJnxOperatingDescr  = oidJnxOperatingTable + ".5"
	OIDJnxOperatingCPU    = oidJnxOperatingTable + ".8"
	OIDJnxOperatingBuffer = oidJnxOperatingTable + ".11"

	// ARISTA-HARDWARE-UTILIZATION-MIB (aristaHardwareUtilizationEntry columns 1..7)
	oidAristaHWUtilTable             = "1.3.6.1.4.1.30065.3.22.1.1.1"
	OIDAristaHWUtilResource          = oidAristaHWUtilTable + ".1"
	OIDAristaHWUtilFeature           = oidAristaHWUtilTable + ".2"
	OIDAristaHWUtilForwardingElement = oidAristaHWUtilTable + ".3"
	OIDAristaHWUtilInUse             = oidAristaHWUtilTable + ".4"
	OIDAristaHWUtilFree              = oidAristaHWUtilTable + ".5"
	OIDAristaHWUtilMax               = oidAristaHWUtilTable + ".7"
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
// Fields ordered pointer-bearing first, then 8B -> 1B scalars for compact GC scan.
type HardwareSensorSample struct {
	SensorIndex  string  `json:"sensor_index"`
	EntityIndex  string  `json:"entity_index,omitempty"`
	Name         string  `json:"name"`
	SensorClass  string  `json:"sensor_class"`
	Unit         string  `json:"unit"`
	Status       string  `json:"status"`
	IfIndex      int     `json:"if_index,omitempty"`
	Value        float64 `json:"value"`
	LowWarn      float64 `json:"low_warn,omitempty"`
	LowAlarm     float64 `json:"low_alarm,omitempty"`
	HighWarn     float64 `json:"high_warn,omitempty"`
	HighAlarm    float64 `json:"high_alarm,omitempty"`
	HasLowWarn   bool    `json:"has_low_warn,omitempty"`
	HasLowAlarm  bool    `json:"has_low_alarm,omitempty"`
	HasHighWarn  bool    `json:"has_high_warn,omitempty"`
	HasHighAlarm bool    `json:"has_high_alarm,omitempty"`
}

// OpticalDOMSample models a transceiver optical reading destined for NATS JetStream.
// Fields ordered pointer-bearing first, then 8B -> 1B scalars (224 B / 88 B ptrdata vs 312 B / 304 B).
type OpticalDOMSample struct {
	IfName         string  `json:"if_name,omitempty"`
	FormFactor     string  `json:"form_factor,omitempty"`
	Vendor         string  `json:"vendor,omitempty"`
	PartNumber     string  `json:"part_number,omitempty"`
	SerialNumber   string  `json:"serial_number,omitempty"`
	Source         string  `json:"source"`
	IfIndex        int     `json:"if_index"`
	RxPowerDBM     float64 `json:"rx_power_dbm"`
	TxPowerDBM     float64 `json:"tx_power_dbm"`
	BiasMA         float64 `json:"bias_ma"`
	TempC          float64 `json:"temp_c"`
	VoltageV       float64 `json:"voltage_v"`
	RxHighAlarmDBM float64 `json:"rx_high_alarm_dbm,omitempty"`
	RxLowAlarmDBM  float64 `json:"rx_low_alarm_dbm,omitempty"`
	RxHighWarnDBM  float64 `json:"rx_high_warn_dbm,omitempty"`
	RxLowWarnDBM   float64 `json:"rx_low_warn_dbm,omitempty"`
	TxHighAlarmDBM float64 `json:"tx_high_alarm_dbm,omitempty"`
	TxLowAlarmDBM  float64 `json:"tx_low_alarm_dbm,omitempty"`
	TxHighWarnDBM  float64 `json:"tx_high_warn_dbm,omitempty"`
	TxLowWarnDBM   float64 `json:"tx_low_warn_dbm,omitempty"`
	HasRx          bool    `json:"has_rx"`
	HasTx          bool    `json:"has_tx"`
	HasBias        bool    `json:"has_bias"`
	HasTemp        bool    `json:"has_temp"`
	HasVoltage     bool    `json:"has_voltage"`
	HasRxHighAlarm bool    `json:"has_rx_high_alarm,omitempty"`
	HasRxLowAlarm  bool    `json:"has_rx_low_alarm,omitempty"`
	HasRxHighWarn  bool    `json:"has_rx_high_warn,omitempty"`
	HasRxLowWarn   bool    `json:"has_rx_low_warn,omitempty"`
	HasTxHighAlarm bool    `json:"has_tx_high_alarm,omitempty"`
	HasTxLowAlarm  bool    `json:"has_tx_low_alarm,omitempty"`
	HasTxHighWarn  bool    `json:"has_tx_high_warn,omitempty"`
	HasTxLowWarn   bool    `json:"has_tx_low_warn,omitempty"`
}

// HardwareResourceSample models a TCAM/forwarding/storage utilization sample
// destined for NATS JetStream.
// Fields ordered pointer-bearing first, then 8B -> 1B scalars.
type HardwareResourceSample struct {
	ResourceKey    string  `json:"resource_key"`
	Name           string  `json:"name"`
	Category       string  `json:"category"`
	Unit           string  `json:"unit"`
	Used           float64 `json:"used"`
	Limit          float64 `json:"limit_value"`
	UtilizationPct float64 `json:"utilization_pct"`
	HasUsed        bool    `json:"has_used,omitempty"`
	HasLimit       bool    `json:"has_limit,omitempty"`
	HasUtilization bool    `json:"has_utilization,omitempty"`
}

// SNMPWalkEntry represents a single OID -> string value result from a table walk.
type SNMPWalkEntry struct {
	OID   string
	Value string
}

// HardwareMetricEnvelope is a canonical JetStream telemetry record produced by
// SNMP hardware/optical walkers.
// Fields ordered pointer-bearing first (ObservedAt loc ptr, Tags map, strings), then scalars.
type HardwareMetricEnvelope struct {
	ObservedAt   time.Time         `json:"observed_at,omitempty"`
	Tags         map[string]string `json:"tags"`
	Subject      string            `json:"subject"`
	Metric       string            `json:"metric"`
	Unit         string            `json:"unit"`
	Value        float64           `json:"value"`
	ValueMissing bool              `json:"value_missing,omitempty"`
}

// ScaleEntitySensorValue applies RFC 3433 EntitySensorDataScale and precision
// to a raw integer sensor reading.
func ScaleEntitySensorValue(raw float64, scaleCode int, precision int) float64 {
	// RFC 3433 EntitySensorDataScale:
	// 1=yocto(1e-24)..8=milli(1e-3), 9=units(1), 10=kilo(1e3)..14=exa(1e18), 15=peta(1e15)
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

// cutOIDPrefix checks whether oid begins with "<prefix>." and returns the
// suffix without allocating a temporary concatenated string (Go's 32-byte
// tmpStringBufSize would otherwise heap-allocate for 32+ char OID prefixes).
func cutOIDPrefix(oid, prefix string) (string, bool) {
	pLen := len(prefix)
	if len(oid) <= pLen || oid[pLen] != '.' || !strings.HasPrefix(oid, prefix) {
		return "", false
	}
	return oid[pLen+1:], true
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
		return snmpEnumOther
	}
}

func sensorClassFromCode(code int) (string, string) {
	switch code {
	case 3, 4:
		return sensorClassVoltage, "V"
	case 5:
		return sensorClassCurrent, "A"
	case 6:
		return sensorClassPower, "W"
	case 8:
		return sensorClassTemperature, "Cel"
	case 9:
		return "humidity", "%"
	case 10:
		return sensorClassFan, "rpm"
	case 14:
		return sensorClassPower, sensorUnitDBM
	default:
		return snmpEnumOther, ""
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
