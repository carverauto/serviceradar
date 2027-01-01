/*
 * Copyright 2026 Carver Automation Corporation.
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

package agent

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/sysmon"
	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
)

// buildSysmonMetricBatch is the canonical sysmon metric envelope of samples.
func buildSysmonMetricBatch(samples []*sysmon.MetricSample, ctx metricEnvelopeContext) (*metricpb.MetricBatch, error) {
	sample := firstSysmonMetricSample(samples)
	if sample == nil {
		return nil, errSysmonSampleBatchEmpty
	}

	batch := &metricpb.MetricBatch{
		SchemaVersion: metricEnvelopeSchemaVersion,
		Resource: metricResource(
			firstMetricNonEmpty(sample.AgentID, ctx.AgentID),
			ctx.GatewayID,
			firstMetricNonEmpty(ptrString(sample.Partition), ctx.Partition),
			"sysmon",
			"sysmon",
			sample.HostID,
			sample.HostIP,
			ctx.KvStoreID,
		),
		IngestIdentity: metricIngest(
			"sysmon-metrics",
			"agent-sysmon",
			firstMetricNonEmpty(sample.AgentID, ctx.AgentID),
			ctx.GatewayID,
		),
		EmittedAtUnixNano: uint64(time.Now().UnixNano()),
	}

	for _, sample := range samples {
		if sample == nil {
			continue
		}

		observedAt := parseMetricTimeNano(sample.Timestamp, time.Now())
		batch.Metrics = append(batch.Metrics, sysmonCPUMetrics(sample, observedAt)...)
		batch.Metrics = append(batch.Metrics, sysmonMemoryMetrics(sample, observedAt)...)
		batch.Metrics = append(batch.Metrics, sysmonDiskMetrics(sample, observedAt)...)
		batch.Metrics = append(batch.Metrics, sysmonNetworkMetrics(sample, observedAt)...)
		batch.Metrics = append(batch.Metrics, sysmonProcessMetrics(sample, observedAt)...)
		batch.Metrics = append(batch.Metrics, sysmonWorkloadMetrics(sample.Cgroups, observedAt)...)
	}

	if len(batch.Metrics) == 0 {
		return nil, errSysmonNoScalarMetrics
	}

	return batch, nil
}

func firstSysmonMetricSample(samples []*sysmon.MetricSample) *sysmon.MetricSample {
	for _, sample := range samples {
		if sample != nil {
			return sample
		}
	}

	return nil
}

func sysmonCPUMetrics(sample *sysmon.MetricSample, observedAt uint64) []*metricpb.Metric {
	metrics := make([]*metricpb.Metric, 0, len(sample.CPUs)+len(sample.Clusters))

	for _, cpu := range sample.CPUs {
		metrics = append(metrics, gaugeMetric(
			"cpu.usage_percent",
			"sysmon.cpu",
			"%",
			cpu.UsagePercent,
			observedAt,
			map[string]string{
				"core_id": strconv.Itoa(int(cpu.CoreID)),
				"label":   cpu.Label,
				"cluster": cpu.Cluster,
			},
		))

		if cpu.FrequencyHz > 0 {
			metrics = append(metrics, gaugeMetric(
				"cpu.frequency_hz",
				"sysmon.cpu",
				"Hz",
				cpu.FrequencyHz,
				observedAt,
				map[string]string{
					"core_id": strconv.Itoa(int(cpu.CoreID)),
					"label":   cpu.Label,
					"cluster": cpu.Cluster,
				},
			))
		}
	}

	for _, cluster := range sample.Clusters {
		if cluster.FrequencyHz <= 0 {
			continue
		}

		metrics = append(metrics, gaugeMetric(
			"cpu.cluster.frequency_hz",
			"sysmon.cpu",
			"Hz",
			cluster.FrequencyHz,
			observedAt,
			map[string]string{"cluster": cluster.Name},
		))
	}

	return metrics
}

func sysmonMemoryMetrics(sample *sysmon.MetricSample, observedAt uint64) []*metricpb.Metric {
	if sample.Memory.TotalBytes == 0 {
		return nil
	}

	tags := map[string]string{
		"used_bytes":     strconv.FormatUint(sample.Memory.UsedBytes, 10),
		"total_bytes":    strconv.FormatUint(sample.Memory.TotalBytes, 10),
		"buffered_bytes": strconv.FormatUint(sample.Memory.BufferedBytes, 10),
		"cached_bytes":   strconv.FormatUint(sample.Memory.CachedBytes, 10),
		"free_bytes":     strconv.FormatUint(sample.Memory.FreeBytes, 10),
	}
	if sample.Memory.AvailableBytes > 0 {
		tags["available_bytes"] = strconv.FormatUint(sample.Memory.AvailableBytes, 10)
	}
	if sample.Memory.SwapTotalBytes > 0 || sample.Memory.SwapUsedBytes > 0 {
		tags["swap_used_bytes"] = strconv.FormatUint(sample.Memory.SwapUsedBytes, 10)
		tags["swap_total_bytes"] = strconv.FormatUint(sample.Memory.SwapTotalBytes, 10)
	}

	return []*metricpb.Metric{
		gaugeMetric(
			"memory.used_percent",
			"sysmon.memory",
			"%",
			float64(sample.Memory.UsedBytes)*100.0/float64(sample.Memory.TotalBytes),
			observedAt,
			tags,
		),
	}
}

func sysmonDiskMetrics(sample *sysmon.MetricSample, observedAt uint64) []*metricpb.Metric {
	metrics := make([]*metricpb.Metric, 0, len(sample.Disks))

	for _, disk := range sample.Disks {
		if disk.TotalBytes == 0 {
			continue
		}

		metrics = append(metrics, gaugeMetric(
			"disk.used_percent",
			"sysmon.disk",
			"%",
			float64(disk.UsedBytes)*100.0/float64(disk.TotalBytes),
			observedAt,
			map[string]string{
				"mount_point": disk.MountPoint,
				"used_bytes":  strconv.FormatUint(disk.UsedBytes, 10),
				"total_bytes": strconv.FormatUint(disk.TotalBytes, 10),
			},
		))
	}

	return metrics
}

func sysmonNetworkMetrics(sample *sysmon.MetricSample, observedAt uint64) []*metricpb.Metric {
	metrics := make([]*metricpb.Metric, 0, len(sample.Network)*4)

	for _, network := range sample.Network {
		// One inventory observation per interface sample, outside the series tags.
		received := networkCounter(network, "network.bytes_recv", "By", network.BytesRecv, observedAt)
		if network.IfIndex > 0 && network.Kind != "" {
			received.Points[0].Metadata = entries(map[string]string{
				"interface_kind": network.Kind,
				"oper_state":     network.OperState,
				"interface_mac":  network.MAC,
			})
		}
		metrics = append(metrics,
			networkCounter(network, "network.bytes_sent", "By", network.BytesSent, observedAt),
			received,
			networkCounter(network, "network.packets_sent", "{packet}", network.PacketsSent, observedAt),
			networkCounter(network, "network.packets_recv", "{packet}", network.PacketsRecv, observedAt),
		)
	}

	return metrics
}

func sysmonProcessMetrics(sample *sysmon.MetricSample, observedAt uint64) []*metricpb.Metric {
	metrics := make([]*metricpb.Metric, 0, 3)
	metrics = append(metrics,
		gaugeMetric("process.count", "sysmon.process", "{process}", float64(sysmonProcessCount(sample)), observedAt, nil),
	)

	if len(sample.Processes) == 0 {
		return metrics
	}

	cpu := &metricpb.Metric{
		Name:       metricUTF8("process.cpu_usage"),
		MetricType: metricUTF8("sysmon.process"),
		Kind:       metricpb.MetricKind_METRIC_KIND_GAUGE,
		Unit:       metricUTF8("%"),
		Points:     make([]*metricpb.MetricPoint, 0, len(sample.Processes)),
	}

	memory := &metricpb.Metric{
		Name:       metricUTF8("process.memory_usage"),
		MetricType: metricUTF8("sysmon.process"),
		Kind:       metricpb.MetricKind_METRIC_KIND_GAUGE,
		Unit:       metricUTF8("By"),
		Points:     make([]*metricpb.MetricPoint, 0, len(sample.Processes)),
	}

	for _, process := range sample.Processes {
		attrs := processAttributes(process)
		seriesHint := processSeriesHint(process)

		cpu.Points = append(cpu.Points, &metricpb.MetricPoint{
			Value:              float64(process.CPUUsage),
			RawValue:           metricUTF8(strconv.FormatFloat(float64(process.CPUUsage), 'f', -1, 64)),
			RawValueType:       metricpb.MetricValueType_METRIC_VALUE_TYPE_DOUBLE,
			ObservedAtUnixNano: observedAt,
			SeriesIdentityHint: seriesHint,
			Attributes:         entries(attrs),
		})

		memory.Points = append(memory.Points, &metricpb.MetricPoint{
			Value:              float64(process.MemoryUsage),
			RawValue:           metricUTF8(strconv.FormatUint(process.MemoryUsage, 10)),
			RawValueType:       metricpb.MetricValueType_METRIC_VALUE_TYPE_UINT64,
			ObservedAtUnixNano: observedAt,
			SeriesIdentityHint: seriesHint,
			Attributes:         entries(attrs),
		})
	}

	metrics = append(metrics, cpu, memory)

	return metrics
}

func sysmonProcessCount(sample *sysmon.MetricSample) int {
	if sample.ProcessCount > 0 {
		return sample.ProcessCount
	}

	return len(sample.Processes)
}

func processAttributes(process sysmon.ProcessMetric) map[string]string {
	return map[string]string{
		"pid":        strconv.FormatUint(uint64(process.PID), 10),
		"name":       process.Name,
		"status":     process.Status,
		"start_time": process.StartTime,
	}
}

func processSeriesHint(process sysmon.ProcessMetric) string {
	return metricUTF8(fmt.Sprintf("process:%d:%s", process.PID, strings.TrimSpace(process.Name)))
}

func gaugeMetric(name, metricType, unit string, value float64, observedAt uint64, attrs map[string]string) *metricpb.Metric {
	return &metricpb.Metric{
		Name:        metricUTF8(name),
		MetricType:  metricUTF8(metricType),
		Kind:        metricpb.MetricKind_METRIC_KIND_GAUGE,
		Temporality: metricpb.MetricTemporality_METRIC_TEMPORALITY_UNSPECIFIED,
		Unit:        metricUTF8(unit),
		Points: []*metricpb.MetricPoint{{
			Value:              value,
			RawValue:           metricUTF8(strconv.FormatFloat(value, 'f', -1, 64)),
			RawValueType:       metricpb.MetricValueType_METRIC_VALUE_TYPE_DOUBLE,
			ObservedAtUnixNano: observedAt,
			Attributes:         entries(attrs),
		}},
	}
}

func networkCounter(network sysmon.NetworkMetric, name, unit string, value, observedAt uint64) *metricpb.Metric {
	return &metricpb.Metric{
		Name:         metricUTF8(name),
		MetricType:   metricUTF8(sysmonNetworkMetricType),
		Kind:         metricpb.MetricKind_METRIC_KIND_SUM,
		Temporality:  metricpb.MetricTemporality_METRIC_TEMPORALITY_CUMULATIVE,
		IsMonotonic:  true,
		Unit:         metricUTF8(unit),
		CounterWidth: 64,
		Points: []*metricpb.MetricPoint{{
			Value:              float64(value),
			RawValue:           metricUTF8(strconv.FormatUint(value, 10)),
			RawValueType:       metricpb.MetricValueType_METRIC_VALUE_TYPE_UINT64,
			ObservedAtUnixNano: observedAt,
			IfIndex:            network.IfIndex,
			Attributes:         entries(map[string]string{"interface": network.Interface}),
		}},
	}
}
