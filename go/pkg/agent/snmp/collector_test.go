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
	"fmt"
	"sync/atomic"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.uber.org/mock/gomock"
)

const (
	testIfHCInOctetsIfIndex7 = "ifHCInOctets::ifindex:7"
	testIfHCInOctetsIndex7   = "ifHCInOctets::index:7"
)

var errTestOIDFailed = errors.New("oid 2 failed")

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
			collector.target.Version = Version1
			collector.lastSpeedProbeAt = time.Now()
			collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
			collector.discontinuityProbeAfter = time.Now().Add(time.Hour)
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
	collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
	collector.discontinuityProbeAfter = time.Now().Add(time.Hour)
	require.NoError(t, collector.pollTarget(context.Background()))

	var found DataPoint
	for _, pt := range drainDataPoints(collector) {
		if pt.OIDName == testIfHCInOctetsIfIndex7 {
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
		if pt.OIDName == testIfHCInOctetsIfIndex7 {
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
		collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
		collector.discontinuityProbeAfter = time.Now().Add(time.Hour)
		require.NoError(t, collector.pollTarget(context.Background()))

		var found DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == testIfHCInOctetsIndex7 {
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
		collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
		collector.discontinuityProbeAfter = time.Now().Add(time.Hour)
		require.NoError(t, collector.pollTarget(context.Background()))

		var found DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == testIfHCInOctetsIndex7 {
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
		collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
		collector.discontinuityProbeAfter = time.Now().Add(time.Hour)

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
			if pt.OIDName == testIfHCInOctetsIndex7 {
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

		// Poll 1: HC probe returns empty (NoSuchInstance) -> falls back to 32-bit, then probe GET fails -> TargetAvailable=1, TTL stamped.
		gomock.InOrder(
			client.EXPECT().
				Get([]string{".1.3.6.1.2.1.31.1.1.1.6.4"}).
				Return(map[string]interface{}{}, nil),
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
		collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
		collector.discontinuityProbeAfter = time.Now().Add(time.Hour)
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
		collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
		collector.discontinuityProbeAfter = time.Now().Add(time.Hour)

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
		collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
		collector.discontinuityProbeAfter = time.Now().Add(time.Hour)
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

func TestCollectorPollGetOIDs_PartialResults(t *testing.T) {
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
			}, errTestOIDFailed)
		client.EXPECT().Close().Return(nil)

		collector := newTestCollector(client, oids)
		collector.lastSpeedProbeAt = time.Now()
		collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
		collector.discontinuityProbeAfter = time.Now().Add(time.Hour)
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

	t.Run("dead SNMPClientImpl target is split once per leaf", func(t *testing.T) {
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
		// (fallback Retries=0) = 4 UDP packets total.
		require.Len(t, responder.getRequests(), 4)
	})
}

func TestCollector_LoopbackUDP_RateCeilingOrderingAndBoundaries(t *testing.T) {
	walkRows := map[string][]gosnmp.SnmpPDU{
		".1.3.6.1.2.1.31.1.1.1.15": {
			{Name: ".1.3.6.1.2.1.31.1.1.1.15.7", Type: gosnmp.Gauge32, Value: uint(10_000)}, // 10 Gbps in Mbps
		},
		".1.3.6.1.2.1.2.2.1.10": {
			{Name: ".1.3.6.1.2.1.2.2.1.10.3", Type: gosnmp.Counter32, Value: uint(4200)},
		},
	}
	getValues := map[string]gosnmp.SnmpPDU{
		".1.3.6.1.2.1.31.1.1.1.6.7":   {Name: ".1.3.6.1.2.1.31.1.1.1.6.7", Type: gosnmp.Counter64, Value: uint64(900_000)},
		".1.3.6.1.2.1.2.2.1.5.7":      {Name: ".1.3.6.1.2.1.2.2.1.5.7", Type: gosnmp.Gauge32, Value: uint(100_000_000)}, // overridden by ifHighSpeed
		".1.3.6.1.2.1.2.2.1.5.3":      {Name: ".1.3.6.1.2.1.2.2.1.5.3", Type: gosnmp.Gauge32, Value: uint(1_000_000_000)},
		".1.3.6.1.2.1.2.2.1.11.3":     {Name: ".1.3.6.1.2.1.2.2.1.11.3", Type: gosnmp.Counter32, Value: uint(100)},
		".1.3.6.1.2.1.2.2.1.13.3":     {Name: ".1.3.6.1.2.1.2.2.1.13.3", Type: gosnmp.Counter32, Value: uint(2)},
		".1.3.6.1.2.1.2.2.1.14.3":     {Name: ".1.3.6.1.2.1.2.2.1.14.3", Type: gosnmp.Counter32, Value: uint(1)},
		".1.3.6.1.2.1.2.2.1.5.9":      {Name: ".1.3.6.1.2.1.2.2.1.5.9", Type: gosnmp.Gauge32, Value: uint(0xFFFFFFFF)}, // sentinel alone -> ignored
		".1.3.6.1.2.1.2.2.1.10.9":     {Name: ".1.3.6.1.2.1.2.2.1.10.9", Type: gosnmp.Counter32, Value: uint(77)},
		".1.3.6.1.4.1.99999.1.15.7":   {Name: ".1.3.6.1.4.1.99999.1.15.7", Type: gosnmp.Gauge32, Value: uint(999_999)}, // spoofed name must not overwrite ifHighSpeed
		".1.3.6.1.2.1.2.2.1.50.7":     {Name: ".1.3.6.1.2.1.2.2.1.50.7", Type: gosnmp.Gauge32, Value: uint(50_000_000)},
		".1.3.6.1.2.1.31.1.1.1.150.7": {Name: ".1.3.6.1.2.1.31.1.1.1.150.7", Type: gosnmp.Gauge32, Value: uint(50_000)},
		".1.3.6.1.2.1.2.2.1.1.7":      {Name: ".1.3.6.1.2.1.2.2.1.1.7", Type: gosnmp.Counter32, Value: uint(7)},
		".1.3.6.1.2.1.4.3.0":          {Name: ".1.3.6.1.2.1.4.3.0", Type: gosnmp.Counter32, Value: uint(500)},
		".1.3.6.1.2.1.1.5.0":          {Name: ".1.3.6.1.2.1.1.5.0", Type: gosnmp.OctetString, Value: []byte("lab-edge-01")},
	}

	responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
		if pkt.PDUType == gosnmp.GetBulkRequest || pkt.PDUType == gosnmp.GetNextRequest {
			root := pkt.Variables[0].Name
			rows := append([]gosnmp.SnmpPDU{}, walkRows[root]...)
			rows = append(rows, gosnmp.SnmpPDU{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView})
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, rows), false
		}

		vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
		for i, v := range pkt.Variables {
			if pdu, ok := getValues[v.Name]; ok {
				vars[i] = pdu
			} else {
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
			}
		}
		return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
	})

	// Deliberately place counters before speeds and include spoofed/sibling OIDs.
	target := &Target{
		Name:      "lab-edge-01",
		Host:      "127.0.0.1",
		Port:      responder.port,
		Community: "public",
		Version:   Version2c,
		Timeout:   Duration(200 * time.Millisecond),
		Retries:   1,
		OIDs: []OIDConfig{
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Name: "ifHCInOctets::ifindex:7", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.2.2.1.10", Name: "ifInOctets", DataType: TypeCounter, Scale: 1, Mode: ModeWalk},
			{OID: ".1.3.6.1.2.1.2.2.1.11.3", Name: "ifInUcastPkts::ifindex:3", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.2.2.1.13.3", Name: "ifInDiscards::ifindex:3", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.2.2.1.14.3", Name: "ifInErrors::ifindex:3", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.2.2.1.10.9", Name: "ifInOctets::ifindex:9", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.2.2.1.5.9", Name: "ifSpeed::ifindex:9", DataType: TypeGauge, Scale: 1},
			{OID: ".1.3.6.1.2.1.2.2.1.5.7", Name: "ifSpeed::ifindex:7", DataType: TypeGauge, Scale: 1},
			{OID: ".1.3.6.1.2.1.2.2.1.5.3", Name: "ifSpeed::ifindex:3", DataType: TypeGauge, Scale: 1},
			{OID: ".1.3.6.1.4.1.99999.1.15.7", Name: "ifHighSpeed::ifindex:7", DataType: TypeGauge, Scale: 1},
			{OID: ".1.3.6.1.2.1.2.2.1.50.7", Name: "siblingSpeedLow::ifindex:7", DataType: TypeGauge, Scale: 1},
			{OID: ".1.3.6.1.2.1.31.1.1.1.150.7", Name: "siblingSpeedHigh::ifindex:7", DataType: TypeGauge, Scale: 1},
			{OID: ".1.3.6.1.2.1.2.2.1.1.7", Name: "ifIndex::ifindex:7", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.4.3.0", Name: "ipInReceives", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.1.5.0", Name: "sysName", DataType: TypeString, Scale: 1},
			{OID: ".1.3.6.1.2.1.31.1.1.1.15", Name: "ifHighSpeed", DataType: TypeGauge, Scale: 1_000_000, Mode: ModeWalk},
		},
	}

	c, err := newCollector(target, logger.NewTestLogger(), nil)
	require.NoError(t, err)
	collector := c.(*SNMPCollector)
	collector.lastSpeedProbeAt = time.Now() // isolate explicit poll ordering without post-counter probe for sentinel idx 9

	require.NoError(t, collector.pollTarget(context.Background()))

	got := make(map[string]DataPoint)
	for _, pt := range drainDataPoints(collector) {
		got[pt.OIDName] = pt
	}

	// Verify walk ifHighSpeed (raw 10_000 Mbps despite Scale=1_000_000) ran before GET counters and was not spoofed.
	require.InDelta(t, 1_562_500_000.0, got["ifHCInOctets::ifindex:7"].MaxCounterRatePerSecond, 1e-6)
	// Verify GET ifSpeed (1 Gbps) ran before WALK ifInOctets and populated GET packet/error/discard counters.
	require.InDelta(t, 156_250_000.0, got["ifInOctets::index:3"].MaxCounterRatePerSecond, 1e-6)
	require.InDelta(t, 2_441_406.25, got["ifInUcastPkts::ifindex:3"].MaxCounterRatePerSecond, 1e-6)
	require.InDelta(t, 2_441_406.25, got["ifInDiscards::ifindex:3"].MaxCounterRatePerSecond, 1e-6)
	require.InDelta(t, 2_441_406.25, got["ifInErrors::ifindex:3"].MaxCounterRatePerSecond, 1e-6)
	// Verify sentinel ifSpeed=0xFFFFFFFF, non-counter/sibling/non-IF-MIB/string/availability emit 0.
	require.Zero(t, got["ifInOctets::ifindex:9"].MaxCounterRatePerSecond)
	require.Zero(t, got["ifIndex::ifindex:7"].MaxCounterRatePerSecond)
	require.Zero(t, got["ipInReceives"].MaxCounterRatePerSecond)
	require.Zero(t, got["sysName"].MaxCounterRatePerSecond)
	require.InDelta(t, 1.0, got[TargetAvailableMetric].Value, 0)
	require.Zero(t, got[TargetAvailableMetric].MaxCounterRatePerSecond)
}

func TestCollector_LoopbackUDP_BestEffortSpeedProbeAndTTL(t *testing.T) {
	t.Run("v2c GET counter triggers best-effort ifHighSpeed probe and populates poll 2", func(t *testing.T) {
		var highSpeedProbeCount atomic.Int32
		var lowSpeedProbeCount atomic.Int32

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				switch v.Name {
				case ".1.3.6.1.2.1.31.1.1.1.6.7":
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: uint64(500)}
				case ".1.3.6.1.2.1.31.1.1.1.15.7":
					highSpeedProbeCount.Add(1)
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Gauge32, Value: uint(10_000)}
				case ".1.3.6.1.2.1.2.2.1.5.7":
					lowSpeedProbeCount.Add(1)
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Gauge32, Value: uint(1_000_000_000)}
				default:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
				}
			}
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
		})

		c, err := newCollector(&Target{
			Name:      "probe-v2c",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(200 * time.Millisecond),
			Retries:   1,
			OIDs: []OIDConfig{
				{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Name: "ifHCInOctets::ifindex:7", DataType: TypeCounter, Scale: 1},
			},
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)

		// Poll 1: counter succeeds, post-counter UDP probe fetches ifHighSpeed and skips ifSpeed.
		require.NoError(t, collector.pollTarget(context.Background()))
		_ = drainDataPoints(collector)
		require.Equal(t, int32(1), highSpeedProbeCount.Load())
		require.Equal(t, int32(0), lowSpeedProbeCount.Load())

		// Poll 2: cached speed populates rate ceiling without any additional UDP speed probe.
		require.NoError(t, collector.pollTarget(context.Background()))
		var found DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == testIfHCInOctetsIfIndex7 {
				found = pt
			}
		}
		require.InDelta(t, 1_562_500_000.0, found.MaxCounterRatePerSecond, 1e-6)
		require.Equal(t, int32(1), highSpeedProbeCount.Load())
		require.Equal(t, int32(0), lowSpeedProbeCount.Load())
	})

	t.Run("failed probe keeps availability=1, backs off for 15m TTL, then v1 probes ifSpeed only", func(t *testing.T) {
		var allowSpeed atomic.Bool
		var highSpeedProbeCount atomic.Int32
		var lowSpeedProbeCount atomic.Int32

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				switch v.Name {
				case ".1.3.6.1.2.1.2.2.1.10.4":
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(1234)}
				case ".1.3.6.1.2.1.31.1.1.1.15.4":
					highSpeedProbeCount.Add(1)
					return buildTestResponsePacket(pkt, gosnmp.GenErr, 1, pkt.Variables), false
				case ".1.3.6.1.2.1.2.2.1.5.4":
					lowSpeedProbeCount.Add(1)
					if !allowSpeed.Load() {
						return buildTestResponsePacket(pkt, gosnmp.GenErr, 1, pkt.Variables), false
					}
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Gauge32, Value: uint(100_000_000)}
				default:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
				}
			}
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
		})

		c, err := newCollector(&Target{
			Name:      "probe-ttl-v1",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(200 * time.Millisecond),
			Retries:   1,
			OIDs: []OIDConfig{
				{OID: ".1.3.6.1.2.1.2.2.1.10.4", Name: "ifInOctets::ifindex:4", DataType: TypeCounter, Scale: 1},
			},
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)

		// Poll 1: probes fail with GenErr, but pollTarget still succeeds with TargetAvailableMetric=1.0.
		require.NoError(t, collector.pollTarget(context.Background()))
		var avail DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == TargetAvailableMetric {
				avail = pt
			}
		}
		require.InDelta(t, 1.0, avail.Value, 0)
		require.Equal(t, int32(1), highSpeedProbeCount.Load())
		require.Equal(t, int32(1), lowSpeedProbeCount.Load())

		// Poll 2 within 15m TTL: zero additional speed probe requests.
		require.NoError(t, collector.pollTarget(context.Background()))
		_ = drainDataPoints(collector)
		require.Equal(t, int32(1), highSpeedProbeCount.Load())
		require.Equal(t, int32(1), lowSpeedProbeCount.Load())

		// Expire TTL on SNMPv1 -> skips ifHighSpeed, probes ifSpeed only, then poll 4 emits ceiling.
		allowSpeed.Store(true)
		collector.mu.Lock()
		collector.lastSpeedProbeAt = time.Now().Add(-16 * time.Minute)
		collector.mu.Unlock()
		collector.target.Version = Version1

		require.NoError(t, collector.pollTarget(context.Background()))
		_ = drainDataPoints(collector)
		require.Equal(t, int32(1), highSpeedProbeCount.Load(), "SNMPv1 must not probe ifHighSpeed")
		require.Equal(t, int32(2), lowSpeedProbeCount.Load())

		require.NoError(t, collector.pollTarget(context.Background()))
		var found DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == "ifInOctets::ifindex:4" {
				found = pt
			}
		}
		require.InDelta(t, 15_625_000.0, found.MaxCounterRatePerSecond, 1e-6)
	})
}

func TestCollector_LoopbackUDP_PartialGetFailureIsolation(t *testing.T) {
	t.Run("multi-chunk GenErr preserves 64 surviving points and rate ceiling with TargetAvailableMetric=0", func(t *testing.T) {
		const totalOIDs = gosnmp.MaxOids + 5
		badOID := fmt.Sprintf(".1.3.6.1.2.1.2.2.1.10.%d", gosnmp.MaxOids+3)

		oids := make([]OIDConfig, 0, totalOIDs)
		oids = append(oids,
			OIDConfig{OID: ".1.3.6.1.2.1.31.1.1.1.6.1", Name: "ifHCInOctets::ifindex:1", DataType: TypeCounter, Scale: 1},
			OIDConfig{OID: ".1.3.6.1.2.1.31.1.1.1.15.1", Name: "ifHighSpeed::ifindex:1", DataType: TypeGauge, Scale: 1},
		)
		for i := 3; i <= totalOIDs; i++ {
			oids = append(oids, OIDConfig{
				OID:      fmt.Sprintf(".1.3.6.1.2.1.2.2.1.10.%d", i),
				Name:     fmt.Sprintf("ifInOctets::ifindex:%d", i),
				DataType: TypeCounter,
				Scale:    1,
			})
		}

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			for idx, v := range pkt.Variables {
				if v.Name == badOID {
					return buildTestResponsePacket(pkt, gosnmp.GenErr, uint8(idx+1), pkt.Variables), false
				}
			}

			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				switch v.Name {
				case ".1.3.6.1.2.1.31.1.1.1.15.1":
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Gauge32, Value: uint(10_000)}
				case ".1.3.6.1.2.1.31.1.1.1.6.1":
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: uint64(88_000)}
				default:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(100 + i)}
				}
			}
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
		})

		c, err := newCollector(&Target{
			Name:      "multi-chunk-partial",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(200 * time.Millisecond),
			Retries:   1,
			OIDs:      oids,
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)
		collector.lastSpeedProbeAt = time.Now()

		pollErr := collector.pollTarget(context.Background())
		require.ErrorIs(t, pollErr, ErrSNMPGet)

		points := drainDataPoints(collector)
		byName := make(map[string]DataPoint, len(points))
		for _, pt := range points {
			byName[pt.OIDName] = pt
		}

		require.Len(t, byName, totalOIDs, "64 surviving OIDs + 1 availability metric")
		require.NotContains(t, byName, fmt.Sprintf("ifInOctets::ifindex:%d", gosnmp.MaxOids+3))
		require.InDelta(t, 1_562_500_000.0, byName["ifHCInOctets::ifindex:1"].MaxCounterRatePerSecond, 1e-6)
		require.InDelta(t, 0.0, byName[TargetAvailableMetric].Value, 0)
		require.Contains(t, byName[TargetAvailableMetric].Error, "GenErr")

		// Verify all requests reused the same UDP session without reconnecting.
		reqs := responder.getRequests()
		require.NotEmpty(t, reqs)
		firstSrc := reqs[0].srcAddr
		for _, req := range reqs {
			require.Equal(t, firstSrc, req.srcAddr)
		}
		impl := collector.client.(*SNMPClientImpl)
		impl.mu.RLock()
		reconnects := impl.reconnects
		impl.mu.RUnlock()
		require.Equal(t, 0, reconnects)
	})

	t.Run("single-OID timeout emits surviving points with Retries=0 on hung leaf and TargetAvailableMetric=0", func(t *testing.T) {
		hungOID := ".1.3.6.1.2.1.31.1.1.1.6.2"
		var hungLeafAttempts atomic.Int32

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			for _, v := range pkt.Variables {
				if v.Name == hungOID {
					if len(pkt.Variables) == 1 {
						hungLeafAttempts.Add(1)
					}
					return nil, true
				}
			}

			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: uint64(500 + i)}
			}
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
		})

		c, err := newCollector(&Target{
			Name:      "single-timeout-partial",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(60 * time.Millisecond),
			Retries:   2,
			OIDs: []OIDConfig{
				{OID: ".1.3.6.1.2.1.31.1.1.1.6.1", Name: "c1", DataType: TypeCounter, Scale: 1},
				{OID: hungOID, Name: "c2", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.31.1.1.1.6.3", Name: "c3", DataType: TypeCounter, Scale: 1},
				{OID: ".1.3.6.1.2.1.31.1.1.1.6.4", Name: "c4", DataType: TypeCounter, Scale: 1},
			},
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)
		collector.lastSpeedProbeAt = time.Now()

		pollErr := collector.pollTarget(context.Background())
		require.ErrorIs(t, pollErr, ErrSNMPGet)

		byName := make(map[string]DataPoint)
		for _, pt := range drainDataPoints(collector) {
			byName[pt.OIDName] = pt
		}
		require.Contains(t, byName, "c1")
		require.NotContains(t, byName, "c2")
		require.Contains(t, byName, "c3")
		require.Contains(t, byName, "c4")
		require.InDelta(t, 0.0, byName[TargetAvailableMetric].Value, 0)
		require.Equal(t, int32(1), hungLeafAttempts.Load(), "hung leaf fallback must use Retries=0")
	})
}

func TestCollector_LoopbackUDP_StopInterruptsBestEffortSpeedProbe(t *testing.T) {
	t.Run("Stop during GET ifHighSpeed probe skips ifSpeed probe", func(t *testing.T) {
		var highProbeCount atomic.Int32
		var lowProbeCount atomic.Int32
		var collectorPtr atomic.Pointer[SNMPCollector]

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				switch v.Name {
				case ".1.3.6.1.2.1.2.2.1.10.4":
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(42)}
				case ".1.3.6.1.2.1.31.1.1.1.15.4":
					highProbeCount.Add(1)
					if col := collectorPtr.Load(); col != nil {
						_ = col.Stop()
					}
					return nil, true
				case ".1.3.6.1.2.1.2.2.1.5.4":
					lowProbeCount.Add(1)
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Gauge32, Value: uint(100_000_000)}
				default:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
				}
			}
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
		})

		c, err := newCollector(&Target{
			Name:      "stop-during-get-probe",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(100 * time.Millisecond),
			Retries:   1,
			OIDs: []OIDConfig{
				{OID: ".1.3.6.1.2.1.2.2.1.10.4", Name: "ifInOctets::ifindex:4", DataType: TypeCounter, Scale: 1},
			},
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)
		collectorPtr.Store(collector)

		_ = collector.pollTarget(context.Background())

		require.Equal(t, int32(1), highProbeCount.Load())
		require.Equal(t, int32(0), lowProbeCount.Load(), "Stop during ifHighSpeed probe must skip ifSpeed probe")

		impl := collector.client.(*SNMPClientImpl)
		impl.mu.RLock()
		session := impl.session
		impl.mu.RUnlock()
		require.Nil(t, session)
	})

	t.Run("context cancel during WALK ifHighSpeed probe skips ifSpeed walk", func(t *testing.T) {
		var highProbeCount atomic.Int32
		var lowProbeCount atomic.Int32
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			root := pkt.Variables[0].Name
			switch root {
			case ".1.3.6.1.2.1.2.2.1.10":
				rows := []gosnmp.SnmpPDU{
					{Name: ".1.3.6.1.2.1.2.2.1.10.4", Type: gosnmp.Counter32, Value: uint(42)},
					{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
				}
				return buildTestResponsePacket(pkt, gosnmp.NoError, 0, rows), false
			case ".1.3.6.1.2.1.31.1.1.1.15":
				highProbeCount.Add(1)
				cancel()
				rows := []gosnmp.SnmpPDU{
					{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
				}
				return buildTestResponsePacket(pkt, gosnmp.NoError, 0, rows), false
			case ".1.3.6.1.2.1.2.2.1.5":
				lowProbeCount.Add(1)
				rows := []gosnmp.SnmpPDU{
					{Name: ".1.3.6.1.2.1.2.2.1.5.4", Type: gosnmp.Gauge32, Value: uint(100_000_000)},
					{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
				}
				return buildTestResponsePacket(pkt, gosnmp.NoError, 0, rows), false
			default:
				return buildTestResponsePacket(pkt, gosnmp.NoError, 0, []gosnmp.SnmpPDU{
					{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
				}), false
			}
		})

		c, err := newCollector(&Target{
			Name:      "cancel-during-walk-probe",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(100 * time.Millisecond),
			Retries:   1,
			OIDs: []OIDConfig{
				{OID: ".1.3.6.1.2.1.2.2.1.10", Name: "ifInOctets", DataType: TypeCounter, Scale: 1, Mode: ModeWalk},
			},
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)

		_ = collector.pollTarget(ctx)

		require.Equal(t, int32(1), highProbeCount.Load())
		require.Equal(t, int32(0), lowProbeCount.Load(), "cancelled context during ifHighSpeed walk probe must skip ifSpeed walk")

		impl := collector.client.(*SNMPClientImpl)
		impl.mu.RLock()
		session := impl.session
		impl.mu.RUnlock()
		require.Nil(t, session)
	})
}

func TestPreferredHCOID(t *testing.T) {
	tests := []struct {
		in     string
		want   string
		wantOK bool
	}{
		{in: ".1.3.6.1.2.1.2.2.1.10.4", want: ".1.3.6.1.2.1.31.1.1.1.6.4", wantOK: true},
		{in: "1.3.6.1.2.1.2.2.1.16.9", want: "1.3.6.1.2.1.31.1.1.1.10.9", wantOK: true},
		{in: ".1.3.6.1.2.1.2.2.1.11.7", want: ".1.3.6.1.2.1.31.1.1.1.7.7", wantOK: true},
		{in: ".1.3.6.1.2.1.2.2.1.17.7", want: ".1.3.6.1.2.1.31.1.1.1.11.7", wantOK: true},
		{in: ".1.3.6.1.2.1.31.1.1.1.2.3", want: ".1.3.6.1.2.1.31.1.1.1.8.3", wantOK: true},
		{in: ".1.3.6.1.2.1.31.1.1.1.4.3", want: ".1.3.6.1.2.1.31.1.1.1.12.3", wantOK: true},
		{in: ".1.3.6.1.2.1.31.1.1.1.3.3", want: ".1.3.6.1.2.1.31.1.1.1.9.3", wantOK: true},
		{in: ".1.3.6.1.2.1.31.1.1.1.5.3", want: ".1.3.6.1.2.1.31.1.1.1.13.3", wantOK: true},
		{in: ".1.3.6.1.2.1.2.2.1.10", want: ".1.3.6.1.2.1.31.1.1.1.6", wantOK: true},
		{in: ".1.3.6.1.2.1.31.1.1.1.6.4", want: "", wantOK: false},
		{in: ".1.3.6.1.2.1.4.3.0", want: "", wantOK: false},
	}

	for _, tt := range tests {
		got, ok := preferredHCOID(tt.in)
		require.Equal(t, tt.wantOK, ok, "input %s", tt.in)
		require.Equal(t, tt.want, got, "input %s", tt.in)
	}
}

const (
	testOIDSysUpTime      = ".1.3.6.1.2.1.1.3.0"
	testOIDIfInOctets4    = ".1.3.6.1.2.1.2.2.1.10.4"
	testOIDIfHCInOctets4  = ".1.3.6.1.2.1.31.1.1.1.6.4"
	testOIDIfHCInOctets7  = ".1.3.6.1.2.1.31.1.1.1.6.7"
	testOIDDiscont4       = ".1.3.6.1.2.1.31.1.1.1.19.4"
	testOIDDiscont7       = ".1.3.6.1.2.1.31.1.1.1.19.7"
	testNameIfInOctets4   = "ifInOctets::ifindex:4"
	testNameIfHCInOctets4 = "ifHCInOctets::ifindex:4"
	testNameIfHCInOctets7 = "ifHCInOctets::ifindex:7"
)

func TestCollector_LoopbackUDP_Prefers64BitCountersAndFallsBack(t *testing.T) {
	t.Run("v2c upgrades 32-bit GET OID to 64-bit HC while keeping series name", func(t *testing.T) {
		var hcHits atomic.Int32
		var legacyHits atomic.Int32
		const hugeCounter = uint64(1)<<34 + 98765

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				switch v.Name {
				case testOIDIfHCInOctets4:
					hcHits.Add(1)
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: hugeCounter}
				case testOIDIfInOctets4:
					legacyHits.Add(1)
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(42)}
				default:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
				}
			}
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
		})

		c, err := newCollector(&Target{
			Name:      "hc-upgrade",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(200 * time.Millisecond),
			Retries:   1,
			OIDs: []OIDConfig{
				{OID: testOIDIfInOctets4, Name: testNameIfInOctets4, DataType: TypeCounter, Scale: 1},
			},
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)
		collector.lastSpeedProbeAt = time.Now()
		collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
		collector.discontinuityProbeAfter = time.Now().Add(time.Hour)

		require.NoError(t, collector.pollTarget(context.Background()))
		require.Equal(t, int32(1), hcHits.Load())
		require.Equal(t, int32(0), legacyHits.Load())

		var got DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == testNameIfInOctets4 {
				got = pt
			}
		}
		require.Equal(t, testOIDIfHCInOctets4, got.OID)
		require.Equal(t, 64, got.CounterWidth)
		require.Equal(t, hugeCounter, got.RawValue)
		require.Equal(t, hugeCounter, got.Value)
	})

	for _, missingType := range []struct {
		name    string
		pduType gosnmp.Asn1BER
	}{
		{name: "NoSuchInstance", pduType: gosnmp.NoSuchInstance},
		{name: "NoSuchObject", pduType: gosnmp.NoSuchObject},
	} {
		t.Run("v2c falls back to 32-bit on "+missingType.name+" and caches TTL", func(t *testing.T) {
			var hcHits atomic.Int32
			var legacyHits atomic.Int32

			responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
				vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
				for i, v := range pkt.Variables {
					switch v.Name {
					case testOIDIfHCInOctets4:
						hcHits.Add(1)
						vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: missingType.pduType}
					case testOIDIfInOctets4:
						legacyHits.Add(1)
						vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(777)}
					default:
						vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
					}
				}
				return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
			})

			c, err := newCollector(&Target{
				Name:      "hc-fallback",
				Host:      "127.0.0.1",
				Port:      responder.port,
				Community: "public",
				Version:   Version2c,
				Timeout:   Duration(200 * time.Millisecond),
				Retries:   1,
				OIDs: []OIDConfig{
					{OID: testOIDIfInOctets4, Name: testNameIfInOctets4, DataType: TypeCounter, Scale: 1},
				},
			}, logger.NewTestLogger(), nil)
			require.NoError(t, err)
			collector := c.(*SNMPCollector)
			collector.lastSpeedProbeAt = time.Now()
			collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
			collector.discontinuityProbeAfter = time.Now().Add(time.Hour)

			require.NoError(t, collector.pollTarget(context.Background()))
			var got DataPoint
			for _, pt := range drainDataPoints(collector) {
				if pt.OIDName == testNameIfInOctets4 {
					got = pt
				}
			}
			require.Equal(t, testOIDIfInOctets4, got.OID)
			require.Equal(t, 32, got.CounterWidth)
			require.Equal(t, uint64(777), got.RawValue)
			require.Equal(t, int32(1), hcHits.Load())
			require.Equal(t, int32(1), legacyHits.Load())

			// Poll 2 within TTL skips HC probe and queries 32-bit directly.
			require.NoError(t, collector.pollTarget(context.Background()))
			_ = drainDataPoints(collector)
			require.Equal(t, int32(1), hcHits.Load())
			require.Equal(t, int32(2), legacyHits.Load())
		})
	}

	t.Run("v1 never requests HC OID or ifCounterDiscontinuityTime", func(t *testing.T) {
		var hcHits atomic.Int32
		var discontHits atomic.Int32
		var sysUpTimeHits atomic.Int32

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				switch v.Name {
				case testOIDIfHCInOctets4:
					hcHits.Add(1)
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchObject}
				case testOIDDiscont4:
					discontHits.Add(1)
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchObject}
				case testOIDSysUpTime:
					sysUpTimeHits.Add(1)
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: uint32(5000)}
				case testOIDIfInOctets4:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(123)}
				default:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Null}
				}
			}
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
		})

		c, err := newCollector(&Target{
			Name:      "v1-no-hc",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version1,
			Timeout:   Duration(200 * time.Millisecond),
			Retries:   1,
			OIDs: []OIDConfig{
				{OID: testOIDIfInOctets4, Name: testNameIfInOctets4, DataType: TypeCounter, Scale: 1},
			},
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)
		collector.lastSpeedProbeAt = time.Now()

		require.NoError(t, collector.pollTarget(context.Background()))
		var got DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == testNameIfInOctets4 {
				got = pt
			}
		}
		require.Equal(t, int32(0), hcHits.Load())
		require.Equal(t, int32(0), discontHits.Load())
		require.Equal(t, int32(1), sysUpTimeHits.Load())
		require.Equal(t, 32, got.CounterWidth)
		require.NotNil(t, got.SysUpTime)
		require.Equal(t, uint32(5000), *got.SysUpTime)
		require.Nil(t, got.IfCounterDiscontinuityTime)
		require.Contains(t, got.ResetAnchor, "sysUpTime:")
	})

	t.Run("v2c walk upgrades to HC and falls back to 32-bit when HC table is empty", func(t *testing.T) {
		var hcRows atomic.Bool
		hcRows.Store(true)

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			root := pkt.Variables[0].Name
			switch root {
			case ".1.3.6.1.2.1.31.1.1.1.6":
				if hcRows.Load() {
					return buildTestResponsePacket(pkt, gosnmp.NoError, 0, []gosnmp.SnmpPDU{
						{Name: ".1.3.6.1.2.1.31.1.1.1.6.4", Type: gosnmp.Counter64, Value: uint64(1)<<33 + 11},
						{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
					}), false
				}
				return buildTestResponsePacket(pkt, gosnmp.NoError, 0, []gosnmp.SnmpPDU{
					{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
				}), false
			case ".1.3.6.1.2.1.2.2.1.10":
				return buildTestResponsePacket(pkt, gosnmp.NoError, 0, []gosnmp.SnmpPDU{
					{Name: ".1.3.6.1.2.1.2.2.1.10.4", Type: gosnmp.Counter32, Value: uint(444)},
					{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
				}), false
			default:
				return buildTestResponsePacket(pkt, gosnmp.NoError, 0, []gosnmp.SnmpPDU{
					{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
				}), false
			}
		})

		c, err := newCollector(&Target{
			Name:      "walk-hc",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(200 * time.Millisecond),
			Retries:   1,
			OIDs: []OIDConfig{
				{OID: ".1.3.6.1.2.1.2.2.1.10", Name: "ifInOctets", DataType: TypeCounter, Scale: 1, Mode: ModeWalk},
			},
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)
		collector.lastSpeedProbeAt = time.Now()
		collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
		collector.discontinuityProbeAfter = time.Now().Add(time.Hour)

		require.NoError(t, collector.pollTarget(context.Background()))
		var got DataPoint
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == "ifInOctets::index:4" {
				got = pt
			}
		}
		require.Equal(t, ".1.3.6.1.2.1.31.1.1.1.6.4", got.OID)
		require.Equal(t, 64, got.CounterWidth)

		hcRows.Store(false)
		require.NoError(t, collector.pollTarget(context.Background()))
		for _, pt := range drainDataPoints(collector) {
			if pt.OIDName == "ifInOctets::index:4" {
				got = pt
			}
		}
		require.Equal(t, ".1.3.6.1.2.1.2.2.1.10.4", got.OID)
		require.Equal(t, 32, got.CounterWidth)
		require.Equal(t, uint64(444), got.RawValue)
	})

	t.Run("does not duplicate-request HC OID when both 32-bit and 64-bit are configured", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		defer ctrl.Finish()

		client := NewMockSNMPClient(ctrl)
		oids := []OIDConfig{
			{OID: ".1.3.6.1.2.1.2.2.1.10.4", Name: "ifInOctets::ifindex:4", DataType: TypeCounter, Scale: 1},
			{OID: ".1.3.6.1.2.1.31.1.1.1.6.4", Name: "ifHCInOctets::ifindex:4", DataType: TypeCounter, Scale: 1},
		}
		client.EXPECT().
			Get([]string{".1.3.6.1.2.1.2.2.1.10.4", ".1.3.6.1.2.1.31.1.1.1.6.4"}).
			Return(map[string]interface{}{
				".1.3.6.1.2.1.2.2.1.10.4":   CounterValue{Value: 100, Width: 32},
				".1.3.6.1.2.1.31.1.1.1.6.4": CounterValue{Value: 200, Width: 64},
			}, nil)
		client.EXPECT().Close().Return(nil)

		collector := newTestCollector(client, oids)
		collector.lastSpeedProbeAt = time.Now()
		collector.sysUpTimeProbeAfter = time.Now().Add(time.Hour)
		collector.discontinuityProbeAfter = time.Now().Add(time.Hour)

		require.NoError(t, collector.pollTarget(context.Background()))
	})
}

func TestCollector_LoopbackUDP_ResetAnchorsAndDiscontinuity(t *testing.T) {
	t.Run("attaches stable anchor across uptime advance, changes on reboot or per-interface discontinuity", func(t *testing.T) {
		var sysUp atomic.Uint32
		var disc4 atomic.Uint32
		var disc7 atomic.Uint32
		sysUp.Store(10_000)
		disc4.Store(0)
		disc7.Store(0)

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				switch v.Name {
				case testOIDSysUpTime:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: sysUp.Load()}
				case testOIDDiscont4:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: disc4.Load()}
				case testOIDDiscont7:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: disc7.Load()}
				case testOIDIfHCInOctets4, testOIDIfHCInOctets7:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: uint64(5000)}
				default:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
				}
			}
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
		})

		c, err := newCollector(&Target{
			Name:      "anchor-v2c",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(200 * time.Millisecond),
			Retries:   1,
			OIDs: []OIDConfig{
				{OID: testOIDIfHCInOctets4, Name: testNameIfHCInOctets4, DataType: TypeCounter, Scale: 1},
				{OID: testOIDIfHCInOctets7, Name: testNameIfHCInOctets7, DataType: TypeCounter, Scale: 1},
			},
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)
		collector.lastSpeedProbeAt = time.Now()

		pollByName := func() map[string]DataPoint {
			require.NoError(t, collector.pollTarget(context.Background()))
			out := make(map[string]DataPoint)
			for _, pt := range drainDataPoints(collector) {
				out[pt.OIDName] = pt
			}
			return out
		}

		// Poll 1: baseline anchor populated.
		p1 := pollByName()
		anchor4P1 := p1[testNameIfHCInOctets4].ResetAnchor
		anchor7P1 := p1[testNameIfHCInOctets7].ResetAnchor
		require.NotEmpty(t, anchor4P1)
		require.Contains(t, anchor4P1, "sysUpTime:")
		require.Contains(t, anchor4P1, "ifCounterDiscontinuityTime:0")
		require.Equal(t, uint32(10_000), *p1[testNameIfHCInOctets4].SysUpTime)
		require.Equal(t, uint32(0), *p1[testNameIfHCInOctets4].IfCounterDiscontinuityTime)

		// Poll 2: sysUpTime advances normally -> anchor stays identical.
		sysUp.Store(11_000)
		p2 := pollByName()
		require.Equal(t, anchor4P1, p2[testNameIfHCInOctets4].ResetAnchor)
		require.Equal(t, anchor7P1, p2[testNameIfHCInOctets7].ResetAnchor)
		require.Equal(t, uint32(11_000), *p2[testNameIfHCInOctets4].SysUpTime)

		// Poll 3: ifCounterDiscontinuityTime advances on ifIndex 4 only -> only ifIndex 4 anchor changes.
		sysUp.Store(12_000)
		disc4.Store(11_500)
		p3 := pollByName()
		require.NotEqual(t, anchor4P1, p3[testNameIfHCInOctets4].ResetAnchor)
		require.Equal(t, uint32(11_500), *p3[testNameIfHCInOctets4].IfCounterDiscontinuityTime)
		require.Equal(t, anchor7P1, p3[testNameIfHCInOctets7].ResetAnchor)

		// Poll 4: device reboot (sysUpTime decreases) -> both interfaces change anchor.
		sysUp.Store(500)
		disc4.Store(0)
		p4 := pollByName()
		require.NotEqual(t, p3[testNameIfHCInOctets4].ResetAnchor, p4[testNameIfHCInOctets4].ResetAnchor)
		require.NotEqual(t, anchor7P1, p4[testNameIfHCInOctets7].ResetAnchor)
		require.Equal(t, uint32(500), *p4[testNameIfHCInOctets4].SysUpTime)
	})

	t.Run("absent sysUpTime and ifCounterDiscontinuityTime succeed and omit anchor fields", func(t *testing.T) {
		var sysUpHits atomic.Int32
		var discontHits atomic.Int32

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				switch v.Name {
				case testOIDSysUpTime:
					sysUpHits.Add(1)
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchObject}
				case testOIDDiscont4:
					discontHits.Add(1)
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
				case testOIDIfHCInOctets4:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: uint64(900)}
				default:
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
				}
			}
			return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
		})

		c, err := newCollector(&Target{
			Name:      "anchor-absent",
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(200 * time.Millisecond),
			Retries:   1,
			OIDs: []OIDConfig{
				{OID: testOIDIfHCInOctets4, Name: testNameIfHCInOctets4, DataType: TypeCounter, Scale: 1},
			},
		}, logger.NewTestLogger(), nil)
		require.NoError(t, err)
		collector := c.(*SNMPCollector)
		collector.lastSpeedProbeAt = time.Now()

		require.NoError(t, collector.pollTarget(context.Background()))
		byName := make(map[string]DataPoint)
		for _, pt := range drainDataPoints(collector) {
			byName[pt.OIDName] = pt
		}
		require.InDelta(t, 1.0, byName[TargetAvailableMetric].Value, 0)
		require.Empty(t, byName[testNameIfHCInOctets4].ResetAnchor)
		require.Nil(t, byName[testNameIfHCInOctets4].SysUpTime)
		require.Nil(t, byName[testNameIfHCInOctets4].IfCounterDiscontinuityTime)
		require.Equal(t, int32(1), sysUpHits.Load())
		require.Equal(t, int32(1), discontHits.Load())

		// Poll 2 within TTL skips re-probing absent anchor OIDs.
		require.NoError(t, collector.pollTarget(context.Background()))
		_ = drainDataPoints(collector)
		require.Equal(t, int32(1), sysUpHits.Load())
		require.Equal(t, int32(1), discontHits.Load())
	})
}

func TestCollectorProcessValue_DeltaResetOnAnchorChange(t *testing.T) {
	baseOID := OIDConfig{
		OID:      testOIDIfInOctets4,
		Name:     testNameIfInOctets4,
		DataType: TypeGauge,
		Delta:    true,
	}
	newCol := func() *SNMPCollector {
		return &SNMPCollector{
			target:              &Target{OIDs: []OIDConfig{baseOID}},
			dataChan:            make(chan DataPoint, 4),
			done:                make(chan struct{}),
			status:              TargetStatus{OIDStatus: make(map[string]OIDStatus)},
			discontinuityTimes:  make(map[int]uint32),
			discontinuityResets: make(map[int]bool),
			logger:              logger.NewTestLogger(),
		}
	}

	t.Run("sysUpTime decrease drops interval and re-baselines instead of emitting spike", func(t *testing.T) {
		c := newCol()
		c.recordSysUpTime(uint32(10_000), time.Now().Add(-10*time.Second))
		c.status.OIDStatus[baseOID.Name] = OIDStatus{
			LastValue:   uint64(1000),
			LastUpdate:  time.Now().Add(-10 * time.Second),
			ResetAnchor: fmt.Sprintf("sysUpTime:%d", c.sysUpTimeAnchor),
		}

		c.beginPollResetState()
		rebootObservedAt := time.Now()
		c.recordSysUpTime(uint32(200), rebootObservedAt)
		require.NoError(t, c.processValue(context.Background(), &baseOID, baseOID.OID, baseOID.Name, "", uint64(2000), nil))
		require.Empty(t, drainDataPoints(c))
		require.InDelta(t, float64(2000), c.status.OIDStatus[baseOID.Name].LastValue, 0)
		require.Equal(t, fmt.Sprintf("sysUpTime:%d", rebootObservedAt.Unix()-2), c.status.OIDStatus[baseOID.Name].ResetAnchor)
	})

	t.Run("ifCounterDiscontinuityTime advance drops interval and re-baselines", func(t *testing.T) {
		c := newCol()
		c.recordDiscontinuityTime(4, uint32(0))
		c.status.OIDStatus[baseOID.Name] = OIDStatus{
			LastValue:   uint64(1000),
			LastUpdate:  time.Now().Add(-10 * time.Second),
			ResetAnchor: "ifCounterDiscontinuityTime:0",
		}

		c.beginPollResetState()
		c.recordDiscontinuityTime(4, uint32(9500))
		require.NoError(t, c.processValue(context.Background(), &baseOID, baseOID.OID, baseOID.Name, "", uint64(2000), nil))
		require.Empty(t, drainDataPoints(c))
		require.InDelta(t, float64(2000), c.status.OIDStatus[baseOID.Name].LastValue, 0)
		require.Equal(t, "ifCounterDiscontinuityTime:9500", c.status.OIDStatus[baseOID.Name].ResetAnchor)
	})
}
