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
	"encoding/json"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.uber.org/mock/gomock"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

func TestSNMPService(t *testing.T) {
	ctrl := gomock.NewController(t)
	defer ctrl.Finish()

	config := &SNMPConfig{
		NodeAddress: "localhost:50051",
		ListenAddr:  ":50052",
		Partition:   "test-partition",
		Targets: []Target{
			{
				Name:      "test-target",
				Host:      "192.168.1.1",
				Port:      161,
				Community: "public",
				Version:   Version2c,
				Interval:  Duration(30 * time.Second),
				Retries:   2,
				OIDs: []OIDConfig{
					{
						OID:      ".1.3.6.1.2.1.1.3.0",
						Name:     "sysUptime",
						DataType: TypeGauge,
					},
				},
			},
		},
	}

	t.Run("NewSNMPService", testNewSNMPService(config))
	t.Run("Start and Stop Service", testStartStopService(ctrl, config))
	t.Run("AddTarget", testAddTarget(ctrl, config))
	t.Run("RemoveTarget", testRemoveTarget(ctrl, config))
	t.Run("GetStatus", testGetStatus(ctrl, config))
}

func TestSNMPServiceStatusResponsesDoNotExposeOIDValues(t *testing.T) {
	t.Parallel()

	ctrl := gomock.NewController(t)
	mockCollector := NewMockCollector(ctrl)
	pollTime := time.Unix(1_700_000_000, 0).UTC()
	rawStatus := TargetStatus{
		Available: true,
		LastPoll:  pollTime,
		HostIP:    "192.0.2.10",
		HostName:  "router-a",
		OIDStatus: map[string]OIDStatus{
			"sysUptime": {
				LastValue:  uint64(123456),
				LastUpdate: pollTime,
				ErrorCount: 2,
			},
		},
	}
	mockCollector.EXPECT().GetStatus().Return(rawStatus).AnyTimes()

	service := newSNMPServiceInternal(&SNMPConfig{}, logger.NewTestLogger())
	service.targets["router-a"] = &targetRuntime{
		target:    &Target{Name: "router-a", Host: "192.0.2.10"},
		collector: mockCollector,
		hostName:  "router-a",
	}

	available, message := service.Check(context.Background())
	require.True(t, available)
	assertSNMPStatusSummaryOnly(t, []byte(message))

	response, err := service.GetServiceStatus(context.Background(), &proto.StatusRequest{ServiceType: "snmp"})
	require.NoError(t, err)
	require.NotNil(t, response)
	require.True(t, response.Available)
	assertSNMPStatusSummaryOnly(t, response.Message)
}

func testNewSNMPService(config *SNMPConfig) func(t *testing.T) {
	return func(t *testing.T) {
		testLogger := logger.NewTestLogger()
		service, err := NewSNMPService(config, testLogger)
		require.NoError(t, err)
		require.NotNil(t, service)
		assert.NotNil(t, service.targets)
	}
}

func assertSNMPStatusSummaryOnly(t *testing.T, message []byte) {
	t.Helper()

	text := string(message)
	assert.NotContains(t, text, "123456")
	assert.NotContains(t, text, `"oid_status"`)
	assert.NotContains(t, text, `"last_value"`)

	var payload map[string]struct {
		Available  bool   `json:"available"`
		ErrorCount int    `json:"error_count"`
		HostIP     string `json:"host_ip"`
		HostName   string `json:"host_name"`
		OIDCount   int    `json:"oid_count"`
	}
	require.NoError(t, json.Unmarshal(message, &payload))
	require.Contains(t, payload, "router-a")

	target := payload["router-a"]
	assert.True(t, target.Available)
	assert.Equal(t, 2, target.ErrorCount)
	assert.Equal(t, "192.0.2.10", target.HostIP)
	assert.Equal(t, "router-a", target.HostName)
	assert.Equal(t, 1, target.OIDCount)
}

func testStartStopService(ctrl *gomock.Controller, config *SNMPConfig) func(t *testing.T) {
	return func(t *testing.T) {
		// Create mock collector factory and mock collector
		mockCollectorFactory := NewMockCollectorFactory(ctrl)
		mockCollector := NewMockCollector(ctrl)

		// Create mock aggregator factory and mock aggregator
		mockAggregatorFactory := NewMockAggregatorFactory(ctrl)
		mockAggregator := NewMockAggregator(ctrl)

		// Create service with mocks
		testLogger := logger.NewTestLogger()
		service, err := NewSNMPService(config, testLogger)
		require.NoError(t, err)

		service.collectorFactory = mockCollectorFactory
		service.aggregatorFactory = mockAggregatorFactory

		dataChan := make(chan DataPoint)

		// Set up expectations
		mockCollectorFactory.EXPECT().
			CreateCollector(gomock.Any(), gomock.Any()).
			Return(mockCollector, nil)

		mockAggregatorFactory.EXPECT().
			CreateAggregator(gomock.Any(), gomock.Any(), defaultMaxPoints).
			Return(mockAggregator, nil)

		mockCollector.EXPECT().Start(gomock.Any()).Return(nil)
		mockCollector.EXPECT().GetResults().Return(dataChan)
		mockCollector.EXPECT().Stop().Return(nil)

		// Test start
		ctx := context.Background()
		err = service.Start(ctx)
		require.NoError(t, err)

		// Give time for the processResults goroutine to call GetResults()
		time.Sleep(10 * time.Millisecond)

		// Test stop
		err = service.Stop()
		require.NoError(t, err)
	}
}

func testAddTarget(ctrl *gomock.Controller, config *SNMPConfig) func(t *testing.T) {
	return func(t *testing.T) {
		// Create mock factories
		mockCollectorFactory := NewMockCollectorFactory(ctrl)
		mockAggregatorFactory := NewMockAggregatorFactory(ctrl)

		// Create mock collector and aggregator
		mockCollector := NewMockCollector(ctrl)
		mockAggregator := NewMockAggregator(ctrl)
		mockCollectorNew := NewMockCollector(ctrl)
		mockAggregatorNew := NewMockAggregator(ctrl)

		// Create service with mocks
		testLogger := logger.NewTestLogger()
		service, err := NewSNMPService(config, testLogger)
		require.NoError(t, err)

		service.collectorFactory = mockCollectorFactory
		service.aggregatorFactory = mockAggregatorFactory

		newTarget := &Target{
			Name:      "new-target",
			Host:      "192.168.1.2",
			Port:      161,
			Community: "public",
			Version:   Version2c,
			Interval:  Duration(30 * time.Second),
			MaxPoints: defaultMaxPoints,
			OIDs: []OIDConfig{
				{
					OID:      ".1.3.6.1.2.1.1.3.0",
					Name:     "sysUptime",
					DataType: TypeGauge,
				},
			},
		}

		initialDataChan := make(chan DataPoint)
		newDataChan := make(chan DataPoint)
		// Channel to signal when GetResults is called for the new target.
		getResultsCalled := make(chan struct{})

		initialTarget := &service.config.Targets[0]
		gomock.InOrder(
			mockCollectorFactory.EXPECT().
				CreateCollector(initialTarget, gomock.Any()).
				Return(mockCollector, nil),
			mockAggregatorFactory.EXPECT().
				CreateAggregator(initialTarget.Name, time.Duration(initialTarget.Interval), initialTarget.MaxPoints).
				Return(mockAggregator, nil),
			mockCollector.EXPECT().
				Start(gomock.Any()).
				Return(nil),
			mockCollector.EXPECT().
				GetResults().
				Return(initialDataChan),
			mockCollectorFactory.EXPECT().
				CreateCollector(newTarget, gomock.Any()).
				Return(mockCollectorNew, nil),
			mockAggregatorFactory.EXPECT().
				CreateAggregator(newTarget.Name, time.Duration(newTarget.Interval), newTarget.MaxPoints).
				Return(mockAggregatorNew, nil),
			mockCollectorNew.EXPECT().
				Start(gomock.Any()).
				Return(nil),
			mockCollectorNew.EXPECT().
				GetResults().
				DoAndReturn(func() <-chan DataPoint {
					close(getResultsCalled) // Signal that GetResults was called
					return newDataChan
				}),
		)

		// Test adding target
		err = service.Start(context.Background())
		require.NoError(t, err)

		ctx, cancel := context.WithTimeout(context.Background(), 1*time.Second)
		defer cancel()

		err = service.AddTarget(ctx, newTarget)
		require.NoError(t, err)

		// Wait for GetResults to be called
		select {
		case <-getResultsCalled:
			// GetResults was called, proceed
		case <-ctx.Done():
			t.Fatal("Timeout waiting for GetResults to be called")
		}

		_, exists := service.targets[newTarget.Name]
		assert.True(t, exists)
	}
}

func testRemoveTarget(ctrl *gomock.Controller, config *SNMPConfig) func(t *testing.T) {
	return func(t *testing.T) {
		mockCollector := NewMockCollector(ctrl)
		testLogger := logger.NewTestLogger()
		service := newSNMPServiceInternal(config, testLogger)

		targetName := "test-target"
		service.targets[targetName] = &targetRuntime{target: &Target{Name: targetName}, collector: mockCollector}

		mockCollector.EXPECT().Stop().Return(nil)

		err := service.RemoveTarget(targetName)
		require.NoError(t, err)

		_, exists := service.targets[targetName]
		assert.False(t, exists)
	}
}

func testGetStatus(ctrl *gomock.Controller, config *SNMPConfig) func(t *testing.T) {
	return func(t *testing.T) {
		// Create mock collector
		mockCollector := NewMockCollector(ctrl)
		mockCollector.EXPECT().GetStatus().Return(TargetStatus{
			Available: true,
			LastPoll:  time.Now(),
			OIDStatus: map[string]OIDStatus{
				"sysUptime": {
					LastValue:  uint64(123456),
					LastUpdate: time.Now(),
				},
			},
		}).AnyTimes()

		// Create service with mock collector
		testLogger := logger.NewTestLogger()
		service := newSNMPServiceInternal(config, testLogger)
		service.targets["test-target"] = &targetRuntime{
			target:    &Target{Name: "test-target"},
			collector: mockCollector,
		}

		// Test GetStatus
		status, err := service.GetStatus(context.Background())
		require.NoError(t, err)
		assert.NotNil(t, status)
		assert.Contains(t, status, "test-target")
		assert.True(t, status["test-target"].Available)
	}
}

// A config change must only touch the targets it changes. Replacing every
// collector on any change cancels in-flight requests and shifts every poll
// schedule, which leaves a gap in every series. A replaced or removed target's
// result processing must end with it.
func TestReconfigureTouchesOnlyChangedTargets(t *testing.T) {
	t.Parallel()
	synctest.Test(t, testReconfigureTouchesOnlyChangedTargets)
}

func testReconfigureTouchesOnlyChangedTargets(t *testing.T) {
	t.Helper()

	ctrl := gomock.NewController(t)

	target := func(name, host string, interval time.Duration) Target {
		return Target{
			Name:      name,
			Host:      host,
			Port:      161,
			Community: "public",
			Version:   Version2c,
			Interval:  Duration(interval),
			Timeout:   Duration(5 * time.Second),
			Retries:   1,
			MaxPoints: defaultMaxPoints,
			OIDs: []OIDConfig{
				{OID: ".1.3.6.1.2.1.1.3.0", Name: "sysUptime", DataType: TypeGauge},
			},
		}
	}

	// keptTarget omits its timeout, so it relies on the default each time.
	keptTarget := func() Target {
		kept := target("kept", "192.0.2.1", time.Minute)
		kept.Timeout = 0

		return kept
	}

	config := &SNMPConfig{
		Enabled: true,
		Targets: []Target{
			keptTarget(),
			target("changed", "192.0.2.2", time.Minute),
			target("removed", "192.0.2.3", time.Minute),
		},
	}

	service, err := NewSNMPServiceForAgent(config, logger.NewTestLogger())
	require.NoError(t, err)

	collectorFactory := NewMockCollectorFactory(ctrl)
	aggregatorFactory := NewMockAggregatorFactory(ctrl)
	service.collectorFactory = collectorFactory
	service.aggregatorFactory = aggregatorFactory
	aggregator := NewMockAggregator(ctrl)
	aggregator.EXPECT().AddPoint(gomock.Any()).AnyTimes()
	aggregatorFactory.EXPECT().
		CreateAggregator(gomock.Any(), gomock.Any(), gomock.Any()).
		Return(aggregator, nil).
		AnyTimes()

	// expectCollector expects one collector to be created and started for the
	// named target, and returns it with its results channel. Like the real
	// factory, creation validates the target it is given. Stop is registered
	// by the caller, so a Stop the test did not expect at that point fails it.
	expectCollector := func(name string) (*MockCollector, chan DataPoint) {
		collector := NewMockCollector(ctrl)
		results := make(chan DataPoint)
		collectorFactory.EXPECT().
			CreateCollector(gomock.Cond(func(x any) bool { return x.(*Target).Name == name }), gomock.Any()).
			DoAndReturn(func(target *Target, _ logger.Logger) (Collector, error) {
				return collector, validateTarget(target)
			})
		collector.EXPECT().Start(gomock.Any()).Return(nil)
		collector.EXPECT().GetResults().Return(results)

		return collector, results
	}

	// delivered reports whether the target's result processing takes a point
	// from its results channel.
	delivered := func(results chan DataPoint) bool {
		select {
		case results <- DataPoint{OIDName: "sysUptime"}:
			return true
		case <-time.After(200 * time.Millisecond):
			return false
		}
	}

	kept, keptResults := expectCollector("kept")
	changed, changedResults := expectCollector("changed")
	removed, removedResults := expectCollector("removed")
	require.NoError(t, service.Start(context.Background()))

	changed.EXPECT().Stop().Return(nil)
	removed.EXPECT().Stop().Return(nil)
	changedAgain, changedAgainResults := expectCollector("changed")
	added, _ := expectCollector("added")

	summary, err := service.Reconfigure(&SNMPConfig{
		Enabled: true,
		Targets: []Target{
			keptTarget(),
			target("changed", "192.0.2.2", 30*time.Second),
			target("added", "192.0.2.4", time.Minute),
		},
	})
	require.NoError(t, err)
	assert.Equal(t, ReconfigureSummary{Unchanged: 1, Restarted: 1, Added: 1, Removed: 1}, summary)

	// Until a cancelled goroutine has run, it can still take a point.
	synctest.Wait()

	service.mu.RLock()
	assert.Same(t, kept, service.targets["kept"].collector)
	assert.Same(t, changedAgain, service.targets["changed"].collector)
	assert.NotContains(t, service.targets, "removed")
	service.mu.RUnlock()

	assert.True(t, delivered(keptResults), "unchanged target must keep processing results")
	assert.True(t, delivered(changedAgainResults), "replacement collector must have its results processed")
	assert.False(t, delivered(changedResults), "replaced collector's result processing must end")
	assert.False(t, delivered(removedResults), "removed target's result processing must end")

	kept.EXPECT().Stop().Return(nil)
	changedAgain.EXPECT().Stop().Return(nil)
	added.EXPECT().Stop().Return(nil)
	require.NoError(t, service.Stop())
}
