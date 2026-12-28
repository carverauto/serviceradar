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
	"strconv"
	"time"

	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
)

// buildICMPMetricBatch builds the ICMP check metric envelope for results.
func buildICMPMetricBatch(results []icmpCheckResult, ctx metricEnvelopeContext) (*metricpb.MetricBatch, error) {
	batch := &metricpb.MetricBatch{
		SchemaVersion: metricEnvelopeSchemaVersion,
		Resource: metricResource(
			ctx.AgentID, ctx.GatewayID, ctx.Partition, "icmp_checks", "icmp", "", "", ctx.KvStoreID,
		),
		IngestIdentity: metricIngest(
			"icmp-metrics", "agent-icmp", ctx.AgentID, ctx.GatewayID,
		),
		EmittedAtUnixNano: uint64(time.Now().UnixNano()),
		Metrics: []*metricpb.Metric{
			icmpMetric("icmp_response_time_ns", "ns"),
			icmpMetric("icmp_packet_loss", "1"),
			icmpMetric("icmp_available", "1"),
		},
	}

	for _, result := range results {
		observedAt := uint64(result.Timestamp)
		if result.Timestamp <= 0 {
			observedAt = uint64(time.Now().UnixNano())
		}

		// Attributes feed the consumer's series-key tags, so keep them limited to
		// real series identity. A changing error string must not fork the series
		// per distinct error, so it lives in point.Metadata (excluded from the
		// series key on both the row and sample/anomaly paths) instead.
		attrs := map[string]string{
			"check_id":   result.CheckID,
			"check_name": result.CheckName,
			"target":     result.Target,
			"device_id":  result.DeviceID,
		}
		meta := map[string]string{
			"error": result.Error,
		}

		if result.ResponseTimeNs >= 0 {
			batch.Metrics[0].Points = append(batch.Metrics[0].Points, &metricpb.MetricPoint{
				Value:              float64(result.ResponseTimeNs),
				RawValue:           metricUTF8(strconv.FormatInt(result.ResponseTimeNs, 10)),
				RawValueType:       metricpb.MetricValueType_METRIC_VALUE_TYPE_INT64,
				ObservedAtUnixNano: observedAt,
				Attributes:         entries(attrs),
				Metadata:           entries(meta),
			})
		}

		batch.Metrics[1].Points = append(batch.Metrics[1].Points, &metricpb.MetricPoint{
			Value:              result.PacketLoss,
			RawValue:           metricUTF8(strconv.FormatFloat(result.PacketLoss, 'f', -1, 64)),
			RawValueType:       metricpb.MetricValueType_METRIC_VALUE_TYPE_DOUBLE,
			ObservedAtUnixNano: observedAt,
			Attributes:         entries(attrs),
			Metadata:           entries(meta),
		})

		availableValue := 0.0
		rawAvailable := rawBoolFalse
		if result.Available {
			availableValue = 1.0
			rawAvailable = rawBoolTrue
		}

		batch.Metrics[2].Points = append(batch.Metrics[2].Points, &metricpb.MetricPoint{
			Value:              availableValue,
			RawValue:           metricUTF8(rawAvailable),
			RawValueType:       metricpb.MetricValueType_METRIC_VALUE_TYPE_BOOL,
			ObservedAtUnixNano: observedAt,
			Attributes:         entries(attrs),
			Metadata:           entries(meta),
		})
	}

	batch.Metrics = metricsWithPoints(batch.Metrics)
	if len(batch.Metrics) == 0 {
		return nil, errICMPNoMetricPoints
	}

	return batch, nil
}

// buildMTRMetricBatch builds the MTR scalar metric envelope for results.
func buildMTRMetricBatch(results []mtrCheckResult, ctx metricEnvelopeContext) (*metricpb.MetricBatch, error) {
	batch := &metricpb.MetricBatch{
		SchemaVersion: metricEnvelopeSchemaVersion,
		Resource: metricResource(
			ctx.AgentID, ctx.GatewayID, ctx.Partition, mtrServiceName, mtrServiceType, "", "", ctx.KvStoreID,
		),
		IngestIdentity: metricIngest(
			"mtr-metrics", "agent-mtr", ctx.AgentID, ctx.GatewayID,
		),
		EmittedAtUnixNano: uint64(time.Now().UnixNano()),
		Metrics: []*metricpb.Metric{
			mtrMetric("mtr.available", "1"),
			mtrMetric("mtr.total_hops", "{hop}"),
			mtrMetric("mtr.hop.loss_percent", "%"),
			mtrMetric("mtr.hop.last_us", "us"),
			mtrMetric("mtr.hop.avg_us", "us"),
			mtrMetric("mtr.hop.min_us", "us"),
			mtrMetric("mtr.hop.max_us", "us"),
			mtrMetric("mtr.hop.stddev_us", "us"),
			mtrMetric("mtr.hop.jitter_us", "us"),
			mtrMetric("mtr.hop.jitter_worst_us", "us"),
			mtrMetric("mtr.hop.jitter_interarrival_us", "us"),
		},
	}

	for _, result := range results {
		observedAt := uint64(result.Timestamp)
		if result.Timestamp <= 0 {
			observedAt = uint64(time.Now().UnixNano())
		}

		attrs := map[string]string{
			"check_id":   result.CheckID,
			"check_name": result.CheckName,
			"target":     result.Target,
			"device_id":  result.DeviceID,
			"error":      result.Error,
		}

		pushGaugePoint(batch.Metrics[0], boolMetricValue(result.Available), observedAt, attrs)

		if result.Trace == nil {
			continue
		}

		traceAttrs := cloneMetricAttrs(attrs)
		traceAttrs["target_ip"] = result.Trace.TargetIP
		traceAttrs["protocol"] = result.Trace.Protocol
		traceAttrs["ip_version"] = strconv.Itoa(result.Trace.IPVersion)

		pushGaugePoint(batch.Metrics[1], float64(result.Trace.TotalHops), observedAt, traceAttrs)

		for _, hop := range result.Trace.Hops {
			hopAttrs := cloneMetricAttrs(traceAttrs)
			hopAttrs["hop_number"] = strconv.Itoa(hop.HopNumber)
			hopAttrs["addr"] = hop.Addr
			hopAttrs["hostname"] = hop.Hostname

			pushGaugePoint(batch.Metrics[2], hop.LossPct, observedAt, hopAttrs)
			pushNonZeroIntPoint(batch.Metrics[3], hop.LastUs, observedAt, hopAttrs)
			pushNonZeroIntPoint(batch.Metrics[4], hop.AvgUs, observedAt, hopAttrs)
			pushNonZeroIntPoint(batch.Metrics[5], hop.MinUs, observedAt, hopAttrs)
			pushNonZeroIntPoint(batch.Metrics[6], hop.MaxUs, observedAt, hopAttrs)
			pushNonZeroIntPoint(batch.Metrics[7], hop.StdDevUs, observedAt, hopAttrs)
			pushNonZeroIntPoint(batch.Metrics[8], hop.JitterUs, observedAt, hopAttrs)
			pushNonZeroIntPoint(batch.Metrics[9], hop.JitterWorstUs, observedAt, hopAttrs)
			pushNonZeroIntPoint(batch.Metrics[10], hop.JitterInterarrivalUs, observedAt, hopAttrs)
		}
	}

	batch.Metrics = metricsWithPoints(batch.Metrics)
	if len(batch.Metrics) == 0 {
		return nil, errMTRNoMetricPoints
	}

	return batch, nil
}

func mtrMetric(name, unit string) *metricpb.Metric {
	return &metricpb.Metric{
		Name:        metricUTF8(name),
		MetricType:  "mtr",
		Kind:        metricpb.MetricKind_METRIC_KIND_GAUGE,
		Temporality: metricpb.MetricTemporality_METRIC_TEMPORALITY_UNSPECIFIED,
		Unit:        metricUTF8(unit),
		Tags: entries(map[string]string{
			"metric_family": "mtr",
		}),
	}
}

func pushNonZeroIntPoint(metric *metricpb.Metric, value int64, observedAt uint64, attrs map[string]string) {
	if value == 0 {
		return
	}

	pushGaugePoint(metric, float64(value), observedAt, attrs)
}

func pushGaugePoint(metric *metricpb.Metric, value float64, observedAt uint64, attrs map[string]string) {
	metric.Points = append(metric.Points, &metricpb.MetricPoint{
		Value:              value,
		RawValue:           metricUTF8(strconv.FormatFloat(value, 'f', -1, 64)),
		RawValueType:       metricpb.MetricValueType_METRIC_VALUE_TYPE_DOUBLE,
		ObservedAtUnixNano: observedAt,
		Attributes:         entries(attrs),
	})
}

func boolMetricValue(value bool) float64 {
	if value {
		return 1
	}

	return 0
}

func cloneMetricAttrs(attrs map[string]string) map[string]string {
	clone := make(map[string]string, len(attrs)+4)
	for key, value := range attrs {
		clone[key] = value
	}

	return clone
}

func icmpMetric(name, unit string) *metricpb.Metric {
	return &metricpb.Metric{
		Name:        metricUTF8(name),
		MetricType:  "icmp",
		Kind:        metricpb.MetricKind_METRIC_KIND_GAUGE,
		Temporality: metricpb.MetricTemporality_METRIC_TEMPORALITY_UNSPECIFIED,
		Unit:        metricUTF8(unit),
		Tags: entries(map[string]string{
			"metric_family": "icmp_check",
		}),
	}
}
