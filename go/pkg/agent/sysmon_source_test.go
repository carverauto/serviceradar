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
	"github.com/stretchr/testify/require"
)

func sourceTrial(t *testing.T, observed time.Time) (*SysmonService, *fakeSysmonCollector) {
	t.Helper()
	dir := t.TempDir()
	id := strings.Repeat("a", 64)
	stamp := observed.UnixNano()
	data, err := json.Marshal(dockerResourceSnapshot{
		ObservedAt: stamp + 1,
		Workloads: []sysmon.CgroupMetric{{
			ContainerID: id, ResetAnchor: id + ":" + strconv.FormatInt(stamp-1, 10),
			ObservedAtUnixNano: uint64(stamp), Gauges: map[string]uint64{"pids.current": 4},
		}},
	})
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(filepath.Join(dir, "workload-identity-snapshot.path"), []byte(filepath.Join(dir, "latest.json")), 0600))
	require.NoError(t, os.WriteFile(filepath.Join(dir, "resource-metrics.json"), data, 0600))
	c := &fakeSysmonCollector{Collector: &stubSysmonCollector{}}
	return &SysmonService{collector: c, logger: logger.NewTestLogger(), configDir: dir, config: &sysmon.ParsedConfig{Enabled: true}}, c
}

func TestDockerSnapshotAfterBufferedCgroups(t *testing.T) {
	for _, tc := range []struct {
		name  string
		mixed bool
	}{{"mixed drain", true}, {"next host drain", false}} {
		t.Run(tc.name, func(t *testing.T) {
			observed := time.Now().Add(-time.Minute)
			s, c := sourceTrial(t, observed)
			s.dockerCutoff = observed.Add(-time.Second).UnixNano()
			c.queued = syntheticSysmonSamples(1)
			// The group was sampled before the switch even though the host
			// sample completed later. Preserve its own observation time.
			c.queued[0].Cgroups = []sysmon.CgroupMetric{{
				Path: "/old.slice", ObservedAtUnixNano: uint64(observed.Add(-time.Minute).UnixNano()),
			}}
			if tc.mixed {
				c.queued = append(c.queued, syntheticSysmonSamples(1)...)
			}
			drained := s.DrainMetrics()
			require.Equal(t, "/old.slice", drained[0].Cgroups[0].Path)
			if !tc.mixed {
				require.Zero(t, s.lastDockerObservation)
				c.queued = syntheticSysmonSamples(1)
				drained = s.DrainMetrics()
			}
			rows := drained[len(drained)-1].Cgroups
			require.Len(t, rows, 1)
			require.Equal(t, uint64(observed.UnixNano()), rows[0].ObservedAtUnixNano)
			require.Equal(t, uint64(4), rows[0].Gauges["pids.current"])
			c.queued = syntheticSysmonSamples(1)
			require.Empty(t, s.DrainMetrics()[0].Cgroups)
		})
	}
}

func TestDisabledDrainRecordsCoverageAndReenableRejectsDisabledInterval(t *testing.T) {
	observed := time.Now().Add(-time.Minute)
	s, c := sourceTrial(t, observed)
	s.config = &sysmon.ParsedConfig{Enabled: false}
	prior := observed.Add(-time.Minute)
	c.queued = syntheticSysmonSamples(1)
	c.queued[0].Timestamp = prior.UTC().Format(time.RFC3339Nano)
	c.queued[0].Cgroups = []sysmon.CgroupMetric{{Path: "/old.slice"}}
	require.Len(t, s.DrainMetrics()[0].Cgroups, 1)
	require.Equal(t, prior.UnixNano(), s.dockerCutoff)

	require.NoError(t, s.Reconfigure(&sysmon.ParsedConfig{Enabled: true, CollectMemory: true}))
	c.queued = syntheticSysmonSamples(1)
	drained := s.DrainMetrics()
	require.Empty(t, drained[0].Cgroups)
	require.NotEmpty(t, drained[0].CPUs)
}
