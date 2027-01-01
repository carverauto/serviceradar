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
	"encoding/json"
	"fmt"
	"testing"
	"time"

	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestScaleEntitySensorValue(t *testing.T) {
	// 3330 milli (scale=8) with precision=0 => 3.33 V
	assert.InDelta(t, 3.33, ScaleEntitySensorValue(3330, 8, 0), 0.0001)
	// 251 units (scale=9) with precision=1 => 25.1 C
	assert.InDelta(t, 25.1, ScaleEntitySensorValue(251, 9, 1), 0.0001)
	// -1950 units (scale=9) with precision=2 => -19.50 dBm
	assert.InDelta(t, -19.5, ScaleEntitySensorValue(-1950, 9, 2), 0.0001)
}

func TestEntityCorrelationAndSensorParsing(t *testing.T) {
	entityEntries := []SNMPWalkEntry{
		{OID: OIDEntPhysicalName + ".1", Value: "Chassis"},
		{OID: OIDEntPhysicalClass + ".1", Value: "3"},
		{OID: OIDEntPhysicalIsFRU + ".1", Value: "1"},
		{OID: OIDEntPhysicalName + ".100", Value: "Ethernet1/24"},
		{OID: OIDEntPhysicalContainedIn + ".100", Value: "1"},
		{OID: OIDEntPhysicalClass + ".100", Value: "10"},
		{OID: OIDEntPhysicalName + ".101", Value: "QSFP-100G-SWDM4"},
		{OID: OIDEntPhysicalContainedIn + ".101", Value: "100"},
		{OID: OIDEntPhysicalClass + ".101", Value: "9"},
		{OID: OIDEntPhysicalSerialNum + ".101", Value: "SYN-OPT-0001"},
		{OID: OIDEntPhysicalName + ".102", Value: "Et1/24 RX Power"},
		{OID: OIDEntPhysicalContainedIn + ".102", Value: "101"},
		{OID: OIDEntPhysicalClass + ".102", Value: "8"},
	}

	entities := ParseEntityPhysicalTable(entityEntries)
	require.Len(t, entities, 4)
	assert.True(t, entities["1"].IsFRU)
	assert.Equal(t, "SYN-OPT-0001", entities["101"].SerialNum)

	sensorEntries := []SNMPWalkEntry{
		{OID: OIDEntPhySensorType + ".102", Value: "14"},
		{OID: OIDEntPhySensorScale + ".102", Value: "9"},
		{OID: OIDEntPhySensorPrecision + ".102", Value: "1"},
		{OID: OIDEntPhySensorValue + ".102", Value: "-62"},
		{OID: OIDEntPhySensorOperStatus + ".102", Value: "1"},
	}

	sensors := ParseEntitySensorTable(sensorEntries, entities, map[string]int{"100": 24})
	require.Len(t, sensors, 1)
	assert.Equal(t, 24, sensors[0].IfIndex)
	assert.Equal(t, "Et1/24 RX Power", sensors[0].Name)
	assert.InDelta(t, -6.2, sensors[0].Value, 0.001)
	assert.Equal(t, "dBm", sensors[0].Unit)
	assert.Equal(t, "ok", sensors[0].Status)
}

func TestJuniperDOMAndJetStreamEnvelopes(t *testing.T) {
	// Independent numeric OIDs from JUNIPER-DOM-MIB (1.3.6.1.4.1.2636.3.60.1.1.1.1.<col>.<ifIndex>):
	// col 5 = RxPower (0.01 dBm), col 6 = TxBias (0.001 mA), col 7 = TxPower (0.01 dBm),
	// col 8 = ModuleTemp (1 C), col 9 = RxHighAlarm (0.01 dBm), col 25 = ModuleVoltage (0.001 V).
	entries := []SNMPWalkEntry{
		{OID: "1.3.6.1.4.1.2636.3.60.1.1.1.1.5.512", Value: "-650"},
		{OID: "1.3.6.1.4.1.2636.3.60.1.1.1.1.6.512", Value: "15000"},
		{OID: "1.3.6.1.4.1.2636.3.60.1.1.1.1.7.512", Value: "-210"},
		{OID: "1.3.6.1.4.1.2636.3.60.1.1.1.1.8.512", Value: "34"},
		{OID: "1.3.6.1.4.1.2636.3.60.1.1.1.1.9.512", Value: "200"},
		{OID: "1.3.6.1.4.1.2636.3.60.1.1.1.1.10.512", Value: "-2100"},
		{OID: "1.3.6.1.4.1.2636.3.60.1.1.1.1.25.512", Value: "3310"},
	}

	samples := ParseJuniperDOMTable(entries)
	require.Len(t, samples, 1)
	assert.Equal(t, 512, samples[0].IfIndex)
	assert.InDelta(t, -6.5, samples[0].RxPowerDBM, 0.001)
	assert.InDelta(t, -2.1, samples[0].TxPowerDBM, 0.001)
	assert.InDelta(t, 15.0, samples[0].BiasMA, 0.001)
	assert.InDelta(t, 34.0, samples[0].TempC, 0.001)
	assert.InDelta(t, 3.31, samples[0].VoltageV, 0.001)
	assert.True(t, samples[0].HasRxHighAlarm)
	assert.InDelta(t, 2.0, samples[0].RxHighAlarmDBM, 0.001)
	assert.True(t, samples[0].HasRxLowAlarm)
	assert.InDelta(t, -21.0, samples[0].RxLowAlarmDBM, 0.001)

	envelopes := BuildOpticalJetStreamEnvelopes("sr:leaf-lon1-01", samples)
	require.Len(t, envelopes, 5)
	assert.Equal(t, "metrics.optical.dom", envelopes[0].Subject)
	assert.Equal(t, "transceiver.rx_power_dbm", envelopes[0].Metric)
	assert.Equal(t, "2", envelopes[0].Tags["rx_high_alarm_dbm"])
	assert.Equal(t, "-21", envelopes[0].Tags["rx_low_alarm_dbm"])
}

func TestBuildOpticalJetStreamEnvelopesNilWhenEmpty(t *testing.T) {
	cases := []struct {
		name    string
		samples []OpticalDOMSample
	}{
		{name: "nil input", samples: nil},
		{name: "empty slice", samples: []OpticalDOMSample{}},
		{
			name: "threshold-only sample",
			samples: []OpticalDOMSample{
				{
					IfIndex:        512,
					Source:         "snmp",
					RxLowAlarmDBM:  -21.0,
					HasRxLowAlarm:  true,
					RxHighAlarmDBM: 2.0,
					HasRxHighAlarm: true,
				},
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			envelopes := BuildOpticalJetStreamEnvelopes("sr:leaf-lon1-01", tc.samples)
			assert.Nil(t, envelopes)
			raw, err := json.Marshal(envelopes)
			require.NoError(t, err)
			assert.Equal(t, "null", string(raw))
		})
	}
}

func TestAristaHardwareUtilAndHostResourcesCPU(t *testing.T) {
	// Independent numeric OIDs from ARISTA-HARDWARE-UTILIZATION-MIB (1.3.6.1.4.1.30065.3.22.1.1.1.<col>.<idx>):
	// col 1 = Resource, col 2 = Feature, col 3 = ForwardingElement,
	// col 4 = InUseEntries, col 5 = FreeEntries, col 6 = CommittedEntries, col 7 = MaxEntries.
	arista := ParseAristaHardwareUtilTable([]SNMPWalkEntry{
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.1.1", Value: "TCAM"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.2.1", Value: "IPv6 LPM"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.3.1", Value: "Jericho0"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.4.1", Value: "100"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.5.1", Value: "9900"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.6.1", Value: "500"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.7.1", Value: "10000"},
	})
	require.Len(t, arista, 1)
	assert.Equal(t, "TCAM / IPv6 LPM / Jericho0", arista[0].Name)
	assert.True(t, arista[0].HasUsed)
	assert.True(t, arista[0].HasLimit)
	assert.True(t, arista[0].HasUtilization)
	assert.InDelta(t, 100.0, arista[0].Used, 0.001)
	assert.InDelta(t, 10000.0, arista[0].Limit, 0.001)
	assert.InDelta(t, 1.0, arista[0].UtilizationPct, 0.01)

	resEnvelopes := BuildResourceJetStreamEnvelopes("sr:leaf-lon1-01", arista)
	require.Len(t, resEnvelopes, 1)
	assert.Equal(t, "metrics.hardware.resources", resEnvelopes[0].Subject)
	assert.Equal(t, "hardware.resource.utilization_pct", resEnvelopes[0].Metric)
	assert.False(t, resEnvelopes[0].ValueMissing)
	assert.False(t, resEnvelopes[0].ObservedAt.IsZero())
	assert.Equal(t, "entries", resEnvelopes[0].Tags["unit"])
	assert.Equal(t, "%", resEnvelopes[0].Unit)
	assert.InDelta(t, 1.0, resEnvelopes[0].Value, 0.01)

	cpus := ParseHostResourcesCPU([]SNMPWalkEntry{
		{OID: "1.3.6.1.2.1.25.3.3.1.2.1", Value: "17"},
		{OID: "1.3.6.1.2.1.25.3.3.1.2.2", Value: "42"},
	})
	require.Len(t, cpus, 2)
	assert.Equal(t, "cpu_core_1", cpus[0].ResourceKey)
	assert.InDelta(t, 42.0, cpus[1].UtilizationPct, 0.01)
}

func TestAristaIncompleteRowPreservesMissingMeasurements(t *testing.T) {
	rows := ParseAristaHardwareUtilTable([]SNMPWalkEntry{
		// Row 1: missing in-use entries (col 4), has max (col 7)
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.1.1", Value: "TCAM"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.7.1", Value: "10000"},
		// Row 2: has in-use (col 4), zero capacity (col 7 = 0)
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.1.2", Value: "LOU"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.4.2", Value: "25"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.7.2", Value: "0"},
		// Row 3: legitimate zero in-use with positive capacity
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.1.3", Value: "RACL"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.4.3", Value: "0"},
		{OID: "1.3.6.1.4.1.30065.3.22.1.1.1.7.3", Value: "4096"},
	})
	require.Len(t, rows, 3)

	assert.False(t, rows[0].HasUsed)
	assert.True(t, rows[0].HasLimit)
	assert.False(t, rows[0].HasUtilization)

	assert.True(t, rows[1].HasUsed)
	assert.False(t, rows[1].HasLimit)
	assert.False(t, rows[1].HasUtilization)

	assert.True(t, rows[2].HasUsed)
	assert.True(t, rows[2].HasLimit)
	assert.True(t, rows[2].HasUtilization)
	assert.InDelta(t, 0.0, rows[2].UtilizationPct, 0.001)

	envelopes := BuildResourceJetStreamEnvelopes("sr:leaf-lon1-01", rows)
	require.Len(t, envelopes, 3)

	assert.True(t, envelopes[0].ValueMissing)
	_, hasUsedTag := envelopes[0].Tags["used"]
	assert.False(t, hasUsedTag)
	assert.Equal(t, "10000", envelopes[0].Tags["limit_value"])
	assert.Equal(t, "false", envelopes[0].Tags["utilization_known"])

	assert.True(t, envelopes[1].ValueMissing)
	assert.Equal(t, "25", envelopes[1].Tags["used"])
	_, hasLimitTag := envelopes[1].Tags["limit_value"]
	assert.False(t, hasLimitTag)

	assert.False(t, envelopes[2].ValueMissing)
	assert.Equal(t, "0", envelopes[2].Tags["used"])
	assert.Equal(t, "4096", envelopes[2].Tags["limit_value"])
}

func TestCiscoEntitySensorThresholdsAndStatusEscalation(t *testing.T) {
	// Independent numeric OIDs from CISCO-ENTITY-SENSOR-MIB:
	// Value table:     1.3.6.1.4.1.9.9.91.1.1.1.1.<col>.<sensorIdx>
	// Threshold table: 1.3.6.1.4.1.9.9.91.1.2.1.1.<col>.<sensorIdx>.<thrIdx>
	// Sensor 201: temperature 78.5 C (785, scale=9, precision=1), operStatus=1 (ok),
	//   high_warn=65.0 C (minor=10, greaterOrEqual=4), high_alarm=75.0 C (critical=30, greaterOrEqual=4).
	// Sensor 202: temperature 68.0 C (680, scale=9, precision=1), operStatus=1 (ok),
	//   high_warn=65.0 C, high_alarm=75.0 C -> should escalate to "warning".
	entries := []SNMPWalkEntry{
		{OID: "1.3.6.1.4.1.9.9.91.1.1.1.1.1.201", Value: "8"},
		{OID: "1.3.6.1.4.1.9.9.91.1.1.1.1.2.201", Value: "9"},
		{OID: "1.3.6.1.4.1.9.9.91.1.1.1.1.3.201", Value: "1"},
		{OID: "1.3.6.1.4.1.9.9.91.1.1.1.1.4.201", Value: "785"},
		{OID: "1.3.6.1.4.1.9.9.91.1.1.1.1.5.201", Value: "1"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.2.201.1", Value: "10"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.3.201.1", Value: "4"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.4.201.1", Value: "650"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.5.201.1", Value: "1"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.2.201.2", Value: "30"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.3.201.2", Value: "4"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.4.201.2", Value: "750"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.5.201.2", Value: "1"},

		{OID: "1.3.6.1.4.1.9.9.91.1.1.1.1.1.202", Value: "8"},
		{OID: "1.3.6.1.4.1.9.9.91.1.1.1.1.2.202", Value: "9"},
		{OID: "1.3.6.1.4.1.9.9.91.1.1.1.1.3.202", Value: "1"},
		{OID: "1.3.6.1.4.1.9.9.91.1.1.1.1.4.202", Value: "680"},
		{OID: "1.3.6.1.4.1.9.9.91.1.1.1.1.5.202", Value: "1"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.2.202.1", Value: "10"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.3.202.1", Value: "4"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.4.202.1", Value: "650"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.2.202.2", Value: "30"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.3.202.2", Value: "4"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.4.202.2", Value: "750"},
	}

	samples := ParseEntitySensorTable(entries, nil, nil)
	require.Len(t, samples, 2)

	assert.Equal(t, "201", samples[0].SensorIndex)
	assert.InDelta(t, 78.5, samples[0].Value, 0.001)
	assert.True(t, samples[0].HasHighWarn)
	assert.InDelta(t, 65.0, samples[0].HighWarn, 0.001)
	assert.True(t, samples[0].HasHighAlarm)
	assert.InDelta(t, 75.0, samples[0].HighAlarm, 0.001)
	assert.Equal(t, "alert", samples[0].Status)

	assert.Equal(t, "202", samples[1].SensorIndex)
	assert.InDelta(t, 68.0, samples[1].Value, 0.001)
	assert.Equal(t, "warning", samples[1].Status)

	envelopes := BuildSensorJetStreamEnvelopes("sr:leaf-lon1-01", samples)
	require.Len(t, envelopes, 2)
	assert.Equal(t, "65", envelopes[0].Tags["high_warn"])
	assert.Equal(t, "75", envelopes[0].Tags["high_alarm"])
	assert.Equal(t, "alert", envelopes[0].Tags["status"])
}

func TestCiscoOpticalSensorCorrelationAndEntityOpticEnrichment(t *testing.T) {
	entityEntries := []SNMPWalkEntry{
		{OID: OIDEntPhysicalName + ".100", Value: "TenGigabitEthernet1/0/1"},
		{OID: OIDEntPhysicalClass + ".100", Value: "10"},
		{OID: OIDEntPhysicalName + ".101", Value: "SFP-10G-LR"},
		{OID: OIDEntPhysicalContainedIn + ".101", Value: "100"},
		{OID: OIDEntPhysicalClass + ".101", Value: "9"},
		{OID: OIDEntPhysicalMfgName + ".101", Value: "SyntheticOptics"},
		{OID: OIDEntPhysicalModelName + ".101", Value: "SFP+-10G-LR"},
		{OID: OIDEntPhysicalSerialNum + ".101", Value: "SYN-CISCO-001"},
		{OID: OIDEntPhysicalName + ".102", Value: "Te1/0/1 Receive Power Sensor"},
		{OID: OIDEntPhysicalContainedIn + ".102", Value: "101"},
		{OID: OIDEntPhysicalClass + ".102", Value: "8"},
		{OID: OIDEntPhysicalName + ".103", Value: "Te1/0/1 Transmit Power Sensor"},
		{OID: OIDEntPhysicalContainedIn + ".103", Value: "101"},
		{OID: OIDEntPhysicalClass + ".103", Value: "8"},
	}
	entities := ParseEntityPhysicalTable(entityEntries)

	sensorEntries := []SNMPWalkEntry{
		{OID: OIDCiscoEntSensorType + ".102", Value: "14"},
		{OID: OIDCiscoEntSensorScale + ".102", Value: "9"},
		{OID: OIDCiscoEntSensorPrecision + ".102", Value: "1"},
		{OID: OIDCiscoEntSensorValue + ".102", Value: "-62"},
		{OID: OIDCiscoEntSensorStatus + ".102", Value: "1"},
		{OID: OIDCiscoEntSensorThresholdSeverity + ".102.1", Value: "30"},
		{OID: OIDCiscoEntSensorThresholdRelation + ".102.1", Value: "2"},
		{OID: OIDCiscoEntSensorThresholdValue + ".102.1", Value: "-210"},
		{OID: OIDCiscoEntSensorType + ".103", Value: "14"},
		{OID: OIDCiscoEntSensorScale + ".103", Value: "9"},
		{OID: OIDCiscoEntSensorPrecision + ".103", Value: "1"},
		{OID: OIDCiscoEntSensorValue + ".103", Value: "-24"},
		{OID: OIDCiscoEntSensorStatus + ".103", Value: "1"},
	}

	sensors := ParseEntitySensorTable(sensorEntries, entities, map[string]int{"100": 10})
	domSamples := ExtractOpticalDOMFromEntitySensors(sensors, entities, map[int]string{10: "TenGigabitEthernet1/0/1"})
	require.Len(t, domSamples, 1)
	assert.Equal(t, "TenGigabitEthernet1/0/1", domSamples[0].IfName)
	assert.Equal(t, "SFP+", domSamples[0].FormFactor)
	assert.Equal(t, "SyntheticOptics", domSamples[0].Vendor)
	assert.Equal(t, "SFP+-10G-LR", domSamples[0].PartNumber)
	assert.Equal(t, "SYN-CISCO-001", domSamples[0].SerialNumber)
	assert.InDelta(t, -6.2, domSamples[0].RxPowerDBM, 0.001)
	assert.InDelta(t, -2.4, domSamples[0].TxPowerDBM, 0.001)
	assert.True(t, domSamples[0].HasRxLowAlarm)
	assert.InDelta(t, -21.0, domSamples[0].RxLowAlarmDBM, 0.001)

	envelopes := BuildOpticalJetStreamEnvelopes("sr:edge-cisco-01", domSamples)
	require.Len(t, envelopes, 2)
	assert.Equal(t, "SFP+", envelopes[0].Tags["form_factor"])
	assert.Equal(t, "SyntheticOptics", envelopes[0].Tags["vendor"])
	assert.Equal(t, "SFP+-10G-LR", envelopes[0].Tags["part_number"])
	assert.Equal(t, "SYN-CISCO-001", envelopes[0].Tags["serial_number"])
}

func TestHostResourcesMemoryAndVendorModuleResources(t *testing.T) {
	hrMem := ParseHostResourcesMemory([]SNMPWalkEntry{
		{OID: OIDHrStorageDescr + ".1", Value: "Physical memory"},
		{OID: OIDHrStorageAllocationUnits + ".1", Value: "4096"},
		{OID: OIDHrStorageSize + ".1", Value: "1000"},
		{OID: OIDHrStorageUsed + ".1", Value: "450"},
		{OID: OIDHrStorageDescr + ".2", Value: "/var"},
		{OID: OIDHrStorageAllocationUnits + ".2", Value: "4096"},
		{OID: OIDHrStorageSize + ".2", Value: "5000"},
		{OID: OIDHrStorageUsed + ".2", Value: "1000"},
	})
	require.Len(t, hrMem, 1)
	assert.Equal(t, "memory", hrMem[0].Category)
	assert.InDelta(t, 45.0, hrMem[0].UtilizationPct, 0.01)

	vendorRes := ParseVendorModuleResources([]SNMPWalkEntry{
		{OID: OIDCiscoMemoryPoolName + ".1", Value: "Processor"},
		{OID: OIDCiscoMemoryPoolUsed + ".1", Value: "600"},
		{OID: OIDCiscoMemoryPoolFree + ".1", Value: "400"},
		{OID: OIDCiscoCPUTotal5min + ".1", Value: "28"},
		{OID: OIDJnxOperatingDescr + ".9.1.0.0", Value: "Routing Engine 0"},
		{OID: OIDJnxOperatingCPU + ".9.1.0.0", Value: "14"},
		{OID: OIDJnxOperatingBuffer + ".9.1.0.0", Value: "52"},
	})
	require.Len(t, vendorRes, 4)
	byKey := make(map[string]HardwareResourceSample, len(vendorRes))
	for _, r := range vendorRes {
		byKey[r.ResourceKey] = r
	}
	assert.Equal(t, "memory", byKey["cisco_mem_1"].Category)
	assert.InDelta(t, 60.0, byKey["cisco_mem_1"].UtilizationPct, 0.01)
	assert.Equal(t, "cpu", byKey["cisco_cpu_1"].Category)
	assert.InDelta(t, 28.0, byKey["cisco_cpu_1"].UtilizationPct, 0.01)
	assert.Equal(t, "cpu", byKey["jnx_cpu_9.1.0.0"].Category)
	assert.Equal(t, "memory", byKey["jnx_mem_9.1.0.0"].Category)
	assert.InDelta(t, 52.0, byKey["jnx_mem_9.1.0.0"].UtilizationPct, 0.01)
}

func TestUnsupportedColumnsDoNotCreatePhantomSamplesOrSuppressFallback(t *testing.T) {
	domSamples := ParseJuniperDOMTable([]SNMPWalkEntry{
		{OID: "1.3.6.1.4.1.2636.3.60.1.1.1.1.1.512", Value: "1"},
		{OID: "1.3.6.1.4.1.2636.3.60.1.1.1.1.2.512", Value: "42"},
	})
	assert.Empty(t, domSamples)

	entities := ParseEntityPhysicalTable([]SNMPWalkEntry{
		{OID: OIDEntPhysicalName + ".100", Value: "TenGigabitEthernet1/0/1"},
		{OID: OIDEntPhysicalClass + ".100", Value: "10"},
		{OID: OIDEntPhysicalName + ".101", Value: "Te1/0/1 RX Power"},
		{OID: OIDEntPhysicalContainedIn + ".101", Value: "100"},
		{OID: OIDEntPhysicalClass + ".101", Value: "8"},
	})
	sensors := ParseEntitySensorTable([]SNMPWalkEntry{
		{OID: OIDCiscoEntSensorType + ".101", Value: "14"},
		{OID: OIDCiscoEntSensorScale + ".101", Value: "9"},
		{OID: OIDCiscoEntSensorPrecision + ".101", Value: "1"},
		{OID: OIDCiscoEntSensorValue + ".101", Value: "-62"},
		{OID: OIDCiscoEntSensorStatus + ".101", Value: "1"},
	}, entities, map[string]int{"100": 512})

	fallback := collectOpticalDOMSamples(
		func(root string) []SNMPWalkEntry {
			if root == oidJnxDomCurrentTable {
				return []SNMPWalkEntry{{OID: "1.3.6.1.4.1.2636.3.60.1.1.1.1.1.512", Value: "1"}}
			}
			return nil
		},
		sensors,
		entities,
		map[int]string{512: "TenGigabitEthernet1/0/1"},
		map[string]int{"100": 512},
	)
	require.Len(t, fallback, 1)
	assert.Equal(t, 512, fallback[0].IfIndex)
	assert.True(t, fallback[0].HasRx)
	assert.InDelta(t, -6.2, fallback[0].RxPowerDBM, 0.001)

	vendorRes := ParseVendorModuleResources([]SNMPWalkEntry{
		{OID: "1.3.6.1.4.1.9.9.48.1.1.1.1.1", Value: "1"},
		{OID: "1.3.6.1.4.1.9.9.48.1.1.1.4.2", Value: "1"},
		{OID: OIDCiscoMemoryPoolUsed + ".3", Value: "invalid"},
		{OID: OIDCiscoMemoryPoolFree + ".4", Value: "not-a-number"},
		{OID: "1.3.6.1.4.1.2636.3.1.13.1.1.9.1.0.0", Value: "9"},
		{OID: OIDJnxOperatingCPU + ".9.1.0.0", Value: "bad"},
	})
	assert.Empty(t, vendorRes)

	sensorSamples := ParseEntitySensorTable([]SNMPWalkEntry{
		{OID: OIDCiscoEntSensorValue + ".301", Value: "not-a-number"},
		{OID: "1.3.6.1.4.1.9.9.91.1.2.1.1.1.302.1", Value: "1"},
		{OID: OIDCiscoEntSensorThresholdValue + ".302.1", Value: "bad"},
	}, nil, nil)
	assert.Empty(t, sensorSamples)
}

func TestWalkHardwareTableStreamingBoundAndErrorDistinction(t *testing.T) {
	const totalPDUs = maxHardwareWalkEntries + 2000
	pdus := make([]gosnmp.SnmpPDU, 0, totalPDUs)
	for i := 1; i <= totalPDUs; i++ {
		pdus = append(pdus, gosnmp.SnmpPDU{
			Name:  fmt.Sprintf(".%s.%d", OIDHrProcessorLoad, i),
			Type:  gosnmp.Integer,
			Value: i % 100,
		})
	}
	agent := startFakeSNMPAgent(t, pdus)

	client := &gosnmp.GoSNMP{
		Target:         "127.0.0.1",
		Port:           agent.port(t),
		Community:      "public",
		Version:        gosnmp.Version2c,
		Timeout:        2 * time.Second,
		Retries:        1,
		MaxRepetitions: 25,
	}
	require.NoError(t, client.Connect())
	t.Cleanup(func() { _ = client.Conn.Close() })

	entries, truncated, err := walkHardwareTable(client, OIDHrProcessorLoad)
	require.NoError(t, err)
	assert.True(t, truncated)
	assert.Len(t, entries, maxHardwareWalkEntries)
	assert.Less(t, agent.requests.Load(), int64(totalPDUs/25))

	closedAgent := startFakeSNMPAgent(t, nil)
	closedPort := closedAgent.port(t)
	_ = closedAgent.conn.Close()

	failingClient := &gosnmp.GoSNMP{
		Target:         "127.0.0.1",
		Port:           closedPort,
		Community:      "public",
		Version:        gosnmp.Version2c,
		Timeout:        50 * time.Millisecond,
		Retries:        0,
		MaxRepetitions: 10,
	}
	require.NoError(t, failingClient.Connect())
	t.Cleanup(func() { _ = failingClient.Conn.Close() })

	failEntries, failTruncated, failErr := walkHardwareTable(failingClient, OIDHrProcessorLoad)
	require.Error(t, failErr)
	assert.False(t, failTruncated)
	assert.Nil(t, failEntries)

	for _, invalidOID := range []string{"", "1.3.6.1.bad", "1.3.6.1.18446744073709551616", "1.3.6.1."} {
		badEntries, badTruncated, badErr := walkHardwareTable(client, invalidOID)
		require.Error(t, badErr, "expected invalid root OID %q to fail", invalidOID)
		assert.False(t, badTruncated)
		assert.Nil(t, badEntries)
	}
}

func TestCollectHardwareEnvelopesSkipsTruncatedMultiColumnTables(t *testing.T) {
	// 512 physical entities x 10 columns = 5120 PDUs (> 4096): columns 11..16 (serial, vendor, model, isFRU)
	// fall past maxHardwareWalkEntries, so publishing would overwrite inventory with is_fru=false and blanks.
	const entityCount = 512
	pdus := make([]gosnmp.SnmpPDU, 0, entityCount*10+6)
	cols := []struct {
		oid   string
		val   any
		ptype gosnmp.Asn1BER
	}{
		{OIDEntPhysicalDescr, "Synthetic Module", gosnmp.OctetString},
		{OIDEntPhysicalContainedIn, 1, gosnmp.Integer},
		{OIDEntPhysicalClass, 9, gosnmp.Integer},
		{OIDEntPhysicalName, "Module", gosnmp.OctetString},
		{OIDEntPhysicalHardwareRev, "1.0", gosnmp.OctetString},
		{OIDEntPhysicalFirmwareRev, "1.0", gosnmp.OctetString},
		{OIDEntPhysicalSoftwareRev, "1.0", gosnmp.OctetString},
		{OIDEntPhysicalSerialNum, "SYN-SER-1", gosnmp.OctetString},
		{OIDEntPhysicalMfgName, "SyntheticVendor", gosnmp.OctetString},
		{OIDEntPhysicalIsFRU, 1, gosnmp.Integer},
	}
	for _, c := range cols {
		for i := 1; i <= entityCount; i++ {
			pdus = append(pdus, gosnmp.SnmpPDU{
				Name:  fmt.Sprintf(".%s.%d", c.oid, i),
				Type:  c.ptype,
				Value: c.val,
			})
		}
	}
	// Also include a complete Juniper DOM row to confirm unrelated complete tables still publish.
	pdus = append(pdus,
		gosnmp.SnmpPDU{Name: "." + OIDJnxDomRxPower + ".512", Type: gosnmp.Integer, Value: -650},
		gosnmp.SnmpPDU{Name: "." + OIDJnxDomRxLowAlarm + ".512", Type: gosnmp.Integer, Value: -2100},
	)

	agent := startFakeSNMPAgent(t, pdus)
	client := &gosnmp.GoSNMP{
		Target:         "127.0.0.1",
		Port:           agent.port(t),
		Community:      "public",
		Version:        gosnmp.Version2c,
		Timeout:        2 * time.Second,
		Retries:        1,
		MaxRepetitions: 25,
	}
	require.NoError(t, client.Connect())
	t.Cleanup(func() { _ = client.Conn.Close() })

	engine := &DiscoveryEngine{}
	envelopes := engine.collectHardwareEnvelopes(client, "sr:leaf-lon1-01", "192.0.2.10", nil)

	for _, env := range envelopes {
		assert.NotEqual(t, "hardware.entity.present", env.Metric)
	}
	require.Len(t, envelopes, 1)
	assert.Equal(t, "transceiver.rx_power_dbm", envelopes[0].Metric)
	assert.Equal(t, "-21", envelopes[0].Tags["rx_low_alarm_dbm"])
}

func TestCollectHardwareEnvelopesPreservesThresholdsOnMixedTableTruncation(t *testing.T) {
	// Standard ENTITY-SENSOR-MIB walk completes with a 78.5 C reading (operStatus=ok),
	// Cisco entSensorValueTable exceeds maxHardwareWalkEntries (truncated), and
	// Cisco entSensorThresholdTable completes with a 75.0 C high-alarm threshold.
	// Standard sensor readings MUST still correlate with complete Cisco thresholds so
	// real hardware alarms are never silently cleared.
	const ciscoRows = 1500 // 1500 * 3 columns = 4500 > maxHardwareWalkEntries (4096)
	pdus := make([]gosnmp.SnmpPDU, 0, ciscoRows*3+16)
	pdus = append(pdus,
		gosnmp.SnmpPDU{Name: "." + OIDEntPhysicalName + ".42", Type: gosnmp.OctetString, Value: "Outlet Temp"},
		gosnmp.SnmpPDU{Name: "." + OIDEntPhysicalClass + ".42", Type: gosnmp.Integer, Value: 8},
		gosnmp.SnmpPDU{Name: "." + OIDEntPhySensorType + ".42", Type: gosnmp.Integer, Value: 8},
		gosnmp.SnmpPDU{Name: "." + OIDEntPhySensorScale + ".42", Type: gosnmp.Integer, Value: 9},
		gosnmp.SnmpPDU{Name: "." + OIDEntPhySensorPrecision + ".42", Type: gosnmp.Integer, Value: 1},
		gosnmp.SnmpPDU{Name: "." + OIDEntPhySensorValue + ".42", Type: gosnmp.Integer, Value: 785},
		gosnmp.SnmpPDU{Name: "." + OIDEntPhySensorOperStatus + ".42", Type: gosnmp.Integer, Value: 1},
		// Complete Cisco threshold table for sensor 42: major alarm (20) when >= (4) 75.0 C (750)
		gosnmp.SnmpPDU{Name: "." + OIDCiscoEntSensorThresholdSeverity + ".42.1", Type: gosnmp.Integer, Value: 20},
		gosnmp.SnmpPDU{Name: "." + OIDCiscoEntSensorThresholdRelation + ".42.1", Type: gosnmp.Integer, Value: 4},
		gosnmp.SnmpPDU{Name: "." + OIDCiscoEntSensorThresholdValue + ".42.1", Type: gosnmp.Integer, Value: 750},
		gosnmp.SnmpPDU{Name: "." + OIDCiscoEntSensorThresholdEvaluation + ".42.1", Type: gosnmp.Integer, Value: 1},
	)
	for i := 1000; i < 1000+ciscoRows; i++ {
		pdus = append(pdus,
			gosnmp.SnmpPDU{Name: fmt.Sprintf(".%s.%d", OIDCiscoEntSensorType, i), Type: gosnmp.Integer, Value: 8},
			gosnmp.SnmpPDU{Name: fmt.Sprintf(".%s.%d", OIDCiscoEntSensorScale, i), Type: gosnmp.Integer, Value: 9},
			gosnmp.SnmpPDU{Name: fmt.Sprintf(".%s.%d", OIDCiscoEntSensorValue, i), Type: gosnmp.Integer, Value: 300},
		)
	}

	agent := startFakeSNMPAgent(t, pdus)
	client := &gosnmp.GoSNMP{
		Target:         "127.0.0.1",
		Port:           agent.port(t),
		Community:      "public",
		Version:        gosnmp.Version2c,
		Timeout:        2 * time.Second,
		Retries:        1,
		MaxRepetitions: 25,
	}
	require.NoError(t, client.Connect())
	t.Cleanup(func() { _ = client.Conn.Close() })

	engine := &DiscoveryEngine{}
	envelopes := engine.collectHardwareEnvelopes(client, "sr:leaf-lon1-01", "192.0.2.10", nil)

	var sensorEnv *HardwareMetricEnvelope
	for i := range envelopes {
		if envelopes[i].Subject == "metrics.hardware.sensors" && envelopes[i].Tags["sensor_index"] == "42" {
			sensorEnv = &envelopes[i]
			break
		}
	}
	require.NotNil(t, sensorEnv, "expected standard sensor 42 envelope to be preserved")
	assert.InDelta(t, 78.5, sensorEnv.Value, 0.01)
	assert.Equal(t, "alert", sensorEnv.Tags["status"])
	assert.Equal(t, "75", sensorEnv.Tags["high_alarm"])
}

func TestCollectHardwareEnvelopesRejectsThresholdProtocolErrorAfterFirstPage(t *testing.T) {
	// Page 1 of Cisco entSensorThresholdTable returns the severity column,
	// then the SNMP agent returns GenErr on the subsequent GetBulk page before
	// threshold values/evaluations are returned. gosnmp.BulkWalk swallows
	// protocol errors and returns nil; walkHardwareTable MUST detect response
	// error statuses so partial threshold data never clears an active alarm.
	pdus := []gosnmp.SnmpPDU{
		{Name: "." + OIDEntPhysicalName + ".42", Type: gosnmp.OctetString, Value: "Outlet Temp"},
		{Name: "." + OIDEntPhysicalClass + ".42", Type: gosnmp.Integer, Value: 8},
		{Name: "." + OIDEntPhySensorType + ".42", Type: gosnmp.Integer, Value: 8},
		{Name: "." + OIDEntPhySensorScale + ".42", Type: gosnmp.Integer, Value: 9},
		{Name: "." + OIDEntPhySensorPrecision + ".42", Type: gosnmp.Integer, Value: 1},
		{Name: "." + OIDEntPhySensorValue + ".42", Type: gosnmp.Integer, Value: 785},
		{Name: "." + OIDEntPhySensorOperStatus + ".42", Type: gosnmp.Integer, Value: 1},
		{Name: "." + OIDCiscoEntSensorThresholdSeverity + ".42.1", Type: gosnmp.Integer, Value: 20},
		{Name: "." + OIDCiscoEntSensorThresholdRelation + ".42.1", Type: gosnmp.Integer, Value: 4},
		{Name: "." + OIDCiscoEntSensorThresholdValue + ".42.1", Type: gosnmp.Integer, Value: 750},
		{Name: "." + OIDCiscoEntSensorThresholdEvaluation + ".42.1", Type: gosnmp.Integer, Value: 1},
	}

	thresholdPageTwoReq := "." + OIDCiscoEntSensorThresholdSeverity + ".42.1"

	cases := []struct {
		name     string
		version  gosnmp.SnmpVersion
		response fakeSNMPResponse
	}{
		{
			name:     "v2c GenErr after severity column",
			version:  gosnmp.Version2c,
			response: fakeSNMPResponse{err: gosnmp.GenErr, errIndex: 1},
		},
		{
			name:     "v2c empty GetBulk response with NoError",
			version:  gosnmp.Version2c,
			response: fakeSNMPResponse{},
		},
		{
			name:    "v2c NoSuchObject mid-walk",
			version: gosnmp.Version2c,
			response: fakeSNMPResponse{
				vars: []gosnmp.SnmpPDU{
					{Name: "." + OIDCiscoEntSensorThresholdValue + ".42.1", Type: gosnmp.NoSuchObject},
				},
			},
		},
		{
			name:    "v2c NoSuchInstance mid-walk",
			version: gosnmp.Version2c,
			response: fakeSNMPResponse{
				vars: []gosnmp.SnmpPDU{
					{Name: "." + OIDCiscoEntSensorThresholdValue + ".42.1", Type: gosnmp.NoSuchInstance},
				},
			},
		},
		{
			name:    "v2c non-increasing out-of-subtree OID",
			version: gosnmp.Version2c,
			response: fakeSNMPResponse{
				vars: []gosnmp.SnmpPDU{
					{Name: "." + OIDCiscoEntSensorValue + ".42", Type: gosnmp.Integer, Value: 785},
				},
			},
		},
		{
			name:    "v1 non-increasing out-of-subtree OID",
			version: gosnmp.Version1,
			response: fakeSNMPResponse{
				vars: []gosnmp.SnmpPDU{
					{Name: "." + OIDCiscoEntSensorValue + ".42", Type: gosnmp.Integer, Value: 785},
				},
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			agent := startFakeSNMPAgentWithOverride(t, pdus, func(reqOID string) (fakeSNMPResponse, bool) {
				if reqOID == thresholdPageTwoReq {
					return tc.response, true
				}
				return fakeSNMPResponse{}, false
			})

			client := &gosnmp.GoSNMP{
				Target:         "127.0.0.1",
				Port:           agent.port(t),
				Community:      "public",
				Version:        tc.version,
				Timeout:        2 * time.Second,
				Retries:        1,
				MaxRepetitions: 1,
			}
			require.NoError(t, client.Connect())
			t.Cleanup(func() { _ = client.Conn.Close() })

			engine := &DiscoveryEngine{}
			envelopes := engine.collectHardwareEnvelopes(client, "sr:leaf-lon1-01", "192.0.2.10", nil)

			for _, env := range envelopes {
				assert.NotEqual(t, "metrics.hardware.sensors", env.Subject,
					"incomplete threshold table must suppress sensor publication instead of clearing active alarm")
			}
		})
	}

	// Verify SNMPv1 complete walk with legitimate NoSuchName end-of-MIB publishes the escalated sensor alarm.
	v1Agent := startFakeSNMPAgent(t, pdus)
	v1Client := &gosnmp.GoSNMP{
		Target:    "127.0.0.1",
		Port:      v1Agent.port(t),
		Community: "public",
		Version:   gosnmp.Version1,
		Timeout:   2 * time.Second,
		Retries:   1,
	}
	require.NoError(t, v1Client.Connect())
	t.Cleanup(func() { _ = v1Client.Conn.Close() })

	v1Engine := &DiscoveryEngine{}
	v1Envelopes := v1Engine.collectHardwareEnvelopes(v1Client, "sr:leaf-lon1-01", "192.0.2.10", nil)
	var v1Sensor *HardwareMetricEnvelope
	for i := range v1Envelopes {
		if v1Envelopes[i].Subject == "metrics.hardware.sensors" && v1Envelopes[i].Tags["sensor_index"] == "42" {
			v1Sensor = &v1Envelopes[i]
			break
		}
	}
	require.NotNil(t, v1Sensor, "expected complete SNMPv1 walk with NoSuchName end-of-MIB to publish sensor 42")
	assert.Equal(t, "alert", v1Sensor.Tags["status"])
	assert.Equal(t, "75", v1Sensor.Tags["high_alarm"])
}
