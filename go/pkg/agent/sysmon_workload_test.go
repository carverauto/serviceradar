// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package agent

import (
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

const expectedWorkloadMetricType = "sysmon.workload"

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
		if metric.MetricType == expectedWorkloadMetricType {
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

func TestDockerSnapshotUsesOriginalTimeOnceAndEnforcesTransitionCutoff(t *testing.T) {
	dir := t.TempDir()
	idA := strings.Repeat("b", 64)
	idB := strings.Repeat("c", 64)
	svc := isolatedSysmonService(t, dir)
	path := filepath.Join(dir, "resource-metrics.json")

	beforeSwitch := time.Now().Add(-time.Minute).UnixNano()
	anchorA := idA + ":" + strconv.FormatInt(beforeSwitch-123, 10)
	anchorB := idB + ":" + strconv.FormatInt(beforeSwitch-123, 10)
	preSnapshot := dockerResourceSnapshot{ObservedAt: beforeSwitch + int64(time.Second), Workloads: []sysmon.CgroupMetric{{
		ContainerID: idA, ContainerName: "example-db", ComposeProject: "example", ComposeService: "db", ResetAnchor: anchorA, ObservedAtUnixNano: uint64(beforeSwitch),
		Counters: map[string]uint64{"io.rbytes": 12, "unknown": 14}, Gauges: map[string]uint64{"memory.current": 11, "io.wbytes": 18},
	}}}
	data, err := json.Marshal(preSnapshot)
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(path, data, 0600))

	collector := &fakeSysmonCollector{Collector: &stubSysmonCollector{}, queued: syntheticSysmonSamples(1)}
	svc.collector = collector
	svc.config = &sysmon.ParsedConfig{Enabled: true, CollectCgroups: true}
	require.Empty(t, svc.DrainMetrics()[0].Cgroups)

	require.NoError(t, svc.ApplyRemoteConfig(sysmon.Config{Enabled: true, CollectMemory: true}))
	require.False(t, svc.config.CollectCgroups)

	// A snapshot recorded during the cgroup-covered period stays suppressed after switching.
	collector.queued = syntheticSysmonSamples(1)
	require.Empty(t, svc.DrainMetrics()[0].Cgroups)

	// A newer snapshot after the switch drops workloads sampled before the cutoff
	// and publishes only workloads observed after the switch using original timestamps.
	time.Sleep(2 * time.Millisecond)
	afterSwitch := time.Now().UnixNano()
	time.Sleep(2 * time.Millisecond)
	completed := time.Now().UnixNano()
	time.Sleep(2 * time.Millisecond)

	postSnapshot := dockerResourceSnapshot{ObservedAt: completed, Workloads: []sysmon.CgroupMetric{
		{
			ContainerID: idA, ContainerName: "example-pre", ResetAnchor: anchorA, ObservedAtUnixNano: uint64(beforeSwitch),
			Counters: map[string]uint64{"io.rbytes": 12}, Gauges: map[string]uint64{"memory.current": 11},
		},
		{
			ContainerID: idB, ContainerName: "example-db", ComposeProject: "example", ComposeService: "db", ResetAnchor: anchorB, ObservedAtUnixNano: uint64(afterSwitch),
			Counters: map[string]uint64{"io.rbytes": 12, "unknown": 14}, Gauges: map[string]uint64{"memory.current": 11, "io.wbytes": 18},
		},
	}}
	data, err = json.Marshal(postSnapshot)
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(path, data, 0600))

	collector.queued = syntheticSysmonSamples(2)
	shared := collector.queued[1]
	batch, err := buildSysmonMetricBatch(svc.DrainMetrics(), metricEnvelopeContext{})
	require.NoError(t, err)
	require.Empty(t, shared.Cgroups)
	var names []string
	for _, m := range batch.Metrics {
		if m.MetricType != expectedWorkloadMetricType {
			continue
		}
		names = append(names, m.Name)
		require.Len(t, m.Points, 1)
		point := m.Points[0]
		require.Equal(t, uint64(afterSwitch), point.ObservedAtUnixNano)
		require.Equal(t, idB, entry(point.Attributes, "container_id"))
		require.Equal(t, "db", entry(point.Metadata, "compose_service"))
		require.Equal(t, anchorB, point.ResetAnchor)
	}
	require.ElementsMatch(t, []string{"workload.io.rbytes", "workload.memory.current"}, names)

	collector.queued = syntheticSysmonSamples(1)
	require.Empty(t, svc.DrainMetrics()[0].Cgroups)

	// Missing per-container timestamps are rejected for Docker rows.
	time.Sleep(2 * time.Millisecond)
	missingStamp := time.Now().UnixNano()
	time.Sleep(2 * time.Millisecond)
	postSnapshot.ObservedAt = missingStamp
	postSnapshot.Workloads = []sysmon.CgroupMetric{{
		ContainerID: idB, ResetAnchor: anchorB, ObservedAtUnixNano: 0,
		Counters: map[string]uint64{"io.rbytes": 20},
	}}
	data, err = json.Marshal(postSnapshot)
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(path, data, 0600))
	collector.queued = syntheticSysmonSamples(1)
	require.Empty(t, svc.DrainMetrics()[0].Cgroups)

	// Native cgroup rows without a per-row timestamp keep the host sample timestamp fallback.
	cgroupSample := syntheticSysmonSamples(1)
	cgroupSample[0].Timestamp = "2026-04-05T06:07:08.123456789Z"
	cgroupSample[0].Cgroups = []sysmon.CgroupMetric{{
		Path: "/alpha.slice", ResetAnchor: "host-anchor",
		Gauges: map[string]uint64{"pids.current": 3},
	}}
	cgroupBatch, err := buildSysmonMetricBatch(cgroupSample, metricEnvelopeContext{})
	require.NoError(t, err)
	var foundCgroup bool
	for _, m := range cgroupBatch.Metrics {
		if m.MetricType == expectedWorkloadMetricType && m.Name == "workload.pids.current" {
			require.Len(t, m.Points, 1)
			require.Equal(t, uint64(1775369228123456789), m.Points[0].ObservedAtUnixNano)
			foundCgroup = true
		}
	}
	require.True(t, foundCgroup)
}

func TestDockerSnapshotOverlappingBufferedCgroupStaysSuppressed(t *testing.T) {
	dir := t.TempDir()
	id := strings.Repeat("d", 64)
	require.NoError(t, os.WriteFile(filepath.Join(dir, "workload-identity-snapshot.path"), []byte(filepath.Join(dir, "latest.json")), 0600))
	path := filepath.Join(dir, "resource-metrics.json")

	observed := time.Now().Add(-time.Second).UnixNano()
	completed := observed + int64(100*time.Millisecond)
	anchor := id + ":" + strconv.FormatInt(observed-100, 10)
	data, err := json.Marshal(dockerResourceSnapshot{
		ObservedAt: completed,
		Workloads: []sysmon.CgroupMetric{{
			ContainerID: id, ResetAnchor: anchor, ObservedAtUnixNano: uint64(observed),
			Gauges: map[string]uint64{"pids.current": 4},
		}},
	})
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(path, data, 0600))

	collector := &fakeSysmonCollector{}
	svc := &SysmonService{
		collector: collector,
		logger:    logger.NewTestLogger(),
		configDir: dir,
		config:    &sysmon.ParsedConfig{Enabled: true, CollectCgroups: false},
	}

	// The cgroup observation overlaps this Docker row, even though the
	// snapshot was completed later. The row stays ineligible after the drain.
	mixed := syntheticSysmonSamples(2)
	mixed[0].Timestamp = time.Unix(0, observed).UTC().Format(time.RFC3339Nano)
	mixed[0].Cgroups = []sysmon.CgroupMetric{{
		Path: "/buffered.slice", ResetAnchor: "boot:1:2",
		Gauges: map[string]uint64{"memory.current": 64},
	}}
	collector.queued = mixed
	drained := svc.DrainMetrics()
	require.Len(t, drained, 2)
	require.Len(t, drained[0].Cgroups, 1)
	require.Empty(t, drained[1].Cgroups)

	collector.queued = syntheticSysmonSamples(1)
	require.Empty(t, svc.DrainMetrics()[0].Cgroups)

	// A snapshot observed after the mixed drain is accepted.
	time.Sleep(2 * time.Millisecond)
	freshObserved := time.Now().UnixNano()
	time.Sleep(2 * time.Millisecond)
	freshCompleted := time.Now().UnixNano()
	time.Sleep(2 * time.Millisecond)
	data, err = json.Marshal(dockerResourceSnapshot{
		ObservedAt: freshCompleted,
		Workloads: []sysmon.CgroupMetric{{
			ContainerID: id, ResetAnchor: anchor, ObservedAtUnixNano: uint64(freshObserved),
			Gauges: map[string]uint64{"pids.current": 5},
		}},
	})
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(path, data, 0600))
	collector.queued = syntheticSysmonSamples(1)
	rows := svc.DrainMetrics()[0].Cgroups
	require.Len(t, rows, 1)
	require.Equal(t, uint64(freshObserved), rows[0].ObservedAtUnixNano)
	require.Equal(t, uint64(5), rows[0].Gauges["pids.current"])
}

func TestDockerSnapshotOmitsNullReadingsAndPreservesZeroAndUint64(t *testing.T) {
	dir := t.TempDir()
	id := strings.Repeat("e", 64)
	require.NoError(t, os.WriteFile(filepath.Join(dir, "workload-identity-snapshot.path"), []byte(filepath.Join(dir, "latest.json")), 0600))
	path := filepath.Join(dir, "resource-metrics.json")

	observed := time.Now().Add(-time.Second).UnixNano()
	completed := observed + int64(100*time.Millisecond)
	anchor := id + ":" + strconv.FormatInt(observed-100, 10)
	payload := `{"observed_at_unix_nano":` + strconv.FormatInt(completed, 10) + `,"workloads":[{` +
		`"container_id":"` + id + `","reset_anchor":"` + anchor + `","observed_at_unix_nano":` + strconv.FormatInt(observed, 10) + `,` +
		`"counters":{"cpu.usage_usec":null,"io.rbytes":0,"io.wbytes":18446744073709551615},` +
		`"gauges":{"memory.current":null,"pids.current":0,"memory.anon":1152921504606846977}}]}`
	require.NoError(t, os.WriteFile(path, []byte(payload), 0600))

	collector := &fakeSysmonCollector{queued: syntheticSysmonSamples(1)}
	svc := &SysmonService{collector: collector, logger: logger.NewTestLogger(), configDir: dir, config: &sysmon.ParsedConfig{Enabled: true}}
	batch, err := buildSysmonMetricBatch(svc.DrainMetrics(), metricEnvelopeContext{})
	require.NoError(t, err)

	got := map[string]string{}
	for _, m := range batch.Metrics {
		if m.MetricType == expectedWorkloadMetricType {
			require.Len(t, m.Points, 1)
			got[m.Name] = m.Points[0].RawValue
		}
	}
	require.Equal(t, map[string]string{
		"workload.io.rbytes":    "0",
		"workload.io.wbytes":    "18446744073709551615",
		"workload.pids.current": "0",
		"workload.memory.anon":  "1152921504606846977",
	}, got)
}

func TestDockerSnapshotFailureLeavesHostTelemetryIntact(t *testing.T) {
	dir := t.TempDir()
	require.NoError(t, os.WriteFile(filepath.Join(dir, "workload-identity-snapshot.path"), []byte(filepath.Join(dir, "latest.json")), 0600))
	path := filepath.Join(dir, "resource-metrics.json")
	collector := &fakeSysmonCollector{}
	svc := &SysmonService{collector: collector, logger: logger.NewTestLogger(), configDir: dir, config: &sysmon.ParsedConfig{Enabled: true}}
	id := strings.Repeat("a", 64)
	now := time.Now()
	completed := now.Add(-time.Second).UnixNano()
	row := sysmon.CgroupMetric{
		ContainerID: id, ResetAnchor: id + ":45", ObservedAtUnixNano: uint64(completed),
		Gauges: map[string]uint64{"pids.current": 2},
	}
	missingTime, afterSnapshot, stale, beforeStart, overflow := row, row, row, row, row
	missingTime.ObservedAtUnixNano = 0
	afterSnapshot.ObservedAtUnixNano = uint64(completed + 1)
	stale.ObservedAtUnixNano = uint64(now.Add(-6 * time.Minute).UnixNano())
	beforeStart.ObservedAtUnixNano = uint64(completed - 1)
	beforeStart.ResetAnchor = id + ":" + strconv.FormatInt(completed, 10)
	overflow.ObservedAtUnixNano = ^uint64(0)
	badAnchor := row
	badAnchor.ResetAnchor = "other:45"
	withPath := row
	withPath.Path = "/different"
	for _, s := range []dockerResourceSnapshot{
		{completed, []sysmon.CgroupMetric{missingTime}},
		{completed, []sysmon.CgroupMetric{afterSnapshot}},
		{completed, []sysmon.CgroupMetric{stale}},
		{completed, []sysmon.CgroupMetric{beforeStart}},
		{completed, []sysmon.CgroupMetric{overflow}},
		{now.Add(-6 * time.Minute).UnixNano(), []sysmon.CgroupMetric{row}},
		{now.Add(time.Minute).UnixNano(), []sysmon.CgroupMetric{row}},
		{now.UnixNano(), []sysmon.CgroupMetric{row, row}},
		{now.UnixNano(), []sysmon.CgroupMetric{badAnchor}},
		{now.UnixNano(), []sysmon.CgroupMetric{withPath}},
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
	svc := isolatedSysmonService(t, dir)
	// Capture the gateway's effective scope without sampling the host hierarchy.
	collector := &stubSysmonCollector{}
	svc.collector = collector
	require.NoError(t, svc.Start(t.Context()))
	require.False(t, svc.IsEnabled())

	remote := sysmon.Config{Enabled: true, CollectMemory: true, SampleInterval: "17s"}
	require.NoError(t, svc.ApplyRemoteConfig(remote))
	require.True(t, svc.IsEnabled())
	require.Len(t, collector.reconfigured, 1)
	scope := collector.reconfigured[0]
	require.True(t, scope.CollectCgroups)
	require.Equal(t, 2, scope.CgroupLimit)
	require.Equal(t, []string{"/sys/fs/cgroup/example.slice"}, scope.CgroupRoots)
	stored, err := sysmon.LoadConfigFromFile(cache)
	require.NoError(t, err)
	assert.Equal(t, remote, *stored, "cache should hold only the host profile")

	// A local edit cannot replace host fields or require a fresh gateway version.
	require.NoError(t, os.WriteFile(local, []byte(`{"enabled":false,"sample_interval":"3s","collect_cgroups":true,"cgroup_limit":4}`), 0600))
	svc.checkConfigUpdate()
	require.True(t, svc.IsEnabled())
	require.Len(t, collector.reconfigured, 2)
	updated := collector.reconfigured[1]
	require.Equal(t, 4, updated.CgroupLimit)
	require.Equal(t, 17*time.Second, updated.SampleInterval)
	require.True(t, updated.CollectMemory)
	require.NoError(t, os.Remove(local))
	svc.checkConfigUpdate()
	require.Len(t, collector.reconfigured, 3)
	require.False(t, collector.reconfigured[2].CollectCgroups)
	require.Equal(t, configSourceRemote, svc.GetConfigSource())
}

func TestInvalidCgroupScopePreservesHostSampling(t *testing.T) {
	dir := t.TempDir()
	err := os.WriteFile(filepath.Join(dir, "sysmon.json"), []byte(`{"enabled":true,"collect_memory":true,"collect_cgroups":true,"cgroup_include":["/invalid["]}`), 0600)
	require.NoError(t, err)
	svc := isolatedSysmonService(t, dir)
	require.NoError(t, svc.Start(t.Context()))
	require.True(t, svc.IsEnabled())
	require.True(t, svc.config.CollectMemory)
	require.False(t, svc.config.CollectCgroups)
}

func TestInvalidLocalCgroupScopeCannotBlockGatewayDisable(t *testing.T) {
	dir := t.TempDir()
	svc := isolatedSysmonService(t, dir)
	require.NoError(t, svc.ApplyRemoteConfig(sysmon.Config{Enabled: true, CollectMemory: true}))
	require.True(t, svc.IsEnabled())
	require.NoError(t, os.WriteFile(filepath.Join(dir, "sysmon.json"), []byte(`{"enabled":true,"collect_cgroups":true,"cgroup_limit":-1}`), 0600))
	require.NoError(t, svc.ApplyRemoteConfig(sysmon.Config{Enabled: false}))
	svc.checkConfigUpdate()
	require.False(t, svc.IsEnabled())
	require.False(t, svc.config.CollectCgroups)
}

func TestWrongTypedLocalCgroupSelectorPreservesDisableAndHostSettings(t *testing.T) {
	dir := t.TempDir()
	cache := filepath.Join(dir, "cache.json")
	local := filepath.Join(dir, "sysmon.json")
	require.NoError(t, os.WriteFile(cache, []byte(`{"enabled":true,"collect_cpu":true,"collect_memory":true}`), 0600))
	require.NoError(t, os.WriteFile(local, []byte(`{"enabled":false,"collect_cgroups":true,"cgroup_limit":"32"}`), 0600))

	svc := isolatedSysmonService(t, dir)
	require.NoError(t, svc.Start(t.Context()))
	require.False(t, svc.IsEnabled())
	require.Equal(t, "local:"+local, svc.GetConfigSource())

	// Local enabled host settings survive wrong-typed selectors without falling back to cache.
	require.NoError(t, os.WriteFile(local, []byte(`{"enabled":true,"collect_cpu":false,"collect_memory":true,"collect_cgroups":true,"cgroup_roots":"/sys/fs/cgroup"}`), 0600))
	svc2 := isolatedSysmonService(t, dir)
	require.NoError(t, svc2.Start(t.Context()))
	require.True(t, svc2.IsEnabled())
	require.False(t, svc2.config.CollectCPU)
	require.True(t, svc2.config.CollectMemory)
	require.False(t, svc2.config.CollectCgroups)

	// Gateway enable/disable and periodic refresh stay intact with wrong-typed local selectors.
	require.NoError(t, svc2.ApplyRemoteConfig(sysmon.Config{Enabled: true, CollectMemory: true}))
	require.True(t, svc2.IsEnabled())
	require.False(t, svc2.config.CollectCgroups)
	require.NoError(t, os.WriteFile(local, []byte(`{"enabled":true,"collect_cgroups":"yes","cgroup_include":123}`), 0600))
	svc2.checkConfigUpdate()
	require.True(t, svc2.IsEnabled())
	require.False(t, svc2.config.CollectCgroups)
	require.NoError(t, svc2.ApplyRemoteConfig(sysmon.Config{Enabled: false}))
	svc2.checkConfigUpdate()
	require.False(t, svc2.IsEnabled())
	require.False(t, svc2.config.CollectCgroups)

	// Cached disable survives wrong-typed cgroup selector instead of falling through to defaults.
	require.NoError(t, os.Remove(local))
	require.NoError(t, os.WriteFile(cache, []byte(`{"enabled":false,"collect_cgroups":true,"cgroup_limit":"32"}`), 0600))
	svc3 := isolatedSysmonService(t, dir)
	require.NoError(t, svc3.Start(t.Context()))
	require.False(t, svc3.IsEnabled())
	require.Equal(t, "cache:"+cache, svc3.GetConfigSource())
}

func TestReconfigureDisablingCgroupsEstablishesDockerCutoff(t *testing.T) {
	dir := t.TempDir()
	id := strings.Repeat("f", 64)
	require.NoError(t, os.WriteFile(filepath.Join(dir, "workload-identity-snapshot.path"), []byte(filepath.Join(dir, "latest.json")), 0600))
	path := filepath.Join(dir, "resource-metrics.json")

	before := time.Now().Add(-time.Second).UnixNano()
	anchor := id + ":" + strconv.FormatInt(before-100, 10)
	data, err := json.Marshal(dockerResourceSnapshot{
		ObservedAt: before + int64(100*time.Millisecond),
		Workloads: []sysmon.CgroupMetric{{
			ContainerID: id, ResetAnchor: anchor, ObservedAtUnixNano: uint64(before),
			Gauges: map[string]uint64{"pids.current": 2},
		}},
	})
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(path, data, 0600))

	collector := &fakeSysmonCollector{Collector: &stubSysmonCollector{}}
	svc := &SysmonService{
		collector: collector,
		logger:    logger.NewTestLogger(),
		configDir: dir,
		config:    &sysmon.ParsedConfig{Enabled: true, CollectCgroups: true},
	}
	require.NoError(t, svc.Reconfigure(&sysmon.ParsedConfig{Enabled: true, CollectCgroups: false}))

	collector.queued = syntheticSysmonSamples(1)
	require.Empty(t, svc.DrainMetrics()[0].Cgroups)
}

func TestRemoteCgroupConfigEnablesCachesRestoresAndDisables(t *testing.T) {
	dir := t.TempDir()
	cache := filepath.Join(dir, "cache.json")
	svc := isolatedSysmonService(t, dir)
	collector := &stubSysmonCollector{}
	svc.collector = collector

	remote := protoToSysmonConfig(&proto.SysmonConfig{
		Enabled:        true,
		SampleInterval: "15s",
		CollectMemory:  true,
		CollectCgroups: true,
		CgroupRoots:    []string{"/sys/fs/cgroup/system.slice"},
		CgroupInclude:  []string{"/system.slice/*.service"},
		CgroupExclude:  []string{"/system.slice/skip.service"},
		CgroupLimit:    16,
	})
	require.NoError(t, svc.ApplyRemoteConfig(remote))
	require.Len(t, collector.reconfigured, 1)
	got := collector.reconfigured[0]
	require.True(t, got.CollectCgroups)
	require.Equal(t, []string{"/sys/fs/cgroup/system.slice"}, got.CgroupRoots)
	require.Equal(t, []string{"/system.slice/*.service"}, got.CgroupInclude)
	require.Equal(t, []string{"/system.slice/skip.service"}, got.CgroupExclude)
	require.Equal(t, 16, got.CgroupLimit)

	// Remote cgroup settings are persisted in the cache so restarts keep collecting.
	stored, err := sysmon.LoadConfigFromFile(cache)
	require.NoError(t, err)
	assert.True(t, stored.CollectCgroups)
	assert.Equal(t, []string{"/sys/fs/cgroup/system.slice"}, stored.CgroupRoots)
	assert.Equal(t, []string{"/system.slice/*.service"}, stored.CgroupInclude)
	assert.Equal(t, []string{"/system.slice/skip.service"}, stored.CgroupExclude)
	assert.Equal(t, 16, stored.CgroupLimit)

	// A fresh service loading from cache restores the remote cgroup settings.
	restarted := isolatedSysmonService(t, dir)
	reloaded, source := restarted.loadConfig()
	require.Equal(t, "cache:"+cache, source)
	require.True(t, reloaded.CollectCgroups)
	require.Equal(t, 16, reloaded.CgroupLimit)
	require.Equal(t, []string{"/sys/fs/cgroup/system.slice"}, reloaded.CgroupRoots)

	// Refreshing without a local file preserves the remote cgroup config.
	svc.started = true
	svc.checkConfigUpdate()
	require.True(t, svc.config.CollectCgroups)
	require.Len(t, collector.reconfigured, 1)

	// Turning collect_cgroups off remotely disables collection and updates cache.
	disabledRemote := protoToSysmonConfig(&proto.SysmonConfig{
		Enabled:        true,
		SampleInterval: "15s",
		CollectMemory:  true,
		CollectCgroups: false,
	})
	require.NoError(t, svc.ApplyRemoteConfig(disabledRemote))
	require.Len(t, collector.reconfigured, 2)
	require.False(t, collector.reconfigured[1].CollectCgroups)
	stored, err = sysmon.LoadConfigFromFile(cache)
	require.NoError(t, err)
	assert.False(t, stored.CollectCgroups)
	assert.Empty(t, stored.CgroupRoots)
}

func TestInvalidRemoteCgroupConfigFailsSafeWithoutBreakingHostMetrics(t *testing.T) {
	dir := t.TempDir()
	cache := filepath.Join(dir, "cache.json")
	svc := isolatedSysmonService(t, dir)
	collector := &stubSysmonCollector{}
	svc.collector = collector

	invalid := protoToSysmonConfig(&proto.SysmonConfig{
		Enabled:        true,
		SampleInterval: "10s",
		CollectMemory:  true,
		CollectCgroups: true,
		CgroupRoots:    []string{"/etc/passwd"},
		CgroupLimit:    16,
	})
	require.NoError(t, svc.ApplyRemoteConfig(invalid))
	require.Len(t, collector.reconfigured, 1)
	require.True(t, collector.reconfigured[0].CollectMemory)
	require.False(t, collector.reconfigured[0].CollectCgroups)

	stored, err := sysmon.LoadConfigFromFile(cache)
	require.NoError(t, err)
	assert.False(t, stored.CollectCgroups)
	assert.Empty(t, stored.CgroupRoots)
}

func TestRemoteCgroupPromotionUpdatesCacheWhenEffectiveConfigMatchesLocal(t *testing.T) {
	dir := t.TempDir()
	cache := filepath.Join(dir, "cache.json")
	local := filepath.Join(dir, "sysmon.json")
	require.NoError(t, os.WriteFile(local, []byte(`{"enabled":false,"collect_cgroups":true,"cgroup_roots":["/sys/fs/cgroup/system.slice"],"cgroup_limit":8}`), 0600))
	svc := isolatedSysmonService(t, dir)
	collector := &stubSysmonCollector{}
	svc.collector = collector

	base := sysmon.Config{Enabled: true, CollectMemory: true, SampleInterval: "10s"}
	require.NoError(t, svc.ApplyRemoteConfig(base))
	require.Len(t, collector.reconfigured, 1)
	require.True(t, collector.reconfigured[0].CollectCgroups)
	require.Equal(t, 8, collector.reconfigured[0].CgroupLimit)

	stored, err := sysmon.LoadConfigFromFile(cache)
	require.NoError(t, err)
	assert.False(t, stored.CollectCgroups)

	// Promoting the same cgroup scope to the remote profile caches it without
	// requiring a redundant collector reconfigure.
	promoted := base
	promoted.CollectCgroups = true
	promoted.CgroupRoots = []string{"/sys/fs/cgroup/system.slice"}
	promoted.CgroupLimit = 8
	require.NoError(t, svc.ApplyRemoteConfig(promoted))
	require.Len(t, collector.reconfigured, 1)

	stored, err = sysmon.LoadConfigFromFile(cache)
	require.NoError(t, err)
	assert.True(t, stored.CollectCgroups)
	assert.Equal(t, 8, stored.CgroupLimit)
	assert.Equal(t, []string{"/sys/fs/cgroup/system.slice"}, stored.CgroupRoots)
}
