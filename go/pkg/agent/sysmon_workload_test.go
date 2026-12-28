// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package agent

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/sysmon"
	"github.com/carverauto/serviceradar/proto"
	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestWorkloadsReachSysmonEdgeRecords(t *testing.T) {
	sp := openTestEdgeSpool(t)
	loop, collector := sysmonEdgeLoop(t, sp)
	collector.queued = syntheticSysmonSamples(1)
	collector.queued[0].Cgroups = []sysmon.CgroupMetric{
		{Path: "/alpha.slice", Slice: "alpha.slice", ResetAnchor: "first", Counters: map[string]uint64{"cpu.usage_usec": 1<<60 + 1, "io.rbytes": 0}, Gauges: map[string]uint64{"memory.current": 100}},
		{Path: "/beta.slice", ResetAnchor: "second", Counters: map[string]uint64{"cpu.usage_usec": 37}, Gauges: map[string]uint64{"pids.current": 2}},
	}
	require.False(t, loop.pushSysmonMetrics())
	require.Empty(t, spooledMetricBatches(t, sp))
	installTestEdgeGrants(t, loop, sysmonEdgeAgentID, []*proto.EdgeOutputGrant{currentMetricsGrant(t)}, time.Now())
	require.True(t, loop.pushSysmonMetrics())
	batches := spooledMetricBatches(t, sp)
	require.Len(t, batches, 1)
	b := batches[0]
	require.Equal(t, "sysmon-metrics", b.GetIngestIdentity().GetSource())
	require.Equal(t, sysmonEdgeAgentID, b.GetResource().GetAgentId())
	m := map[string]*metricpb.Metric{}
	for _, metric := range b.Metrics {
		if metric.MetricType == "sysmon.workload" {
			m[metric.Name] = metric
		}
	}
	require.Len(t, m, 4)
	cpu := m["workload.cpu.usage_usec"]
	require.Equal(t, metricpb.MetricKind_METRIC_KIND_SUM, cpu.Kind)
	require.Equal(t, metricpb.MetricTemporality_METRIC_TEMPORALITY_CUMULATIVE, cpu.Temporality)
	require.True(t, cpu.IsMonotonic)
	require.Equal(t, uint32(64), cpu.CounterWidth)
	require.Equal(t, "us", cpu.Unit)
	require.Len(t, cpu.Points, 2)
	require.Equal(t, "1152921504606846977", cpu.Points[0].RawValue)
	require.Equal(t, "first", cpu.Points[0].ResetAnchor)
	require.Equal(t, "alpha.slice", entry(cpu.Points[0].Metadata, "slice"))
	require.Equal(t, "/beta.slice", entry(cpu.Points[1].Attributes, "cgroup_path"))
	require.Equal(t, "second", cpu.Points[1].ResetAnchor)
	require.Equal(t, "0", m["workload.io.rbytes"].Points[0].RawValue)
	require.Len(t, m["workload.io.rbytes"].Points, 1)
	for _, name := range []string{"workload.pids.current", "workload.memory.current"} {
		require.Equal(t, metricpb.MetricKind_METRIC_KIND_GAUGE, m[name].Kind)
		require.False(t, m[name].IsMonotonic)
		require.Len(t, m[name].Points, 1)
	}
}

func TestDockerSnapshotUsesOriginalTimeOnceAndNeverSupplantsCgroups(t *testing.T) {
	dir := t.TempDir()
	id := strings.Repeat("b", 64)
	observed := time.Now().Add(-time.Minute).UnixNano()
	stamp := strconv.FormatInt(observed-123, 10)
	anchor := id + ":" + stamp
	require.NoError(t, os.WriteFile(filepath.Join(dir, "workload-identity-snapshot.path"), []byte(filepath.Join(dir, "latest.json")), 0600))
	path := filepath.Join(dir, "resource-metrics.json")
	completed := observed + int64(time.Second)
	snapshot := dockerResourceSnapshot{ObservedAt: completed, Workloads: []sysmon.CgroupMetric{{
		ContainerID: id, ContainerName: "example-db", ComposeProject: "example", ComposeService: "db", ResetAnchor: anchor, ObservedAtUnixNano: uint64(observed),
		Counters: map[string]uint64{"io.rbytes": 12, "unknown": 14}, Gauges: map[string]uint64{"memory.current": 11, "io.wbytes": 18},
	}}}
	data, err := json.Marshal(snapshot)
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(path, data, 0600))
	collector := &fakeSysmonCollector{queued: syntheticSysmonSamples(1)}
	svc := &SysmonService{collector: collector, logger: logger.NewTestLogger(), configDir: dir, config: &sysmon.ParsedConfig{Enabled: true, CollectCgroups: true}}
	require.Empty(t, svc.DrainMetrics()[0].Cgroups)
	svc.config.CollectCgroups = false
	collector.queued = syntheticSysmonSamples(2)
	shared := collector.queued[1]
	batch, err := buildSysmonMetricBatch(svc.DrainMetrics(), metricEnvelopeContext{})
	require.NoError(t, err)
	require.Empty(t, shared.Cgroups)
	var names []string
	for _, m := range batch.Metrics {
		if m.MetricType != "sysmon.workload" {
			continue
		}
		names = append(names, m.Name)
		require.Len(t, m.Points, 1)
		point := m.Points[0]
		require.Equal(t, uint64(observed), point.ObservedAtUnixNano)
		require.Equal(t, id, entry(point.Attributes, "container_id"))
		require.Equal(t, "db", entry(point.Metadata, "compose_service"))
		require.Equal(t, anchor, point.ResetAnchor)
	}
	require.ElementsMatch(t, []string{"workload.io.rbytes", "workload.memory.current"}, names)
	collector.queued = syntheticSysmonSamples(1)
	require.Empty(t, svc.DrainMetrics()[0].Cgroups)

	// A row without its own timestamp uses the completion time.
	snapshot.ObservedAt = completed + int64(time.Second)
	snapshot.Workloads[0].ObservedAtUnixNano = 0
	data, err = json.Marshal(snapshot)
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(path, data, 0600))
	collector.queued = syntheticSysmonSamples(1)
	rows := svc.DrainMetrics()[0].Cgroups
	require.Len(t, rows, 1)
	require.Equal(t, uint64(snapshot.ObservedAt), rows[0].ObservedAtUnixNano)
}

func TestDockerSnapshotFailureLeavesHostTelemetryIntact(t *testing.T) {
	dir := t.TempDir()
	require.NoError(t, os.WriteFile(filepath.Join(dir, "workload-identity-snapshot.path"), []byte(filepath.Join(dir, "latest.json")), 0600))
	path := filepath.Join(dir, "resource-metrics.json")
	collector := &fakeSysmonCollector{}
	svc := &SysmonService{collector: collector, logger: logger.NewTestLogger(), configDir: dir, config: &sysmon.ParsedConfig{Enabled: true}}
	id := strings.Repeat("a", 64)
	row := sysmon.CgroupMetric{ContainerID: id, ResetAnchor: id + ":45", Gauges: map[string]uint64{"pids.current": 2}}
	now := time.Now()
	completed := now.Add(-time.Second).UnixNano()
	afterSnapshot, stale, beforeStart, overflow := row, row, row, row
	afterSnapshot.ObservedAtUnixNano = uint64(completed + 1)
	stale.ObservedAtUnixNano = uint64(now.Add(-6 * time.Minute).UnixNano())
	beforeStart.ObservedAtUnixNano = uint64(completed - 1)
	beforeStart.ResetAnchor = id + ":" + strconv.FormatInt(completed, 10)
	overflow.ObservedAtUnixNano = ^uint64(0)
	for _, s := range []dockerResourceSnapshot{
		{completed, []sysmon.CgroupMetric{afterSnapshot}},
		{completed, []sysmon.CgroupMetric{stale}},
		{completed, []sysmon.CgroupMetric{beforeStart}},
		{completed, []sysmon.CgroupMetric{overflow}},
		{now.Add(-6 * time.Minute).UnixNano(), []sysmon.CgroupMetric{row}},
		{now.Add(time.Minute).UnixNano(), []sysmon.CgroupMetric{row}},
		{now.UnixNano(), []sysmon.CgroupMetric{row, row}},
		{now.UnixNano(), []sysmon.CgroupMetric{{ContainerID: id, ResetAnchor: "other:45"}}},
		{now.UnixNano(), []sysmon.CgroupMetric{{ContainerID: id, ResetAnchor: id + ":45", Path: "/different"}}},
	} {
		data, err := json.Marshal(s)
		require.NoError(t, err)
		require.NoError(t, os.WriteFile(path, data, 0600))
		collector.queued = syntheticSysmonSamples(1)
		sample := svc.DrainMetrics()[0]
		require.Empty(t, sample.Cgroups)
		require.NotEmpty(t, sample.CPUs)
	}
}

func TestLocalCgroupScopeSurvivesGatewayConfigWithoutStickingInCache(t *testing.T) {
	dir := t.TempDir()
	cache := filepath.Join(dir, "cache.json")
	local := filepath.Join(dir, "sysmon.json")
	require.NoError(t, os.WriteFile(local, []byte(`{"enabled":false,"collect_cgroups":true,"cgroup_roots":["/sys/fs/cgroup/example.slice"],"cgroup_include":["/example.slice"],"cgroup_limit":2}`), 0600))
	svc, err := NewSysmonService(SysmonServiceConfig{ConfigDir: dir, CachePath: cache})
	require.NoError(t, err)
	require.NoError(t, svc.Start(t.Context()))
	t.Cleanup(func() { require.NoError(t, svc.Stop(context.Background())) })
	require.False(t, svc.IsEnabled())

	remote := sysmon.Config{Enabled: true, CollectMemory: true, SampleInterval: "17s"}
	require.NoError(t, svc.ApplyRemoteConfig(remote))
	require.True(t, svc.IsEnabled())
	require.True(t, svc.config.CollectCgroups)
	require.Equal(t, 2, svc.config.CgroupLimit)
	require.Equal(t, []string{"/sys/fs/cgroup/example.slice"}, svc.config.CgroupRoots)
	stored, err := sysmon.LoadConfigFromFile(cache)
	require.NoError(t, err)
	assert.Equal(t, remote, *stored, "cache should hold only the host profile")

	// A local edit cannot replace host fields or require a fresh gateway version.
	require.NoError(t, os.WriteFile(local, []byte(`{"enabled":false,"sample_interval":"3s","collect_cgroups":true,"cgroup_limit":4}`), 0600))
	svc.checkConfigUpdate()
	require.True(t, svc.IsEnabled())
	require.Equal(t, 4, svc.config.CgroupLimit)
	require.Equal(t, 17*time.Second, svc.config.SampleInterval)
	require.True(t, svc.config.CollectMemory)
	require.NoError(t, os.Remove(local))
	svc.checkConfigUpdate()
	require.False(t, svc.config.CollectCgroups)
	require.Equal(t, configSourceRemote, svc.GetConfigSource())
}

func TestInvalidCgroupScopePreservesHostSampling(t *testing.T) {
	dir := t.TempDir()
	err := os.WriteFile(filepath.Join(dir, "sysmon.json"), []byte(`{"enabled":true,"collect_memory":true,"collect_cgroups":true,"cgroup_include":["/invalid["]}`), 0600)
	require.NoError(t, err)
	svc, err := NewSysmonService(SysmonServiceConfig{ConfigDir: dir, CachePath: filepath.Join(dir, "cache.json")})
	require.NoError(t, err)
	require.NoError(t, svc.Start(t.Context()))
	t.Cleanup(func() { require.NoError(t, svc.Stop(context.Background())) })
	require.True(t, svc.IsEnabled())
	require.True(t, svc.config.CollectMemory)
	require.False(t, svc.config.CollectCgroups)
}

func TestInvalidLocalCgroupScopeCannotBlockGatewayDisable(t *testing.T) {
	dir := t.TempDir()
	svc, err := NewSysmonService(SysmonServiceConfig{ConfigDir: dir, CachePath: filepath.Join(dir, "cache.json")})
	require.NoError(t, err)
	require.NoError(t, svc.ApplyRemoteConfig(sysmon.Config{Enabled: true, CollectMemory: true}))
	t.Cleanup(func() { require.NoError(t, svc.Stop(context.Background())) })
	require.True(t, svc.IsEnabled())
	require.NoError(t, os.WriteFile(filepath.Join(dir, "sysmon.json"), []byte(`{"enabled":true,"collect_cgroups":true,"cgroup_limit":-1}`), 0600))
	require.NoError(t, svc.ApplyRemoteConfig(sysmon.Config{Enabled: false}))
	svc.checkConfigUpdate()
	require.False(t, svc.IsEnabled())
	require.False(t, svc.config.CollectCgroups)
}
