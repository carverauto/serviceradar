package agent

import (
	"math"
	"regexp"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/mtr"
	"github.com/carverauto/serviceradar/go/pkg/netperf"
	"github.com/carverauto/serviceradar/go/pkg/sysmon"
	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
	netperfpb "github.com/carverauto/serviceradar/proto/netperf/v1"
	"github.com/stretchr/testify/require"
)

func TestSysmonNetworkPointIdentity(t *testing.T) {
	t.Parallel()

	for _, index := range []int32{0, 19} {
		sample := &sysmon.MetricSample{Network: []sysmon.NetworkMetric{{
			Interface: "uplink0", IfIndex: index, BytesSent: 811, BytesRecv: 940, PacketsSent: 8, PacketsRecv: 4,
		}}}
		points := sysmonNetworkMetrics(sample, 123)
		require.Len(t, points, 4)
		metrics := map[string]float64{}
		for _, m := range points {
			require.Len(t, m.Points, 1)
			point := m.Points[0]
			require.Equal(t, index, point.IfIndex)
			require.Equal(t, "uplink0", entry(point.Attributes, "interface"))
			require.Equal(t, "sysmon.network", m.MetricType)
			require.Equal(t, uint32(64), m.CounterWidth)
			require.True(t, m.IsMonotonic)
			metrics[m.Name] = point.Value
		}
		require.Equal(t, map[string]float64{
			"network.bytes_sent": 811, "network.bytes_recv": 940,
			"network.packets_sent": 8, "network.packets_recv": 4,
		}, metrics)
	}
}

func TestSysmonNetworkPointInventory(t *testing.T) {
	t.Parallel()
	sample := &sysmon.MetricSample{Network: []sysmon.NetworkMetric{{
		Interface: "port-b", IfIndex: 31, Kind: "physical", OperState: "up", MAC: "02:00:00:00:00:72",
	}}}
	points := sysmonNetworkMetrics(sample, 123)
	require.Len(t, points, 4)
	for _, metric := range points {
		p := metric.Points[0]
		require.Len(t, p.Attributes, 1)
		require.Equal(t, "port-b", entry(p.Attributes, "interface"))
		if metric.Name == "network.bytes_recv" {
			require.Equal(t, "physical", entry(p.Metadata, "interface_kind"))
			require.Equal(t, "up", entry(p.Metadata, "oper_state"))
			require.Equal(t, "02:00:00:00:00:72", entry(p.Metadata, "interface_mac"))
		} else {
			require.Empty(t, p.Metadata)
		}
	}
}

func TestBuildSysmonMetricBatch(t *testing.T) {
	t.Parallel()

	partition := defaultPartition
	batch, err := buildSysmonMetricBatch([]*sysmon.MetricSample{{
		Timestamp: "2026-06-12T00:00:00Z",
		HostID:    "host-1",
		HostIP:    "10.0.0.10",
		Partition: &partition,
		AgentID:   "agent-1",
		CPUs: []sysmon.CPUMetric{
			{CoreID: 0, UsagePercent: 12.5},
		},
		Memory: sysmon.MemoryMetric{UsedBytes: 50, TotalBytes: 100},
		Network: []sysmon.NetworkMetric{
			{Interface: "eth0", BytesSent: 1000, BytesRecv: 2000, PacketsSent: 10, PacketsRecv: 20},
		},
		ProcessCount: 42,
		Processes: []sysmon.ProcessMetric{
			{
				PID:         1234,
				Name:        "nginx",
				CPUUsage:    2.5,
				MemoryUsage: 104857600,
				Status:      "Running",
				StartTime:   "2026-06-11T23:00:00Z",
			},
		},
	}}, metricEnvelopeContext{AgentID: "agent-fallback", GatewayID: "gateway-1", Partition: "fallback"})
	require.NoError(t, err)

	require.Equal(t, metricEnvelopeSchemaVersion, batch.SchemaVersion)
	require.Equal(t, "agent-1", batch.Resource.AgentId)
	require.Equal(t, "gateway-1", batch.Resource.GatewayId)
	require.Equal(t, "sysmon-metrics", batch.IngestIdentity.Source)

	metrics := metricsByName(batch)
	require.Equal(t, metricpb.MetricKind_METRIC_KIND_GAUGE, metrics["memory.used_percent"].Kind)
	require.InDelta(t, 50.0, metrics["memory.used_percent"].Points[0].Value, 1e-9)
	require.Equal(t, metricpb.MetricKind_METRIC_KIND_SUM, metrics["network.bytes_sent"].Kind)
	require.Equal(t, metricpb.MetricTemporality_METRIC_TEMPORALITY_CUMULATIVE, metrics["network.bytes_sent"].Temporality)
	require.True(t, metrics["network.bytes_sent"].IsMonotonic)
	require.Equal(t, uint32(64), metrics["network.bytes_sent"].CounterWidth)
	require.InDelta(t, 42.0, metrics["process.count"].Points[0].Value, 1e-9)

	processCPU := metrics["process.cpu_usage"]
	require.NotNil(t, processCPU)
	require.Equal(t, "sysmon.process", processCPU.MetricType)
	require.InDelta(t, 2.5, processCPU.Points[0].Value, 1e-9)
	require.Equal(t, "1234", entry(processCPU.Points[0].Attributes, "pid"))
	require.Equal(t, "nginx", entry(processCPU.Points[0].Attributes, "name"))
	require.Equal(t, "Running", entry(processCPU.Points[0].Attributes, "status"))

	processMemory := metrics["process.memory_usage"]
	require.NotNil(t, processMemory)
	require.Equal(t, metricpb.MetricValueType_METRIC_VALUE_TYPE_UINT64, processMemory.Points[0].RawValueType)
	require.Equal(t, "104857600", processMemory.Points[0].RawValue)
}

func TestBuildSysmonMetricBatchFallsBackToProcessListLength(t *testing.T) {
	t.Parallel()

	batch, err := buildSysmonMetricBatch([]*sysmon.MetricSample{{
		Timestamp: "2026-06-12T00:00:00Z",
		HostID:    "host-1",
		HostIP:    "10.0.0.10",
		Processes: []sysmon.ProcessMetric{
			{PID: 1, Name: "init"},
			{PID: 2, Name: "agent"},
		},
	}}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: "default"})
	require.NoError(t, err)

	metrics := metricsByName(batch)
	require.InDelta(t, 2.0, metrics["process.count"].Points[0].Value, 1e-9)
}

func TestBuildSysmonMetricBatchIncludesMultipleSamples(t *testing.T) {
	t.Parallel()

	partition := defaultPartition
	batch, err := buildSysmonMetricBatch([]*sysmon.MetricSample{
		{
			Timestamp: "2026-06-12T00:00:00Z",
			HostID:    "host-1",
			HostIP:    "10.0.0.10",
			Partition: &partition,
			AgentID:   "agent-1",
			CPUs: []sysmon.CPUMetric{
				{CoreID: 0, UsagePercent: 12.5},
			},
		},
		{
			Timestamp: "2026-06-12T00:00:01Z",
			HostID:    "host-1",
			HostIP:    "10.0.0.10",
			Partition: &partition,
			AgentID:   "agent-1",
			CPUs: []sysmon.CPUMetric{
				{CoreID: 0, UsagePercent: 20.0},
			},
		},
	}, metricEnvelopeContext{AgentID: "agent-fallback", GatewayID: "gateway-1", Partition: "fallback"})
	require.NoError(t, err)

	require.Equal(t, metricEnvelopeSchemaVersion, batch.SchemaVersion)
	require.Equal(t, "sysmon-metrics", batch.IngestIdentity.Source)
	require.Len(t, batch.Metrics, 4)

	cpuMetrics := metricsByNameAndObservedAt(batch, "cpu.usage_percent")
	require.Len(t, cpuMetrics, 2)

	firstObservedAt := uint64(time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC).UnixNano())
	secondObservedAt := uint64(time.Date(2026, 6, 12, 0, 0, 1, 0, time.UTC).UnixNano())
	require.InDelta(t, 12.5, cpuMetrics[firstObservedAt].Points[0].Value, 1e-9)
	require.InDelta(t, 20.0, cpuMetrics[secondObservedAt].Points[0].Value, 1e-9)
}

func TestBuildSNMPMetricBatchPreservesCounterSemantics(t *testing.T) {
	t.Parallel()

	ifIndex := 7
	batch, err := buildSNMPMetricBatch([]snmpMetricResult{
		{
			Target:       "router-a",
			Host:         "10.0.0.20",
			Metric:       "ifHCInOctets",
			OID:          ".1.3.6.1.2.1.31.1.1.1.6.7",
			Value:        uint64(1234),
			RawValue:     uint64(1234),
			Timestamp:    time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:     "counter",
			IfIndex:      &ifIndex,
			InterfaceUID: "ifindex:7",
		},
	}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: defaultPartition})
	require.NoError(t, err)

	require.Equal(t, "snmp-metrics", batch.IngestIdentity.Source)
	require.Len(t, batch.Metrics, 1)

	metric := batch.Metrics[0]
	require.Equal(t, "ifHCInOctets", metric.Name)
	require.Equal(t, "snmp", metric.MetricType)
	require.Equal(t, metricpb.MetricKind_METRIC_KIND_SUM, metric.Kind)
	require.Equal(t, metricpb.MetricTemporality_METRIC_TEMPORALITY_CUMULATIVE, metric.Temporality)
	require.True(t, metric.IsMonotonic)
	require.Equal(t, uint32(64), metric.CounterWidth)
	require.Equal(t, "10.0.0.20", entry(metric.Tags, "host"))

	point := metric.Points[0]
	require.InDelta(t, float64(1234), point.Value, 1e-9)
	require.Equal(t, "1234", point.RawValue)
	require.Equal(t, metricpb.MetricValueType_METRIC_VALUE_TYPE_UINT64, point.RawValueType)
	require.Equal(t, int32(7), point.IfIndex)
	require.Equal(t, "ifindex:7", point.InterfaceUid)
	require.Equal(t, "10.0.0.20", entry(point.Attributes, "host"))

	// The OID is metadata-only: it must stay observable but never feed the
	// series-key tags (which would fork the series per OID).
	require.Empty(t, entry(point.Attributes, "oid"))
	require.Equal(t, ".1.3.6.1.2.1.31.1.1.1.6.7", entry(point.Metadata, "oid"))
	require.Equal(t, ".1.3.6.1.2.1.31.1.1.1.6.7", entry(metric.Metadata, "oid"))
}

func TestBuildSNMPMetricBatchCarriesProfileIDInPointMetadata(t *testing.T) {
	t.Parallel()

	profileID := "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
	batch, err := buildSNMPMetricBatch([]snmpMetricResult{
		{
			Target:    "clearpass-a",
			Host:      "10.0.0.8",
			Metric:    "node_version",
			OID:       ".1.3.6.1.4.1.14823.1.6.1.1.1.1.1.3.0",
			Value:     "6.11.15",
			RawValue:  "6.11.15",
			Timestamp: time.Date(2026, 8, 30, 0, 0, 0, 0, time.UTC),
			DataType:  "string",
			ProfileID: profileID,
		},
	}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: defaultPartition})
	require.NoError(t, err)

	require.Len(t, batch.Metrics, 1)

	point := batch.Metrics[0].Points[0]
	require.Equal(t, profileID, entry(point.Metadata, "snmp_profile_id"))
	require.Equal(t, "true", entry(point.Metadata, "non_numeric"))
	// Provenance must not fork the series: attributes feed the series key.
	require.Empty(t, entry(point.Attributes, "snmp_profile_id"))
}

func TestBuildICMPMetricBatch(t *testing.T) {
	t.Parallel()

	batch, err := buildICMPMetricBatch([]icmpCheckResult{
		{
			CheckID:        "check-1",
			CheckName:      "core-router",
			Target:         "10.0.0.30",
			DeviceID:       "sr:device-1",
			Available:      true,
			ResponseTimeNs: 12_345_678,
			PacketLoss:     0.25,
			Error:          "timeout waiting for reply",
			Timestamp:      time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC).UnixNano(),
		},
	}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: defaultPartition, KvStoreID: "kv-1"})
	require.NoError(t, err)

	require.Equal(t, metricEnvelopeSchemaVersion, batch.SchemaVersion)
	require.Equal(t, "icmp-metrics", batch.IngestIdentity.Source)
	require.Equal(t, "agent-icmp", batch.IngestIdentity.ProducerKind)
	require.Equal(t, "icmp_checks", batch.Resource.ServiceName)
	require.Equal(t, "icmp", batch.Resource.ServiceType)
	require.Equal(t, "kv-1", batch.Resource.KvStoreId)

	metrics := metricsByName(batch)
	require.Equal(t, metricpb.MetricKind_METRIC_KIND_GAUGE, metrics["icmp_response_time_ns"].Kind)
	require.Equal(t, "ns", metrics["icmp_response_time_ns"].Unit)
	require.InDelta(t, float64(12_345_678), metrics["icmp_response_time_ns"].Points[0].Value, 1e-9)
	require.Equal(t, "12345678", metrics["icmp_response_time_ns"].Points[0].RawValue)
	require.Equal(t, metricpb.MetricValueType_METRIC_VALUE_TYPE_INT64, metrics["icmp_response_time_ns"].Points[0].RawValueType)
	require.InDelta(t, 0.25, metrics["icmp_packet_loss"].Points[0].Value, 1e-9)
	require.InDelta(t, 1.0, metrics["icmp_available"].Points[0].Value, 1e-9)
	require.Equal(t, "true", metrics["icmp_available"].Points[0].RawValue)
	require.Equal(t, "check-1", entry(metrics["icmp_available"].Points[0].Attributes, "check_id"))
	require.Equal(t, "10.0.0.30", entry(metrics["icmp_available"].Points[0].Attributes, "target"))
	require.Equal(t, "sr:device-1", entry(metrics["icmp_available"].Points[0].Attributes, "device_id"))

	// The error string is observability-only: it must stay reachable via
	// metadata but never feed the series-key tags (which would fork the series
	// per distinct error message).
	for _, name := range []string{"icmp_response_time_ns", "icmp_packet_loss", "icmp_available"} {
		point := metrics[name].Points[0]
		require.Empty(t, entry(point.Attributes, "error"), name)
		require.Equal(t, "timeout waiting for reply", entry(point.Metadata, "error"), name)
	}
}

func TestBuildMTRMetricBatch(t *testing.T) {
	t.Parallel()

	batch, err := buildMTRMetricBatch([]mtrCheckResult{
		{
			CheckID:   "check-1",
			CheckName: "wan-path",
			Target:    "example.net",
			DeviceID:  "sr:device-1",
			Available: true,
			Timestamp: time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC).UnixNano(),
			Trace: &mtr.TraceResult{
				Target:        "example.net",
				TargetIP:      "203.0.113.10",
				TargetReached: true,
				TotalHops:     2,
				Protocol:      "icmp",
				IPVersion:     4,
				PacketSize:    64,
				Hops: []mtr.HopSnapshot{
					{
						HopNumber:            1,
						Addr:                 "192.0.2.1",
						Hostname:             "edge-router",
						Sent:                 10,
						Received:             10,
						LossPct:              0,
						LastUs:               1_200,
						AvgUs:                1_100,
						MinUs:                1_000,
						MaxUs:                1_300,
						StdDevUs:             20,
						JitterUs:             15,
						JitterWorstUs:        25,
						JitterInterarrivalUs: 12,
					},
				},
			},
		},
	}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: defaultPartition, KvStoreID: "kv-1"})
	require.NoError(t, err)

	require.Equal(t, metricEnvelopeSchemaVersion, batch.SchemaVersion)
	require.Equal(t, "mtr-metrics", batch.IngestIdentity.Source)
	require.Equal(t, "agent-mtr", batch.IngestIdentity.ProducerKind)
	require.Equal(t, "mtr_traces", batch.Resource.ServiceName)
	require.Equal(t, "mtr", batch.Resource.ServiceType)
	require.Equal(t, "kv-1", batch.Resource.KvStoreId)

	metrics := metricsByName(batch)
	require.Equal(t, metricpb.MetricKind_METRIC_KIND_GAUGE, metrics["mtr.available"].Kind)
	require.Equal(t, "1", metrics["mtr.available"].Unit)
	require.InDelta(t, 1.0, metrics["mtr.available"].Points[0].Value, 1e-9)
	require.Equal(t, "{hop}", metrics["mtr.total_hops"].Unit)
	require.InDelta(t, 2.0, metrics["mtr.total_hops"].Points[0].Value, 1e-9)

	lossPoint := metrics["mtr.hop.loss_percent"].Points[0]
	require.Equal(t, "example.net", entry(lossPoint.Attributes, "target"))
	require.Equal(t, "203.0.113.10", entry(lossPoint.Attributes, "target_ip"))
	require.Equal(t, "1", entry(lossPoint.Attributes, "hop_number"))
	require.Equal(t, "192.0.2.1", entry(lossPoint.Attributes, "addr"))
	require.Equal(t, "edge-router", entry(lossPoint.Attributes, "hostname"))
	require.Equal(t, "sr:device-1", entry(lossPoint.Attributes, "device_id"))

	require.Equal(t, "us", metrics["mtr.hop.avg_us"].Unit)
	require.InDelta(t, 1_100.0, metrics["mtr.hop.avg_us"].Points[0].Value, 1e-9)
	require.Equal(t, "1100", metrics["mtr.hop.avg_us"].Points[0].RawValue)
}

func TestBuildSweepMetricBatch(t *testing.T) {
	t.Parallel()

	batch, err := buildSweepMetricBatchFromMap(map[string]any{
		"network":         "edge-lan",
		"execution_id":    "exec-1",
		"sweep_group_id":  "group-1",
		"total_hosts":     2,
		"available_hosts": 1,
		"last_sweep":      int64(1_780_000_000),
		"sequence":        42,
		"ports": []any{
			map[string]any{"port": 443, "available": 1},
		},
		"hosts": []any{
			map[string]any{
				"host":          "10.0.0.10",
				"hostname":      "node-a",
				"available":     true,
				"response_time": 123456,
				"icmp_status": map[string]any{
					"available":   true,
					"round_trip":  123456,
					"packet_loss": 0.01,
				},
				"port_results": []any{
					map[string]any{"port": 443, "available": true, "response_time": 222222, "service": "https"},
				},
			},
		},
		"scanner_stats": map[string]any{
			"protocol":             "icmp",
			"address_family":       "ipv4",
			"scanner_path":         "raw",
			"packets_sent":         100,
			"packets_recv":         99,
			"rx_drop_rate_percent": 0.5,
			"queue_depth":          3,
		},
		"banner_grab": map[string]any{
			"sweep_banner_grab_candidates_total":        7,
			"sweep_banner_grab_match_batch_bytes_total": 512,
			"sweep_banner_grab_inflight":                2,
		},
	}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: defaultPartition, KvStoreID: "kv-1"})
	require.NoError(t, err)

	require.Equal(t, metricEnvelopeSchemaVersion, batch.SchemaVersion)
	require.Equal(t, "sweep-metrics", batch.IngestIdentity.Source)
	require.Equal(t, "agent-sweep", batch.IngestIdentity.ProducerKind)
	require.Equal(t, networkSweepServiceName, batch.Resource.ServiceName)
	require.Equal(t, sweepType, batch.Resource.ServiceType)
	require.Equal(t, "kv-1", batch.Resource.KvStoreId)

	metrics := metricsByName(batch)
	require.InDelta(t, 2.0, metrics["sweep.total_hosts"].Points[0].Value, 1e-9)
	require.Equal(t, "{host}", metrics["sweep.total_hosts"].Unit)
	require.Equal(t, batch.EmittedAtUnixNano, metrics["sweep.total_hosts"].Points[0].ObservedAtUnixNano)
	require.Equal(t, "1780000000", entry(metrics["sweep.total_hosts"].Points[0].Metadata, "last_sweep"))
	require.NotEqual(t, uint64(1_780_000_000)*uint64(time.Second), metrics["sweep.total_hosts"].Points[0].ObservedAtUnixNano)
	require.InDelta(t, 1.0, metrics["sweep.host.available"].Points[0].Value, 1e-9)
	require.Equal(t, "true", metrics["sweep.host.available"].Points[0].RawValue)
	require.Equal(t, "10.0.0.10", entry(metrics["sweep.host.available"].Points[0].Attributes, "target"))
	require.Equal(t, "node-a", entry(metrics["sweep.host.available"].Points[0].Attributes, "hostname"))
	require.Equal(t, "edge-lan", entry(metrics["sweep.host.available"].Points[0].Attributes, "network"))
	require.InDelta(t, 123456.0, metrics["sweep.host.icmp_response_time_ns"].Points[0].Value, 1e-9)
	require.InDelta(t, 0.01, metrics["sweep.host.icmp_packet_loss"].Points[0].Value, 1e-9)

	portPoint := metrics["sweep.host.port.available"].Points[0]
	require.Equal(t, "443", entry(portPoint.Attributes, "port"))
	require.Equal(t, "https", entry(portPoint.Attributes, "service"))
	require.InDelta(t, 1.0, portPoint.Value, 1e-9)

	scannerCounter := metrics["sweep.scanner.packets_sent"]
	require.Equal(t, metricpb.MetricKind_METRIC_KIND_SUM, scannerCounter.Kind)
	require.Equal(t, metricpb.MetricTemporality_METRIC_TEMPORALITY_CUMULATIVE, scannerCounter.Temporality)
	require.True(t, scannerCounter.IsMonotonic)
	require.Equal(t, "icmp", entry(scannerCounter.Points[0].Attributes, "protocol"))
	require.InDelta(t, 100.0, scannerCounter.Points[0].Value, 1e-9)
	require.Equal(t, "%", metrics["sweep.scanner.rx_drop_rate_percent"].Unit)
	require.InDelta(t, 0.5, metrics["sweep.scanner.rx_drop_rate_percent"].Points[0].Value, 1e-9)

	require.Equal(t, "By", metrics["sweep.banner_grab.match_batch_bytes_total"].Unit)
	require.InDelta(t, 512.0, metrics["sweep.banner_grab.match_batch_bytes_total"].Points[0].Value, 1e-9)
	require.InDelta(t, 2.0, metrics["sweep.banner_grab.inflight"].Points[0].Value, 1e-9)
}

func TestBuildNetperfMetricBatchBidirectionalAndResponderStats(t *testing.T) {
	t.Parallel()

	ctx := metricEnvelopeContext{
		AgentID:   "agent-spoke-01",
		GatewayID: "gateway-01",
		Partition: "default",
	}

	batch, err := buildNetperfMetricBatch([]netperfSample{
		{
			Kind:          netperfSampleTest,
			Timestamp:     1_795_046_400_000_000_000,
			PermitID:      "permit-1",
			TargetAddress: "192.0.2.10",
			Result: &netperf.TestResult{
				Available:        true,
				Target:           "192.0.2.10:5199",
				ResponderAgentID: "agent-hub-01",
				ResponderLabel:   "hub-east",
				PolicyID:         "policy-1",
				ProfileID:        "profile-1",
				Protocol:         netperfpb.NetperfProtocol_NETPERF_PROTOCOL_UDP,
				Direction:        netperfpb.NetperfDirection_NETPERF_DIRECTION_BIDIRECTIONAL,
				Parallel:         2,
				ExecutionSource:  netperfpb.NetperfExecutionSource_NETPERF_EXECUTION_SOURCE_ON_DEMAND,
				Upload: &netperf.PhaseResult{
					Direction:       netperfpb.NetperfDirection_NETPERF_DIRECTION_UPLOAD,
					DurationSeconds: 4.0,
					BytesSent:       4_000_000,
					BytesReceived:   3_900_000,
					BitsPerSecond:   7_800_000,
					PacketsSent:     3333,
					PacketsReceived: 3250,
					PacketsLost:     83,
					LossPercent:     2.49,
					JitterMs:        0.42,
				},
				Download: &netperf.PhaseResult{
					Direction:       netperfpb.NetperfDirection_NETPERF_DIRECTION_DOWNLOAD,
					DurationSeconds: 4.0,
					BytesSent:       5_000_000,
					BytesReceived:   5_000_000,
					BitsPerSecond:   10_000_000,
					PacketsSent:     4166,
					PacketsReceived: 4166,
					PacketsLost:     0,
					LossPercent:     0,
					JitterMs:        0.15,
				},
			},
		},
		{
			Kind:      netperfSampleResponderStats,
			Timestamp: 1_795_046_405_000_000_000,
			ResponderStats: netperf.ResponderSnapshot{
				ActiveSessions:      2,
				SessionsTotal:       19,
				BusyRejectionsTotal: 3,
				BytesTotal:          99_000_000,
			},
		},
	}, ctx)
	require.NoError(t, err)
	require.Equal(t, "rperf-metrics", batch.GetIngestIdentity().GetSource())
	require.Equal(t, "agent", batch.GetIngestIdentity().GetProducerKind())
	require.Equal(t, "rperf", batch.GetResource().GetServiceName())

	byName := metricsByName(batch)
	require.Len(t, byName["rperf.available"].GetPoints(), 2)
	require.Equal(t, "upload", entry(byName["rperf.available"].GetPoints()[0].GetAttributes(), "direction"))
	require.Equal(t, "download", entry(byName["rperf.available"].GetPoints()[1].GetAttributes(), "direction"))
	require.Equal(t, "hub-east", entry(byName["rperf.available"].GetPoints()[0].GetAttributes(), "target"))
	require.Equal(t, "udp", entry(byName["rperf.available"].GetPoints()[0].GetAttributes(), "protocol"))
	require.Equal(t, "on_demand", entry(byName["rperf.available"].GetPoints()[0].GetAttributes(), "execution_source"))
	require.Equal(t, "permit-1", entry(byName["rperf.available"].GetPoints()[0].GetMetadata(), "permit_id"))
	require.InDelta(t, 7_800_000.0, byName["rperf.bits_per_second"].GetPoints()[0].GetValue(), 1e-6)
	require.InDelta(t, 0.15, byName["rperf.jitter_ms"].GetPoints()[1].GetValue(), 1e-6)
	require.InDelta(t, 2.0, byName["rperf.responder_active_sessions"].GetPoints()[0].GetValue(), 1e-6)
	require.InDelta(t, 3.0, byName["rperf.responder_busy_rejections_total"].GetPoints()[0].GetValue(), 1e-6)
	require.InDelta(t, 99_000_000.0, byName["rperf.responder_bytes_total"].GetPoints()[0].GetValue(), 1e-6)
}

func TestBuildNetperfMetricBatchFailedBidirectionalKeepsRequestedDirection(t *testing.T) {
	t.Parallel()

	batch, err := buildNetperfMetricBatch([]netperfSample{
		{
			Kind:          netperfSampleTest,
			Timestamp:     1_795_046_400_000_000_000,
			TargetAddress: "192.0.2.10",
			Result: &netperf.TestResult{
				Available:        false,
				Error:            "responder unreachable",
				ResponderAgentID: "agent-hub-01",
				Protocol:         netperfpb.NetperfProtocol_NETPERF_PROTOCOL_TCP,
				Direction:        netperfpb.NetperfDirection_NETPERF_DIRECTION_BIDIRECTIONAL,
				Parallel:         1,
				ExecutionSource:  netperfpb.NetperfExecutionSource_NETPERF_EXECUTION_SOURCE_ON_DEMAND,
			},
		},
	}, metricEnvelopeContext{AgentID: "agent-spoke-01", GatewayID: "gateway-01", Partition: "default"})
	require.NoError(t, err)

	byName := metricsByName(batch)
	points := byName["rperf.available"].GetPoints()
	require.Len(t, points, 1)
	require.Equal(t, "bidirectional", entry(points[0].GetAttributes(), "direction"))
	require.InDelta(t, 0.0, points[0].GetValue(), 1e-9)
	require.Equal(t, "responder unreachable", entry(points[0].GetMetadata(), "error"))
	require.Nil(t, byName["rperf.bits_per_second"])
}

func metricsByName(batch *metricpb.MetricBatch) map[string]*metricpb.Metric {
	metrics := make(map[string]*metricpb.Metric, len(batch.Metrics))
	for _, metric := range batch.Metrics {
		metrics[metric.Name] = metric
	}

	return metrics
}

func metricsByNameAndObservedAt(batch *metricpb.MetricBatch, name string) map[uint64]*metricpb.Metric {
	metrics := make(map[uint64]*metricpb.Metric)
	for _, metric := range batch.Metrics {
		if metric.Name != name || len(metric.Points) == 0 {
			continue
		}

		metrics[metric.Points[0].ObservedAtUnixNano] = metric
	}

	return metrics
}

func entry(entries []*metricpb.StringMapEntry, key string) string {
	for _, entry := range entries {
		if entry.Key == key {
			return entry.Value
		}
	}

	return ""
}

// A string-typed OID - a software version, a node role, a service name - has no
// float representation, and used to be dropped here before it ever reached the
// consumer. That left it with nowhere to land at all, since
// timeseries_metrics.value is NOT NULL double precision.
func TestBuildSNMPMetricBatchKeepsStringReadings(t *testing.T) {
	t.Parallel()

	batch, err := buildSNMPMetricBatch([]snmpMetricResult{
		{
			Target:    "clearpass-a",
			Host:      "10.0.0.30",
			Metric:    "node_version",
			OID:       ".1.3.6.1.4.1.14823.1.6.1.1.1.1.1.3.0",
			Value:     "6.11.15",
			RawValue:  "6.11.15",
			Timestamp: time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:  "string",
		},
	}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: defaultPartition})
	require.NoError(t, err)

	require.Len(t, batch.Metrics, 1)

	point := batch.Metrics[0].Points[0]
	require.Equal(t, "6.11.15", point.RawValue)

	// The marker lives in metadata, never in tags or attributes: those feed the
	// consumer's series key, so a marker there would fork every SNMP series.
	require.Equal(t, "true", entry(point.Metadata, "non_numeric"))
	require.Empty(t, entry(point.Attributes, "non_numeric"))
	require.Empty(t, entry(batch.Metrics[0].Tags, "non_numeric"))
}

// A reading with neither a number nor a raw string is genuinely nothing to
// record, and must still be dropped rather than stored as an empty fact.
func TestBuildSNMPMetricBatchStillDropsValuelessReadings(t *testing.T) {
	t.Parallel()

	batch, err := buildSNMPMetricBatch([]snmpMetricResult{
		{
			Target:    "clearpass-a",
			Host:      "10.0.0.30",
			Metric:    "node_version",
			OID:       ".1.3.6.1.4.1.14823.1.6.1.1.1.1.1.3.0",
			Value:     nil,
			RawValue:  nil,
			Timestamp: time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:  "string",
		},
	}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: defaultPartition})

	require.ErrorIs(t, err, errSnmpNoMetricPoints)
	require.Nil(t, batch)
}

// The walk index rides as its own metadata field. Recovering it from
// interface_uid instead would be wrong for a scalar get on a non-interface OID
// whose last arc is a positive integer, where ifIndexForSNMPPoint derives
// "ifindex:<last arc>" from the OID itself.
func TestBuildSNMPMetricBatchCarriesRawOIDIndex(t *testing.T) {
	t.Parallel()

	batch, err := buildSNMPMetricBatch([]snmpMetricResult{
		{
			Target:    "clearpass-a",
			Host:      "10.0.0.30",
			Metric:    "service_name",
			OID:       ".1.3.6.1.4.1.14823.1.6.1.1.3.1.1.2.4",
			OIDIndex:  "4",
			Value:     "radius",
			RawValue:  "radius",
			Timestamp: time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:  "string",
		},
		{
			Target:    "clearpass-a",
			Host:      "10.0.0.30",
			Metric:    "node_role",
			OID:       ".1.3.6.1.4.1.14823.1.6.1.1.1.1.1.5.0",
			Value:     "publisher",
			RawValue:  "publisher",
			Timestamp: time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:  "string",
		},
	}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: defaultPartition})
	require.NoError(t, err)

	require.Len(t, batch.Metrics, 2)

	byName := map[string]*metricpb.MetricPoint{}
	for _, metric := range batch.Metrics {
		byName[metric.Name] = metric.Points[0]
	}

	require.Equal(t, "4", entry(byName["service_name"].Metadata, "oid_index"))
	// A scalar get has no index, and must not be given one.
	require.Empty(t, entry(byName["node_role"].Metadata, "oid_index"))
}

func TestBuildSNMPMetricBatchEmitsMaxCounterRateInMetadataOnly(t *testing.T) {
	t.Parallel()

	ifIndex := 7
	batch, err := buildSNMPMetricBatch([]snmpMetricResult{
		{
			Target:                  "router-a",
			Host:                    "192.0.2.20",
			Metric:                  "ifHCInOctets",
			OID:                     ".1.3.6.1.2.1.31.1.1.1.6.7",
			Value:                   uint64(123456),
			RawValue:                uint64(123456),
			Timestamp:               time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:                "counter",
			IfIndex:                 &ifIndex,
			InterfaceUID:            "ifindex:7",
			MaxCounterRatePerSecond: 15_625_000_000, // 100 Gbps -> must be plain decimal, not 1.5625e+10
		},
		{
			Target:                  "router-a",
			Host:                    "192.0.2.20",
			Metric:                  "ifHCInUcastPkts",
			OID:                     ".1.3.6.1.2.1.31.1.1.1.7.7",
			Value:                   uint64(99),
			RawValue:                uint64(99),
			Timestamp:               time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:                "counter",
			IfIndex:                 &ifIndex,
			InterfaceUID:            "ifindex:7",
			MaxCounterRatePerSecond: 2_441_406.25,
		},
		{
			Target:                  "router-a",
			Host:                    "192.0.2.20",
			Metric:                  "node_version",
			OID:                     ".1.3.6.1.4.1.14823.1.6.1.1.1.1.1.3.0",
			Value:                   "1.2.3",
			RawValue:                "1.2.3",
			Timestamp:               time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:                "string",
			MaxCounterRatePerSecond: 1234, // non-numeric reading must never emit ceiling
		},
		{
			Target:                  "router-a",
			Host:                    "192.0.2.20",
			Metric:                  "ifOutOctets",
			OID:                     ".1.3.6.1.2.1.2.2.1.16.7",
			Value:                   uint64(42),
			RawValue:                uint64(42),
			Timestamp:               time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:                "counter",
			IfIndex:                 &ifIndex,
			InterfaceUID:            "ifindex:7",
			MaxCounterRatePerSecond: math.NaN(),
		},
		{
			Target:                  "router-a",
			Host:                    "192.0.2.20",
			Metric:                  "ifInErrors",
			OID:                     ".1.3.6.1.2.1.2.2.1.14.7",
			Value:                   uint64(0),
			RawValue:                uint64(0),
			Timestamp:               time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:                "counter",
			IfIndex:                 &ifIndex,
			InterfaceUID:            "ifindex:7",
			MaxCounterRatePerSecond: math.Inf(1),
		},
	}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: defaultPartition})
	require.NoError(t, err)

	plainDecimal := regexp.MustCompile(`^[0-9]+(\.[0-9]+){0,1}$`)
	byName := metricsByName(batch)

	octetsMetric := byName["ifHCInOctets"]
	octetsRate := entry(octetsMetric.Points[0].Metadata, "max_counter_rate_per_second")
	require.Equal(t, "15625000000", octetsRate)
	require.Regexp(t, plainDecimal, octetsRate)
	require.Empty(t, entry(octetsMetric.Points[0].Attributes, "max_counter_rate_per_second"))
	require.Empty(t, entry(octetsMetric.Tags, "max_counter_rate_per_second"))

	pktsMetric := byName["ifHCInUcastPkts"]
	pktsRate := entry(pktsMetric.Points[0].Metadata, "max_counter_rate_per_second")
	require.Equal(t, "2441406.25", pktsRate)
	require.Regexp(t, plainDecimal, pktsRate)

	require.Empty(t, entry(byName["node_version"].Points[0].Metadata, "max_counter_rate_per_second"))
	require.Empty(t, entry(byName["ifOutOctets"].Points[0].Metadata, "max_counter_rate_per_second"))
	require.Empty(t, entry(byName["ifInErrors"].Points[0].Metadata, "max_counter_rate_per_second"))
}

func TestBuildSNMPMetricBatch_ResetAnchorAndMetadata(t *testing.T) {
	ifIndex := 4
	sysUp := uint32(12_345)
	discontZero := uint32(0)

	batch, err := buildSNMPMetricBatch([]snmpMetricResult{
		{
			Target:                     "router-a",
			Host:                       "192.0.2.20",
			Metric:                     "ifInOctets",
			OID:                        ".1.3.6.1.2.1.31.1.1.1.6.4",
			Value:                      uint64(1)<<33 + 1,
			RawValue:                   uint64(1)<<33 + 1,
			Timestamp:                  time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:                   "counter",
			CounterWidth:               64,
			IfIndex:                    &ifIndex,
			InterfaceUID:               "ifindex:4",
			ResetAnchor:                "sysUpTime:1780000000;ifCounterDiscontinuityTime:0",
			SysUpTime:                  &sysUp,
			IfCounterDiscontinuityTime: &discontZero,
		},
		{
			Target:       "router-a",
			Host:         "192.0.2.20",
			Metric:       "ifOutOctets",
			OID:          ".1.3.6.1.2.1.2.2.1.16.4",
			Value:        uint64(10),
			RawValue:     uint64(10),
			Timestamp:    time.Date(2026, 6, 12, 0, 0, 0, 0, time.UTC),
			DataType:     "counter",
			IfIndex:      &ifIndex,
			InterfaceUID: "ifindex:4",
		},
	}, metricEnvelopeContext{AgentID: "agent-1", GatewayID: "gateway-1", Partition: defaultPartition})
	require.NoError(t, err)

	byName := metricsByName(batch)
	inMetric := byName["ifInOctets"]
	require.NotNil(t, inMetric)
	pt := inMetric.Points[0]
	require.Equal(t, "sysUpTime:1780000000;ifCounterDiscontinuityTime:0", pt.ResetAnchor)
	require.Equal(t, ".1.3.6.1.2.1.31.1.1.1.6.4", entry(pt.Metadata, "oid"))
	require.Equal(t, "12345", entry(pt.Metadata, "sys_up_time"))
	require.Equal(t, "0", entry(pt.Metadata, "if_counter_discontinuity_time"))
	require.Empty(t, entry(pt.Attributes, "sys_up_time"))
	require.Empty(t, entry(pt.Attributes, "if_counter_discontinuity_time"))
	require.Empty(t, entry(inMetric.Tags, "sys_up_time"))
	require.Empty(t, entry(inMetric.Tags, "if_counter_discontinuity_time"))

	outMetric := byName["ifOutOctets"]
	require.NotNil(t, outMetric)
	require.Empty(t, outMetric.Points[0].ResetAnchor)
	require.Empty(t, entry(outMetric.Points[0].Metadata, "sys_up_time"))
	require.Empty(t, entry(outMetric.Points[0].Metadata, "if_counter_discontinuity_time"))
}
