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

package mapper

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

func TestWalkPortBitmap(t *testing.T) {
	var ports []int32
	walkPortBitmap([]byte{0xA0, 0x01}, func(port int32) {
		ports = append(ports, port)
	})
	assert.Equal(t, []int32{1, 3, 16}, ports)
}

func TestCanonicalizeMAC(t *testing.T) {
	assert.Equal(t, "02:00:5e:cd:20:f3", canonicalizeMAC("02005ECD20F3"))
	assert.Equal(t, "02:00:5e:cd:20:f3", canonicalizeMAC("02-00-5E-CD-20-F3"))
	assert.Equal(t, "02:00:5e:cd:20:f3", canonicalizeMAC("02:00:5e:cd:20:f3"))
	assert.Empty(t, canonicalizeMAC("invalid"))
}

func TestParseIPToPhysicalEntryIPv4AndIPv6(t *testing.T) {
	// IPv4 with length prefix: ifIndex=12, type=1, len=4, 192.0.2.10
	ifIdx, ip, ver, ok := parseIPToPhysicalEntry(
		oidIPToPhysicalPhys+".12.1.4.192.0.2.10",
		oidIPToPhysicalPhys,
	)
	require.True(t, ok)
	assert.Equal(t, int32(12), ifIdx)
	assert.Equal(t, "192.0.2.10", ip)
	assert.Equal(t, 4, ver)

	// IPv6 (RFC 3849 2001:db8::1) with length prefix: ifIndex=14, type=2, len=16
	ifIdx6, ip6, ver6, ok6 := parseIPToPhysicalEntry(
		oidIPToPhysicalPhys+".14.2.16.32.1.13.184.0.0.0.0.0.0.0.0.0.0.0.1",
		oidIPToPhysicalPhys,
	)
	require.True(t, ok6)
	assert.Equal(t, int32(14), ifIdx6)
	assert.Equal(t, "2001:db8::1", ip6)
	assert.Equal(t, 6, ver6)
}

func TestExtractLAGMembersRespectsObservedOperAndLACPState(t *testing.T) {
	ifNames := map[int32]string{
		100: "Port-Channel2000",
		55:  "Ethernet55/1",
		56:  "Ethernet56/1",
	}
	ifOper := map[int32]string{
		55: "up",
		56: "down",
	}
	lacpStates := map[int32]string{
		55: lacpOperStateName([]byte{0x1c}), // sync+collecting+distributing => active
	}

	dot3ad := []gosnmp.SnmpPDU{
		{Name: oidDot3adAggPortSelectedAgg + ".55", Type: gosnmp.Integer, Value: 100},
	}
	ifStack := []gosnmp.SnmpPDU{
		{Name: oidIfStackStatus + ".100.56", Type: gosnmp.Integer, Value: 1},
	}

	members := extractLAGMembersWithState(ifNames, ifOper, lacpStates, dot3ad, ifStack)
	require.Len(t, members, 2)

	assert.Equal(t, "Port-Channel2000", members[0].LAGIfName)
	assert.Equal(t, "Ethernet55/1", members[0].MemberIfName)
	assert.Equal(t, "active", members[0].LACPState)
	assert.Equal(t, "up", members[0].OperState)
	assert.Equal(t, "dot3ad", members[0].Source)

	assert.Equal(t, "Port-Channel2000", members[1].LAGIfName)
	assert.Equal(t, "Ethernet56/1", members[1].MemberIfName)
	assert.Equal(t, "unknown", members[1].LACPState)
	assert.Equal(t, "down", members[1].OperState)
	assert.Equal(t, "ifStackTable", members[1].Source)

	// Without observed oper/LACP state, defaults must be "unknown" rather than fabricated "up"/"selected".
	unknownMembers := extractLAGMembersWithState(ifNames, nil, nil, dot3ad, ifStack)
	require.Len(t, unknownMembers, 2)
	assert.Equal(t, "unknown", unknownMembers[0].OperState)
	assert.Equal(t, "unknown", unknownMembers[0].LACPState)
}

func TestSTPPortStateAndRoleDerivation(t *testing.T) {
	assert.Equal(t, "forwarding", stpPortStateName(5))
	assert.Equal(t, "blocking", stpPortStateName(2))
	assert.Equal(t, "unknown", stpPortStateName(99))

	localMAC := "02:00:5e:00:00:01"
	localBridge := "32768:02:00:5e:00:00:01"
	remoteRoot := "4096:02:00:5e:00:00:aa"

	assert.Equal(t, "designated", deriveSTPPortRole("forwarding", localBridge, localMAC))
	assert.Equal(t, "root", deriveSTPPortRole("forwarding", remoteRoot, localMAC))
	assert.Equal(t, "alternate", deriveSTPPortRole("blocking", remoteRoot, localMAC))
	assert.Equal(t, "designated", deriveSTPPortRole("forwarding", remoteRoot, "02:00:5e:00:00:aa"))
	assert.Equal(t, "disabled", deriveSTPPortRole("disabled", remoteRoot, localMAC))
	assert.Equal(t, "unknown", deriveSTPPortRole("forwarding", remoteRoot, ""))
	assert.Equal(t, "unknown", deriveSTPPortRole("forwarding", "", localMAC))
}

func TestFDBVLANAndARPEntryStatusNames(t *testing.T) {
	assert.Equal(t, "learned", fdbStatusName(3))
	assert.Equal(t, "self", fdbStatusName(4))
	assert.Equal(t, "unknown", fdbStatusName(99))

	assert.Equal(t, "active", vlanRowStatusName(1))
	assert.Equal(t, "suspended", vlanRowStatusName(2))
	assert.Equal(t, "unknown", vlanRowStatusName(9))

	assert.Equal(t, "dynamic", arpEntryTypeName(3))
	assert.Equal(t, "static", arpEntryTypeName(4))
	assert.Equal(t, "unknown", arpEntryTypeName(9))
}

func TestBuildL2CompletedTablesPreservesPerTableCompletionAndRespectsInterruption(t *testing.T) {
	completed, allDone := buildL2CompletedTables(nil, map[string]bool{"fdb_entries": true}, map[string]bool{})
	assert.False(t, allDone)
	assert.Equal(t, []string{"vlans", "stp_ports", "arp_entries", "lag_members"}, completed)

	interrupted, allInterrupted := buildL2CompletedTables(context.Canceled, map[string]bool{}, map[string]bool{})
	assert.False(t, allInterrupted)
	assert.Empty(t, interrupted)

	clean, allClean := buildL2CompletedTables(nil, map[string]bool{}, map[string]bool{})
	assert.True(t, allClean)
	assert.Equal(t, []string{"vlans", "stp_ports", "arp_entries", "fdb_entries", "lag_members"}, clean)

	// Partial failure on any constituent walk (e.g. IP-MIB timeout while legacy IPv4 succeeds)
	// must exclude that table from completedTables so TTL pruning cannot drop unchecked entries.
	partialTrunc := map[string]bool{}
	partialFail := map[string]bool{}
	walkErr := context.DeadlineExceeded
	recordL2TableStatus("arp_entries", partialTrunc, partialFail, l2WalkStatus{err: walkErr}, l2WalkStatus{})
	recordL2TableStatus("lag_members", partialTrunc, partialFail, l2WalkStatus{}, l2WalkStatus{err: walkErr})
	recordL2TableStatus("fdb_entries", partialTrunc, partialFail, l2WalkStatus{}, l2WalkStatus{err: walkErr})
	partialCompleted, partialAll := buildL2CompletedTables(nil, partialTrunc, partialFail)
	assert.False(t, partialAll)
	assert.Equal(t, []string{"vlans", "stp_ports"}, partialCompleted)
}

func TestBuildDot1qFdbIDToVLANsUsesLatestTimeMarkAndHandlesSVL(t *testing.T) {
	pdus := []gosnmp.SnmpPDU{
		// Older timeMark maps VLAN 200 -> FDB ID 3
		{Name: oidDot1qVlanFdbID + ".100.200", Type: gosnmp.Gauge32, Value: uint32(3)},
		// Newer timeMark updates VLAN 200 -> FDB ID 7
		{Name: oidDot1qVlanFdbID + ".250.200", Type: gosnmp.Gauge32, Value: uint32(7)},
		// Shared VLAN learning: VLAN 201 also maps -> FDB ID 7
		{Name: oidDot1qVlanFdbID + ".250.201", Type: gosnmp.Gauge32, Value: uint32(7)},
	}

	mapping := buildDot1qFdbIDToVLANs(pdus)
	assert.Equal(t, []int32{200, 201}, resolveDot1qVLANIDs(7, mapping))
	assert.Empty(t, mapping[3])
	// Unmapped FDB IDs must never fabricate a VLAN ID equal to the FDB ID.
	assert.Empty(t, resolveDot1qVLANIDs(42, mapping))
}

func TestCollectL2FDBMarksIncompleteWhenVlanFdbMappingMissing(t *testing.T) {
	// Independent Q-BRIDGE-MIB OIDs: dot1qVlanFdbId (1.3.6.1.2.1.17.7.1.4.2.1.3),
	// dot1qTpFdbPort (1.3.6.1.2.1.17.7.1.2.2.1.2), dot1qTpFdbStatus (1.3.6.1.2.1.17.7.1.2.2.1.3).
	const (
		qBridgeFdbPort   = ".1.3.6.1.2.1.17.7.1.2.2.1.2"
		qBridgeFdbStatus = ".1.3.6.1.2.1.17.7.1.2.2.1.3"
		qBridgeVlanFdbID = ".1.3.6.1.2.1.17.7.1.4.2.1.3"
	)

	// Switch exposes FDB 7 with MAC 02:00:5e:00:00:01 but no dot1qVlanFdbId row for FDB 7.
	macSuffix := ".7.2.0.94.0.0.1"
	unmappedAgent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		{Name: qBridgeFdbPort + macSuffix, Type: gosnmp.Integer, Value: 12},
		{Name: qBridgeFdbStatus + macSuffix, Type: gosnmp.Integer, Value: 3},
	})
	unmappedClient := connectFakeSNMPClient(t, unmappedAgent)

	engine := &DiscoveryEngine{logger: logger.NewTestLogger()}
	resolvePort := func(bp int32) (int32, string) { return bp, "Ethernet1/12" }

	truncated := map[string]bool{}
	failed := map[string]bool{}
	entries, _ := engine.collectL2FDB(unmappedClient, resolvePort, l2WalkStatus{}, truncated, failed)
	assert.Empty(t, entries)
	assert.True(t, failed["fdb_entries"])

	completed, allDone := buildL2CompletedTables(nil, truncated, failed)
	assert.False(t, allDone)
	assert.NotContains(t, completed, "fdb_entries")

	// When dot1qVlanFdbId maps FDB 7 -> VLAN 100, entry resolves to VLAN 100 and completes cleanly.
	mappedAgent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		{Name: qBridgeFdbPort + macSuffix, Type: gosnmp.Integer, Value: 12},
		{Name: qBridgeFdbStatus + macSuffix, Type: gosnmp.Integer, Value: 3},
		{Name: qBridgeVlanFdbID + ".0.100", Type: gosnmp.Gauge32, Value: uint32(7)},
	})
	mappedClient := connectFakeSNMPClient(t, mappedAgent)

	truncated2 := map[string]bool{}
	failed2 := map[string]bool{}
	entries2, _ := engine.collectL2FDB(mappedClient, resolvePort, l2WalkStatus{}, truncated2, failed2)
	require.Len(t, entries2, 1)
	assert.Equal(t, int32(100), entries2[0].VLANID)
	assert.Equal(t, "02:00:5e:00:00:01", entries2[0].MACAddress)
	assert.Equal(t, "learned", entries2[0].EntryStatus)
	assert.Empty(t, truncated2)
	assert.Empty(t, failed2)

	// Bridge-port map failure must mark fdb_entries, vlans, and stp_ports incomplete.
	bpErr := l2WalkStatus{err: context.DeadlineExceeded}
	truncBP := map[string]bool{}
	failBP := map[string]bool{}
	_, _ = engine.collectL2FDB(mappedClient, resolvePort, bpErr, truncBP, failBP)
	_ = collectL2VLANs(mappedClient, resolvePort, nil, bpErr, truncBP, failBP)
	_ = collectL2STPPorts(mappedClient, resolvePort, bpErr, truncBP, failBP)
	assert.True(t, failBP["fdb_entries"])
	assert.True(t, failBP["vlans"])
	assert.True(t, failBP["stp_ports"])
}

func TestCollectL2ARPEntriesPreservesLinkLocalNeighborsPerInterface(t *testing.T) {
	// Independent RFC 4293 IP-MIB OIDs: ipNetToPhysicalPhysAddress and ipNetToPhysicalType.
	const (
		rfc4293PhysAddr = ".1.3.6.1.2.1.4.35.1.4"
		rfc4293PhysType = ".1.3.6.1.2.1.4.35.1.6"
	)

	// Two neighbors sharing fe80::1 on separate interfaces (ifIndex 10 vs 11) with distinct MACs and types.
	fe80Suffix := ".2.16.254.128.0.0.0.0.0.0.0.0.0.0.0.0.0.1"
	agent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		{Name: rfc4293PhysAddr + ".10" + fe80Suffix, Type: gosnmp.OctetString, Value: []byte{0x02, 0x00, 0x5e, 0x00, 0x10, 0x01}},
		{Name: rfc4293PhysAddr + ".11" + fe80Suffix, Type: gosnmp.OctetString, Value: []byte{0x02, 0x00, 0x5e, 0x00, 0x11, 0x01}},
		{Name: rfc4293PhysType + ".10" + fe80Suffix, Type: gosnmp.Integer, Value: 3},
		{Name: rfc4293PhysType + ".11" + fe80Suffix, Type: gosnmp.Integer, Value: 4},
	})
	client := connectFakeSNMPClient(t, agent)

	ifNames := map[int32]string{10: "Ethernet1/10", 11: "Ethernet1/11"}
	truncated := map[string]bool{}
	failed := map[string]bool{}
	entries := collectL2ARPEntries(client, ifNames, truncated, failed)

	assert.Empty(t, truncated)
	assert.Empty(t, failed)
	require.Len(t, entries, 2)

	byIf := map[string]ARPEntry{}
	for _, entry := range entries {
		byIf[entry.IfName] = entry
	}

	e10 := byIf["Ethernet1/10"]
	assert.Equal(t, "fe80::1", e10.IPAddress)
	assert.Equal(t, "02:00:5e:00:10:01", e10.MACAddress)
	assert.Equal(t, "dynamic", e10.EntryType)
	assert.Equal(t, 6, e10.IPVersion)

	e11 := byIf["Ethernet1/11"]
	assert.Equal(t, "fe80::1", e11.IPAddress)
	assert.Equal(t, "02:00:5e:00:11:01", e11.MACAddress)
	assert.Equal(t, "static", e11.EntryType)
	assert.Equal(t, 6, e11.IPVersion)
}

func TestCollectL2VLANsOmitsUniqueMACsWhenFDBIncomplete(t *testing.T) {
	const (
		qBridgeVlanName      = ".1.3.6.1.2.1.17.7.1.4.3.1.1"
		qBridgeVlanRowStatus = ".1.3.6.1.2.1.17.7.1.4.3.1.5"
	)

	agent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		{Name: qBridgeVlanName + ".100", Type: gosnmp.OctetString, Value: []byte("CORP")},
		{Name: qBridgeVlanRowStatus + ".100", Type: gosnmp.Integer, Value: 1},
		{Name: qBridgeVlanName + ".200", Type: gosnmp.OctetString, Value: []byte("EMPTY")},
		{Name: qBridgeVlanRowStatus + ".200", Type: gosnmp.Integer, Value: 1},
	})
	client := connectFakeSNMPClient(t, agent)
	resolvePort := func(bp int32) (int32, string) { return bp, "Ethernet1/1" }

	macSets := map[int32]map[string]struct{}{
		100: {"02:00:5e:00:00:01": {}},
	}

	complete := collectL2VLANs(client, resolvePort, macSets, l2WalkStatus{}, map[string]bool{}, map[string]bool{})
	require.Len(t, complete, 2)
	require.NotNil(t, complete[0].UniqueMACs)
	assert.Equal(t, 1, *complete[0].UniqueMACs)
	require.NotNil(t, complete[1].UniqueMACs)
	assert.Equal(t, 0, *complete[1].UniqueMACs)

	failed := collectL2VLANs(client, resolvePort, macSets, l2WalkStatus{}, map[string]bool{}, map[string]bool{"fdb_entries": true})
	require.Len(t, failed, 2)
	assert.Nil(t, failed[0].UniqueMACs)
	assert.Nil(t, failed[1].UniqueMACs)

	raw, err := json.Marshal(failed[0])
	require.NoError(t, err)
	assert.NotContains(t, string(raw), "unique_mac_count")

	trunc := collectL2VLANs(client, resolvePort, macSets, l2WalkStatus{}, map[string]bool{"fdb_entries": true}, map[string]bool{})
	require.Len(t, trunc, 2)
	assert.Nil(t, trunc[0].UniqueMACs)
}
