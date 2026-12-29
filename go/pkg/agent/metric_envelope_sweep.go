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
	"strings"
	"time"

	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
)

// buildSweepMetricBatchFromMap builds the sweep metric envelope for one sweep
// status or results payload.
func buildSweepMetricBatchFromMap(decoded map[string]any, ctx metricEnvelopeContext) (*metricpb.MetricBatch, error) {
	if len(decoded) == 0 {
		return nil, errSweepPayloadEmpty
	}

	observedAt := sweepObservedAt(decoded)
	baseAttrs := sweepBaseAttrs(decoded)
	builder := newSweepMetricBuilder(ctx)

	summaryMetadata := make(map[string]string)
	if lastSweep, ok := intLikeFromAny(decoded["last_sweep"]); ok && lastSweep > 0 {
		summaryMetadata["last_sweep"] = strconv.FormatInt(lastSweep, 10)
	}
	builder.summaryGauge("sweep.total_hosts", "{host}", numberFromAny(decoded["total_hosts"]), baseAttrs, summaryMetadata)
	builder.summaryGauge("sweep.available_hosts", "{host}", numberFromAny(decoded["available_hosts"]), baseAttrs, summaryMetadata)
	builder.summaryGauge("sweep.sequence", "1", numberFromAny(decoded["sequence"]), baseAttrs, summaryMetadata)

	for _, portValue := range listFromAny(decoded["ports"]) {
		port, ok := mapFromAny(portValue)
		if !ok {
			continue
		}
		attrs := cloneMetricAttrs(baseAttrs)
		if value, ok := intLikeFromAny(port["port"]); ok {
			attrs["port"] = strconv.FormatInt(value, 10)
		}
		builder.gauge("sweep.port.available_hosts", "{host}", numberFromAny(port["available"]), observedAt, attrs)
	}

	for _, hostValue := range listFromAny(decoded["hosts"]) {
		host, ok := mapFromAny(hostValue)
		if !ok {
			continue
		}
		attrs := cloneMetricAttrs(baseAttrs)
		hostName := stringFromAny(host["host"])
		if hostName == "" {
			continue
		}
		attrs["target"] = hostName
		if hostname := stringFromAny(host["hostname"]); hostname != "" {
			attrs["hostname"] = hostname
		}

		builder.boolGauge("sweep.host.available", boolFromAny(host["available"]), observedAt, attrs)
		builder.gauge("sweep.host.response_time_ns", "ns", durationNumberFromAny(host["response_time"]), observedAt, attrs)

		if icmpStatus, ok := mapFromAny(host["icmp_status"]); ok {
			builder.boolGauge("sweep.host.icmp_available", boolFromAny(icmpStatus["available"]), observedAt, attrs)
			builder.gauge("sweep.host.icmp_response_time_ns", "ns", durationNumberFromAny(icmpStatus["round_trip"]), observedAt, attrs)
			builder.gauge("sweep.host.icmp_packet_loss", "1", numberFromAny(icmpStatus["packet_loss"]), observedAt, attrs)
		}

		for _, portValue := range listFromAny(host["port_results"]) {
			port, ok := mapFromAny(portValue)
			if !ok {
				continue
			}
			portAttrs := cloneMetricAttrs(attrs)
			if value, ok := intLikeFromAny(port["port"]); ok {
				portAttrs["port"] = strconv.FormatInt(value, 10)
			}
			if service := stringFromAny(port["service"]); service != "" {
				portAttrs["service"] = service
			}
			builder.boolGauge("sweep.host.port.available", boolFromAny(port["available"]), observedAt, portAttrs)
			builder.gauge("sweep.host.port.response_time_ns", "ns", durationNumberFromAny(port["response_time"]), observedAt, portAttrs)
		}
	}

	if scannerStats, ok := mapFromAny(decoded["scanner_stats"]); ok {
		attrs := cloneMetricAttrs(baseAttrs)
		for _, key := range []string{"protocol", "address_family", "scanner_path"} {
			if value := stringFromAny(scannerStats[key]); value != "" {
				attrs[key] = value
			}
		}
		builder.scannerStats(scannerStats, observedAt, attrs)
	}

	if bannerStats, ok := mapFromAny(firstMetricNonNil(decoded["banner_grab"], decoded["bannerGrab"])); ok {
		builder.bannerStats(bannerStats, observedAt, baseAttrs)
	}

	if len(builder.batch.Metrics) == 0 {
		return nil, errSweepNoMetricPoints
	}

	return builder.batch, nil
}

type sweepMetricBuilder struct {
	batch   *metricpb.MetricBatch
	metrics map[string]*metricpb.Metric
}

func newSweepMetricBuilder(ctx metricEnvelopeContext) *sweepMetricBuilder {
	return &sweepMetricBuilder{
		batch: &metricpb.MetricBatch{
			SchemaVersion: metricEnvelopeSchemaVersion,
			Resource: metricResource(
				ctx.AgentID, ctx.GatewayID, ctx.Partition, networkSweepServiceName, sweepType, "", "", ctx.KvStoreID,
			),
			IngestIdentity: metricIngest(
				"sweep-metrics", "agent-sweep", ctx.AgentID, ctx.GatewayID,
			),
			EmittedAtUnixNano: uint64(time.Now().UnixNano()),
		},
		metrics: make(map[string]*metricpb.Metric),
	}
}

func (b *sweepMetricBuilder) gauge(name, unit string, value *float64, observedAt uint64, attrs map[string]string) {
	if value == nil {
		return
	}
	metric := b.metric(name, unit, metricpb.MetricKind_METRIC_KIND_GAUGE, metricpb.MetricTemporality_METRIC_TEMPORALITY_UNSPECIFIED, false)
	pushGaugePoint(metric, *value, observedAt, attrs)
}

// Summary values describe the current report, while last_sweep can still name
// an earlier completed sweep. Reusing that timestamp would collide with a
// later report whose count or sequence changed under the same series key.
func (b *sweepMetricBuilder) summaryGauge(name, unit string, value *float64, attrs, metadata map[string]string) {
	if value == nil {
		return
	}
	metric := b.metric(name, unit, metricpb.MetricKind_METRIC_KIND_GAUGE, metricpb.MetricTemporality_METRIC_TEMPORALITY_UNSPECIFIED, false)
	pushGaugePoint(metric, *value, b.batch.EmittedAtUnixNano, attrs)
	metric.Points[len(metric.Points)-1].Metadata = entries(metadata)
}

func (b *sweepMetricBuilder) boolGauge(name string, value *bool, observedAt uint64, attrs map[string]string) {
	if value == nil {
		return
	}
	metric := b.metric(name, "1", metricpb.MetricKind_METRIC_KIND_GAUGE, metricpb.MetricTemporality_METRIC_TEMPORALITY_UNSPECIFIED, false)
	raw := rawBoolFalse
	numeric := 0.0
	if *value {
		raw = rawBoolTrue
		numeric = 1.0
	}
	metric.Points = append(metric.Points, &metricpb.MetricPoint{
		Value:              numeric,
		RawValue:           metricUTF8(raw),
		RawValueType:       metricpb.MetricValueType_METRIC_VALUE_TYPE_BOOL,
		ObservedAtUnixNano: observedAt,
		Attributes:         entries(attrs),
	})
}

func (b *sweepMetricBuilder) counter(name, unit string, value *float64, observedAt uint64, attrs map[string]string) {
	if value == nil {
		return
	}
	metric := b.metric(name, unit, metricpb.MetricKind_METRIC_KIND_SUM, metricpb.MetricTemporality_METRIC_TEMPORALITY_CUMULATIVE, true)
	metric.Points = append(metric.Points, &metricpb.MetricPoint{
		Value:              *value,
		RawValue:           metricUTF8(strconv.FormatFloat(*value, 'f', -1, 64)),
		RawValueType:       metricpb.MetricValueType_METRIC_VALUE_TYPE_DOUBLE,
		ObservedAtUnixNano: observedAt,
		Attributes:         entries(attrs),
	})
}

func (b *sweepMetricBuilder) metric(
	name string,
	unit string,
	kind metricpb.MetricKind,
	temporality metricpb.MetricTemporality,
	monotonic bool,
) *metricpb.Metric {
	if metric, ok := b.metrics[name]; ok {
		return metric
	}
	metric := &metricpb.Metric{
		Name:        metricUTF8(name),
		MetricType:  "sweep",
		Kind:        kind,
		Temporality: temporality,
		IsMonotonic: monotonic,
		Unit:        metricUTF8(unit),
		Tags: entries(map[string]string{
			"metric_family": "sweep",
		}),
	}
	b.metrics[name] = metric
	b.batch.Metrics = append(b.batch.Metrics, metric)
	return metric
}

func (b *sweepMetricBuilder) scannerStats(stats map[string]any, observedAt uint64, attrs map[string]string) {
	counterKeys := []string{
		"packets_sent", "packets_recv", "packets_dropped", "ring_blocks_processed", "ring_blocks_dropped",
		"retries_attempted", "retries_successful", "ports_allocated", "ports_released", "port_exhaustion_count",
		"rate_limit_deferrals", "rate_limit_waits", "source_port_waits", "rate_limit_wait_time_ms",
		"source_port_wait_time_ms", "dials_started", "dials_succeeded", "dial_timeouts", "dial_resets",
		"dial_resource_errors",
	}
	for _, key := range counterKeys {
		b.counter("sweep.scanner."+key, sweepScannerUnit(key), numberFromAny(stats[key]), observedAt, attrs)
	}
	for _, key := range []string{"rx_drop_rate_percent", "active_dials", "max_active_dials", "queue_depth", "max_queue_depth"} {
		b.gauge("sweep.scanner."+key, sweepScannerUnit(key), numberFromAny(stats[key]), observedAt, attrs)
	}
}

func (b *sweepMetricBuilder) bannerStats(stats map[string]any, observedAt uint64, attrs map[string]string) {
	counterKeys := []string{
		"sweep_banner_grab_candidates_total", "sweep_banner_grab_probes_total",
		"sweep_banner_grab_match_batches_total", "sweep_banner_grab_match_batch_bytes_total",
		"sweep_banner_grab_bytes_received_total", "sweep_banner_grab_skipped_fresh_total",
		"sweep_banner_grab_skipped_backoff_total", "sweep_banner_grab_matches_total",
		"sweep_banner_grab_empty_response_total", "sweep_banner_grab_connection_reset_total",
		"sweep_banner_grab_timeout_total", "sweep_banner_grab_errors_total",
	}
	for _, key := range counterKeys {
		b.counter("sweep.banner_grab."+strings.TrimPrefix(key, "sweep_banner_grab_"), sweepBannerUnit(key), numberFromAny(stats[key]), observedAt, attrs)
	}
	for _, key := range []string{"sweep_banner_grab_inflight", "sweep_banner_grab_queue_depth"} {
		b.gauge("sweep.banner_grab."+strings.TrimPrefix(key, "sweep_banner_grab_"), "1", numberFromAny(stats[key]), observedAt, attrs)
	}
}

func sweepScannerUnit(key string) string {
	switch {
	case strings.HasSuffix(key, "_time_ms"):
		return "ms"
	case key == "rx_drop_rate_percent":
		return "%"
	default:
		return "1"
	}
}

func sweepBannerUnit(key string) string {
	if strings.Contains(key, "_bytes_") || strings.HasSuffix(key, "_bytes_total") {
		return "By"
	}
	return "1"
}

func sweepObservedAt(payload map[string]any) uint64 {
	if value, ok := intLikeFromAny(payload["last_sweep"]); ok && value > 0 {
		return uint64(value) * uint64(time.Second/time.Nanosecond)
	}
	return uint64(time.Now().UnixNano())
}

func sweepBaseAttrs(payload map[string]any) map[string]string {
	attrs := map[string]string{
		"network":        stringFromAny(payload["network"]),
		"execution_id":   stringFromAny(firstMetricNonNil(payload["execution_id"], payload["executionId"])),
		"sweep_group_id": stringFromAny(payload["sweep_group_id"]),
	}
	for key, value := range attrs {
		if value == "" {
			delete(attrs, key)
		}
	}
	return attrs
}
