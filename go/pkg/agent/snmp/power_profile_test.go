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
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestClassifyPowerOID(t *testing.T) {
	cases := []struct {
		name string
		oid  string
		want PowerReadingMetadata
		ok   bool
	}{
		{
			name: "RFC1628 UPS input voltage phase A",
			oid:  ".1.3.6.1.2.1.33.1.3.3.1.3.1",
			want: PowerReadingMetadata{Vendor: "ups-mib", Subsystem: "input", Phase: "A", Unit: "V", Scale: 1.0},
			ok:   true,
		},
		{
			name: "RFC1628 UPS output current phase C",
			oid:  "1.3.6.1.2.1.33.1.4.4.1.3.3",
			want: PowerReadingMetadata{Vendor: "ups-mib", Subsystem: "output", Phase: "C", Unit: "A", Scale: 0.1},
			ok:   true,
		},
		{
			name: "RFC1628 UPS battery charge scalar",
			oid:  ".1.3.6.1.2.1.33.1.2.4.0",
			want: PowerReadingMetadata{Vendor: "ups-mib", Subsystem: "battery", Phase: "total", Unit: "pct", Scale: 1.0},
			ok:   true,
		},
		{
			name: "APC rPDU2 phase B active power (hundredths of kW)",
			oid:  ".1.3.6.1.4.1.318.1.1.26.6.3.1.7.2",
			want: PowerReadingMetadata{Vendor: "apc", Subsystem: "pdu_phase", Phase: "B", Unit: "kW", Scale: 0.01},
			ok:   true,
		},
		{
			name: "APC rPDU2 phase A apparent power (hundredths of kVA)",
			oid:  ".1.3.6.1.4.1.318.1.1.26.6.3.1.8.1",
			want: PowerReadingMetadata{Vendor: "apc", Subsystem: "pdu_phase", Phase: "A", Unit: "kVA", Scale: 0.01},
			ok:   true,
		},
		{
			name: "APC rPDU2 device power (hundredths of kW)",
			oid:  ".1.3.6.1.4.1.318.1.1.26.4.3.1.5.1",
			want: PowerReadingMetadata{Vendor: "apc", Subsystem: "output", Phase: "total", Unit: "kW", Scale: 0.01},
			ok:   true,
		},
		{
			name: "APC rPDU2 cumulative kWh",
			oid:  ".1.3.6.1.4.1.318.1.1.26.4.3.1.9.1",
			want: PowerReadingMetadata{Vendor: "apc", Subsystem: "output", Phase: "total", Unit: "kWh", Scale: 0.1},
			ok:   true,
		},
		{
			name: "Eaton XUPS input current phase B (whole RMS Amps)",
			oid:  ".1.3.6.1.4.1.534.1.3.4.1.3.2",
			want: PowerReadingMetadata{Vendor: "eaton", Subsystem: "input", Phase: "B", Unit: "A", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Eaton XUPS output current phase C (whole RMS Amps)",
			oid:  ".1.3.6.1.4.1.534.1.4.4.1.3.3",
			want: PowerReadingMetadata{Vendor: "eaton", Subsystem: "output", Phase: "C", Unit: "A", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Eaton XUPS output watts phase A",
			oid:  ".1.3.6.1.4.1.534.1.4.4.1.4.1",
			want: PowerReadingMetadata{Vendor: "eaton", Subsystem: "output", Phase: "A", Unit: "W", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Vertiv battery capacity scalar",
			oid:  ".1.3.6.1.4.1.476.1.42.3.5.1.19.0",
			want: PowerReadingMetadata{Vendor: "vertiv", Subsystem: "battery", Phase: "total", Unit: "pct", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Vertiv DC measurement point voltage",
			oid:  ".1.3.6.1.4.1.476.1.42.3.5.2.4.1.4.1",
			want: PowerReadingMetadata{Vendor: "vertiv", Subsystem: "dc_bus", Phase: "total", Unit: "V", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Vertiv line measurement true power phase B",
			oid:  ".1.3.6.1.4.1.476.1.42.3.5.2.3.1.9.1.2",
			want: PowerReadingMetadata{Vendor: "vertiv", Subsystem: "output", Phase: "B", Unit: "W", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Vertiv line measurement current phase A",
			oid:  ".1.3.6.1.4.1.476.1.42.3.5.2.3.1.6.1.1",
			want: PowerReadingMetadata{Vendor: "vertiv", Subsystem: "output", Phase: "A", Unit: "A", Scale: 1.0},
			ok:   true,
		},
		{
			name: "RFC1628 UPS DC bus battery current",
			oid:  ".1.3.6.1.2.1.33.1.2.6.0",
			want: PowerReadingMetadata{Vendor: "ups-mib", Subsystem: "dc_bus", Phase: "total", Unit: "A", Scale: 0.1},
			ok:   true,
		},
		{
			name: "RFC1628 UPS rectifier input line bads",
			oid:  ".1.3.6.1.2.1.33.1.3.1.0",
			want: PowerReadingMetadata{Vendor: "ups-mib", Subsystem: "rectifier", Phase: "total", Unit: "count", Scale: 1.0},
			ok:   true,
		},
		{
			name: "APC UPS DC bus actual voltage",
			oid:  ".1.3.6.1.4.1.318.1.1.1.2.2.8.0",
			want: PowerReadingMetadata{Vendor: "apc", Subsystem: "dc_bus", Phase: "total", Unit: "V", Scale: 1.0},
			ok:   true,
		},
		{
			name: "APC UPS rectifier input fail cause",
			oid:  ".1.3.6.1.4.1.318.1.1.1.3.2.5.0",
			want: PowerReadingMetadata{Vendor: "apc", Subsystem: "rectifier", Phase: "total", Unit: "enum", Scale: 1.0},
			ok:   true,
		},
		{
			name: "APC UPS inverter output status",
			oid:  ".1.3.6.1.4.1.318.1.1.1.4.1.1.0",
			want: PowerReadingMetadata{Vendor: "apc", Subsystem: "inverter", Phase: "total", Unit: "enum", Scale: 1.0},
			ok:   true,
		},
		{
			name: "APC UPS 3-phase output power phase B",
			oid:  ".1.3.6.1.4.1.318.1.1.1.9.3.3.1.13.1.2",
			want: PowerReadingMetadata{Vendor: "apc", Subsystem: "output", Phase: "B", Unit: "W", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Eaton input frequency",
			oid:  ".1.3.6.1.4.1.534.1.3.1.0",
			want: PowerReadingMetadata{Vendor: "eaton", Subsystem: "input", Phase: "total", Unit: "Hz", Scale: 0.1},
			ok:   true,
		},
		{
			name: "Eaton rectifier ABM charger status",
			oid:  ".1.3.6.1.4.1.534.1.2.5.0",
			want: PowerReadingMetadata{Vendor: "eaton", Subsystem: "rectifier", Phase: "total", Unit: "enum", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Eaton rectifier input source",
			oid:  ".1.3.6.1.4.1.534.1.3.5.0",
			want: PowerReadingMetadata{Vendor: "eaton", Subsystem: "rectifier", Phase: "total", Unit: "enum", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Eaton DC bus battery current",
			oid:  ".1.3.6.1.4.1.534.1.2.3.0",
			want: PowerReadingMetadata{Vendor: "eaton", Subsystem: "dc_bus", Phase: "total", Unit: "A", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Raritan PDU2 inlet aggregate active energy (sensorType=8)",
			oid:  ".1.3.6.1.4.1.13742.6.5.2.3.1.4.1.1.8",
			want: PowerReadingMetadata{Vendor: "raritan", Subsystem: "input", Phase: "total", Unit: "Wh", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Raritan PDU2 inlet pole phase B rmsCurrent (pole=2, sensorType=1)",
			oid:  ".1.3.6.1.4.1.13742.6.5.2.4.1.4.1.1.2.1",
			want: PowerReadingMetadata{Vendor: "raritan", Subsystem: "input", Phase: "B", Unit: "A", Scale: 1.0},
			ok:   true,
		},
		{
			name: "RFC1628 UPS input voltage zero-padded phase A",
			oid:  ".1.3.6.1.2.1.33.1.3.3.1.3.01",
			want: PowerReadingMetadata{Vendor: "ups-mib", Subsystem: "input", Phase: "A", Unit: "V", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Raritan PDU2 inlet zero-padded sensorType=08",
			oid:  ".1.3.6.1.4.1.13742.6.5.2.3.1.4.1.1.08",
			want: PowerReadingMetadata{Vendor: "raritan", Subsystem: "input", Phase: "total", Unit: "Wh", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Raritan PDU2 inlet pole zero-padded phase and sensorType",
			oid:  ".1.3.6.1.4.1.13742.6.5.2.4.1.4.1.1.02.01",
			want: PowerReadingMetadata{Vendor: "raritan", Subsystem: "input", Phase: "B", Unit: "A", Scale: 1.0},
			ok:   true,
		},
		{
			name: "Raritan PDU2 inlet sensor state column is rejected",
			oid:  ".1.3.6.1.4.1.13742.6.5.2.3.1.3.1.1.1",
			ok:   false,
		},
		{
			name: "Raritan PDU2 inlet sensor min/max validity column is rejected",
			oid:  ".1.3.6.1.4.1.13742.6.5.2.3.1.7.1.1.5",
			ok:   false,
		},
		{
			name: "non-power IF-MIB OID",
			oid:  ".1.3.6.1.2.1.31.1.1.1.6.10",
			ok:   false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, ok := ClassifyPowerOID(tc.oid)
			require.Equal(t, tc.ok, ok)
			if tc.ok {
				assert.Equal(t, tc.want, got)
			}
		})
	}
}

var (
	benchPowerMeta PowerReadingMetadata
	benchPowerOK   bool
)

func BenchmarkClassifyPowerOID_NonPower(b *testing.B) {
	const oid = ".1.3.6.1.2.1.31.1.1.1.6.10"
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		benchPowerMeta, benchPowerOK = ClassifyPowerOID(oid)
	}
}

func BenchmarkClassifyPowerOID_PhasedPower(b *testing.B) {
	const oid = ".1.3.6.1.4.1.476.1.42.3.5.2.3.1.9.1.2"
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		benchPowerMeta, benchPowerOK = ClassifyPowerOID(oid)
	}
}

func BenchmarkClassifyPowerOID_RaritanPhased(b *testing.B) {
	const oid = ".1.3.6.1.4.1.13742.6.5.2.4.1.4.1.1.2.1"
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		benchPowerMeta, benchPowerOK = ClassifyPowerOID(oid)
	}
}
