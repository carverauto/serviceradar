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
	"math"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent/snmp"
	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
)

// buildSNMPMetricBatch builds the SNMP metric envelope for results.
func buildSNMPMetricBatch(results []snmpMetricResult, ctx metricEnvelopeContext) (*metricpb.MetricBatch, error) {
	batch := &metricpb.MetricBatch{
		SchemaVersion: metricEnvelopeSchemaVersion,
		Resource: metricResource(
			ctx.AgentID, ctx.GatewayID, ctx.Partition, "snmp", "snmp", "", "", ctx.KvStoreID,
		),
		IngestIdentity: metricIngest(
			"snmp-metrics", "agent-snmp", ctx.AgentID, ctx.GatewayID,
		),
		EmittedAtUnixNano: uint64(time.Now().UnixNano()),
		Metrics:           make([]*metricpb.Metric, 0, len(results)),
	}

	for _, result := range results {
		value, numeric := numericMetricValue(result.Value)
		raw := rawMetricValue(result.RawValue, result.Value)

		// A string-typed OID - a software version, a node role, a service name -
		// is a legal SNMP reading with no float representation, and it used to be
		// discarded right here. That left it with nowhere to land at all, since
		// timeseries_metrics.value is NOT NULL double precision. It now rides
		// through carrying value 0 plus an explicit marker, and the consumer
		// routes marked points to device_snmp_facts while keeping them OUT of the
		// time series. A reading with neither a number nor a raw string is still
		// genuinely nothing to record.
		if !numeric && raw == "" {
			continue
		}

		observedAt := timeToUnixNano(result.Timestamp, time.Now())
		kind := metricKind(result.Kind, result.DataType, result.Delta)

		point := &metricpb.MetricPoint{
			Value:              value,
			RawValue:           metricUTF8(raw),
			RawValueType:       metricValueType(result.RawValue, result.Value),
			ObservedAtUnixNano: observedAt,
			ResetAnchor:        metricUTF8(result.ResetAnchor),
			IfIndex:            int32Value(result.IfIndex),
			InterfaceUid:       metricUTF8(result.InterfaceUID),
			// Attributes feed the consumer's series-key tags, so keep them limited to
			// real series identity. The OID is metadata-only and must not fork the
			// series per OID, so it lives in point.Metadata (excluded from the series
			// key on both the row and sample/anomaly paths) instead.
			Attributes: entries(map[string]string{
				"target": result.Target,
				"host":   result.Host,
			}),
			Metadata: entries(snmpPointMetadata(result, numeric)),
		}

		metric := &metricpb.Metric{
			Name:         metricUTF8(result.Metric),
			MetricType:   "snmp",
			Kind:         kind,
			Temporality:  metricTemporality(result.Temporality, result.Delta, kind),
			IsMonotonic:  metricIsMonotonic(result, kind),
			Unit:         metricUTF8(result.Unit),
			Scale:        result.Scale,
			CounterWidth: metricCounterWidth(result.CounterWidth, kind),
			Points:       []*metricpb.MetricPoint{point},
			Tags:         snmpSeriesTags(result),
			Metadata: entries(map[string]string{
				"data_type": result.DataType,
				"oid":       result.OID,
			}),
		}

		if result.Host != "" {
			metric.Metadata = append(metric.Metadata, &metricpb.StringMapEntry{Key: "target_device_ip", Value: metricUTF8(result.Host)})
		}

		batch.Metrics = append(batch.Metrics, metric)
	}

	if len(batch.Metrics) == 0 {
		return nil, errSnmpNoMetricPoints
	}

	return batch, nil
}

// Keep walked rows distinct without labeling a disk, pool or sensor as a port.
// Existing interface series retain their original tags. The full OID stays
// in metadata, including when a counter switches to its high-capacity OID.
func snmpSeriesTags(result snmpMetricResult) []*metricpb.StringMapEntry {
	tags := map[string]string{"target": result.Target, "host": result.Host}
	if result.InterfaceUID != "" {
		tags["interface_uid"] = result.InterfaceUID
	} else if result.OIDIndex != "" {
		tags["oid_index"] = result.OIDIndex
	}
	if result.SensorIndex != "" {
		tags["sensor_index"] = result.SensorIndex
	}
	return entries(tags)
}

// snmpPointMetadata preserves the raw walk suffix for fact consumers even
// when snmpSeriesTags uses interface identity. TimeseriesSeriesKey ignores
// metadata, so markers such as non_numeric stay here to avoid splitting series.
func snmpPointMetadata(result snmpMetricResult, numeric bool) map[string]string {
	metadata := map[string]string{
		"oid":       result.OID,
		"oid_index": result.OIDIndex,
	}

	if result.ProfileID != "" {
		metadata["snmp_profile_id"] = result.ProfileID
	}

	if result.HostName != "" {
		metadata["host_name"] = result.HostName
	}

	if result.Error != "" {
		metadata["error"] = result.Error
	}

	if result.SysUpTime != nil {
		metadata["sys_up_time"] = strconv.FormatUint(uint64(*result.SysUpTime), 10)
	}

	if powerMeta, ok := snmp.ClassifyPowerOID(result.OID); ok {
		metadata["telemetry_class"] = "power"
		metadata["power_vendor"] = powerMeta.Vendor
		metadata["power_subsystem"] = powerMeta.Subsystem
		metadata["power_phase"] = powerMeta.Phase
		metadata["power_unit"] = powerMeta.Unit
	}

	if result.IfCounterDiscontinuityTime != nil {
		metadata["if_counter_discontinuity_time"] = strconv.FormatUint(uint64(*result.IfCounterDiscontinuityTime), 10)
	}

	if !numeric {
		metadata["non_numeric"] = "true"
	} else if result.MaxCounterRatePerSecond > 0 &&
		!math.IsNaN(result.MaxCounterRatePerSecond) &&
		!math.IsInf(result.MaxCounterRatePerSecond, 0) {
		metadata["max_counter_rate_per_second"] = strconv.FormatFloat(result.MaxCounterRatePerSecond, 'f', -1, 64)
	}

	for k, v := range result.ExtraMetadata {
		if k != "" && v != "" {
			if _, exists := metadata[k]; !exists {
				metadata[k] = v
			}
		}
	}

	return metadata
}

func metricTemporality(temporality string, delta bool, kind metricpb.MetricKind) metricpb.MetricTemporality {
	switch strings.ToLower(strings.TrimSpace(temporality)) {
	case "delta":
		return metricpb.MetricTemporality_METRIC_TEMPORALITY_DELTA
	case "cumulative":
		return metricpb.MetricTemporality_METRIC_TEMPORALITY_CUMULATIVE
	}

	if delta {
		return metricpb.MetricTemporality_METRIC_TEMPORALITY_DELTA
	}

	if kind == metricpb.MetricKind_METRIC_KIND_SUM {
		return metricpb.MetricTemporality_METRIC_TEMPORALITY_CUMULATIVE
	}

	return metricpb.MetricTemporality_METRIC_TEMPORALITY_UNSPECIFIED
}

func metricIsMonotonic(result snmpMetricResult, kind metricpb.MetricKind) bool {
	if result.IsMonotonic {
		return true
	}

	return kind == metricpb.MetricKind_METRIC_KIND_SUM &&
		!result.Delta &&
		strings.Contains(strings.ToLower(result.DataType), "counter")
}

func metricCounterWidth(width int, kind metricpb.MetricKind) uint32 {
	if width > 0 {
		return uint32(width)
	}

	if kind == metricpb.MetricKind_METRIC_KIND_SUM {
		return 64
	}

	return 0
}
