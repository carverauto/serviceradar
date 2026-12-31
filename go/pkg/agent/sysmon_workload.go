// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package agent

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/sysmon"
)

const (
	workloadSnapshotBytes = 1 << 20
	workloadSnapshotTTL   = 5 * time.Minute
)

var errInvalidWorkloadSnapshot = errors.New("invalid workload resource snapshot")

type dockerResourceSnapshot struct {
	ObservedAt int64                 `json:"observed_at_unix_nano"`
	Workloads  []sysmon.CgroupMetric `json:"workloads"`
}

// The Workload Identity add-on owns the socket. Opting into Docker metrics
// produces this separate, atomic snapshot alongside its inventory file.
func readDockerResources(path string, last, cutoff int64, now time.Time) ([]sysmon.CgroupMetric, int64, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return nil, last, err
	}
	if !info.Mode().IsRegular() || info.Size() > workloadSnapshotBytes {
		return nil, last, errInvalidWorkloadSnapshot
	}
	file, err := os.Open(path)
	if err != nil {
		return nil, last, err
	}
	defer func() { _ = file.Close() }()
	data, err := io.ReadAll(io.LimitReader(file, workloadSnapshotBytes+1))
	if err != nil {
		return nil, last, err
	}
	var snapshot dockerResourceSnapshot
	if len(data) > workloadSnapshotBytes || json.Unmarshal(data, &snapshot) != nil || len(snapshot.Workloads) > sysmon.MaxCgroupLimit {
		return nil, last, errInvalidWorkloadSnapshot
	}
	oldest := now.Add(-workloadSnapshotTTL).UnixNano()
	if oldest <= 0 || snapshot.ObservedAt <= last || snapshot.ObservedAt <= cutoff || snapshot.ObservedAt < oldest || snapshot.ObservedAt > now.UnixNano() {
		return nil, last, nil
	}
	seen := make(map[string]bool, len(snapshot.Workloads))
	rows := make([]sysmon.CgroupMetric, 0, len(snapshot.Workloads))
	for i := range snapshot.Workloads {
		w := &snapshot.Workloads[i]
		if seen[w.ContainerID] || !validDockerWorkload(w, oldest, snapshot.ObservedAt) {
			return nil, last, errInvalidWorkloadSnapshot
		}
		seen[w.ContainerID] = true
		if cutoff > 0 && w.ObservedAtUnixNano <= uint64(cutoff) {
			continue
		}
		if len(w.Counters)+len(w.Gauges) == 0 {
			continue
		}
		rows = append(rows, *w)
	}
	return rows, snapshot.ObservedAt, nil
}

func validDockerWorkload(w *sysmon.CgroupMetric, oldest, completed int64) bool {
	if oldest <= 0 || completed < oldest || w.ObservedAtUnixNano == 0 || w.ObservedAtUnixNano < uint64(oldest) || w.ObservedAtUnixNano > uint64(completed) {
		return false
	}
	if len(w.ContainerID) != 64 || w.Path != "" || w.Slice != "" || w.PodUID != "" || len(w.ContainerName) > 255 || len(w.ComposeProject) > 255 || len(w.ComposeService) > 255 {
		return false
	}
	if _, err := hex.DecodeString(w.ContainerID); err != nil {
		return false
	}
	id, stamp, ok := strings.Cut(w.ResetAnchor, ":")
	start, err := strconv.ParseInt(stamp, 10, 64)
	return ok && id == w.ContainerID && err == nil && start > 0 && uint64(start) <= w.ObservedAtUnixNano
}

func (s *SysmonService) advanceDockerCutoffLocked(ts int64) {
	if ts > s.dockerCutoff {
		s.dockerCutoff = ts
	}
}

func (s *SysmonService) recordCgroupCutoffLocked(prev, next *sysmon.ParsedConfig) {
	// A Docker scan may span an interval where sysmon was disabled or
	// cgroups owned coverage. Only rows observed after the switch qualify.
	if prev == nil {
		return
	}
	if next == nil || !next.Enabled || (!next.CollectCgroups && (!prev.Enabled || prev.CollectCgroups)) {
		s.advanceDockerCutoffLocked(time.Now().UnixNano())
	}
}

// Record coverage even when the service has since been disabled. A late
// drain must not discard fresh Docker data collected after the switch.
func (s *SysmonService) dockerSampleIndexLocked(samples []*sysmon.MetricSample, now time.Time) int {
	index := -1
	for i, sample := range samples {
		if sample == nil {
			continue
		}
		if len(sample.Cgroups) == 0 {
			index = i
			continue
		}

		index = -1
		for _, group := range sample.Cgroups {
			at := group.ObservedAtUnixNano
			if at == 0 {
				at = parseMetricTimeNano(sample.Timestamp, now)
			}
			if at <= uint64(now.UnixNano()) {
				s.advanceDockerCutoffLocked(int64(at))
			}
		}
	}
	return index
}

// Drain hands ownership to the edge queue. A retry reuses the original sample
// and timestamp. Never mutate a sample that Latest may still be serving.
func (s *SysmonService) appendDockerResources(samples []*sysmon.MetricSample) {
	now := time.Now()
	index := s.dockerSampleIndexLocked(samples, now)
	if s.config == nil || !s.config.Enabled || s.config.CollectCgroups || index < 0 {
		return
	}
	path := filepath.Join(filepath.Dir(workloadSnapshotPath(s.configDir)), "resource-metrics.json")
	rows, stamp, err := readDockerResources(path, s.lastDockerObservation, s.dockerCutoff, now)
	if err != nil {
		if !errors.Is(err, os.ErrNotExist) {
			s.logger.Warn().Err(err).Msg("Skipping Docker resource snapshot")
		}
		return
	}
	s.lastDockerObservation = stamp
	if len(rows) == 0 {
		return
	}
	sample := *samples[index]
	sample.Cgroups = rows
	samples[index] = &sample
}

// withCgroups returns a copy of config with its five cgroup fields replaced by
// those from src.
func withCgroups(config, src sysmon.Config) sysmon.Config {
	config.CollectCgroups = src.CollectCgroups
	config.CgroupRoots = src.CgroupRoots
	config.CgroupInclude = src.CgroupInclude
	config.CgroupExclude = src.CgroupExclude
	config.CgroupLimit = src.CgroupLimit
	return config
}

// resolveRemoteCgroups applies the remote profile's cgroup configuration when
// enabled remotely, or falls back to an explicit local sysmon.json opt-in when
// the remote profile leaves collect_cgroups false. Both inputs should already
// have passed validateCgroups.
func resolveRemoteCgroups(remote, local sysmon.Config) sysmon.Config {
	if remote.CollectCgroups {
		return remote
	}
	if local.CollectCgroups {
		return withCgroups(remote, local)
	}
	return remote
}

// Invalid workload selectors must never suppress host sampling or prevent the
// gateway from disabling sysmon. Validate this optional portion independently
// from host settings so malformed remote, local, or cached selectors simply
// disable cgroup collection with a warning.
func (s *SysmonService) validateCgroups(cfg sysmon.Config, source string) sysmon.Config {
	err := cfg.CgroupDecodeError()
	if err == nil && cfg.CollectCgroups {
		scope := withCgroups(sysmon.Config{}, cfg)
		_, err = scope.Parse()
	}
	if err != nil {
		s.logger.Warn().Err(err).Str("source", source).Msg("Ignoring invalid cgroup settings")
		return withCgroups(cfg, sysmon.Config{})
	}
	return cfg
}
