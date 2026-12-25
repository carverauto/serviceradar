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

// Package snmp pkg/agent/snmp/service_test.go
package snmp

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.uber.org/mock/gomock"
)

func TestCollector_WithMocks(t *testing.T) {
	ctrl := gomock.NewController(t)
	defer ctrl.Finish()

	tests := []struct {
		name      string
		setupMock func(*MockCollector)
		runTest   func(*MockCollector) error
		wantErr   bool
	}{
		{
			name: "successful collection",
			setupMock: func(mc *MockCollector) {
				dataChan := make(chan DataPoint, 1)
				mc.EXPECT().Start(gomock.Any()).Return(nil)
				mc.EXPECT().GetResults().Return(dataChan).AnyTimes()
				mc.EXPECT().Stop().Return(nil)
			},
			runTest: func(mc *MockCollector) error {
				ctx := context.Background()
				if err := mc.Start(ctx); err != nil {
					return err
				}
				_ = mc.GetResults() // Ensure GetResults is called
				return mc.Stop()
			},
			wantErr: false,
		},
		{
			name: "start failure",
			setupMock: func(mc *MockCollector) {
				mc.EXPECT().Start(gomock.Any()).Return(assert.AnError)
				mc.EXPECT().GetResults().Return(make(<-chan DataPoint)).AnyTimes()
			},
			runTest: func(mc *MockCollector) error {
				ctx := context.Background()
				if err := mc.Start(ctx); err != nil {
					_ = mc.GetResults() // Ensure GetResults is called even in error case
					return err
				}
				return nil
			},
			wantErr: true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			mockCollector := NewMockCollector(ctrl)
			tt.setupMock(mockCollector)

			err := tt.runTest(mockCollector)

			if tt.wantErr {
				assert.Error(t, err)
			} else {
				assert.NoError(t, err)
			}
		})
	}
}

func TestCollectorProcessResult_PreservesRawCounterSemantics(t *testing.T) {
	collector := &SNMPCollector{
		target: &Target{
			OIDs: []OIDConfig{
				{
					OID:      ".1.3.6.1.2.1.31.1.1.1.6.7",
					Name:     "ifHCInOctets::ifindex:7",
					DataType: TypeCounter,
					Scale:    1,
					Delta:    true,
				},
			},
		},
		dataChan: make(chan DataPoint, 1),
		done:     make(chan struct{}),
		status: TargetStatus{
			OIDStatus: make(map[string]OIDStatus),
		},
	}

	err := collector.processResult(
		context.Background(),
		".1.3.6.1.2.1.31.1.1.1.6.7",
		CounterValue{Value: 9_007_199_254_740_993, Width: 64},
	)
	require.NoError(t, err)

	point := <-collector.dataChan
	require.Equal(t, "ifHCInOctets::ifindex:7", point.OIDName)
	require.Equal(t, uint64(9_007_199_254_740_993), point.Value)
	require.Equal(t, uint64(9_007_199_254_740_993), point.RawValue)
	require.Equal(t, TypeCounter, point.DataType)
	require.False(t, point.Delta)
	require.Equal(t, counterKindSum, point.Kind)
	require.Equal(t, counterTemporalityCumulative, point.Temporality)
	require.True(t, point.IsMonotonic)
	require.Equal(t, 64, point.CounterWidth)
}

func TestCalculateDelta_ResetDefault(t *testing.T) {
	delta, ok := calculateDelta(uint64(1000), uint64(1600), 0)
	require.True(t, ok)
	require.InDelta(t, 600.0, delta, 1e-9)

	_, ok = calculateDelta(uint64(1600), uint64(100), 64)
	require.False(t, ok)

	_, ok = calculateDelta(uint64(1600), uint64(100), 0)
	require.False(t, ok)

	delta, ok = calculateDelta(maxCounter32-99, uint64(100), 32)
	require.True(t, ok)
	require.InDelta(t, 200.0, delta, 1e-9)
}

func TestCollectorProcessResult_NonCounterDeltaStillRates(t *testing.T) {
	collector := &SNMPCollector{
		target: &Target{
			OIDs: []OIDConfig{
				{
					OID:      ".1.3.6.1.4.1.1.1.0",
					Name:     "customGaugeDelta",
					DataType: TypeGauge,
					Delta:    true,
				},
			},
		},
		dataChan: make(chan DataPoint, 1),
		done:     make(chan struct{}),
		status: TargetStatus{
			OIDStatus: map[string]OIDStatus{
				"customGaugeDelta": {
					LastValue:  uint64(100),
					LastUpdate: time.Now().Add(-10 * time.Second),
				},
			},
		},
	}

	err := collector.processResult(context.Background(), ".1.3.6.1.4.1.1.1.0", uint64(200))
	require.NoError(t, err)

	point := <-collector.dataChan
	require.Equal(t, TypeFloat, point.DataType)
	require.False(t, point.Delta)
	require.InDelta(t, 10.0, point.Value, 0.1)
}

// A Gauge32 arrives on the wire as a bare uint64 (not a CounterValue). Even when
// an OID is misconfigured DataType:counter, it must NOT be classified or
// rate-normalized as a counter — the SNMP wire type, not operator config,
// decides. Regression guard for the gauge-as-counter footgun.
func TestCollectorProcessResult_GaugeWireMislabeledAsCounter_DowngradedToGauge(t *testing.T) {
	collector := &SNMPCollector{
		target: &Target{
			OIDs: []OIDConfig{
				{
					OID:      ".1.3.6.1.2.1.2.2.1.5.7",
					Name:     "ifSpeed::ifindex:7",
					DataType: TypeCounter, // operator misconfiguration on a Gauge32 OID
					Scale:    1,
				},
			},
		},
		dataChan: make(chan DataPoint, 1),
		done:     make(chan struct{}),
		status: TargetStatus{
			OIDStatus: make(map[string]OIDStatus),
		},
		logger: logger.NewTestLogger(),
	}

	// Gauge32 wire value: a bare uint64, not a CounterValue.
	err := collector.processResult(context.Background(), ".1.3.6.1.2.1.2.2.1.5.7", uint64(1_000_000_000))
	require.NoError(t, err)

	point := <-collector.dataChan
	require.Equal(t, TypeGauge, point.DataType, "mislabeled gauge must be downgraded to gauge")
	require.NotEqual(t, counterKindSum, point.Kind, "must not be classified as a counter (SUM)")
	require.False(t, point.IsMonotonic, "a gauge is not monotonic")
	require.False(t, point.Delta)
	require.Equal(t, 0, point.CounterWidth, "no counter width for a gauge")
}

// A real Counter32 (CounterValue{Width:32}) on a DataType:counter OID is still
// classified as a counter — the gate only downgrades non-counter wire types.
func TestCollectorProcessResult_RealCounter32StaysCounter(t *testing.T) {
	collector := &SNMPCollector{
		target: &Target{
			OIDs: []OIDConfig{
				{
					OID:      ".1.3.6.1.2.1.2.2.1.10.7",
					Name:     "ifInOctets::ifindex:7",
					DataType: TypeCounter,
					Scale:    1,
				},
			},
		},
		dataChan: make(chan DataPoint, 1),
		done:     make(chan struct{}),
		status: TargetStatus{
			OIDStatus: make(map[string]OIDStatus),
		},
		logger: logger.NewTestLogger(),
	}

	err := collector.processResult(
		context.Background(),
		".1.3.6.1.2.1.2.2.1.10.7",
		CounterValue{Value: 12345, Width: 32},
	)
	require.NoError(t, err)

	point := <-collector.dataChan
	require.Equal(t, TypeCounter, point.DataType)
	require.Equal(t, counterKindSum, point.Kind)
	require.True(t, point.IsMonotonic)
	require.Equal(t, 32, point.CounterWidth)
}

func TestCollector_MaxCounterRatePerSecond_SpeedPrecedenceAndUnits(t *testing.T) {
	tests := []struct {
		name     string
		oids     []OIDConfig
		getResp  map[string]interface{}
		wantRate map[string]float64
	}{
		{
			name: "ifHighSpeed 10Gbps octet counter and Scale=1000000 still uses raw Mbps",
			oids: []OIDConfig{
				{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Name: "ifHCInOctets::ifindex:7", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.31.1.1.1.15.7", Name: "ifHighSpeed::ifindex:7", DataType: TypeGauge, Scale: 1_000_000},
			},
			getResp: map[string]interface{}{
				".1.3.6.1.2.1.31.1.1.1.6.7":  CounterValue{Value: 900, Width: 64},
				".1.3.6.1.2.1.31.1.1.1.15.7": uint64(10_000), // 10 Gbps in Mbps
			},
			wantRate: map[string]float64{
				"ifHCInOctets::ifindex:7": (10_000_000_000.0 / 8.0) * 1.25,
				"ifHighSpeed::ifindex:7":  0,
			},
		},
		{
			name: "ifSpeed 1Gbps octet and packet counters",
			oids: []OIDConfig{
				{OID: ".1.3.6.1.2.1.2.2.1.10.3", Name: "ifInOctets::ifindex:3", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.2.2.1.11.3", Name: "ifInUcastPkts::ifindex:3", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.2.2.1.14.3", Name: "ifInErrors::ifindex:3", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.2.2.1.13.3", Name: "ifInDiscards::ifindex:3", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.2.2.1.5.3", Name: "ifSpeed::ifindex:3", DataType: TypeGauge, Scale: 1},
			},
			getResp: map[string]interface{}{
				".1.3.6.1.2.1.2.2.1.10.3": CounterValue{Value: 100, Width: 32},
				".1.3.6.1.2.1.2.2.1.11.3": CounterValue{Value: 10, Width: 32},
				".1.3.6.1.2.1.2.2.1.14.3": CounterValue{Value: 1, Width: 32},
				".1.3.6.1.2.1.2.2.1.13.3": CounterValue{Value: 2, Width: 32},
				".1.3.6.1.2.1.2.2.1.5.3":  uint64(1_000_000_000),
			},
			wantRate: map[string]float64{
				"ifInOctets::ifindex:3":    (1_000_000_000.0 / 8.0) * 1.25,
				"ifInUcastPkts::ifindex:3": (1_000_000_000.0 / 512.0) * 1.25,
				"ifInErrors::ifindex:3":    (1_000_000_000.0 / 512.0) * 1.25,
				"ifInDiscards::ifindex:3":  (1_000_000_000.0 / 512.0) * 1.25,
			},
		},
		{
			name: "ifHighSpeed 10Gbps octet counter with Scale=1 overrides positive non-sentinel ifSpeed",
			oids: []OIDConfig{
				{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Name: "ifHCInOctets::ifindex:7", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.2.2.1.5.7", Name: "ifSpeed::ifindex:7", DataType: TypeGauge, Scale: 1},
				{OID: ".1.3.6.1.2.1.31.1.1.1.15.7", Name: "ifHighSpeed::ifindex:7", DataType: TypeGauge, Scale: 1},
			},
			getResp: map[string]interface{}{
				".1.3.6.1.2.1.31.1.1.1.6.7":  CounterValue{Value: 900, Width: 64},
				".1.3.6.1.2.1.2.2.1.5.7":     uint64(100_000_000), // 100 Mbps
				".1.3.6.1.2.1.31.1.1.1.15.7": uint64(10_000),      // 10 Gbps in Mbps
			},
			wantRate: map[string]float64{
				"ifHCInOctets::ifindex:7": (10_000_000_000.0 / 8.0) * 1.25,
				"ifHighSpeed::ifindex:7":  0,
				"ifSpeed::ifindex:7":      0,
			},
		},
		{
			name: "ifHighSpeed overrides ifSpeed including 0xFFFFFFFF sentinel",
			oids: []OIDConfig{
				{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Name: "ifHCInOctets::ifindex:7", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.31.1.1.1.7.7", Name: "ifHCInUcastPkts::ifindex:7", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.2.2.1.5.7", Name: "ifSpeed::ifindex:7", DataType: TypeGauge, Scale: 1},
				{OID: ".1.3.6.1.2.1.31.1.1.1.15.7", Name: "ifHighSpeed::ifindex:7", DataType: TypeGauge, Scale: 1},
			},
			getResp: map[string]interface{}{
				".1.3.6.1.2.1.31.1.1.1.6.7":  CounterValue{Value: 100, Width: 64},
				".1.3.6.1.2.1.31.1.1.1.7.7":  CounterValue{Value: 20, Width: 64},
				".1.3.6.1.2.1.2.2.1.5.7":     uint64(4_294_967_295), // 0xFFFFFFFF sentinel
				".1.3.6.1.2.1.31.1.1.1.15.7": uint64(25_000),        // 25 Gbps
			},
			wantRate: map[string]float64{
				"ifHCInOctets::ifindex:7":    (25_000_000_000.0 / 8.0) * 1.25,
				"ifHCInUcastPkts::ifindex:7": (25_000_000_000.0 / 512.0) * 1.25,
			},
		},
		{
			name: "0xFFFFFFFF ifSpeed alone is ignored and non-interface/column-boundary counters emit 0",
			oids: []OIDConfig{
				{OID: ".1.3.6.1.2.1.2.2.1.5.9", Name: "ifSpeed::ifindex:9", DataType: TypeGauge, Scale: 1},
				{OID: ".1.3.6.1.2.1.2.2.1.10.9", Name: "ifInOctets::ifindex:9", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.2.2.1.1.9", Name: "ifIndex::ifindex:9", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.4.3.0", Name: "ipInReceives", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.1.5.0", Name: "sysName", DataType: TypeString, Scale: 1},
			},
			getResp: map[string]interface{}{
				".1.3.6.1.2.1.2.2.1.5.9":  uint64(4_294_967_295),
				".1.3.6.1.2.1.2.2.1.10.9": CounterValue{Value: 100, Width: 32},
				".1.3.6.1.2.1.2.2.1.1.9":  CounterValue{Value: 9, Width: 32},
				".1.3.6.1.2.1.4.3.0":      CounterValue{Value: 500, Width: 32},
				".1.3.6.1.2.1.1.5.0":      "edge-sw-1",
			},
			wantRate: map[string]float64{
				"ifInOctets::ifindex:9": 0,
				"ifIndex::ifindex:9":    0,
				"ipInReceives":          0,
				"sysName":               0,
			},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			ctrl := gomock.NewController(t)
			defer ctrl.Finish()

			client := NewMockSNMPClient(ctrl)
			oidList := make([]string, len(tt.oids))
			for i := range tt.oids {
				oidList[i] = tt.oids[i].OID
			}
			client.EXPECT().Get(oidList).Return(tt.getResp, nil)
			client.EXPECT().Close().Return(nil)

			collector := newTestCollector(client, tt.oids)
			require.NoError(t, collector.pollTarget(context.Background()))

			got := make(map[string]float64)
			for _, pt := range drainDataPoints(collector) {
				if pt.OIDName == TargetAvailableMetric {
					require.Zero(t, pt.MaxCounterRatePerSecond)
					continue
				}
				got[pt.OIDName] = pt.MaxCounterRatePerSecond
			}

			for name, want := range tt.wantRate {
				require.InDelta(t, want, got[name], 1e-6, "oid %s", name)
			}
		})
	}
}

func TestCollector_MixedGetWalkOrderingAndSpeedPersistence(t *testing.T) {
	ctrl := gomock.NewController(t)
	defer ctrl.Finish()

	client := NewMockSNMPClient(ctrl)
	// Counter listed before walk speeds; walk ifSpeed listed before walk ifHighSpeed.
	oids := []OIDConfig{
		{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Name: "ifHCInOctets::ifindex:7", DataType: TypeCounter, Scale: 1},
		{OID: ".1.3.6.1.2.1.2.2.1.5", Name: "ifSpeed", DataType: TypeGauge, Scale: 1, Mode: ModeWalk},
		{OID: ".1.3.6.1.2.1.31.1.1.1.15", Name: "ifHighSpeed", DataType: TypeGauge, Scale: 1, Mode: ModeWalk},
	}

	// Poll 1: ifHighSpeed (10 Gbps) must run before ifSpeed (1 Gbps) and GET counter,
	// so poll #1 emits 10 Gbps octet rate and ifSpeed does not overwrite ifHighSpeed.
	gomock.InOrder(
		client.EXPECT().
			Walk(".1.3.6.1.2.1.31.1.1.1.15", defaultWalkMaxRows, defaultWalkTimeout).
			Return([]WalkResult{{OID: ".1.3.6.1.2.1.31.1.1.1.15.7", Index: "7", Value: uint64(10_000)}}, nil),
		client.EXPECT().
			Walk(".1.3.6.1.2.1.2.2.1.5", defaultWalkMaxRows, defaultWalkTimeout).
			Return([]WalkResult{{OID: ".1.3.6.1.2.1.2.2.1.5.7", Index: "7", Value: uint64(1_000_000_000)}}, nil),
		client.EXPECT().
			Get([]string{".1.3.6.1.2.1.31.1.1.1.6.7"}).
			Return(map[string]interface{}{".1.3.6.1.2.1.31.1.1.1.6.7": CounterValue{Value: 100, Width: 64}}, nil),
		client.EXPECT().Close().Return(nil),
	)

	collector := newTestCollector(client, oids)
	require.NoError(t, collector.pollTarget(context.Background()))

	var found DataPoint
	for _, pt := range drainDataPoints(collector) {
		if pt.OIDName == "ifHCInOctets::ifindex:7" {
			found = pt
		}
	}
	require.InDelta(t, (10_000_000_000.0/8.0)*1.25, found.MaxCounterRatePerSecond, 1e-6)

	// Poll 2: a 0 reading on ifHighSpeed must not overwrite the cached 10 Gbps speed.
	gomock.InOrder(
		client.EXPECT().
			Walk(".1.3.6.1.2.1.31.1.1.1.15", defaultWalkMaxRows, defaultWalkTimeout).
			Return([]WalkResult{{OID: ".1.3.6.1.2.1.31.1.1.1.15.7", Index: "7", Value: uint64(0)}}, nil),
		client.EXPECT().
			Walk(".1.3.6.1.2.1.2.2.1.5", defaultWalkMaxRows, defaultWalkTimeout).
			Return([]WalkResult{{OID: ".1.3.6.1.2.1.2.2.1.5.7", Index: "7", Value: uint64(100_000_000)}}, nil),
		client.EXPECT().
			Get([]string{".1.3.6.1.2.1.31.1.1.1.6.7"}).
			Return(map[string]interface{}{".1.3.6.1.2.1.31.1.1.1.6.7": CounterValue{Value: 200, Width: 64}}, nil),
		client.EXPECT().Close().Return(nil),
	)

	require.NoError(t, collector.pollTarget(context.Background()))
	for _, pt := range drainDataPoints(collector) {
		if pt.OIDName == "ifHCInOctets::ifindex:7" {
			found = pt
		}
	}
	require.InDelta(t, (10_000_000_000.0/8.0)*1.25, found.MaxCounterRatePerSecond, 1e-6)
}

func TestCollector_WalkAndMixedGetSpeedWalkCounterOrdering(t *testing.T) {
	t.Run("pure walk orders ifHighSpeed and ifSpeed before walk counters on poll 1", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.31.1.1.1.6", Name: "ifHCInOctets", DataType: TypeCounter, Scale: 1, Mode: ModeWalk},
			{OID: ".1.3.6.1.2.1.2.2.1.5", Name: "ifSpeed", DataType: TypeGauge, Scale: 1, Mode: ModeWalk},
			{OID: ".1.3.6.1.2.1.31.1.1.1.15", Name: "ifHighSpeed", DataType: TypeGauge, Scale: 1, Mode: ModeWalk},
		}

		gomock.InOrder(
			client.EXPECT().
				Walk(".1.3.6.1.2.1.31.1.1.1.15", defaultWalkMaxRows, defaultWalkTimeout).
				Return([]WalkResult{{OID: ".1.3.6.1.2.1.31.1.1.1.15.7", Index: "7", Value: uint64(10_000)}}, nil),
			client.EXPECT().
				Walk(".1.3.6.1.2.1.2.2.1.5", defaultWalkMaxRows, defaultWalkTimeout).
				Return([]WalkResult{{OID: ".1.3.6.1.2.1.2.2.1.5.7", Index: "7", Value: uint64(1_000_000_000)}}, nil),
			client.EXPECT().
				Walk(".1.3.6.1.2.1.31.1.1.1.6", defaultWalkMaxRows, defaultWalkTimeout).
				Return([]WalkResult{{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Index: "7", Value: CounterValue{Value: 100, Width: 64}}}, nil),
			client.EXPECT().Close().Return(nil),
		)

		collector := newTestCollector(client, oids)
		require.NoError(t, collector.pollTarget(context.Background()))

		var found DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == "ifHCInOctets::index:7" {
				found = pt
			}
		}
		require.InDelta(t, (10_000_000_000.0/8.0)*1.25, found.MaxCounterRatePerSecond, 1e-6)
	})

	t.Run("mixed GET ifHighSpeed before WALK counter populates poll 1", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.31.1.1.1.6", Name: "ifHCInOctets", DataType: TypeCounter, Scale: 1, Mode: ModeWalk},
			{OID: ".1.3.6.1.2.1.31.1.1.1.15.7", Name: "ifHighSpeed::ifindex:7", DataType: TypeGauge, Scale: 1},
		}

		gomock.InOrder(
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.15.7"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.31.1.1.1.15.7": uint64(10_000)}, nil),
			client.EXPECT().
				Walk(".1.3.6.1.2.1.31.1.1.1.6", defaultWalkMaxRows, defaultWalkTimeout).
				Return([]WalkResult{{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Index: "7", Value: CounterValue{Value: 100, Width: 64}}}, nil),
			client.EXPECT().Close().Return(nil),
		)

		collector := newTestCollector(client, oids)
		require.NoError(t, collector.pollTarget(context.Background()))

		var found DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == "ifHCInOctets::index:7" {
				found = pt
			}
		}
		require.InDelta(t, (10_000_000_000.0/8.0)*1.25, found.MaxCounterRatePerSecond, 1e-6)
	})
}

func TestCollector_BestEffortSpeedProbe_WalkAndTTLAndV1(t *testing.T) {
	t.Run("walk counter probes ifHighSpeed and skips ifSpeed when all indices resolved", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.31.1.1.1.6", Name: "ifHCInOctets", DataType: TypeCounter, Scale: 1, Mode: ModeWalk},
		}

		// Poll 1: counter walk succeeds, then best-effort walk of ifHighSpeed resolves index 7 -> no ifSpeed walk!
		gomock.InOrder(
			client.EXPECT().
				Walk(".1.3.6.1.2.1.31.1.1.1.6", defaultWalkMaxRows, defaultWalkTimeout).
				Return([]WalkResult{{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Index: "7", Value: CounterValue{Value: 100, Width: 64}}}, nil),
			client.EXPECT().
				Walk(".1.3.6.1.2.1.31.1.1.1.15", defaultWalkMaxRows, defaultWalkTimeout).
				Return([]WalkResult{{OID: ".1.3.6.1.2.1.31.1.1.1.15.7", Index: "7", Value: uint64(10_000)}}, nil),
			client.EXPECT().Close().Return(nil),
		)

		collector := newTestCollector(client, oids)
		collector.probeInterfaceSpeed = true

		require.NoError(t, collector.pollTarget(context.Background()))
		_ = drainDataPoints(collector)

		// Poll 2: cached speed populates MaxCounterRatePerSecond, no extra probe.
		gomock.InOrder(
			client.EXPECT().
				Walk(".1.3.6.1.2.1.31.1.1.1.6", defaultWalkMaxRows, defaultWalkTimeout).
				Return([]WalkResult{{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Index: "7", Value: CounterValue{Value: 200, Width: 64}}}, nil),
			client.EXPECT().Close().Return(nil),
		)

		require.NoError(t, collector.pollTarget(context.Background()))
		var found DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == "ifHCInOctets::index:7" {
				found = pt
			}
		}
		require.InDelta(t, (10_000_000_000.0/8.0)*1.25, found.MaxCounterRatePerSecond, 1e-6)
	})

	t.Run("unreachable target skips speed probe", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Name: "ifHCInOctets::ifindex:7", DataType: TypeCounter, Scale: 1},
		}

		client.EXPECT().Get([]string{".1.3.6.1.2.1.31.1.1.1.6.7"}).Return(nil, ErrSNMPConnect)
		client.EXPECT().Close().Return(nil)

		collector := newTestCollector(client, oids)
		collector.probeInterfaceSpeed = true

		err := collector.pollTarget(context.Background())
		require.Error(t, err)
	})

	t.Run("probe failure does not fail pollTarget and backs off for 15m TTL", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.2.2.1.10.4", Name: "ifInOctets::ifindex:4", DataType: TypeCounter, Scale: 1},
		}

		// Poll 1: counter GET succeeds, probe GET fails -> pollTarget still succeeds (TargetAvailable=1), TTL stamped.
		gomock.InOrder(
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.2.2.1.10.4"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.2.2.1.10.4": CounterValue{Value: 100, Width: 32}}, nil),
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.15.4"}).
				Return(nil, ErrSNMPGet),
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.2.2.1.5.4"}).
				Return(nil, ErrSNMPGet),
			client.EXPECT().Close().Return(nil),
		)

		collector := newTestCollector(client, oids)
		collector.probeInterfaceSpeed = true
		require.NoError(t, collector.pollTarget(context.Background()))

		var avail DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == TargetAvailableMetric {
				avail = pt
			}
		}
		require.InDelta(t, 1.0, avail.Value, 0)

		// Poll 2 within 15m TTL: no probe calls issued!
		gomock.InOrder(
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.2.2.1.10.4"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.2.2.1.10.4": CounterValue{Value: 200, Width: 32}}, nil),
			client.EXPECT().Close().Return(nil),
		)
		require.NoError(t, collector.pollTarget(context.Background()))
		_ = drainDataPoints(collector)

		// Advance lastSpeedProbeAt past 15m TTL on Version1 -> skips ifHighSpeed, probes ifSpeed only.
		collector.mu.Lock()
		collector.lastSpeedProbeAt = time.Now().Add(-16 * time.Minute)
		collector.mu.Unlock()
		collector.target.Version = Version1

		gomock.InOrder(
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.2.2.1.10.4"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.2.2.1.10.4": CounterValue{Value: 300, Width: 32}}, nil),
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.2.2.1.5.4"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.2.2.1.5.4": uint64(100_000_000)}, nil),
			client.EXPECT().Close().Return(nil),
		)
		require.NoError(t, collector.pollTarget(context.Background()))
		require.Equal(t, uint64(100_000_000), collector.lookupInterfaceSpeed(4))
	})

	t.Run("non-IF-MIB target skips speed probe", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.4.3.0", Name: "ipInReceives", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.1.5.0", Name: "sysName", DataType: TypeString, Scale: 1},
		}

		client.EXPECT().
			Get([]string{".1.3.6.1.2.1.4.3.0", ".1.3.6.1.2.1.1.5.0"}).
			Return(map[string]interface{}{
				".1.3.6.1.2.1.4.3.0": CounterValue{Value: 123, Width: 32},
				".1.3.6.1.2.1.1.5.0": "edge-sw-1",
			}, nil)
		client.EXPECT().Close().Return(nil)

		collector := newTestCollector(client, oids)
		collector.probeInterfaceSpeed = true

		require.NoError(t, collector.pollTarget(context.Background()))
	})

	t.Run("zero/empty probe backs off for 15m TTL and GET probe populates poll 2", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.5", Name: "ifHCInOctets::ifindex:5", DataType: TypeCounter, Scale: 1},
		}

		// Poll 1: probe gets 0 / empty -> backs off for 15m TTL.
		gomock.InOrder(
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.6.5"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.31.1.1.1.6.5": CounterValue{Value: 100, Width: 64}}, nil),
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.15.5"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.31.1.1.1.15.5": uint64(0)}, nil),
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.2.2.1.5.5"}).
				Return(map[string]interface{}{}, nil),
			client.EXPECT().Close().Return(nil),
		)

		collector := newTestCollector(client, oids)
		collector.probeInterfaceSpeed = true
		require.NoError(t, collector.pollTarget(context.Background()))
		_ = drainDataPoints(collector)

		// Poll 2 within 15m TTL: no probe calls.
		gomock.InOrder(
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.6.5"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.31.1.1.1.6.5": CounterValue{Value: 200, Width: 64}}, nil),
			client.EXPECT().Close().Return(nil),
		)
		require.NoError(t, collector.pollTarget(context.Background()))
		_ = drainDataPoints(collector)

		// Expire TTL: GET probe resolves ifHighSpeed -> skips ifSpeed GET -> next poll emits rate.
		collector.mu.Lock()
		collector.lastSpeedProbeAt = time.Now().Add(-16 * time.Minute)
		collector.mu.Unlock()

		gomock.InOrder(
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.6.5"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.31.1.1.1.6.5": CounterValue{Value: 300, Width: 64}}, nil),
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.15.5"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.31.1.1.1.15.5": uint64(10_000)}, nil),
			client.EXPECT().Close().Return(nil),
		)
		require.NoError(t, collector.pollTarget(context.Background()))
		_ = drainDataPoints(collector)

		gomock.InOrder(
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.6.5"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.31.1.1.1.6.5": CounterValue{Value: 400, Width: 64}}, nil),
			client.EXPECT().Close().Return(nil),
		)
		require.NoError(t, collector.pollTarget(context.Background()))
		var found DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == "ifHCInOctets::ifindex:5" {
				found = pt
			}
		}
		require.InDelta(t, (10_000_000_000.0/8.0)*1.25, found.MaxCounterRatePerSecond, 1e-6)
	})
}

func TestCollectorPollGetOIDs_PartialResultsAndFallback(t *testing.T) {
	t.Run("mock client returning partial results and error still emits surviving points", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.1", Name: "ifHCInOctets::ifindex:1", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.2", Name: "ifHCInOctets::ifindex:2", DataType: TypeCounter, Scale: 1},
		}

		client.EXPECT().
			Get([]string{".1.3.6.1.2.1.31.1.1.1.6.1", ".1.3.6.1.2.1.31.1.1.1.6.2"}).
			Return(map[string]interface{}{
				".1.3.6.1.2.1.31.1.1.1.6.1": CounterValue{Value: 555, Width: 64},
			}, errors.New("oid 2 failed"))
		client.EXPECT().Close().Return(nil)

		collector := newTestCollector(client, oids)
		err := collector.pollTarget(context.Background())
		require.ErrorIs(t, err, ErrSNMPGet)

		points := drainDataPoints(collector)
		byName := make(map[string]DataPoint, len(points))
		for _, pt := range points {
			byName[pt.OIDName] = pt
		}
		require.Contains(t, byName, "ifHCInOctets::ifindex:1")
		require.Equal(t, uint64(555), byName["ifHCInOctets::ifindex:1"].Value)
		require.InDelta(t, 0.0, byName[TargetAvailableMetric].Value, 0)
	})

	t.Run("non-SNMPClientImpl binary splits when batch Get returns nil and error", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.1", Name: "ifHCInOctets::ifindex:1", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.2", Name: "ifHCInOctets::ifindex:2", DataType: TypeCounter, Scale: 1},
		}

		gomock.InOrder(
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.6.1", ".1.3.6.1.2.1.31.1.1.1.6.2"}).
				Return(nil, errors.New("batch timeout")),
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.6.1"}).
				Return(map[string]interface{}{".1.3.6.1.2.1.31.1.1.1.6.1": CounterValue{Value: 777, Width: 64}}, nil),
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.6.2"}).
				Return(nil, errors.New("oid 2 timeout")),
			client.EXPECT().Close().Return(nil),
		)

		collector := newTestCollector(client, oids)
		err := collector.pollTarget(context.Background())
		require.ErrorIs(t, err, ErrSNMPGet)

		points := drainDataPoints(collector)
		byName := make(map[string]DataPoint, len(points))
		for _, pt := range points {
			byName[pt.OIDName] = pt
		}
		require.Contains(t, byName, "ifHCInOctets::ifindex:1")
		require.Equal(t, uint64(777), byName["ifHCInOctets::ifindex:1"].Value)
		require.InDelta(t, 0.0, byName[TargetAvailableMetric].Value, 0)
	})

	t.Run("non-SNMPClientImpl aborts split after 2 consecutive leaf failures with zero results", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.1", Name: "c1", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.2", Name: "c2", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.3", Name: "c3", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.4", Name: "c4", DataType: TypeCounter, Scale: 1},
		}

		// Right half [c3, c4] must NOT be probed once [c1] and [c2] fail with 0 results.
		gomock.InOrder(
			client.EXPECT().
				Get([]string{oids[0].OID, oids[1].OID, oids[2].OID, oids[3].OID}).
				Return(nil, errors.New("dead host")),
			client.EXPECT().
				Get([]string{oids[0].OID, oids[1].OID}).
				Return(nil, errors.New("dead host")),
			client.EXPECT().
				Get([]string{oids[0].OID}).
				Return(nil, errors.New("dead host")),
			client.EXPECT().
				Get([]string{oids[1].OID}).
				Return(nil, errors.New("dead host")),
			client.EXPECT().Close().Return(nil),
		)

		collector := newTestCollector(client, oids)
		err := collector.pollTarget(context.Background())
		require.ErrorIs(t, err, ErrSNMPGet)
	})

	t.Run("SNMPClientImpl is not double-split by pollGetOIDs", func(t *testing.T) {
		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			return nil, true // dead host
		})

		target := &Target{
			Name:      "dead-target",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(40 * time.Millisecond),
			Retries:   1,
			OIDs: []OIDConfig{
				{OID: ".1.3.6.1.2.1.31.1.1.1.6.1", Name: "c1", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.31.1.1.1.6.2", Name: "c2", DataType: TypeCounter, Scale: 1},
			},
		}

		c, err := newCollector(target, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)

		err = collector.pollTarget(context.Background())
		require.ErrorIs(t, err, ErrSNMPGet)

		// SNMPClientImpl.Get sends: [c1, c2] twice (Retries=1), then [c1] once and [c2] once
		// (fallback Retries=0) = 4 UDP packets total. Double-splitting in pollGetOIDs would send more.
		require.Len(t, responder.getRequests(), 4)
	})

	t.Run("non-SNMPClientImpl respects ctx cancellation during split fallback", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.1", Name: "c1", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.2", Name: "c2", DataType: TypeCounter, Scale: 1},
		}

		ctx, cancel := context.WithCancel(context.Background())

		gomock.InOrder(
			client.EXPECT().
				Get([]string{oids[0].OID, oids[1].OID}).
				DoAndReturn(func(_ []string) (map[string]interface{}, error) {
					cancel()
					return nil, errors.New("batch failed")
				}),
			client.EXPECT().Close().Return(nil),
		)

		collector := newTestCollector(client, oids)
		err := collector.pollTarget(ctx)
		require.ErrorIs(t, err, ErrSNMPGet)
		require.ErrorIs(t, err, context.Canceled)
	})
}
