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
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	snmpchecker "github.com/carverauto/serviceradar/go/pkg/agent/snmp"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/mapper"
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
	require.Empty(t, results[0].InterfaceUID)
	require.Equal(t, "3", results[0].OIDIndex)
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

const (
	testLoopbackSysUpTimeOID       = ".1.3.6.1.2.1.1.3.0"
	testLoopbackInOctets4OID       = ".1.3.6.1.2.1.2.2.1.10.4"
	testLoopbackHCInOctets4OID     = ".1.3.6.1.2.1.31.1.1.1.6.4"
	testLoopbackHCInOctets7OID     = ".1.3.6.1.2.1.31.1.1.1.6.7"
	testLoopbackDiscontPrefix      = ".1.3.6.1.2.1.31.1.1.1.19."
	testLoopbackDiscont4OID        = ".1.3.6.1.2.1.31.1.1.1.19.4"
	testLoopbackDiscont7OID        = ".1.3.6.1.2.1.31.1.1.1.19.7"
	testLoopbackTargetLifecycle    = "router-lifecycle"
	testLoopbackTargetNoAnchors    = "router-no-anchors"
	testLoopbackTargetFallback     = "router-fallback"
	testLoopbackMetricHCInOctets   = "ifHCInOctets"
	testLoopbackMetricInOctetsRate = "ifInOctetsRate"
	testLoopbackUIDIf4             = "ifindex:4"
	testLoopbackUIDIf7             = "ifindex:7"
)

func marshalAndDecodeSNMPBatch(
	t *testing.T,
	svc *SNMPAgentService,
	accumulated map[string][]snmpchecker.DataPoint,
) *metricpb.MetricBatch {
	t.Helper()
	statuses, err := svc.GetTargetStatuses(context.Background())
	require.NoError(t, err)
	results := (&PushLoop{}).buildSNMPDrainedResults(statuses, accumulated, svc.GetProfileID())
	batch, err := buildSNMPMetricBatch(results, metricEnvelopeContext{
		AgentID:   "agent-live-3508",
		GatewayID: "gateway-live-3508",
		Partition: defaultPartition,
	})
	require.NoError(t, err)
	wireBytes, err := proto.Marshal(batch)
	require.NoError(t, err)
	var decoded metricpb.MetricBatch
	require.NoError(t, proto.Unmarshal(wireBytes, &decoded))
	return &decoded
}

func waitSNMPPolls(
	t *testing.T,
	svc *SNMPAgentService,
	wantCounts map[string]int,
	timeout time.Duration,
) map[string][]snmpchecker.DataPoint {
	t.Helper()
	accumulated := make(map[string][]snmpchecker.DataPoint)
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		drained, err := svc.DrainMetrics(context.Background())
		require.NoError(t, err)
		for k, pts := range drained {
			accumulated[k] = append(accumulated[k], pts...)
		}
		allMet := true
		for target, want := range wantCounts {
			if len(accumulated[target+"|"+snmpchecker.TargetAvailableMetric]) < want {
				allMet = false
				break
			}
		}
		if allMet {
			return accumulated
		}
		time.Sleep(25 * time.Millisecond)
	}
	for target, want := range wantCounts {
		got := len(accumulated[target+"|"+snmpchecker.TargetAvailableMetric])
		require.GreaterOrEqual(t, got, want, "timed out waiting for %d polls on %s", want, target)
	}
	return accumulated
}

func TestSNMPServiceLoopbackUDP_HC64AndResetAnchorMetricBatch(t *testing.T) {
	t.Run("v2c_64bit_hc_upgrade_get_and_walk_all_8_columns_metric_batch", func(t *testing.T) {
		t.Parallel()
		testSNMPHC64UpgradeMetricBatch(t)
	})
	t.Run("v2c_hc_fallback_pdu_error_non_counter64_walk_ttl_and_v1_isolation", func(t *testing.T) {
		t.Parallel()
		testSNMPHCFallbackAndV1MetricBatch(t)
	})
	t.Run("unreachable_target_single_timeout_zero_fallback_and_anchor_probes", func(t *testing.T) {
		t.Parallel()
		testSNMPUnreachableSingleTimeout(t)
	})
	t.Run("multi_poll_reset_anchor_lifecycle_missed_probe_reboot_and_delta_drop", func(t *testing.T) {
		t.Parallel()
		testSNMPResetAnchorLifecycleMetricBatch(t)
	})
}

func testSNMPHC64UpgradeMetricBatch(t *testing.T) {
	t.Helper()
	// RFC 2863 independent oracle: all 8 32-bit IF-MIB columns -> 64-bit ifXTable HC columns.
	type hcCase struct {
		name   string
		oid32  string
		oid64  string
		value  uint64
		ifIdx  int
		isWalk bool
	}
	cases := []hcCase{
		{name: "ifInOctets", oid32: testLoopbackInOctets4OID, oid64: testLoopbackHCInOctets4OID, value: uint64(1)<<34 + 101, ifIdx: 4},
		{name: "ifOutOctets", oid32: ".1.3.6.1.2.1.2.2.1.16.4", oid64: ".1.3.6.1.2.1.31.1.1.1.10.4", value: uint64(1)<<34 + 202, ifIdx: 4},
		{name: "ifInUcastPkts", oid32: ".1.3.6.1.2.1.2.2.1.11.4", oid64: ".1.3.6.1.2.1.31.1.1.1.7.4", value: uint64(1)<<33 + 303, ifIdx: 4},
		{name: "ifOutUcastPkts", oid32: ".1.3.6.1.2.1.2.2.1.17.4", oid64: ".1.3.6.1.2.1.31.1.1.1.11.4", value: uint64(1)<<33 + 404, ifIdx: 4},
		{name: "ifInMulticastPkts", oid32: ".1.3.6.1.2.1.31.1.1.1.2.4", oid64: ".1.3.6.1.2.1.31.1.1.1.8.4", value: uint64(1)<<33 + 505, ifIdx: 4},
		{name: "ifOutMulticastPkts", oid32: ".1.3.6.1.2.1.31.1.1.1.4.4", oid64: ".1.3.6.1.2.1.31.1.1.1.12.4", value: uint64(1)<<33 + 606, ifIdx: 4},
		{name: "ifInBroadcastPkts", oid32: ".1.3.6.1.2.1.31.1.1.1.3.4", oid64: ".1.3.6.1.2.1.31.1.1.1.9.4", value: uint64(1)<<33 + 707, ifIdx: 4},
		{name: "ifOutBroadcastPkts", oid32: ".1.3.6.1.2.1.31.1.1.1.5.4", oid64: ".1.3.6.1.2.1.31.1.1.1.13.4", value: uint64(1)<<33 + 808, ifIdx: 4},
		{name: "ifInOctetsWalk", oid32: ".1.3.6.1.2.1.2.2.1.10", oid64: testLoopbackHCInOctets7OID, value: uint64(1)<<35 + 909, ifIdx: 7, isWalk: true},
	}

	hcByOID := make(map[string]uint64, len(cases)+1)
	for _, c := range cases {
		hcByOID[c.oid64] = c.value
	}
	hcByOID[".1.3.6.1.2.1.31.1.1.1.6.8"] = uint64(1)<<33 + 8888

	var dupHCSeen atomic.Int32
	var legacy32Seen atomic.Int32

	port := startLoopbackSNMPResponder(t, func(pkt *gosnmp.SnmpPacket) *gosnmp.SnmpPacket {
		if pkt.PDUType == gosnmp.GetBulkRequest || pkt.PDUType == gosnmp.GetNextRequest {
			root := pkt.Variables[0].Name
			switch root {
			case ".1.3.6.1.2.1.31.1.1.1.6":
				return &gosnmp.SnmpPacket{
					Version:   pkt.Version,
					Community: pkt.Community,
					PDUType:   gosnmp.GetResponse,
					RequestID: pkt.RequestID,
					Variables: []gosnmp.SnmpPDU{
						{Name: testLoopbackHCInOctets7OID, Type: gosnmp.Counter64, Value: hcByOID[testLoopbackHCInOctets7OID]},
						{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
					},
				}
			case ".1.3.6.1.2.1.31.1.1.1.19":
				return &gosnmp.SnmpPacket{
					Version:   pkt.Version,
					Community: pkt.Community,
					PDUType:   gosnmp.GetResponse,
					RequestID: pkt.RequestID,
					Variables: []gosnmp.SnmpPDU{
						{Name: testLoopbackDiscont4OID, Type: gosnmp.TimeTicks, Value: uint32(0)},
						{Name: testLoopbackDiscont7OID, Type: gosnmp.TimeTicks, Value: uint32(0)},
						{Name: ".1.3.6.1.2.1.31.1.1.1.19.8", Type: gosnmp.TimeTicks, Value: uint32(0)},
						{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
					},
				}
			default:
				return &gosnmp.SnmpPacket{
					Version:   pkt.Version,
					Community: pkt.Community,
					PDUType:   gosnmp.GetResponse,
					RequestID: pkt.RequestID,
					Variables: []gosnmp.SnmpPDU{{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView}},
				}
			}
		}

		seenInPkt := make(map[string]int)
		vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
		for i, v := range pkt.Variables {
			seenInPkt[v.Name]++
			if v.Name == ".1.3.6.1.2.1.31.1.1.1.6.8" && seenInPkt[v.Name] > 1 {
				dupHCSeen.Add(1)
			}
			switch {
			case v.Name == testLoopbackSysUpTimeOID:
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: uint32(10_000)}
			case strings.HasPrefix(v.Name, testLoopbackDiscontPrefix):
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: uint32(0)}
			case v.Name == ".1.3.6.1.2.1.2.2.1.10.8":
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(88)}
			default:
				if val, ok := hcByOID[v.Name]; ok {
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: val}
				} else {
					if strings.HasPrefix(v.Name, ".1.3.6.1.2.1.2.2.1.") {
						legacy32Seen.Add(1)
					}
					vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
				}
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

	oids := make([]snmpchecker.OIDConfig, 0, len(cases)+2)
	for _, c := range cases {
		if c.isWalk {
			oids = append(oids, snmpchecker.OIDConfig{
				OID: c.oid32, Name: c.name, DataType: snmpchecker.TypeCounter, Scale: 1, Mode: snmpchecker.ModeWalk,
			})
		} else {
			oids = append(oids, snmpchecker.OIDConfig{
				OID: c.oid32, Name: c.name + "::ifindex:4", DataType: snmpchecker.TypeCounter, Scale: 1,
			})
		}
	}
	// Explicitly configure both 32-bit and 64-bit on ifIndex 8 to verify no duplicate HC request.
	oids = append(oids,
		snmpchecker.OIDConfig{OID: ".1.3.6.1.2.1.2.2.1.10.8", Name: "explicit32::ifindex:8", DataType: snmpchecker.TypeCounter, Scale: 1},
		snmpchecker.OIDConfig{OID: ".1.3.6.1.2.1.31.1.1.1.6.8", Name: "explicit64::ifindex:8", DataType: snmpchecker.TypeCounter, Scale: 1},
	)

	svc, err := NewSNMPAgentService(SNMPAgentServiceConfig{
		AgentID:   "agent-live-3508",
		Partition: defaultPartition,
		CachePath: filepath.Join(t.TempDir(), "snmp-hc64.json"),
		Logger:    logger.NewTestLogger(),
		TestConfig: &snmpchecker.SNMPConfig{
			Enabled: true,
			Targets: []snmpchecker.Target{{
				Name:      "router-hc64",
				Host:      "127.0.0.1",
				Port:      port,
				Community: "public",
				Version:   snmpchecker.Version2c,
				Interval:  snmpchecker.Duration(5 * time.Second),
				Timeout:   snmpchecker.Duration(250 * time.Millisecond),
				Retries:   1,
				OIDs:      oids,
			}},
		},
	})
	require.NoError(t, err)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	require.NoError(t, svc.Start(ctx))
	accumulated := waitSNMPPolls(t, svc, map[string]int{"router-hc64": 1}, 15*time.Second)
	decoded := marshalAndDecodeSNMPBatch(t, svc, accumulated)
	require.NoError(t, svc.Stop(context.Background()))

	require.Equal(t, int32(0), dupHCSeen.Load(), "must not duplicate-request HC OID when both 32-bit and 64-bit are configured")
	require.Equal(t, int32(0), legacy32Seen.Load(), "must not query 32-bit OIDs when HC Counter64 succeeds")

	byKey := make(map[string]*metricpb.Metric)
	for _, m := range decoded.Metrics {
		key := m.Name + "|" + entry(m.Tags, "interface_uid")
		if _, exists := byKey[key]; !exists {
			byKey[key] = m
		}
	}

	anchorRe := regexp.MustCompile(`^sysUpTime:\d+;ifCounterDiscontinuityTime:0$`)
	for _, c := range cases {
		key := c.name + "|ifindex:" + strconv.Itoa(c.ifIdx)
		m := byKey[key]
		require.NotNil(t, m, "missing metric %s", key)
		pt := m.Points[0]
		require.Equal(t, uint32(64), m.CounterWidth, "metric %s", key)
		require.Equal(t, metricpb.MetricKind_METRIC_KIND_SUM, m.Kind)
		require.Equal(t, metricpb.MetricTemporality_METRIC_TEMPORALITY_CUMULATIVE, m.Temporality)
		require.True(t, m.IsMonotonic)
		require.Equal(t, strconv.FormatUint(c.value, 10), pt.RawValue)
		require.Equal(t, c.oid64, entry(pt.Metadata, "oid"))
		require.Equal(t, c.oid64, entry(m.Metadata, "oid"))
		require.Regexp(t, anchorRe, pt.ResetAnchor)
		require.Equal(t, "10000", entry(pt.Metadata, "sys_up_time"))
		require.Equal(t, "0", entry(pt.Metadata, "if_counter_discontinuity_time"))
		require.Empty(t, entry(pt.Attributes, "sys_up_time"))
		require.Empty(t, entry(pt.Attributes, "if_counter_discontinuity_time"))
		require.Empty(t, entry(m.Tags, "sys_up_time"))
		require.Empty(t, entry(m.Tags, "if_counter_discontinuity_time"))
		t.Logf("LIVE HC64 %s oid=%s width=%d raw=%s anchor=%s sys_up_time=%s discont=%s",
			key, entry(pt.Metadata, "oid"), m.CounterWidth, pt.RawValue, pt.ResetAnchor,
			entry(pt.Metadata, "sys_up_time"), entry(pt.Metadata, "if_counter_discontinuity_time"))
	}

	explicit32 := byKey["explicit32|ifindex:8"]
	explicit64 := byKey["explicit64|ifindex:8"]
	require.NotNil(t, explicit32)
	require.NotNil(t, explicit64)
	require.Equal(t, uint32(32), explicit32.CounterWidth)
	require.Equal(t, uint32(64), explicit64.CounterWidth)

	avail := byKey[snmpchecker.TargetAvailableMetric+"|"]
	require.NotNil(t, avail)
	require.InDelta(t, 1.0, avail.Points[0].Value, 0)
}

func newHCFallbackResponderHandler(
	hcGetHits, hcWalkHits, v1HCHits, v1DiscontHits *atomic.Int32,
) func(*gosnmp.SnmpPacket) *gosnmp.SnmpPacket {
	return func(pkt *gosnmp.SnmpPacket) *gosnmp.SnmpPacket {
		if pkt.Version == gosnmp.Version1 {
			return handleHCFallbackV1Packet(pkt, v1HCHits, v1DiscontHits)
		}

		if pkt.PDUType == gosnmp.GetBulkRequest || pkt.PDUType == gosnmp.GetNextRequest {
			return handleHCFallbackWalkPacket(pkt, hcWalkHits)
		}

		// If any HC OID configured to return NoAccess is present in this GET, reply with NoAccess PDU error.
		for idx, v := range pkt.Variables {
			if v.Name == testLoopbackHCInOctets4OID || v.Name == ".1.3.6.1.2.1.31.1.1.1.6.99" {
				hcGetHits.Add(1)
				return &gosnmp.SnmpPacket{
					Version:    pkt.Version,
					Community:  pkt.Community,
					PDUType:    gosnmp.GetResponse,
					RequestID:  pkt.RequestID,
					Error:      gosnmp.NoAccess,
					ErrorIndex: uint8(idx + 1),
					Variables:  pkt.Variables,
				}
			}
		}

		vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
		for i, v := range pkt.Variables {
			switch v.Name {
			case ".1.3.6.1.2.1.31.1.1.1.10.4": // non-Counter64 (Counter32)
				hcGetHits.Add(1)
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(999)}
			case ".1.3.6.1.2.1.31.1.1.1.7.4": // NoSuchObject
				hcGetHits.Add(1)
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchObject}
			case ".1.3.6.1.2.1.31.1.1.1.11.4": // NoSuchInstance
				hcGetHits.Add(1)
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
			case testLoopbackInOctets4OID:
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(4100)}
			case ".1.3.6.1.2.1.2.2.1.16.4":
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(4200)}
			case ".1.3.6.1.2.1.2.2.1.11.4":
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(4300)}
			case ".1.3.6.1.2.1.2.2.1.17.4":
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(4400)}
			case ".1.3.6.1.2.1.2.2.1.10.99":
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
			case testLoopbackSysUpTimeOID:
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: uint32(8000)}
			default:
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
}

func handleHCFallbackV1Packet(pkt *gosnmp.SnmpPacket, v1HCHits, v1DiscontHits *atomic.Int32) *gosnmp.SnmpPacket {
	vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
	for i, v := range pkt.Variables {
		switch {
		case strings.HasPrefix(v.Name, ".1.3.6.1.2.1.31.1.1.1.19"):
			v1DiscontHits.Add(1)
			vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Null}
		case strings.HasPrefix(v.Name, ".1.3.6.1.2.1.31.1.1.1."):
			v1HCHits.Add(1)
			vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Null}
		case v.Name == testLoopbackSysUpTimeOID:
			vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: uint32(5000)}
		case v.Name == testLoopbackInOctets4OID:
			vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter32, Value: uint(1234)}
		default:
			vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Null}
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

func handleHCFallbackWalkPacket(pkt *gosnmp.SnmpPacket, hcWalkHits *atomic.Int32) *gosnmp.SnmpPacket {
	root := pkt.Variables[0].Name
	switch root {
	case ".1.3.6.1.2.1.31.1.1.1.8": // ifHCInMulticastPkts -> return non-Counter64 (Counter32)
		hcWalkHits.Add(1)
		return &gosnmp.SnmpPacket{
			Version:   pkt.Version,
			Community: pkt.Community,
			PDUType:   gosnmp.GetResponse,
			RequestID: pkt.RequestID,
			Variables: []gosnmp.SnmpPDU{
				{Name: ".1.3.6.1.2.1.31.1.1.1.8.4", Type: gosnmp.Counter32, Value: uint(77)},
				{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
			},
		}
	case ".1.3.6.1.2.1.31.1.1.1.2": // 32-bit ifInMulticastPkts fallback walk
		return &gosnmp.SnmpPacket{
			Version:   pkt.Version,
			Community: pkt.Community,
			PDUType:   gosnmp.GetResponse,
			RequestID: pkt.RequestID,
			Variables: []gosnmp.SnmpPDU{
				{Name: ".1.3.6.1.2.1.31.1.1.1.2.4", Type: gosnmp.Counter32, Value: uint(4500)},
				{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView},
			},
		}
	default:
		return &gosnmp.SnmpPacket{
			Version:   pkt.Version,
			Community: pkt.Community,
			PDUType:   gosnmp.GetResponse,
			RequestID: pkt.RequestID,
			Variables: []gosnmp.SnmpPDU{{Name: ".1.3.6.1.2.1.99.0", Type: gosnmp.EndOfMibView}},
		}
	}
}

func testSNMPHCFallbackAndV1MetricBatch(t *testing.T) {
	t.Helper()
	var hcGetHits atomic.Int32
	var hcWalkHits atomic.Int32
	var v1HCHits atomic.Int32
	var v1DiscontHits atomic.Int32

	port := startLoopbackSNMPResponder(t, newHCFallbackResponderHandler(&hcGetHits, &hcWalkHits, &v1HCHits, &v1DiscontHits))

	svc, err := NewSNMPAgentService(SNMPAgentServiceConfig{
		AgentID:   "agent-live-3508",
		Partition: defaultPartition,
		CachePath: filepath.Join(t.TempDir(), "snmp-fallback.json"),
		Logger:    logger.NewTestLogger(),
		TestConfig: &snmpchecker.SNMPConfig{
			Enabled: true,
			Targets: []snmpchecker.Target{
				{
					Name:      testLoopbackTargetFallback,
					Host:      "127.0.0.1",
					Port:      port,
					Community: "fallback",
					Version:   snmpchecker.Version2c,
					Interval:  snmpchecker.Duration(5 * time.Second),
					Timeout:   snmpchecker.Duration(250 * time.Millisecond),
					Retries:   1,
					OIDs: []snmpchecker.OIDConfig{
						{OID: testLoopbackInOctets4OID, Name: "ifInOctets::ifindex:4", DataType: snmpchecker.TypeCounter, Scale: 1},
						{OID: ".1.3.6.1.2.1.2.2.1.16.4", Name: "ifOutOctets::ifindex:4", DataType: snmpchecker.TypeCounter, Scale: 1},
						{OID: ".1.3.6.1.2.1.2.2.1.11.4", Name: "ifInUcastPkts::ifindex:4", DataType: snmpchecker.TypeCounter, Scale: 1},
						{OID: ".1.3.6.1.2.1.2.2.1.17.4", Name: "ifOutUcastPkts::ifindex:4", DataType: snmpchecker.TypeCounter, Scale: 1},
						{OID: ".1.3.6.1.2.1.2.2.1.10.99", Name: "ifInOctets::ifindex:99", DataType: snmpchecker.TypeCounter, Scale: 1},
						{OID: ".1.3.6.1.2.1.31.1.1.1.2", Name: "ifInMulticastPkts", DataType: snmpchecker.TypeCounter, Scale: 1, Mode: snmpchecker.ModeWalk},
					},
				},
				{
					Name:      "router-v1",
					Host:      "127.0.0.1",
					Port:      port,
					Community: "v1pub",
					Version:   snmpchecker.Version1,
					Interval:  snmpchecker.Duration(5 * time.Second),
					Timeout:   snmpchecker.Duration(250 * time.Millisecond),
					Retries:   1,
					OIDs: []snmpchecker.OIDConfig{
						{OID: testLoopbackInOctets4OID, Name: "ifInOctets::ifindex:4", DataType: snmpchecker.TypeCounter, Scale: 1},
					},
				},
			},
		},
	})
	require.NoError(t, err)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	require.NoError(t, svc.Start(ctx))
	poll1 := waitSNMPPolls(t, svc, map[string]int{testLoopbackTargetFallback: 1, "router-v1": 1}, 15*time.Second)
	hcGetAfterPoll1 := hcGetHits.Load()
	hcWalkAfterPoll1 := hcWalkHits.Load()
	poll2 := waitSNMPPolls(t, svc, map[string]int{testLoopbackTargetFallback: 1}, 15*time.Second)
	accumulated := poll1
	for k, pts := range poll2 {
		accumulated[k] = append(accumulated[k], pts...)
	}
	hcGetAfterPoll2 := hcGetHits.Load()
	hcWalkAfterPoll2 := hcWalkHits.Load()
	decoded := marshalAndDecodeSNMPBatch(t, svc, accumulated)
	require.NoError(t, svc.Stop(context.Background()))

	require.Equal(t, int32(1), hcWalkAfterPoll1)
	require.Equal(t, hcWalkAfterPoll1, hcWalkAfterPoll2, "non-Counter64 HC walk must back off within TTL")
	require.Positive(t, hcGetAfterPoll1)
	require.Equal(t, hcGetAfterPoll1, hcGetAfterPoll2, "HC GET fallback must back off within TTL on poll 2")
	require.Equal(t, int32(0), v1HCHits.Load(), "SNMPv1 must never request HC OIDs")
	require.Equal(t, int32(0), v1DiscontHits.Load(), "SNMPv1 must never request ifCounterDiscontinuityTime")

	wantFallbackOID := map[string]string{
		"router-fallback|ifInOctets|ifindex:4":        testLoopbackInOctets4OID,
		"router-fallback|ifOutOctets|ifindex:4":       ".1.3.6.1.2.1.2.2.1.16.4",
		"router-fallback|ifInUcastPkts|ifindex:4":     ".1.3.6.1.2.1.2.2.1.11.4",
		"router-fallback|ifOutUcastPkts|ifindex:4":    ".1.3.6.1.2.1.2.2.1.17.4",
		"router-fallback|ifInMulticastPkts|ifindex:4": ".1.3.6.1.2.1.31.1.1.1.2.4",
		"router-v1|ifInOctets|ifindex:4":              testLoopbackInOctets4OID,
	}
	seenFallback := make(map[string]bool)
	fallbackAvailCount := 0
	for _, m := range decoded.Metrics {
		target := entry(m.Tags, "target")
		if target == testLoopbackTargetFallback && m.Name == snmpchecker.TargetAvailableMetric {
			fallbackAvailCount++
			require.InDelta(t, 1.0, m.Points[0].Value, 0, "fallback target must stay available despite HC NoAccess")
			require.Empty(t, entry(m.Points[0].Metadata, "error"))
		}
		key := target + "|" + m.Name + "|" + entry(m.Tags, "interface_uid")
		if wantOID, ok := wantFallbackOID[key]; ok {
			seenFallback[key] = true
			require.Equal(t, uint32(32), m.CounterWidth, "metric %s", key)
			require.Equal(t, wantOID, entry(m.Points[0].Metadata, "oid"), "metric %s", key)
			if target == "router-v1" {
				require.Equal(t, "5000", entry(m.Points[0].Metadata, "sys_up_time"))
				require.Empty(t, entry(m.Points[0].Metadata, "if_counter_discontinuity_time"))
				require.True(t, strings.HasPrefix(m.Points[0].ResetAnchor, "sysUpTime:"))
				require.NotContains(t, m.Points[0].ResetAnchor, "ifCounterDiscontinuityTime:")
			}
		}
	}
	require.GreaterOrEqual(t, fallbackAvailCount, 2)
	for key := range wantFallbackOID {
		require.True(t, seenFallback[key], "missing fallback metric %s", key)
	}
	t.Logf("LIVE FALLBACK+V1 avail_polls=%d hc_walk_hits=%d v1_hc_hits=%d v1_discont_hits=%d",
		fallbackAvailCount, hcWalkAfterPoll2, v1HCHits.Load(), v1DiscontHits.Load())
}

func testSNMPUnreachableSingleTimeout(t *testing.T) {
	t.Helper()
	var mu sync.Mutex
	requestedOIDs := make(map[string]int)

	port := startLoopbackSNMPResponder(t, func(pkt *gosnmp.SnmpPacket) *gosnmp.SnmpPacket {
		mu.Lock()
		for _, v := range pkt.Variables {
			requestedOIDs[v.Name]++
		}
		mu.Unlock()
		return nil // silent drop -> transport timeout
	})

	svc, err := NewSNMPAgentService(SNMPAgentServiceConfig{
		AgentID:   "agent-live-3508",
		Partition: defaultPartition,
		CachePath: filepath.Join(t.TempDir(), "snmp-unreachable.json"),
		Logger:    logger.NewTestLogger(),
		TestConfig: &snmpchecker.SNMPConfig{
			Enabled: true,
			Targets: []snmpchecker.Target{{
				Name:      "router-dead",
				Host:      "127.0.0.1",
				Port:      port,
				Community: "public",
				Version:   snmpchecker.Version2c,
				Interval:  snmpchecker.Duration(5 * time.Second),
				Timeout:   snmpchecker.Duration(100 * time.Millisecond),
				Retries:   1,
				OIDs: []snmpchecker.OIDConfig{
					{OID: testLoopbackInOctets4OID, Name: "ifInOctets::ifindex:4", DataType: snmpchecker.TypeCounter, Scale: 1},
					{OID: ".1.3.6.1.2.1.2.2.1.16", Name: "ifOutOctets", DataType: snmpchecker.TypeCounter, Scale: 1, Mode: snmpchecker.ModeWalk},
				},
			}},
		},
	})
	require.NoError(t, err)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	require.NoError(t, svc.Start(ctx))
	accumulated := waitSNMPPolls(t, svc, map[string]int{"router-dead": 1}, 15*time.Second)
	decoded := marshalAndDecodeSNMPBatch(t, svc, accumulated)
	require.NoError(t, svc.Stop(context.Background()))

	mu.Lock()
	defer mu.Unlock()
	require.Positive(t, requestedOIDs[testLoopbackHCInOctets4OID], "initial HC GET must be attempted")
	require.Positive(t, requestedOIDs[".1.3.6.1.2.1.31.1.1.1.10"], "initial HC WALK must be attempted")
	require.Equal(t, 0, requestedOIDs[testLoopbackInOctets4OID], "unreachable GET must not issue 32-bit fallback")
	require.Equal(t, 0, requestedOIDs[".1.3.6.1.2.1.2.2.1.16"], "unreachable WALK must not issue 32-bit fallback")
	require.Equal(t, 0, requestedOIDs[testLoopbackSysUpTimeOID], "unreachable target must not probe sysUpTime")
	for oid := range requestedOIDs {
		require.False(t, strings.HasPrefix(oid, ".1.3.6.1.2.1.31.1.1.1.19"), "unreachable target must not probe ifCounterDiscontinuityTime (%s)", oid)
	}

	var avail *metricpb.Metric
	for _, m := range decoded.Metrics {
		if m.Name == snmpchecker.TargetAvailableMetric {
			avail = m
			break
		}
	}
	require.NotNil(t, avail)
	require.InDelta(t, 0.0, avail.Points[0].Value, 0)
	require.NotEmpty(t, entry(avail.Points[0].Metadata, "error"))
	t.Logf("LIVE UNREACHABLE avail=%.0f error=%q requested_oids=%v",
		avail.Points[0].Value, entry(avail.Points[0].Metadata, "error"), requestedOIDs)
}

func newResetLifecycleResponderHandler(
	pollNum, noAnchorSysUpHits, noAnchorDiscontHits *atomic.Int32,
) func(*gosnmp.SnmpPacket) *gosnmp.SnmpPacket {
	return func(pkt *gosnmp.SnmpPacket) *gosnmp.SnmpPacket {
		if pkt.Community == "no-anchors" {
			return handleNoAnchorsPacket(pkt, noAnchorSysUpHits, noAnchorDiscontHits)
		}

		// Advance scripted poll phase whenever the primary counter batch arrives.
		for _, v := range pkt.Variables {
			if v.Name == testLoopbackHCInOctets4OID {
				pollNum.Add(1)
				break
			}
		}
		phase := pollNum.Load()
		if phase > 6 {
			phase = 6
		}

		if errResp := maybeLifecyclePhaseError(pkt, phase); errResp != nil {
			return errResp
		}

		sysUpTicks := []uint32{0, 10_000, 11_000, 11_500, 12_000, 500, 1_500}[phase]
		disc4Ticks := []uint32{0, 0, 0, 0, 11_500, 0, 0}[phase]
		hc4Val := []uint64{0, 1000, 2000, 3000, 4000, 100, 1100}[phase]
		hc7Val := []uint64{0, 2000, 3000, 4000, 5000, 200, 1200}[phase]
		// Delta gauge on ifIndex 4: jumps on Poll 4 (discontinuity reset) and Poll 5 (reboot reset)
		// from exact integer baselines; both intervals must be dropped with no spike.
		delta4Val := []uint{0, 1000, 1100, 1200, 500_000_000, 900_000_000, 900_000_100}[phase]
		// Delta gauge on ifIndex 7: jumps to 500_000_000 on reboot (phase 5), then +100 on phase 6
		// where disc7=0 is unchanged so Poll 6 resumes emitting a small valid post-reboot rate.
		delta7Val := []uint{0, 1000, 1100, 1200, 1300, 500_000_000, 500_000_100}[phase]

		vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
		for i, v := range pkt.Variables {
			switch v.Name {
			case testLoopbackSysUpTimeOID:
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: sysUpTicks}
			case testLoopbackDiscont4OID:
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: disc4Ticks}
			case testLoopbackDiscont7OID:
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.TimeTicks, Value: uint32(0)}
			case testLoopbackHCInOctets4OID:
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: hc4Val}
			case testLoopbackHCInOctets7OID:
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: hc7Val}
			case testLoopbackInOctets4OID:
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Gauge32, Value: delta4Val}
			case ".1.3.6.1.2.1.2.2.1.10.7":
				vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Gauge32, Value: delta7Val}
			default:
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
}

func handleNoAnchorsPacket(
	pkt *gosnmp.SnmpPacket,
	noAnchorSysUpHits, noAnchorDiscontHits *atomic.Int32,
) *gosnmp.SnmpPacket {
	vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
	for i, v := range pkt.Variables {
		switch v.Name {
		case testLoopbackSysUpTimeOID:
			noAnchorSysUpHits.Add(1)
			vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchObject}
		case testLoopbackDiscont4OID:
			noAnchorDiscontHits.Add(1)
			vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.NoSuchInstance}
		case testLoopbackHCInOctets4OID:
			vars[i] = gosnmp.SnmpPDU{Name: v.Name, Type: gosnmp.Counter64, Value: uint64(9000)}
		default:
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

func maybeLifecyclePhaseError(pkt *gosnmp.SnmpPacket, phase int32) *gosnmp.SnmpPacket {
	// Phase 3: transiently fail sysUpTime probe.
	if phase == 3 {
		for idx, v := range pkt.Variables {
			if v.Name == testLoopbackSysUpTimeOID {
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
	}

	// Phase 5: reboot observed via sysUpTime=500 while discontinuity probe transiently fails.
	if phase == 5 {
		for idx, v := range pkt.Variables {
			if strings.HasPrefix(v.Name, testLoopbackDiscontPrefix) {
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
	}

	return nil
}

func testSNMPResetAnchorLifecycleMetricBatch(t *testing.T) {
	t.Helper()
	var pollNum atomic.Int32
	var noAnchorSysUpHits atomic.Int32
	var noAnchorDiscontHits atomic.Int32

	port := startLoopbackSNMPResponder(t, newResetLifecycleResponderHandler(&pollNum, &noAnchorSysUpHits, &noAnchorDiscontHits))

	svc, err := NewSNMPAgentService(SNMPAgentServiceConfig{
		AgentID:   "agent-live-3508",
		Partition: defaultPartition,
		CachePath: filepath.Join(t.TempDir(), "snmp-lifecycle.json"),
		Logger:    logger.NewTestLogger(),
		TestConfig: &snmpchecker.SNMPConfig{
			Enabled: true,
			Targets: []snmpchecker.Target{
				{
					Name:      testLoopbackTargetLifecycle,
					Host:      "127.0.0.1",
					Port:      port,
					Community: "lifecycle",
					Version:   snmpchecker.Version2c,
					Interval:  snmpchecker.Duration(5 * time.Second),
					Timeout:   snmpchecker.Duration(250 * time.Millisecond),
					Retries:   1,
					OIDs: []snmpchecker.OIDConfig{
						{OID: testLoopbackHCInOctets4OID, Name: "ifHCInOctets::ifindex:4", DataType: snmpchecker.TypeCounter, Scale: 1},
						{OID: testLoopbackHCInOctets7OID, Name: "ifHCInOctets::ifindex:7", DataType: snmpchecker.TypeCounter, Scale: 1},
						{OID: testLoopbackInOctets4OID, Name: "ifInOctetsRate::ifindex:4", DataType: snmpchecker.TypeGauge, Delta: true, Scale: 1},
						{OID: ".1.3.6.1.2.1.2.2.1.10.7", Name: "ifInOctetsRate::ifindex:7", DataType: snmpchecker.TypeGauge, Delta: true, Scale: 1},
					},
				},
				{
					Name:      testLoopbackTargetNoAnchors,
					Host:      "127.0.0.1",
					Port:      port,
					Community: "no-anchors",
					Version:   snmpchecker.Version2c,
					Interval:  snmpchecker.Duration(5 * time.Second),
					Timeout:   snmpchecker.Duration(250 * time.Millisecond),
					Retries:   1,
					OIDs: []snmpchecker.OIDConfig{
						{OID: testLoopbackHCInOctets4OID, Name: "ifHCInOctets::ifindex:4", DataType: snmpchecker.TypeCounter, Scale: 1},
					},
				},
			},
		},
	})
	require.NoError(t, err)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	require.NoError(t, svc.Start(ctx))
	accumulated := waitSNMPPolls(t, svc, map[string]int{testLoopbackTargetLifecycle: 6, testLoopbackTargetNoAnchors: 2}, 45*time.Second)
	// Trim to the first 6 lifecycle polls in case a 7th arrived during drain.
	for _, key := range []string{
		"router-lifecycle|ifHCInOctets::ifindex:4",
		"router-lifecycle|ifHCInOctets::ifindex:7",
	} {
		require.GreaterOrEqual(t, len(accumulated[key]), 6)
		accumulated[key] = accumulated[key][:6]
	}
	decoded := marshalAndDecodeSNMPBatch(t, svc, accumulated)
	require.NoError(t, svc.Stop(context.Background()))

	var if4Pts, if7Pts, delta4Pts, delta7Pts, noAnchorPts []*metricpb.MetricPoint
	for _, m := range decoded.Metrics {
		target := entry(m.Tags, "target")
		uid := entry(m.Tags, "interface_uid")
		switch {
		case target == testLoopbackTargetLifecycle && m.Name == testLoopbackMetricHCInOctets && uid == testLoopbackUIDIf4:
			if4Pts = append(if4Pts, m.Points[0])
		case target == testLoopbackTargetLifecycle && m.Name == testLoopbackMetricHCInOctets && uid == testLoopbackUIDIf7:
			if7Pts = append(if7Pts, m.Points[0])
		case target == testLoopbackTargetLifecycle && m.Name == testLoopbackMetricInOctetsRate && uid == testLoopbackUIDIf4:
			delta4Pts = append(delta4Pts, m.Points[0])
		case target == testLoopbackTargetLifecycle && m.Name == testLoopbackMetricInOctetsRate && uid == testLoopbackUIDIf7:
			delta7Pts = append(delta7Pts, m.Points[0])
		case target == testLoopbackTargetNoAnchors && m.Name == testLoopbackMetricHCInOctets && uid == testLoopbackUIDIf4:
			noAnchorPts = append(noAnchorPts, m.Points[0])
		}
	}

	require.Len(t, if4Pts, 6)
	require.Len(t, if7Pts, 6)

	// Poll 1 -> Poll 2: normal sysUpTime advance keeps anchor byte-identical.
	require.NotEmpty(t, if4Pts[0].ResetAnchor)
	require.Equal(t, if4Pts[0].ResetAnchor, if4Pts[1].ResetAnchor)
	require.Equal(t, if7Pts[0].ResetAnchor, if7Pts[1].ResetAnchor)
	require.Equal(t, "10000", entry(if4Pts[0].Metadata, "sys_up_time"))
	require.Equal(t, "11000", entry(if4Pts[1].Metadata, "sys_up_time"))

	// Poll 3: missed sysUpTime probe must emit empty ResetAnchor and omit sys_up_time metadata.
	require.Empty(t, if4Pts[2].ResetAnchor)
	require.Empty(t, entry(if4Pts[2].Metadata, "sys_up_time"))
	require.Equal(t, "0", entry(if4Pts[2].Metadata, "if_counter_discontinuity_time"))

	// Poll 4: sysUpTime recovers (no 15m backoff); disc4 advances -> ONLY ifIndex 4 anchor changes.
	require.Equal(t, "12000", entry(if4Pts[3].Metadata, "sys_up_time"))
	require.Equal(t, "11500", entry(if4Pts[3].Metadata, "if_counter_discontinuity_time"))
	require.NotEqual(t, if4Pts[0].ResetAnchor, if4Pts[3].ResetAnchor)
	require.Equal(t, if7Pts[0].ResetAnchor, if7Pts[3].ResetAnchor)

	// Poll 5: reboot observed (sysUpTime=500) while discontinuity probe missed -> anchor MUST change immediately.
	require.Equal(t, "500", entry(if4Pts[4].Metadata, "sys_up_time"))
	require.Empty(t, entry(if4Pts[4].Metadata, "if_counter_discontinuity_time"))
	require.NotEmpty(t, if4Pts[4].ResetAnchor)
	require.NotEmpty(t, if7Pts[4].ResetAnchor)
	require.NotEqual(t, if4Pts[3].ResetAnchor, if4Pts[4].ResetAnchor)
	require.NotEqual(t, if7Pts[3].ResetAnchor, if7Pts[4].ResetAnchor)

	// Poll 6: discontinuity recovers to 0 -> ifIndex 7 settles identically to Poll 5.
	require.Equal(t, if7Pts[4].ResetAnchor, if7Pts[5].ResetAnchor)
	require.Equal(t, "1500", entry(if7Pts[5].Metadata, "sys_up_time"))
	require.Equal(t, "0", entry(if7Pts[5].Metadata, "if_counter_discontinuity_time"))

	// Delta OID on ifIndex 4: Poll 4 discontinuity jump (1200 -> 500M) and Poll 5 reboot jump
	// (500M -> 900M) both started from exact integer baselines and must be dropped without spikes.
	require.NotEmpty(t, delta4Pts)
	for i, pt := range delta4Pts {
		require.Less(t, pt.Value, 10_000.0, "delta4 point %d must not spike across discontinuity/reboot (got %f)", i, pt.Value)
	}

	// Delta OID on ifIndex 7: Poll 5 reboot jump (1300 -> 500M) must be dropped, and Poll 6 (+100)
	// must emit a small post-reboot rate (~20/s) once disc7=0 matches Poll 5's settled anchor.
	require.GreaterOrEqual(t, len(delta7Pts), 3)
	for i, pt := range delta7Pts {
		require.Less(t, pt.Value, 10_000.0, "delta7 point %d must not spike across reboot (got %f)", i, pt.Value)
	}
	lastDelta7 := delta7Pts[len(delta7Pts)-1]
	require.InDelta(t, float64(if7Pts[5].ObservedAtUnixNano), float64(lastDelta7.ObservedAtUnixNano), float64(time.Second),
		"delta7 must resume emitting on Poll 6 after Poll 5 reboot re-baseline")

	// Target without anchor OIDs succeeds with empty anchor and backs off within TTL.
	require.GreaterOrEqual(t, len(noAnchorPts), 2)
	require.Empty(t, noAnchorPts[0].ResetAnchor)
	require.Empty(t, entry(noAnchorPts[0].Metadata, "sys_up_time"))
	require.Empty(t, entry(noAnchorPts[0].Metadata, "if_counter_discontinuity_time"))
	require.Equal(t, int32(1), noAnchorSysUpHits.Load())
	require.Equal(t, int32(1), noAnchorDiscontHits.Load())

	t.Logf("LIVE LIFECYCLE if4=[p1:%s p2:%s p3:%q p4:%s p5:%s p6:%s] if7=[p1:%s p4:%s p5:%s p6:%s] delta4_pts=%d delta7_pts=%d last_delta7_rate=%.2f no_anchor_hits=(%d,%d)",
		if4Pts[0].ResetAnchor, if4Pts[1].ResetAnchor, if4Pts[2].ResetAnchor, if4Pts[3].ResetAnchor, if4Pts[4].ResetAnchor, if4Pts[5].ResetAnchor,
		if7Pts[0].ResetAnchor, if7Pts[3].ResetAnchor, if7Pts[4].ResetAnchor, if7Pts[5].ResetAnchor,
		len(delta4Pts), len(delta7Pts), lastDelta7.Value, noAnchorSysUpHits.Load(), noAnchorDiscontHits.Load())
}

func TestBuildMapperHardwareMetricResultsPreservesIdentityTimestampUnitAndMissingValues(t *testing.T) {
	collectedAt := time.Date(2026, 12, 31, 10, 15, 30, 0, time.UTC)

	pub := NewMapperResultPublisher()
	envelopes := []mapper.HardwareMetricEnvelope{
		{
			Subject:    "metrics.hardware.sensors",
			Metric:     "hardware.sensor.power",
			Value:      -6.2,
			Unit:       "dBm",
			ObservedAt: collectedAt,
			Tags: map[string]string{
				"device_uid":       "sr:leaf-lon1-01",
				"target_device_ip": "192.0.2.10",
				"if_index":         "24",
				"sensor_index":     "102",
				"name":             "Et1/24 RX Power",
				"sensor_class":     "power",
				"status":           "ok",
			},
		},
		{
			Subject:    "metrics.hardware.sensors",
			Metric:     "hardware.sensor.power",
			Value:      -2.1,
			Unit:       "dBm",
			ObservedAt: collectedAt,
			Tags: map[string]string{
				"device_uid":       "sr:leaf-lon1-01",
				"target_device_ip": "192.0.2.10",
				"if_index":         "24",
				"sensor_index":     "103",
				"name":             "Et1/24 TX Power",
				"sensor_class":     "power",
				"status":           "ok",
			},
		},
		{
			Subject:    "metrics.hardware.resources",
			Metric:     "hardware.resource.utilization_pct",
			Value:      1.0,
			Unit:       "%",
			ObservedAt: collectedAt,
			Tags: map[string]string{
				"device_uid":       "sr:leaf-lon1-01",
				"target_device_ip": "192.0.2.10",
				"resource_key":     "arista_hw_1",
				"name":             "TCAM / IPv6 LPM",
				"category":         "tcam",
				"used":             "100",
				"limit_value":      "10000",
				"unit":             "entries",
			},
		},
		{
			Subject:      "metrics.hardware.resources",
			Metric:       "hardware.resource.utilization_pct",
			Value:        0,
			ValueMissing: true,
			Unit:         "%",
			ObservedAt:   collectedAt,
			Tags: map[string]string{
				"device_uid":        "sr:leaf-lon1-01",
				"target_device_ip":  "192.0.2.10",
				"resource_key":      "arista_hw_2",
				"name":              "TCAM / Missing InUse",
				"category":          "tcam",
				"limit_value":       "10000",
				"unit":              "entries",
				"utilization_known": "false",
			},
		},
	}

	require.NoError(t, pub.PublishHardwareTelemetry(context.Background(), envelopes))
	drained, ok := pub.DrainHardwareTelemetry(100)
	require.True(t, ok)
	require.Len(t, drained, 4)

	results := buildMapperHardwareMetricResults(drained)
	batch, err := buildSNMPMetricBatch(results, metricEnvelopeContext{
		AgentID:   "agent-01",
		GatewayID: "gw-01",
		Partition: "default",
	})
	require.NoError(t, err)
	require.Len(t, batch.Metrics, 4)

	findEntry := func(entries []*metricpb.StringMapEntry, key string) string {
		for _, e := range entries {
			if e.Key == key {
				return e.Value
			}
		}
		return ""
	}

	// Distinct sensor_index tags preserved alongside interface_uid so RX and TX do not collide.
	rxMetric := batch.Metrics[0]
	txMetric := batch.Metrics[1]
	require.Equal(t, "ifindex:24", findEntry(rxMetric.Tags, "interface_uid"))
	require.Equal(t, "ifindex:24", findEntry(txMetric.Tags, "interface_uid"))
	require.Equal(t, "102", findEntry(rxMetric.Tags, "sensor_index"))
	require.Equal(t, "103", findEntry(txMetric.Tags, "sensor_index"))

	// Collection-time ObservedAt preserved verbatim on all drained metrics.
	expectedNano := uint64(collectedAt.UnixNano())
	for i, m := range batch.Metrics {
		require.Equal(t, expectedNano, m.Points[0].ObservedAtUnixNano, "metric %d lost collection timestamp", i)
	}

	// Resource counter unit ("entries") preserved in metadata while metric unit stays "%".
	tcamMetric := batch.Metrics[2]
	require.Equal(t, "%", tcamMetric.Unit)
	require.Equal(t, "entries", findEntry(tcamMetric.Points[0].Metadata, "unit"))

	// Incomplete resource row marked non_numeric and utilization_known=false instead of 0% gauge.
	missingMetric := batch.Metrics[3]
	require.Equal(t, "true", findEntry(missingMetric.Points[0].Metadata, "non_numeric"))
	require.Equal(t, "false", findEntry(missingMetric.Points[0].Metadata, "utilization_known"))
	require.Equal(t, "entries", findEntry(missingMetric.Points[0].Metadata, "unit"))
}

func TestBuildSNMPDrainedResultsNormalizesJuniperDOMReadings(t *testing.T) {
	statuses := map[string]snmpchecker.TargetStatus{
		"juniper-leaf": {
			HostIP: "192.0.2.20",
			Target: &snmpchecker.Target{
				OIDs: []snmpchecker.OIDConfig{
					{OID: ".1.3.6.1.4.1.2636.3.60.1.1.1.1.5", Name: "jnxDomCurrentRxLaserPower", DataType: snmpchecker.TypeGauge, Scale: 0.01, Mode: snmpchecker.ModeWalk},
					{OID: ".1.3.6.1.4.1.2636.3.60.1.1.1.1.6", Name: "jnxDomCurrentTxLaserBiasCurrent", DataType: snmpchecker.TypeGauge, Scale: 0.001, Mode: snmpchecker.ModeWalk},
					{OID: ".1.3.6.1.4.1.2636.3.60.1.1.1.1.7", Name: "jnxDomCurrentTxLaserOutputPower", DataType: snmpchecker.TypeGauge, Scale: 0.01, Mode: snmpchecker.ModeWalk},
					{OID: ".1.3.6.1.4.1.2636.3.60.1.1.1.1.8", Name: "jnxDomCurrentModuleTemperature", DataType: snmpchecker.TypeGauge, Scale: 1.0, Mode: snmpchecker.ModeWalk},
					{OID: ".1.3.6.1.4.1.2636.3.60.1.1.1.1.25", Name: "jnxDomCurrentModuleVoltage", DataType: snmpchecker.TypeGauge, Scale: 0.001, Mode: snmpchecker.ModeWalk},
				},
			},
		},
	}

	observedAt := time.Date(2026, 12, 31, 18, 0, 0, 0, time.UTC)
	metrics := map[string][]snmpchecker.DataPoint{
		"juniper-leaf|jnxDomCurrentRxLaserPower::index:512": {
			{OIDName: "jnxDomCurrentRxLaserPower::index:512", OIDIndex: "512", Value: -6.5, RawValue: nil, Timestamp: observedAt, DataType: snmpchecker.TypeGauge, Scale: 0.01},
		},
		"juniper-leaf|jnxDomCurrentTxLaserBiasCurrent::index:512": {
			{OIDName: "jnxDomCurrentTxLaserBiasCurrent::index:512", OIDIndex: "512", Value: 15.0, RawValue: nil, Timestamp: observedAt, DataType: snmpchecker.TypeGauge, Scale: 0.001},
		},
		"juniper-leaf|jnxDomCurrentTxLaserOutputPower::index:512": {
			{OIDName: "jnxDomCurrentTxLaserOutputPower::index:512", OIDIndex: "512", Value: -2.1, RawValue: nil, Timestamp: observedAt, DataType: snmpchecker.TypeGauge, Scale: 0.01},
		},
		"juniper-leaf|jnxDomCurrentModuleTemperature::index:512": {
			{OIDName: "jnxDomCurrentModuleTemperature::index:512", OIDIndex: "512", Value: 34.0, RawValue: nil, Timestamp: observedAt, DataType: snmpchecker.TypeGauge, Scale: 1.0},
		},
		"juniper-leaf|jnxDomCurrentModuleVoltage::index:512": {
			{OIDName: "jnxDomCurrentModuleVoltage::index:512", OIDIndex: "512", Value: 3.31, RawValue: nil, Timestamp: observedAt, DataType: snmpchecker.TypeGauge, Scale: 0.001},
		},
	}

	results := (&PushLoop{}).buildSNMPDrainedResults(statuses, metrics, "")
	require.Len(t, results, 5)

	byMetric := make(map[string]snmpMetricResult, len(results))
	for _, r := range results {
		byMetric[r.Metric] = r
	}

	rx, ok := byMetric["transceiver.rx_power_dbm"]
	require.True(t, ok, "expected canonical transceiver.rx_power_dbm metric")
	require.Equal(t, "dBm", rx.Unit)
	require.InDelta(t, -6.5, rx.Value, 0.0001)
	require.InDelta(t, 1.0, rx.Scale, 0)
	require.Nil(t, rx.RawValue)
	require.NotNil(t, rx.IfIndex)
	require.Equal(t, 512, *rx.IfIndex)
	require.Equal(t, "ifindex:512", rx.InterfaceUID)
	require.Equal(t, ".1.3.6.1.4.1.2636.3.60.1.1.1.1.5.512", rx.OID)

	require.Contains(t, byMetric, "transceiver.bias_ma")
	require.Equal(t, "mA", byMetric["transceiver.bias_ma"].Unit)
	require.InDelta(t, 15.0, byMetric["transceiver.bias_ma"].Value, 0.0001)
	require.InDelta(t, 1.0, byMetric["transceiver.bias_ma"].Scale, 0)
	require.Contains(t, byMetric, "transceiver.tx_power_dbm")
	require.InDelta(t, -2.1, byMetric["transceiver.tx_power_dbm"].Value, 0.0001)
	require.Contains(t, byMetric, "transceiver.temp_c")
	require.Contains(t, byMetric, "transceiver.voltage_v")
	require.Equal(t, "V", byMetric["transceiver.voltage_v"].Unit)
	require.InDelta(t, 3.31, byMetric["transceiver.voltage_v"].Value, 0.0001)

	batch, err := buildSNMPMetricBatch(results, metricEnvelopeContext{AgentID: "agent-1", Partition: "default"})
	require.NoError(t, err)
	rawByName := make(map[string]string, len(batch.Metrics))
	for _, m := range batch.Metrics {
		rawByName[m.Name] = m.Points[0].RawValue
	}
	require.Equal(t, "-6.5", rawByName["transceiver.rx_power_dbm"])
	require.Equal(t, "15", rawByName["transceiver.bias_ma"])
	require.Equal(t, "-2.1", rawByName["transceiver.tx_power_dbm"])
	require.Equal(t, "3.31", rawByName["transceiver.voltage_v"])
}
