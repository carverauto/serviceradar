// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package agent

import (
	"strconv"

	"github.com/carverauto/serviceradar/go/pkg/sysmon"
	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
)

// Keep host attribution on the sysmon resource. Names describe the workload,
// while only the kernel path or full container ID identifies the series.
// ResetAnchor belongs to the observation so recreating a slice resets its
// counter baseline without permanently adding a series per restart.
func sysmonWorkloadMetrics(rows []sysmon.CgroupMetric, observedAt uint64) []*metricpb.Metric {
	if len(rows) == 0 {
		return nil
	}
	// Both collectors use this closed vocabulary. A snapshot cannot introduce a
	// metric name, override a unit or change a gauge to a cumulative counter.
	var workloadFields = [...]struct {
		name    string
		unit    string
		counter bool
	}{
		{"cpu.usage_usec", "us", true},
		{"cpu.user_usec", "us", true},
		{"cpu.system_usec", "us", true},
		{"memory.current", "By", false},
		{"memory.anon", "By", false},
		{"memory.file", "By", false},
		{"memory.pgfault", "{fault}", true},
		{"memory.pgmajfault", "{fault}", true},
		{"pids.current", "{task}", false},
		{"io.rbytes", "By", true},
		{"io.wbytes", "By", true},
		{"io.rios", "{operation}", true},
		{"io.wios", "{operation}", true},
	}

	var metrics [len(workloadFields)]*metricpb.Metric
	for _, row := range rows {
		if row.ResetAnchor == "" || (row.Path == "" && row.ContainerID == "") {
			continue
		}
		at := row.ObservedAtUnixNano
		if at == 0 {
			if row.Path == "" {
				continue
			}
			at = observedAt
		}
		tags := map[string]string{"cgroup_path": row.Path, "container_id": row.ContainerID}
		attrs := entries(tags)
		meta := entries(map[string]string{"slice": row.Slice, "pod_uid": row.PodUID,
			"container_name": row.ContainerName, "compose_project": row.ComposeProject, "compose_service": row.ComposeService})
		for i, field := range workloadFields {
			values := row.Gauges
			if field.counter {
				values = row.Counters
			}
			value, ok := values[field.name]
			if !ok {
				continue
			}
			if metrics[i] == nil {
				m := &metricpb.Metric{Name: "workload." + field.name, MetricType: "sysmon.workload",
					Kind: metricpb.MetricKind_METRIC_KIND_GAUGE, Unit: field.unit}
				if field.counter {
					m.Kind = metricpb.MetricKind_METRIC_KIND_SUM
					m.Temporality = metricpb.MetricTemporality_METRIC_TEMPORALITY_CUMULATIVE
					m.IsMonotonic = true
					m.CounterWidth = 64
				}
				metrics[i] = m
			}
			metrics[i].Points = append(metrics[i].Points, &metricpb.MetricPoint{
				Value: float64(value), RawValue: strconv.FormatUint(value, 10), RawValueType: metricpb.MetricValueType_METRIC_VALUE_TYPE_UINT64,
				ObservedAtUnixNano: at, ResetAnchor: row.ResetAnchor, Attributes: attrs, Metadata: meta,
			})
		}
	}
	var result []*metricpb.Metric
	for _, m := range metrics {
		if m != nil {
			result = append(result, m)
		}
	}
	return result
}
