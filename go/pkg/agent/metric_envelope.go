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
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
	"time"

	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
)

const (
	metricEnvelopeSchemaVersion = "serviceradar.metric.v1"

	// sysmonNetworkMetricType is the metric_type stamped on cumulative sysmon
	// network counter metrics.
	sysmonNetworkMetricType = "sysmon.network"

	// rawBoolFalse / rawBoolTrue are the canonical raw string forms used for
	// boolean metric points.
	rawBoolFalse = "false"
	rawBoolTrue  = "true"
)

var (
	// errSysmonSampleBatchEmpty is returned when a sysmon sample batch contains
	// no usable samples.
	errSysmonSampleBatchEmpty = errors.New("sysmon sample batch is empty")
	// errSysmonNoScalarMetrics is returned when a sysmon sample batch produces no
	// scalar metrics.
	errSysmonNoScalarMetrics = errors.New("sysmon sample batch has no scalar metrics")
	// errSnmpNoMetricPoints is returned when an SNMP payload yields no numeric
	// metric points.
	// Not "no numeric points": a payload of only string-typed readings is
	// legitimate now and must not be refused. This fires only when nothing at
	// all was recordable.
	errSnmpNoMetricPoints = errors.New("snmp payload has no recordable metric points")
	// errICMPNoMetricPoints is returned when an ICMP payload yields no metric
	// points.
	errICMPNoMetricPoints = errors.New("icmp payload has no metric points")
	// errMTRNoMetricPoints is returned when an MTR payload yields no metric
	// points.
	errMTRNoMetricPoints = errors.New("mtr payload has no metric points")
	// errSweepPayloadEmpty is returned when a sweep payload is empty.
	errSweepPayloadEmpty = errors.New("sweep payload is empty")
	// errSweepNoMetricPoints is returned when a sweep payload yields no metric
	// points.
	errSweepNoMetricPoints = errors.New("sweep payload has no metric points")
)

type metricEnvelopeContext struct {
	AgentID   string
	GatewayID string
	Partition string
	KvStoreID string
}

func metricsWithPoints(metrics []*metricpb.Metric) []*metricpb.Metric {
	filtered := metrics[:0]
	for _, metric := range metrics {
		if len(metric.Points) > 0 {
			filtered = append(filtered, metric)
		}
	}

	return filtered
}

func firstMetricNonNil(values ...any) any {
	for _, value := range values {
		if value != nil {
			return value
		}
	}

	return nil
}

func listFromAny(value any) []any {
	if values, ok := value.([]any); ok {
		return values
	}

	return nil
}

func mapFromAny(value any) (map[string]any, bool) {
	values, ok := value.(map[string]any)

	return values, ok
}

func stringFromAny(value any) string {
	switch v := value.(type) {
	case string:
		return strings.TrimSpace(v)
	case fmt.Stringer:
		return strings.TrimSpace(v.String())
	default:
		return ""
	}
}

func boolFromAny(value any) *bool {
	switch v := value.(type) {
	case bool:
		return &v
	case string:
		parsed, err := strconv.ParseBool(strings.TrimSpace(v))
		if err != nil {
			return nil
		}

		return &parsed
	default:
		return nil
	}
}

func numberFromAny(value any) *float64 {
	parsed, ok := numericMetricValue(value)
	if !ok || math.IsNaN(parsed) || math.IsInf(parsed, 0) {
		return nil
	}

	return &parsed
}

func durationNumberFromAny(value any) *float64 {
	if parsed := numberFromAny(value); parsed != nil {
		return parsed
	}

	text := stringFromAny(value)
	if text == "" {
		return nil
	}

	if duration, err := time.ParseDuration(text); err == nil {
		value := float64(duration.Nanoseconds())

		return &value
	}

	return nil
}

func intLikeFromAny(value any) (int64, bool) {
	switch v := value.(type) {
	case int:
		return int64(v), true
	case int8:
		return int64(v), true
	case int16:
		return int64(v), true
	case int32:
		return int64(v), true
	case int64:
		return v, true
	case uint:
		if uint64(v) > math.MaxInt64 {
			return 0, false
		}

		return int64(v), true
	case uint8:
		return int64(v), true
	case uint16:
		return int64(v), true
	case uint32:
		return int64(v), true
	case uint64:
		if v > math.MaxInt64 {
			return 0, false
		}

		return int64(v), true
	case float32:
		value := float64(v)
		if math.Trunc(value) != value || value > math.MaxInt64 || value < math.MinInt64 {
			return 0, false
		}

		return int64(value), true
	case float64:
		if math.Trunc(v) != v || v > math.MaxInt64 || v < math.MinInt64 {
			return 0, false
		}

		return int64(v), true
	case json.Number:
		parsed, err := v.Int64()
		if err == nil {
			return parsed, true
		}
	case string:
		parsed, err := strconv.ParseInt(strings.TrimSpace(v), 10, 64)
		if err == nil {
			return parsed, true
		}
	}

	return 0, false
}

func parseMetricTimeNano(value string, fallback time.Time) uint64 {
	if parsed, err := time.Parse(time.RFC3339Nano, value); err == nil {
		return timeToUnixNano(parsed, fallback)
	}

	return timeToUnixNano(fallback, time.Now())
}

func timeToUnixNano(value time.Time, fallback time.Time) uint64 {
	if value.IsZero() {
		value = fallback
	}

	unixNano := value.UnixNano()
	if unixNano <= 0 {
		return uint64(time.Now().UnixNano())
	}

	return uint64(unixNano)
}

func entries(values map[string]string) []*metricpb.StringMapEntry {
	if len(values) == 0 {
		return nil
	}

	entries := make([]*metricpb.StringMapEntry, 0, len(values))
	for key, value := range values {
		if strings.TrimSpace(key) == "" || strings.TrimSpace(value) == "" {
			continue
		}

		entries = append(entries, &metricpb.StringMapEntry{Key: metricUTF8(key), Value: metricUTF8(value)})
	}
	// Sorted, so the same values always encode to the same bytes: an edge record's
	// payload is digest-bound, and map iteration order is random.
	slices.SortFunc(entries, func(a, b *metricpb.StringMapEntry) int { return strings.Compare(a.GetKey(), b.GetKey()) })

	return entries
}

func metricUTF8(s string) string {
	return strings.ToValidUTF8(s, "\uFFFD")
}

func metricResource(agentID, gatewayID, partition, serviceName, serviceType, hostID, hostIP, kvStoreID string) *metricpb.MetricResource {
	return &metricpb.MetricResource{
		AgentId:     metricUTF8(agentID),
		GatewayId:   metricUTF8(gatewayID),
		Partition:   metricUTF8(partition),
		ServiceName: metricUTF8(serviceName),
		ServiceType: metricUTF8(serviceType),
		HostId:      metricUTF8(hostID),
		HostIp:      metricUTF8(hostIP),
		KvStoreId:   metricUTF8(kvStoreID),
	}
}

func metricIngest(source, producerKind, producerID, attestedBy string) *metricpb.IngestIdentity {
	return &metricpb.IngestIdentity{
		Source:       metricUTF8(source),
		PayloadKind:  metricEnvelopeSchemaVersion,
		ProducerKind: metricUTF8(producerKind),
		ProducerId:   metricUTF8(producerID),
		AttestedBy:   metricUTF8(attestedBy),
	}
}

func numericMetricValue(value any) (float64, bool) {
	switch v := value.(type) {
	case float64:
		return v, true
	case float32:
		return float64(v), true
	case int:
		return float64(v), true
	case int64:
		return float64(v), true
	case uint64:
		return float64(v), true
	case uint:
		return float64(v), true
	case json.Number:
		parsed, err := v.Float64()
		return parsed, err == nil
	case string:
		parsed, err := strconv.ParseFloat(strings.TrimSpace(v), 64)
		return parsed, err == nil
	default:
		return 0, false
	}
}

func rawMetricValue(values ...any) string {
	for _, value := range values {
		if value == nil {
			continue
		}

		return fmt.Sprint(value)
	}

	return ""
}

func metricValueType(values ...any) metricpb.MetricValueType {
	for _, value := range values {
		switch value.(type) {
		case float64, float32:
			return metricpb.MetricValueType_METRIC_VALUE_TYPE_DOUBLE
		case int, int64:
			return metricpb.MetricValueType_METRIC_VALUE_TYPE_INT64
		case uint, uint64:
			return metricpb.MetricValueType_METRIC_VALUE_TYPE_UINT64
		case bool:
			return metricpb.MetricValueType_METRIC_VALUE_TYPE_BOOL
		case string:
			return metricpb.MetricValueType_METRIC_VALUE_TYPE_STRING
		}
	}

	return metricpb.MetricValueType_METRIC_VALUE_TYPE_UNSPECIFIED
}

func metricKind(kind, dataType string, delta bool) metricpb.MetricKind {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "sum", "counter":
		return metricpb.MetricKind_METRIC_KIND_SUM
	case "gauge":
		return metricpb.MetricKind_METRIC_KIND_GAUGE
	}

	if delta || strings.Contains(strings.ToLower(dataType), "counter") {
		return metricpb.MetricKind_METRIC_KIND_SUM
	}

	return metricpb.MetricKind_METRIC_KIND_GAUGE
}

func ptrString(value *string) string {
	if value == nil {
		return ""
	}

	return *value
}

func firstMetricNonEmpty(values ...string) string {
	for _, value := range values {
		if strings.TrimSpace(value) != "" {
			return value
		}
	}

	return ""
}

func int32Value(value *int) int32 {
	if value == nil {
		return 0
	}

	return int32(*value)
}
