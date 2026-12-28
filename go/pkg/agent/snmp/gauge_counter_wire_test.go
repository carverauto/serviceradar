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

package snmp

import (
	"context"
	"sync/atomic"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/require"
)

func TestCollector_LoopbackUDP_Counter64WireGaugePreservesDecreasingLevels(t *testing.T) {
	const (
		synoRaidFreeSizeCol  = ".1.3.6.1.4.1.6574.3.1.1.4"
		synoRaidTotalSizeCol = ".1.3.6.1.4.1.6574.3.1.1.5"
		synoSmartRaw64Col    = ".1.3.6.1.4.1.6574.5.1.1.10"
		synoStorageReadXCol  = ".1.3.6.1.4.1.6574.101.1.1.12"
		syntheticScalarOID   = ".1.3.6.1.4.1.6574.3.1.1.4.99"
	)

	type pollSnapshot struct {
		raidFree   uint64
		raidTotal  uint64
		smartRaw64 uint64
		scalarCap  uint64
		readBytes  uint64
	}

	snapshots := []pollSnapshot{
		{
			raidFree:   8_000_000_000_000,
			raidTotal:  12_000_000_000_000,
			smartRaw64: 42,
			scalarCap:  500_000,
			readBytes:  1000,
		},
		{
			raidFree:   7_500_000_000_000,
			raidTotal:  10_000_000_000_000,
			smartRaw64: 38,
			scalarCap:  250_000,
			readBytes:  2500,
		},
	}

	var pollIdx atomic.Int32
	responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
		snap := snapshots[pollIdx.Load()]
		if pkt.PDUType == gosnmp.GetRequest {
			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				if v.Name == syntheticScalarOID {
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: snap.scalarCap}
				} else {
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
				}
			}
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
		}

		root := pkt.Variables[0].Name
		end := gosnmp.SnmpPDU{Name: ".1.3.6.1.4.1.6574.999.0", Type: gosnmp.EndOfMibView}
		switch root {
		case synoRaidFreeSizeCol:
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, []gosnmp.SnmpPDU{
				{Name: synoRaidFreeSizeCol + ".0", Type: gosnmp.Counter64, Value: snap.raidFree},
				end,
			}), false
		case synoRaidTotalSizeCol:
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, []gosnmp.SnmpPDU{
				{Name: synoRaidTotalSizeCol + ".0", Type: gosnmp.Counter64, Value: snap.raidTotal},
				end,
			}), false
		case synoSmartRaw64Col:
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, []gosnmp.SnmpPDU{
				{Name: synoSmartRaw64Col + ".0", Type: gosnmp.Counter64, Value: snap.smartRaw64},
				end,
			}), false
		case synoStorageReadXCol:
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, []gosnmp.SnmpPDU{
				{Name: synoStorageReadXCol + ".0", Type: gosnmp.Counter64, Value: snap.readBytes},
				end,
			}), false
		default:
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, []gosnmp.SnmpPDU{end}), false
		}
	})

	c, err := newCollector(&Target{
		Name:      "nas-synthetic",
		Host:      "127.0.0.1",
		Port:      responder.port,
		Community: "public",
		Version:   Version2c,
		Timeout:   Duration(200 * time.Millisecond),
		Retries:   1,
		OIDs: []OIDConfig{
			{OID: synoRaidFreeSizeCol, Name: "synoRaidFreeSize", DataType: TypeGauge, Scale: 1, Mode: ModeWalk},
			{OID: synoRaidTotalSizeCol, Name: "synoRaidTotalSize", DataType: TypeGauge, Scale: 1, Mode: ModeWalk},
			{OID: synoSmartRaw64Col, Name: "synoDiskSMARTAttrRaw64", DataType: TypeGauge, Scale: 1, Mode: ModeWalk},
			{OID: synoStorageReadXCol, Name: "synoStorageIONReadX", DataType: TypeCounter, Scale: 1, Mode: ModeWalk},
			{OID: syntheticScalarOID, Name: "synoScalarCapacity", DataType: TypeGauge, Scale: 1},
		},
	}, logger.NewTestLogger(), nil)
	require.NoError(t, err)

	collector := c.(*SNMPCollector)
	collector.lastSpeedProbeAt = time.Now()
	collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
	collector.discontinuityProbeAfter = time.Now().Add(time.Hour)

	for i, snap := range snapshots {
		pollIdx.Store(int32(i))
		require.NoError(t, collector.pollTarget(context.Background()))

		byName := make(map[string]DataPoint)
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName != TargetAvailableMetric {
				byName[pt.OIDName] = pt
			}
		}

		expectedGauges := map[string]float64{
			"synoRaidFreeSize::index:0":       float64(snap.raidFree),
			"synoRaidTotalSize::index:0":      float64(snap.raidTotal),
			"synoDiskSMARTAttrRaw64::index:0": float64(snap.smartRaw64),
			"synoScalarCapacity":              float64(snap.scalarCap),
		}

		for name, wantVal := range expectedGauges {
			pt, ok := byName[name]
			require.True(t, ok, "poll %d missing gauge point %s", i+1, name)
			require.Equal(t, TypeGauge, pt.DataType, "poll %d %s", i+1, name)
			require.InDelta(t, wantVal, pt.Value, 0, "poll %d %s", i+1, name)
			require.False(t, pt.Delta, "poll %d %s", i+1, name)
			require.False(t, pt.IsMonotonic, "poll %d %s", i+1, name)
			require.Empty(t, pt.Kind, "poll %d %s", i+1, name)
			require.Empty(t, pt.Temporality, "poll %d %s", i+1, name)
			require.Equal(t, 0, pt.CounterWidth, "poll %d %s", i+1, name)
			require.Nil(t, pt.RawValue, "poll %d %s", i+1, name)
		}

		counterPt, ok := byName["synoStorageIONReadX::index:0"]
		require.True(t, ok, "poll %d missing counter point", i+1)
		require.Equal(t, TypeCounter, counterPt.DataType)
		require.Equal(t, snap.readBytes, counterPt.Value)
		require.Equal(t, snap.readBytes, counterPt.RawValue)
		require.Equal(t, counterKindSum, counterPt.Kind)
		require.Equal(t, counterTemporalityCumulative, counterPt.Temporality)
		require.True(t, counterPt.IsMonotonic)
		require.Equal(t, 64, counterPt.CounterWidth)
		require.False(t, counterPt.Delta)
	}
}

func TestCollector_CounterWireValue_NumericSiblingTypes(t *testing.T) {
	tests := []struct {
		name     string
		dataType DataType
		input    CounterValue
		wantVal  interface{}
	}{
		{
			name:     "gauge accepts Counter32 wrapper",
			dataType: TypeGauge,
			input:    CounterValue{Value: 512, Width: 32},
			wantVal:  float64(512),
		},
		{
			name:     "float accepts Counter64 wrapper",
			dataType: TypeFloat,
			input:    CounterValue{Value: 4096, Width: 64},
			wantVal:  float64(4096),
		},
		{
			name:     "bytes accepts Counter64 wrapper",
			dataType: TypeBytes,
			input:    CounterValue{Value: 8192, Width: 64},
			wantVal:  uint64(8192),
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			const oid = ".1.3.6.1.4.1.6574.3.1.1.4.1"
			collector := newTestCollector(nil, []OIDConfig{
				{OID: oid, Name: "metric", DataType: tt.dataType, Scale: 1},
			})

			require.NoError(t, collector.processResult(context.Background(), oid, tt.input))

			points := drainDataPoints(collector)
			require.Len(t, points, 1)
			require.Equal(t, tt.dataType, points[0].DataType)
			require.Equal(t, tt.wantVal, points[0].Value)
			require.Equal(t, 0, points[0].CounterWidth)
			require.False(t, points[0].IsMonotonic)
			require.Empty(t, points[0].Kind)
			require.Empty(t, points[0].Temporality)
			require.False(t, points[0].Delta)
		})
	}
}
