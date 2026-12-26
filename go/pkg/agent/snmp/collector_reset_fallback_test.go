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
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"go.uber.org/mock/gomock"
)

var errTestTransportTimeout = errors.New("request timeout")

func pointsByName(points []DataPoint) map[string]DataPoint {
	byName := make(map[string]DataPoint, len(points))
	for _, pt := range points {
		byName[pt.OIDName] = pt
	}
	return byName
}

// A missed best-effort sysUpTime probe must not re-emit the previous poll's
// sysUpTime ticks or reset anchor, and a transient miss on a target that has
// already answered sysUpTime must not suppress the next poll's probe.
func TestCollector_MissedSysUpTimeProbeEmitsNoStaleAnchor(t *testing.T) {
	ctrl := gomock.NewController(t)
	client := NewMockSNMPClient(ctrl)
	client.EXPECT().Close().Return(nil).AnyTimes()

	const (
		counterOID  = ".1.3.6.1.2.1.31.1.1.1.6.4"
		sysUpOID    = "." + oidSysUpTime
		discontOID  = "." + oidColIfCounterDiscontinuity + ".4"
		counterName = "ifHCInOctets::ifindex:4"
	)
	oids := []OIDConfig{{OID: counterOID, Name: counterName, DataType: TypeCounter, Scale: 1}}

	counterGet := func(v uint64) *gomock.Call {
		return client.EXPECT().Get([]string{counterOID}).
			Return(map[string]interface{}{counterOID: CounterValue{Value: v, Width: 64}}, nil)
	}
	discontGet := func() *gomock.Call {
		return client.EXPECT().Get([]string{discontOID}).
			Return(map[string]interface{}{discontOID: uint32(0)}, nil)
	}

	gomock.InOrder(
		counterGet(1000),
		client.EXPECT().Get([]string{sysUpOID}).Return(map[string]interface{}{sysUpOID: uint32(10_000)}, nil),
		discontGet(),
		counterGet(2000),
		client.EXPECT().Get([]string{sysUpOID}).Return(nil, errTestTransportTimeout),
		discontGet(),
		counterGet(3000),
		client.EXPECT().Get([]string{sysUpOID}).Return(map[string]interface{}{sysUpOID: uint32(10_500)}, nil),
		discontGet(),
	)

	collector := newTestCollector(client, oids)
	collector.lastSpeedProbeAt = time.Now()

	require.NoError(t, collector.pollTarget(context.Background()))
	first := pointsByName(drainDataPoints(collector))[counterName]
	require.NotNil(t, first.SysUpTime)
	require.Equal(t, uint32(10_000), *first.SysUpTime)
	require.Contains(t, first.ResetAnchor, "sysUpTime:")

	require.NoError(t, collector.pollTarget(context.Background()))
	second := pointsByName(drainDataPoints(collector))[counterName]
	require.Nil(t, second.SysUpTime, "sysUpTime was not observed this poll")
	require.Empty(t, second.ResetAnchor, "an anchor missing a previously established component must be unknown")
	require.NotNil(t, second.IfCounterDiscontinuityTime)

	require.NoError(t, collector.pollTarget(context.Background()))
	third := pointsByName(drainDataPoints(collector))[counterName]
	require.NotNil(t, third.SysUpTime)
	require.Equal(t, uint32(10_500), *third.SysUpTime)
	require.Equal(t, first.ResetAnchor, third.ResetAnchor)
}

// A sysUpTime reply whose value is not a TimeTicks-sized integer is not an
// observation, so the probe backs off instead of being retried every poll.
func TestCollector_InvalidSysUpTimeValueBacksOffProbe(t *testing.T) {
	ctrl := gomock.NewController(t)
	client := NewMockSNMPClient(ctrl)
	client.EXPECT().Close().Return(nil).AnyTimes()

	const gaugeOID = ".1.3.6.1.2.1.25.1.1.0"
	sysUpOID := "." + oidSysUpTime
	oids := []OIDConfig{{OID: gaugeOID, Name: "rate", DataType: TypeGauge, Delta: true, Scale: 1}}

	client.EXPECT().Get([]string{gaugeOID}).Return(map[string]interface{}{gaugeOID: uint64(1)}, nil).Times(2)
	client.EXPECT().Get([]string{sysUpOID}).Return(map[string]interface{}{sysUpOID: "not-ticks"}, nil).Times(1)

	collector := newTestCollector(client, oids)
	collector.lastSpeedProbeAt = time.Now()

	require.NoError(t, collector.pollTarget(context.Background()))
	require.NoError(t, collector.pollTarget(context.Background()))
	require.False(t, collector.hasSysUpTime)
}

func TestCollector_HCWalkFallbackAndSingleTimeout(t *testing.T) {
	const (
		lowCol = ".1.3.6.1.2.1.2.2.1.10"
		hcCol  = ".1.3.6.1.2.1.31.1.1.1.6"
	)
	walkCfg := OIDConfig{OID: lowCol, Name: "ifInOctets", DataType: TypeCounter, Scale: 1, Mode: ModeWalk}

	t.Run("non-Counter64 HC rows fall back to the 32-bit column", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		client := NewMockSNMPClient(ctrl)
		gomock.InOrder(
			client.EXPECT().Walk(hcCol, gomock.Any(), gomock.Any()).
				Return([]WalkResult{{OID: hcCol + ".4", Index: "4", Value: CounterValue{Value: 7, Width: 32}}}, nil),
			client.EXPECT().Walk(lowCol, gomock.Any(), gomock.Any()).
				Return([]WalkResult{{OID: lowCol + ".4", Index: "4", Value: CounterValue{Value: 9, Width: 32}}}, nil),
		)

		collector := newTestCollector(client, []OIDConfig{walkCfg})
		rows, err := collector.fetchWalkOID(context.Background(), &collector.target.OIDs[0])
		require.NoError(t, err)
		require.Len(t, rows, 1)
		require.Equal(t, lowCol+".4", rows[0].OID)
		require.True(t, collector.hcFallbackActive(lowCol, time.Now()))
	})

	t.Run("transport error on the HC walk is not retried on the 32-bit column", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		client := NewMockSNMPClient(ctrl)
		client.EXPECT().Walk(hcCol, gomock.Any(), gomock.Any()).Return(nil, errTestTransportTimeout).Times(1)

		collector := newTestCollector(client, []OIDConfig{walkCfg})
		rows, err := collector.fetchWalkOID(context.Background(), &collector.target.OIDs[0])
		require.ErrorIs(t, err, ErrSNMPWalk)
		require.ErrorIs(t, err, errTestTransportTimeout)
		require.Empty(t, rows)
	})
}

func TestCollector_HCGetPDUErrorClearedByFallback(t *testing.T) {
	const (
		sysNameOID = ".1.3.6.1.2.1.1.5.0"
		lowOID     = ".1.3.6.1.2.1.2.2.1.10.4"
		hcOID      = ".1.3.6.1.2.1.31.1.1.1.6.4"
	)
	pduErr := func(oid string) error {
		return errors.Join(&SNMPError{
			Op:      "get",
			Target:  "192.0.2.10",
			OID:     oid,
			Wrapped: fmt.Errorf("%w: NoAccess (index 1) for %s", ErrSNMPGet, oid),
		})
	}

	t.Run("HC PDU error alongside other results", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		client := NewMockSNMPClient(ctrl)
		gomock.InOrder(
			client.EXPECT().Get([]string{sysNameOID, hcOID}).
				Return(map[string]interface{}{sysNameOID: "host01"}, pduErr(hcOID)),
			client.EXPECT().Get([]string{lowOID}).
				Return(map[string]interface{}{lowOID: CounterValue{Value: 42, Width: 32}}, nil),
		)

		collector := newTestCollector(client, []OIDConfig{
			{OID: sysNameOID, Name: "sysName", DataType: TypeString},
			{OID: lowOID, Name: "ifInOctets::ifindex:4", DataType: TypeCounter, Scale: 1},
		})
		cfgs, _ := collector.partitionOIDs()
		pending, err := collector.fetchGetOIDs(context.Background(), cfgs)
		require.NoError(t, err)
		require.Contains(t, pending.results, lowOID)
		require.Contains(t, pending.results, sysNameOID)
	})

	t.Run("HC PDU error as the only GET OID still falls back", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		client := NewMockSNMPClient(ctrl)
		gomock.InOrder(
			client.EXPECT().Get([]string{hcOID}).Return(nil, pduErr(hcOID)),
			client.EXPECT().Get([]string{lowOID}).
				Return(map[string]interface{}{lowOID: CounterValue{Value: 42, Width: 32}}, nil),
		)

		collector := newTestCollector(client, []OIDConfig{
			{OID: lowOID, Name: "ifInOctets::ifindex:4", DataType: TypeCounter, Scale: 1},
		})
		cfgs, _ := collector.partitionOIDs()
		pending, err := collector.fetchGetOIDs(context.Background(), cfgs)
		require.NoError(t, err)
		require.Contains(t, pending.results, lowOID)
	})

	t.Run("transport error with no results does not trigger a second GET", func(t *testing.T) {
		ctrl := gomock.NewController(t)
		client := NewMockSNMPClient(ctrl)
		client.EXPECT().Get([]string{hcOID}).Return(nil, errTestTransportTimeout).Times(1)

		collector := newTestCollector(client, []OIDConfig{
			{OID: lowOID, Name: "ifInOctets::ifindex:4", DataType: TypeCounter, Scale: 1},
		})
		cfgs, _ := collector.partitionOIDs()
		_, err := collector.fetchGetOIDs(context.Background(), cfgs)
		require.ErrorIs(t, err, errTestTransportTimeout)
	})
}

// A reboot observed through sysUpTime on a poll where the interface's
// ifCounterDiscontinuityTime probe was missed must still change the anchor,
// and the anchor must settle once the discontinuity value is seen unchanged.
func TestCounterResetState_ObservedResetWithMissedComponent(t *testing.T) {
	c := &SNMPCollector{}
	bootAt := time.Now().Add(-time.Minute)
	c.beginPollResetState()
	require.True(t, c.recordSysUpTime(uint32(10_000), bootAt))
	require.True(t, c.recordDiscontinuityTime(4, uint32(0)))
	before, _, _, _ := c.counterResetState(4)
	require.Equal(t, fmt.Sprintf("sysUpTime:%d;ifCounterDiscontinuityTime:0", bootAt.Unix()-100), before)

	c.beginPollResetState()
	rebootSeenAt := time.Now()
	require.True(t, c.recordSysUpTime(uint32(500), rebootSeenAt))
	during, sysUp, discont, reset := c.counterResetState(4)
	require.True(t, reset)
	require.Nil(t, discont, "ifCounterDiscontinuityTime was not observed this poll")
	require.NotNil(t, sysUp)
	require.Equal(t, fmt.Sprintf("sysUpTime:%d;ifCounterDiscontinuityTime:0", rebootSeenAt.Unix()-5), during)

	c.beginPollResetState()
	require.True(t, c.recordSysUpTime(uint32(1_500), rebootSeenAt.Add(10*time.Second)))
	require.True(t, c.recordDiscontinuityTime(4, uint32(0)))
	after, _, _, reset := c.counterResetState(4)
	require.False(t, reset)
	require.Equal(t, during, after)
}

// A 32-bit fallback that succeeds without error resolves the opportunistic HC
// probe errors even for an interface the device reports as NoSuchInstance.
func TestCollector_HCGetFallbackResolvesAbsentInstance(t *testing.T) {
	const (
		low4  = ".1.3.6.1.2.1.2.2.1.10.4"
		low99 = ".1.3.6.1.2.1.2.2.1.10.99"
		hc4   = ".1.3.6.1.2.1.31.1.1.1.6.4"
		hc99  = ".1.3.6.1.2.1.31.1.1.1.6.99"
	)
	pduErr := func(oid string) error {
		return &SNMPError{
			Op:      "get",
			Target:  "192.0.2.10",
			OID:     oid,
			Wrapped: fmt.Errorf("%w: NoAccess (index 1) for %s", ErrSNMPGet, oid),
		}
	}

	ctrl := gomock.NewController(t)
	client := NewMockSNMPClient(ctrl)
	gomock.InOrder(
		client.EXPECT().Get([]string{hc4, hc99}).Return(nil, errors.Join(pduErr(hc4), pduErr(hc99))),
		client.EXPECT().Get([]string{low4, low99}).
			Return(map[string]interface{}{low4: CounterValue{Value: 42, Width: 32}}, nil),
	)

	collector := newTestCollector(client, []OIDConfig{
		{OID: low4, Name: "ifInOctets::ifindex:4", DataType: TypeCounter, Scale: 1},
		{OID: low99, Name: "ifInOctets::ifindex:99", DataType: TypeCounter, Scale: 1},
	})
	cfgs, _ := collector.partitionOIDs()
	pending, err := collector.fetchGetOIDs(context.Background(), cfgs)
	require.NoError(t, err)
	require.Contains(t, pending.results, low4)
}
