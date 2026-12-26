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
	"context"
	"errors"
	"net"
	"path/filepath"
	"regexp"
	"sync"
	"testing"
	"time"

	snmpchecker "github.com/carverauto/serviceradar/go/pkg/agent/snmp"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/require"
	"google.golang.org/protobuf/proto"
)

func TestBuildSNMPDrainedResultsPreservesCounterSemantics(t *testing.T) {
	statuses := map[string]snmpchecker.TargetStatus{
		"core-switch": {
			HostIP: "10.0.0.20",
			Target: &snmpchecker.Target{
				OIDs: []snmpchecker.OIDConfig{
					{
						OID:      ".1.3.6.1.2.1.31.1.1.1.6.7",
						Name:     "ifHCInOctets::ifindex:7",
						DataType: snmpchecker.TypeCounter,
						Scale:    1,
						Delta:    true,
					},
				},
			},
		},
	}

	observedAt := time.Date(2026, 6, 13, 18, 20, 0, 0, time.UTC)

	metrics := map[string][]snmpchecker.DataPoint{
		"core-switch|ifHCInOctets::ifindex:7": {
			{
				OIDName:                 "ifHCInOctets::ifindex:7",
				Value:                   uint64(9_007_199_254_740_993),
				RawValue:                uint64(9_007_199_254_740_993),
				Timestamp:               observedAt,
				DataType:                snmpchecker.TypeCounter,
				Scale:                   1,
				Delta:                   false,
				Kind:                    "sum",
				Temporality:             "cumulative",
				IsMonotonic:             true,
				CounterWidth:            64,
				MaxCounterRatePerSecond: 1_562_500_000,
			},
		},
	}

	results := (&PushLoop{}).buildSNMPDrainedResults(statuses, metrics, "")
	require.Len(t, results, 1)

	result := results[0]
	require.Equal(t, "core-switch", result.Target)
	require.Equal(t, "10.0.0.20", result.Host)
	require.Equal(t, "ifHCInOctets", result.Metric)
	require.Equal(t, ".1.3.6.1.2.1.31.1.1.1.6.7", result.OID)
	require.Equal(t, uint64(9_007_199_254_740_993), result.Value)
	require.Equal(t, uint64(9_007_199_254_740_993), result.RawValue)
	require.Equal(t, "counter", result.DataType)
	require.False(t, result.Delta)
	require.Equal(t, "sum", result.Kind)
	require.Equal(t, "cumulative", result.Temporality)
	require.True(t, result.IsMonotonic)
	require.Equal(t, 64, result.CounterWidth)
	require.InDelta(t, 1_562_500_000.0, result.MaxCounterRatePerSecond, 1e-6)
	require.Equal(t, "ifindex:7", result.InterfaceUID)
	require.NotNil(t, result.IfIndex)
	require.Equal(t, 7, *result.IfIndex)
	require.Equal(t, observedAt, result.Timestamp)
}

func TestBuildSNMPDrainedResultsTagsWalkedIfTableRows(t *testing.T) {
	statuses := map[string]snmpchecker.TargetStatus{
		"udm": {
			HostIP: "192.168.2.254",
			Target: &snmpchecker.Target{
				OIDs: []snmpchecker.OIDConfig{
					{
						OID:      ".1.3.6.1.2.1.31.1.1.1.6",
						Name:     "ifInOctets",
						DataType: snmpchecker.TypeCounter,
						Scale:    1,
						Delta:    true,
						Mode:     snmpchecker.ModeWalk,
					},
					{
						OID:      ".1.3.6.1.2.1.31.1.1.1.6.13",
						Name:     "ifInOctets::ifindex:13",
						DataType: snmpchecker.TypeCounter,
						Scale:    1,
						Delta:    true,
					},
				},
			},
		},
	}

	observedAt := time.Date(2026, 8, 20, 6, 57, 0, 0, time.UTC)
	metrics := map[string][]snmpchecker.DataPoint{
		"udm|ifInOctets::index:13": {
			{
				OIDName:      "ifInOctets::index:13",
				OIDIndex:     "13",
				Value:        uint64(100),
				RawValue:     uint64(100),
				Timestamp:    observedAt,
				DataType:     snmpchecker.TypeCounter,
				Kind:         "sum",
				Temporality:  "cumulative",
				IsMonotonic:  true,
				CounterWidth: 64,
			},
		},
		"udm|ifInOctets::index:520": {
			{
				OIDName:      "ifInOctets::index:520",
				OIDIndex:     "520",
				Value:        uint64(200),
				RawValue:     uint64(200),
				Timestamp:    observedAt,
				DataType:     snmpchecker.TypeCounter,
				Kind:         "sum",
				Temporality:  "cumulative",
				IsMonotonic:  true,
				CounterWidth: 64,
			},
		},
	}

	results := (&PushLoop{}).buildSNMPDrainedResults(statuses, metrics, "")
	require.Len(t, results, 2)

	byIndex := map[int]snmpMetricResult{}
	for _, result := range results {
		require.NotNil(t, result.IfIndex, "walked IF-MIB rows must carry ifIndex, got %+v", result)
		byIndex[*result.IfIndex] = result
	}

	row13 := byIndex[13]
	require.Equal(t, "ifInOctets", row13.Metric)
	require.Equal(t, "ifindex:13", row13.InterfaceUID)
	require.Equal(t, ".1.3.6.1.2.1.31.1.1.1.6.13", row13.OID)

	row520 := byIndex[520]
	require.Equal(t, "ifInOctets", row520.Metric)
	require.Equal(t, "ifindex:520", row520.InterfaceUID)
	require.Equal(t, ".1.3.6.1.2.1.31.1.1.1.6.520", row520.OID)
}

func TestBuildSNMPDrainedResultsDoesNotTreatNonIfTableWalkIndexAsIfIndex(t *testing.T) {
	statuses := map[string]snmpchecker.TargetStatus{
		"clearpass": {
			HostIP: "10.0.0.8",
			Target: &snmpchecker.Target{
				OIDs: []snmpchecker.OIDConfig{
					{
						OID:      ".1.3.6.1.4.1.14823.1.6.1.1.3.1.1.4",
						Name:     "cppmServiceCount",
						DataType: snmpchecker.TypeGauge,
						Scale:    1,
						Mode:     snmpchecker.ModeWalk,
					},
				},
			},
		},
	}

	metrics := map[string][]snmpchecker.DataPoint{
		"clearpass|cppmServiceCount::index:3": {
			{
				OIDName:   "cppmServiceCount::index:3",
				OIDIndex:  "3",
				Value:     uint64(12),
				Timestamp: time.Date(2026, 8, 20, 6, 57, 0, 0, time.UTC),
				DataType:  snmpchecker.TypeGauge,
			},
		},
	}

	results := (&PushLoop{}).buildSNMPDrainedResults(statuses, metrics, "")
	require.Len(t, results, 1)
	require.Equal(t, "cppmServiceCount", results[0].Metric)
	require.Equal(t, "index:3", results[0].InterfaceUID)
	require.Nil(t, results[0].IfIndex)
}

func TestBuildSNMPDrainedResultsCopiesProfileID(t *testing.T) {
	profileID := "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
	statuses := map[string]snmpchecker.TargetStatus{
		"clearpass": {
			HostIP: "10.0.0.8",
			Target: &snmpchecker.Target{
				ID: "target-1",
				OIDs: []snmpchecker.OIDConfig{
					{
						OID:      ".1.3.6.1.4.1.14823.1.6.1.1.1.1.1.3.0",
						Name:     "node_version",
						DataType: snmpchecker.TypeString,
					},
				},
			},
		},
	}

	metrics := map[string][]snmpchecker.DataPoint{
		"clearpass|node_version": {
			{
				OIDName:   "node_version",
				Value:     "6.11.15",
				RawValue:  "6.11.15",
				Timestamp: time.Date(2026, 8, 30, 0, 0, 0, 0, time.UTC),
				DataType:  snmpchecker.TypeString,
			},
		},
	}

	results := (&PushLoop{}).buildSNMPDrainedResults(statuses, metrics, profileID)
	require.Len(t, results, 1)
	require.Equal(t, profileID, results[0].ProfileID)
	require.Equal(t, "6.11.15", results[0].Value)
}

func TestBuildSNMPDrainedResultsToMetricBatch_MaxCounterRateInMetadataOnly(t *testing.T) {
	observedAt := time.Date(2026, 6, 14, 12, 0, 0, 0, time.UTC)
	statuses := map[string]snmpchecker.TargetStatus{
		"router-a": {
			HostIP: "192.0.2.20",
			Target: &snmpchecker.Target{
				OIDs: []snmpchecker.OIDConfig{
					{
						OID:      ".1.3.6.1.2.1.31.1.1.1.6.7",
						Name:     "ifHCInOctets::ifindex:7",
						DataType: snmpchecker.TypeCounter,
						Scale:    1,
					},
					{
						OID:      ".1.3.6.1.2.1.31.1.1.1.15.7",
						Name:     "ifHighSpeed::ifindex:7",
						DataType: snmpchecker.TypeGauge,
						Scale:    1,
					},
				},
			},
		},
	}

	metrics := map[string][]snmpchecker.DataPoint{
		"router-a|ifHCInOctets::ifindex:7": {
			{
				OIDName:                 "ifHCInOctets::ifindex:7",
				Value:                   uint64(500_000),
				RawValue:                uint64(500_000),
				Timestamp:               observedAt,
				DataType:                snmpchecker.TypeCounter,
				Scale:                   1,
				Kind:                    "sum",
				Temporality:             "cumulative",
				IsMonotonic:             true,
				CounterWidth:            64,
				MaxCounterRatePerSecond: 1_562_500_000,
			},
		},
		"router-a|ifHighSpeed::ifindex:7": {
			{
				OIDName:   "ifHighSpeed::ifindex:7",
				Value:     float64(10_000),
				Timestamp: observedAt,
				DataType:  snmpchecker.TypeGauge,
				Scale:     1,
			},
		},
		"router-a|" + snmpchecker.TargetAvailableMetric: {
			{
				OIDName:   snmpchecker.TargetAvailableMetric,
				Value:     1.0,
				RawValue:  true,
				Timestamp: observedAt,
				DataType:  snmpchecker.TypeBoolean,
				Scale:     1,
				Kind:      "gauge",
			},
		},
	}

	drained := (&PushLoop{}).buildSNMPDrainedResults(statuses, metrics, "")
	batch, err := buildSNMPMetricBatch(drained, metricEnvelopeContext{
		AgentID:   "agent-1",
		GatewayID: "gateway-1",
		Partition: defaultPartition,
	})
	require.NoError(t, err)

	plainDecimal := regexp.MustCompile(`^[0-9]+(\.[0-9]+){0,1}$`)
	byName := metricsByName(batch)

	octets := byName["ifHCInOctets"]
	require.NotNil(t, octets)
	rate := entry(octets.Points[0].Metadata, "max_counter_rate_per_second")
	require.Equal(t, "1562500000", rate)
	require.Regexp(t, plainDecimal, rate)
	require.Empty(t, entry(octets.Points[0].Attributes, "max_counter_rate_per_second"))
	require.Empty(t, entry(octets.Tags, "max_counter_rate_per_second"))

	highSpeed := byName["ifHighSpeed"]
	require.NotNil(t, highSpeed)
	require.Empty(t, entry(highSpeed.Points[0].Metadata, "max_counter_rate_per_second"))

	avail := byName[snmpchecker.TargetAvailableMetric]
	require.NotNil(t, avail)
	require.Empty(t, entry(avail.Points[0].Metadata, "max_counter_rate_per_second"))
}

func startLoopbackSNMPResponder(
	t *testing.T,
	handler func(pkt *gosnmp.SnmpPacket) *gosnmp.SnmpPacket,
) uint16 {
	t.Helper()

	conn, err := new(net.ListenConfig).ListenPacket(t.Context(), "udp", "127.0.0.1:0")
	require.NoError(t, err)

	udpAddr, ok := conn.LocalAddr().(*net.UDPAddr)
	require.True(t, ok)

	done := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		decoder := &gosnmp.GoSNMP{MaxOids: gosnmp.MaxOids}
		buf := make([]byte, 64*1024)
		for {
			_ = conn.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
			n, addr, readErr := conn.ReadFrom(buf)
			if readErr != nil {
				select {
				case <-done:
					return
				default:
					var netErr net.Error
					if errors.As(readErr, &netErr) && netErr.Timeout() {
						continue
					}
					return
				}
			}

			pktCopy := make([]byte, n)
			copy(pktCopy, buf[:n])
			pkt, decErr := decoder.SnmpDecodePacket(pktCopy)
			if decErr != nil {
				continue
			}

			reply := handler(pkt)
			if reply == nil {
				continue
			}

			raw, encErr := reply.MarshalMsg()
			if encErr != nil {
				continue
			}
			_, _ = conn.WriteTo(raw, addr)
		}
	}()

	t.Cleanup(func() {
		close(done)
		_ = conn.Close()
		wg.Wait()
	})

	return uint16(udpAddr.Port)
}

// TestSNMPServiceLoopbackUDP_EndToEndMetricBatch drives the real SNMPService,
// SNMPCollector, SNMPClientImpl, SNMPAggregator, PushLoop.buildSNMPDrainedResults,
// and buildSNMPMetricBatch protobuf serialization over loopback UDP.
func TestSNMPServiceLoopbackUDP_EndToEndMetricBatch(t *testing.T) {
	walkRows := map[string][]gosnmp.SnmpPDU{
		".1.3.6.1.2.1.31.1.1.1.15": {
			{Name: ".1.3.6.1.2.1.31.1.1.1.15.7", Type: gosnmp.Gauge32, Value: uint(10_000)}, // 10 Gbps in Mbps
		},
		".1.3.6.1.2.1.31.1.1.1.6": {
			{Name: ".1.3.6.1.2.1.31.1.1.1.6.7", Type: gosnmp.Counter64, Value: uint64(420_000)},
		},
	}

	healthyGet := map[string]gosnmp.SnmpPDU{
		".1.3.6.1.2.1.2.2.1.5.3":    {Name: ".1.3.6.1.2.1.2.2.1.5.3", Type: gosnmp.Gauge32, Value: uint(1_000_000_000)},
		".1.3.6.1.2.1.2.2.1.11.3":   {Name: ".1.3.6.1.2.1.2.2.1.11.3", Type: gosnmp.Counter32, Value: uint(55)},
		".1.3.6.1.2.1.2.2.1.13.3":   {Name: ".1.3.6.1.2.1.2.2.1.13.3", Type: gosnmp.Counter32, Value: uint(3)},
		".1.3.6.1.2.1.2.2.1.14.3":   {Name: ".1.3.6.1.2.1.2.2.1.14.3", Type: gosnmp.Counter32, Value: uint(1)},
		".1.3.6.1.4.1.99999.1.15.7": {Name: ".1.3.6.1.4.1.99999.1.15.7", Type: gosnmp.Gauge32, Value: uint(999_999)},
		".1.3.6.1.2.1.4.3.0":        {Name: ".1.3.6.1.2.1.4.3.0", Type: gosnmp.Counter32, Value: uint(888)},
		".1.3.6.1.2.1.1.5.0":        {Name: ".1.3.6.1.2.1.1.5.0", Type: gosnmp.OctetString, Value: []byte("router-healthy")},
	}

	partialBadOID := ".1.3.6.1.2.1.2.2.1.10.99"
	partialGet := map[string]gosnmp.SnmpPDU{
		".1.3.6.1.2.1.31.1.1.1.15.7": {Name: ".1.3.6.1.2.1.31.1.1.1.15.7", Type: gosnmp.Gauge32, Value: uint(10_000)},
		".1.3.6.1.2.1.31.1.1.1.6.7":  {Name: ".1.3.6.1.2.1.31.1.1.1.6.7", Type: gosnmp.Counter64, Value: uint64(777_000)},
		".1.3.6.1.2.1.4.3.0":         {Name: ".1.3.6.1.2.1.4.3.0", Type: gosnmp.Counter32, Value: uint(321)},
	}

	port := startLoopbackSNMPResponder(t, func(pkt *gosnmp.SnmpPacket) *gosnmp.SnmpPacket {
		if pkt.PDUType == gosnmp.GetBulkRequest || pkt.PDUType == gosnmp.GetNextRequest {
			root := pkt.Variables[0].Name
			rows := append([]gosnmp.SnmpPDU{}, walkRows[root]...)
			rows = append(rows, gosnmp.SnmpPDU{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView})
			return &gosnmp.SnmpPacket{
				Version:   pkt.Version,
				Community: pkt.Community,
				PDUType:   gosnmp.GetResponse,
				RequestID: pkt.RequestID,
				Variables: rows,
			}
		}

		if pkt.Community == "partial" {
			for idx, v := range pkt.Variables {
				if v.Name == partialBadOID {
					return &gosnmp.SnmpPacket{
						Version:    pkt.Version,
						Community:  pkt.Community,
						PDUType:    gosnmp.GetResponse,
						RequestID:  pkt.RequestID,
						Error:      gosnmp.GenErr,
						ErrorIndex: uint8(idx + 1),
						Variables:  pkt.Variables,
					}
				}
			}
			vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
			for i, v := range pkt.Variables {
				if pdu, ok := partialGet[v.Name]; ok {
					vars[i] = pdu
				} else {
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
				}
			}
			return &gosnmp.SnmpPacket{
				Version:   pkt.Version,
				Community: pkt.Community,
				PDUType:   gosnmp.GetResponse,
				RequestID: pkt.RequestID,
				Variables: vars,
			}
		}

		vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
		for i, v := range pkt.Variables {
			if pdu, ok := healthyGet[v.Name]; ok {
				vars[i] = pdu
			} else {
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
			}
		}
		return &gosnmp.SnmpPacket{
			Version:   pkt.Version,
			Community: pkt.Community,
			PDUType:   gosnmp.GetResponse,
			RequestID: pkt.RequestID,
			Variables: vars,
		}
	})

	cfg := &snmpchecker.SNMPConfig{
		Enabled:   true,
		ProfileID: "profile-3508",
		Targets: []snmpchecker.Target{
			{
				Name:      "router-healthy",
				Host:      "127.0.0.1",
				Port:      port,
				Community: "healthy",
				Version:   snmpchecker.Version2c,
				Interval:  snmpchecker.Duration(5 * time.Second),
				Timeout:   snmpchecker.Duration(250 * time.Millisecond),
				Retries:   1,
				OIDs: []snmpchecker.OIDConfig{
					{OID: ".1.3.6.1.2.1.31.1.1.1.6", Name: "ifHCInOctets", DataType: snmpchecker.TypeCounter, Scale: 1, Mode: snmpchecker.ModeWalk},
					{OID: ".1.3.6.1.2.1.2.2.1.11.3", Name: "ifInUcastPkts::ifindex:3", DataType: snmpchecker.TypeCounter, Scale: 1},
					{OID: ".1.3.6.1.2.1.2.2.1.13.3", Name: "ifInDiscards::ifindex:3", DataType: snmpchecker.TypeCounter, Scale: 1},
					{OID: ".1.3.6.1.2.1.2.2.1.14.3", Name: "ifInErrors::ifindex:3", DataType: snmpchecker.TypeCounter, Scale: 1},
					{OID: ".1.3.6.1.2.1.2.2.1.5.3", Name: "ifSpeed::ifindex:3", DataType: snmpchecker.TypeGauge, Scale: 1},
					{OID: ".1.3.6.1.4.1.99999.1.15.7", Name: "ifHighSpeed::ifindex:7", DataType: snmpchecker.TypeGauge, Scale: 1},
					{OID: ".1.3.6.1.2.1.4.3.0", Name: "ipInReceives", DataType: snmpchecker.TypeCounter, Scale: 1},
					{OID: ".1.3.6.1.2.1.1.5.0", Name: "sysName", DataType: snmpchecker.TypeString, Scale: 1},
					{OID: ".1.3.6.1.2.1.31.1.1.1.15", Name: "ifHighSpeed", DataType: snmpchecker.TypeGauge, Scale: 1_000_000, Mode: snmpchecker.ModeWalk},
				},
			},
			{
				Name:      "router-partial",
				Host:      "127.0.0.1",
				Port:      port,
				Community: "partial",
				Version:   snmpchecker.Version2c,
				Interval:  snmpchecker.Duration(5 * time.Second),
				Timeout:   snmpchecker.Duration(250 * time.Millisecond),
				Retries:   1,
				OIDs: []snmpchecker.OIDConfig{
					{OID: ".1.3.6.1.2.1.31.1.1.1.6.7", Name: "ifHCInOctets::ifindex:7", DataType: snmpchecker.TypeCounter, Scale: 1},
					{OID: ".1.3.6.1.2.1.31.1.1.1.15.7", Name: "ifHighSpeed::ifindex:7", DataType: snmpchecker.TypeGauge, Scale: 1},
					{OID: ".1.3.6.1.2.1.4.3.0", Name: "ipInReceives", DataType: snmpchecker.TypeCounter, Scale: 1},
					{OID: partialBadOID, Name: "ifInOctets::ifindex:99", DataType: snmpchecker.TypeCounter, Scale: 1},
				},
			},
		},
	}

	svc, err := NewSNMPAgentService(SNMPAgentServiceConfig{
		AgentID:    "agent-live-test",
		Partition:  defaultPartition,
		CachePath:  filepath.Join(t.TempDir(), "snmp-cache.json"),
		Logger:     logger.NewTestLogger(),
		TestConfig: cfg,
	})
	require.NoError(t, err)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	require.NoError(t, svc.Start(ctx))
	defer func() { _ = svc.Stop(context.Background()) }()

	accumulated := make(map[string][]snmpchecker.DataPoint)
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		drained, drainErr := svc.DrainMetrics(ctx)
		require.NoError(t, drainErr)
		for k, pts := range drained {
			accumulated[k] = append(accumulated[k], pts...)
		}
		if len(accumulated["router-healthy|"+snmpchecker.TargetAvailableMetric]) > 0 &&
			len(accumulated["router-partial|"+snmpchecker.TargetAvailableMetric]) > 0 {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	require.NotEmpty(t, accumulated["router-healthy|"+snmpchecker.TargetAvailableMetric], "timed out waiting for healthy target poll")
	require.NotEmpty(t, accumulated["router-partial|"+snmpchecker.TargetAvailableMetric], "timed out waiting for partial target poll")

	statuses, err := svc.GetTargetStatuses(ctx)
	require.NoError(t, err)

	results := (&PushLoop{}).buildSNMPDrainedResults(statuses, accumulated, svc.GetProfileID())
	batch, err := buildSNMPMetricBatch(results, metricEnvelopeContext{
		AgentID:   "agent-live-test",
		GatewayID: "gateway-live-test",
		Partition: defaultPartition,
	})
	require.NoError(t, err)

	wireBytes, err := proto.Marshal(batch)
	require.NoError(t, err)

	var decoded metricpb.MetricBatch
	require.NoError(t, proto.Unmarshal(wireBytes, &decoded))

	plainDecimal := regexp.MustCompile(`^[0-9]+(\.[0-9]+){0,1}$`)
	byTargetMetric := make(map[string]*metricpb.Metric)
	for _, m := range decoded.Metrics {
		target := entry(m.Tags, "target")
		key := target + "|" + m.Name
		// Prefer IF-MIB metric over enterprise spoof if names match; disambiguate by OID when needed.
		if _, ok := byTargetMetric[key]; ok {
			t.Logf("additional metric %s oid=%s meta_rate=%q", key, entry(m.Points[0].Metadata, "oid"), entry(m.Points[0].Metadata, "max_counter_rate_per_second"))
			continue
		}
		byTargetMetric[key] = m
	}

	assertCeiling := func(key, wantRate string) {
		t.Helper()
		m, ok := byTargetMetric[key]
		require.True(t, ok, "missing metric %s", key)
		pt := m.Points[0]
		rate := entry(pt.Metadata, "max_counter_rate_per_second")
		require.Equal(t, wantRate, rate, "metric %s", key)
		require.Regexp(t, plainDecimal, rate)
		require.Empty(t, entry(pt.Attributes, "max_counter_rate_per_second"))
		require.Empty(t, entry(m.Tags, "max_counter_rate_per_second"))
		t.Logf("LIVE METRIC %s oid=%s value=%.0f metadata.max_counter_rate_per_second=%s",
			key, entry(pt.Metadata, "oid"), pt.Value, rate)
	}

	// Healthy target assertions (walk + get mixed mode)
	assertCeiling("router-healthy|ifHCInOctets", "1562500000")
	assertCeiling("router-healthy|ifInUcastPkts", "2441406.25")
	assertCeiling("router-healthy|ifInDiscards", "2441406.25")
	assertCeiling("router-healthy|ifInErrors", "2441406.25")

	for _, noCeilingKey := range []string{
		"router-healthy|ipInReceives",
		"router-healthy|sysName",
		"router-healthy|ifSpeed",
		"router-healthy|" + snmpchecker.TargetAvailableMetric,
	} {
		m, ok := byTargetMetric[noCeilingKey]
		require.True(t, ok, "missing metric %s", noCeilingKey)
		require.Empty(t, entry(m.Points[0].Metadata, "max_counter_rate_per_second"), "unexpected ceiling on %s", noCeilingKey)
	}
	healthyAvail := byTargetMetric["router-healthy|"+snmpchecker.TargetAvailableMetric]
	require.InDelta(t, 1.0, healthyAvail.Points[0].Value, 0)
	require.Empty(t, entry(healthyAvail.Points[0].Metadata, "error"))

	// Partial GET failure target assertions
	assertCeiling("router-partial|ifHCInOctets", "1562500000")
	require.Contains(t, byTargetMetric, "router-partial|ipInReceives")
	require.NotContains(t, byTargetMetric, "router-partial|ifInOctets")
	partialAvail := byTargetMetric["router-partial|"+snmpchecker.TargetAvailableMetric]
	require.NotNil(t, partialAvail)
	require.InDelta(t, 0.0, partialAvail.Points[0].Value, 0)
	require.Contains(t, entry(partialAvail.Points[0].Metadata, "error"), "GenErr")
	t.Logf("LIVE PARTIAL AVAILABILITY router-partial value=%.0f metadata.error=%q",
		partialAvail.Points[0].Value, entry(partialAvail.Points[0].Metadata, "error"))
}

func TestBuildSNMPDrainedResults_ThreadsResetAnchorsAndUpgradedOID(t *testing.T) {
	observedAt := time.Date(2026, 6, 12, 12, 0, 0, 0, time.UTC)
	sysUp := uint32(12_345)
	discontZero := uint32(0)

	statuses := map[string]snmpchecker.TargetStatus{
		"router-a": {
			HostIP:   "192.0.2.20",
			HostName: "router-a.example.com",
			Target: &snmpchecker.Target{
				Name: "router-a",
				OIDs: []snmpchecker.OIDConfig{
					{OID: ".1.3.6.1.2.1.2.2.1.10.4", Name: "ifInOctets::ifindex:4", DataType: snmpchecker.TypeCounter, Scale: 1},
				},
			},
		},
	}
	metrics := map[string][]snmpchecker.DataPoint{
		"router-a|ifInOctets::ifindex:4": {
			{
				OIDName:                    "ifInOctets::ifindex:4",
				OID:                        ".1.3.6.1.2.1.31.1.1.1.6.4",
				Value:                      uint64(1)<<33 + 1,
				RawValue:                   uint64(1)<<33 + 1,
				Timestamp:                  observedAt,
				DataType:                   snmpchecker.TypeCounter,
				Scale:                      1,
				Kind:                       "sum",
				Temporality:                "cumulative",
				IsMonotonic:                true,
				CounterWidth:               64,
				ResetAnchor:                "sysUpTime:1780000000;ifCounterDiscontinuityTime:0",
				SysUpTime:                  &sysUp,
				IfCounterDiscontinuityTime: &discontZero,
			},
		},
	}

	drained := (&PushLoop{}).buildSNMPDrainedResults(statuses, metrics, "")
	require.Len(t, drained, 1)
	require.Equal(t, ".1.3.6.1.2.1.31.1.1.1.6.4", drained[0].OID)
	require.Equal(t, "sysUpTime:1780000000;ifCounterDiscontinuityTime:0", drained[0].ResetAnchor)
	require.NotNil(t, drained[0].SysUpTime)
	require.Equal(t, uint32(12_345), *drained[0].SysUpTime)
	require.NotNil(t, drained[0].IfCounterDiscontinuityTime)
	require.Equal(t, uint32(0), *drained[0].IfCounterDiscontinuityTime)
}
