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
	"net"
	"testing"
	"time"

	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

func connectFakeSNMPClient(t *testing.T, agent *fakeSNMPAgent) *gosnmp.GoSNMP {
	t.Helper()
	client := &gosnmp.GoSNMP{
		Target:    "127.0.0.1",
		Port:      agent.port(t),
		Community: "public",
		Version:   gosnmp.Version2c,
		Timeout:   2 * time.Second,
		Retries:   1,
	}
	require.NoError(t, client.Connect())
	t.Cleanup(func() { _ = client.Conn.Close() })
	return client
}

func TestCollectBGPPeersWithRFC4273AndVendorMIBs(t *testing.T) {
	// Independent numeric OIDs from RFC 4273 (BGP4-MIB) and vendor BGPv2 MIBs.
	const (
		rfc4273PeerState   = ".1.3.6.1.2.1.15.3.1.2"
		rfc4273AdminStatus = ".1.3.6.1.2.1.15.3.1.3"
		rfc4273LocalAddr   = ".1.3.6.1.2.1.15.3.1.5"
		rfc4273RemoteAs    = ".1.3.6.1.2.1.15.3.1.9"
		rfc4273InUpdates   = ".1.3.6.1.2.1.15.3.1.10"
		rfc4273OutUpdates  = ".1.3.6.1.2.1.15.3.1.11"
		rfc4273EstabTime   = ".1.3.6.1.2.1.15.3.1.16"
	)

	peerSuffix := ".198.51.100.2"
	agent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		{Name: rfc4273PeerState + peerSuffix, Type: gosnmp.Integer, Value: 6},
		{Name: rfc4273AdminStatus + peerSuffix, Type: gosnmp.Integer, Value: 2},
		{Name: rfc4273LocalAddr + peerSuffix, Type: gosnmp.OctetString, Value: []byte("192.0.2.1")},
		{Name: rfc4273RemoteAs + peerSuffix, Type: gosnmp.Integer, Value: 64500},
		{Name: rfc4273InUpdates + peerSuffix, Type: gosnmp.Counter32, Value: uint32(120)},
		{Name: rfc4273OutUpdates + peerSuffix, Type: gosnmp.Counter32, Value: uint32(45)},
		{Name: rfc4273EstabTime + peerSuffix, Type: gosnmp.Gauge32, Value: uint32(3600)},
	})
	client := connectFakeSNMPClient(t, agent)

	truncated := map[string]bool{}
	failed := map[string]bool{}
	peers := collectBGPPeers(client, truncated, failed)

	require.Len(t, peers, 1)
	assert.Empty(t, truncated)
	assert.Empty(t, failed)
	assert.Equal(t, "198.51.100.2", peers[0].PeerIP)
	assert.Equal(t, "192.0.2.1", peers[0].LocalIP)
	assert.Equal(t, int64(64500), peers[0].RemoteASN)
	assert.Equal(t, "established", peers[0].State)
	require.NotNil(t, peers[0].UpdatesIn)
	assert.Equal(t, int64(120), *peers[0].UpdatesIn)
	require.NotNil(t, peers[0].UpdatesOut)
	assert.Equal(t, int64(45), *peers[0].UpdatesOut)
	require.NotNil(t, peers[0].UptimeSeconds)
	assert.Equal(t, int64(3600), *peers[0].UptimeSeconds)
	assert.Equal(t, "snmp", peers[0].Source)
}

func TestParseVendorBGPv2IPv6AndMultiVRFPeers(t *testing.T) {
	// Independent vendor OIDs: Cisco cbgpPeer2, Arista aristaBgp4V2, Juniper jnxBgpM2.
	const (
		ciscoState      = ".1.3.6.1.4.1.9.9.187.1.2.5.1.3"
		ciscoRemoteAs   = ".1.3.6.1.4.1.9.9.187.1.2.5.1.11"
		ciscoInUpdates  = ".1.3.6.1.4.1.9.9.187.1.2.5.1.12"
		ciscoOutUpdates = ".1.3.6.1.4.1.9.9.187.1.2.5.1.13"
		ciscoUptime     = ".1.3.6.1.4.1.9.9.187.1.2.5.1.19"

		aristaState    = ".1.3.6.1.4.1.30065.3.21.1.2.1.1.11"
		aristaRemoteAs = ".1.3.6.1.4.1.30065.3.21.1.2.1.1.10"

		juniperState    = ".1.3.6.1.4.1.2636.5.1.1.2.1.1.1.2"
		juniperRemoteAs = ".1.3.6.1.4.1.2636.5.1.1.2.1.1.1.13"
		juniperUptime   = ".1.3.6.1.4.1.2636.5.1.1.2.4.1.1.1"
	)

	ipv6Suffix := ".2.16.32.1.13.184.0.0.0.0.0.0.0.0.0.0.0.2"
	peers := parseVendorBGPv2PeersFromPDUs(
		vendorBGPCisco,
		ciscoState, ciscoRemoteAs, ciscoInUpdates, ciscoOutUpdates, ciscoUptime,
		[]gosnmp.SnmpPDU{{Name: ciscoState + ipv6Suffix, Type: gosnmp.Integer, Value: 6}},
		[]gosnmp.SnmpPDU{{Name: ciscoRemoteAs + ipv6Suffix, Type: gosnmp.Integer, Value: 64501}},
		[]gosnmp.SnmpPDU{{Name: ciscoInUpdates + ipv6Suffix, Type: gosnmp.Counter32, Value: uint32(75)}},
		[]gosnmp.SnmpPDU{{Name: ciscoOutUpdates + ipv6Suffix, Type: gosnmp.Counter32, Value: uint32(30)}},
		[]gosnmp.SnmpPDU{{Name: ciscoUptime + ipv6Suffix, Type: gosnmp.Gauge32, Value: uint32(1800)}},
	)

	require.Len(t, peers, 1)
	assert.Equal(t, "default", peers[0].VRF)
	assert.Equal(t, "2001:db8::2", peers[0].PeerIP)
	assert.Equal(t, int64(64501), peers[0].RemoteASN)
	assert.Equal(t, "established", peers[0].State)
	require.NotNil(t, peers[0].UpdatesIn)
	assert.Equal(t, int64(75), *peers[0].UpdatesIn)
	require.NotNil(t, peers[0].UpdatesOut)
	assert.Equal(t, int64(30), *peers[0].UpdatesOut)
	require.NotNil(t, peers[0].UptimeSeconds)
	assert.Equal(t, int64(1800), *peers[0].UptimeSeconds)

	aristaDefault := ".1.1.4.198.51.100.2"
	aristaVRF2 := ".2.1.4.198.51.100.2"
	aristaPeers := parseVendorBGPv2PeersFromPDUs(
		vendorBGPArista,
		aristaState, aristaRemoteAs, "", "", "",
		[]gosnmp.SnmpPDU{
			{Name: aristaState + aristaDefault, Type: gosnmp.Integer, Value: 6},
			{Name: aristaState + aristaVRF2, Type: gosnmp.Integer, Value: 3},
		},
		[]gosnmp.SnmpPDU{
			{Name: aristaRemoteAs + aristaDefault, Type: gosnmp.Integer, Value: 64510},
			{Name: aristaRemoteAs + aristaVRF2, Type: gosnmp.Integer, Value: 64509},
		},
		nil, nil, nil,
	)
	require.Len(t, aristaPeers, 2)
	assert.Equal(t, "default", aristaPeers[0].VRF)
	assert.Equal(t, "198.51.100.2", aristaPeers[0].PeerIP)
	assert.Equal(t, int64(64510), aristaPeers[0].RemoteASN)
	assert.Equal(t, "established", aristaPeers[0].State)
	assert.Nil(t, aristaPeers[0].UptimeSeconds)
	assert.Equal(t, "vrf-2", aristaPeers[1].VRF)
	assert.Equal(t, "198.51.100.2", aristaPeers[1].PeerIP)
	assert.Equal(t, int64(64509), aristaPeers[1].RemoteASN)
	assert.Equal(t, "active", aristaPeers[1].State)

	juniperDefault := ".0.1.4.192.0.2.1.1.4.198.51.100.9"
	juniperVRF12 := ".12.1.4.203.0.113.1.1.4.198.51.100.9"
	juniperPeers := parseVendorBGPv2PeersFromPDUs(
		vendorBGPJuniper,
		juniperState, juniperRemoteAs, "", "", juniperUptime,
		[]gosnmp.SnmpPDU{
			{Name: juniperState + juniperDefault, Type: gosnmp.Integer, Value: 6},
			{Name: juniperState + juniperVRF12, Type: gosnmp.Integer, Value: 6},
		},
		[]gosnmp.SnmpPDU{
			{Name: juniperRemoteAs + juniperDefault, Type: gosnmp.Integer, Value: 64500},
			{Name: juniperRemoteAs + juniperVRF12, Type: gosnmp.Integer, Value: 64511},
		},
		nil, nil, nil,
	)
	require.Len(t, juniperPeers, 2)
	assert.Equal(t, "default", juniperPeers[0].VRF)
	assert.Equal(t, "192.0.2.1", juniperPeers[0].LocalIP)
	assert.Nil(t, juniperPeers[0].UpdatesIn)
	assert.Nil(t, juniperPeers[0].UpdatesOut)
	assert.Nil(t, juniperPeers[0].UptimeSeconds)
	assert.Equal(t, "vrf-12", juniperPeers[1].VRF)
	assert.Equal(t, "203.0.113.1", juniperPeers[1].LocalIP)
	assert.Equal(t, int64(64511), juniperPeers[1].RemoteASN)
	assert.Nil(t, juniperPeers[1].UpdatesIn)
	assert.Nil(t, juniperPeers[1].UpdatesOut)
}

func TestCollectIGPAdjacenciesMatchesRFC4444RFC4750AndRFC5643(t *testing.T) {
	// Independent numeric OIDs from RFC 4444 (ISIS-MIB), RFC 4750 (OSPF-MIB),
	// and RFC 5643 (OSPFV3-MIB), including decoys on formerly wrong columns.
	const (
		rfc4444CircIfIndex   = ".1.3.6.1.2.1.138.1.3.2.1.2"  // isisCircIfIndex
		rfc4444AdjState      = ".1.3.6.1.2.1.138.1.6.1.1.2"
		rfc4444AdjNeighSysID = ".1.3.6.1.2.1.138.1.6.1.1.6"
		rfc4444AdjWrongCol7  = ".1.3.6.1.2.1.138.1.6.1.1.7"  // isisISAdjNeighExtendedCircID
		rfc4444AdjUsage      = ".1.3.6.1.2.1.138.1.6.1.1.8"  // isisISAdjUsage
		rfc4444AdjLastUpTime = ".1.3.6.1.2.1.138.1.6.1.1.11" // isisISAdjLastUpTime
		rfc4444AdjWrongCol13 = ".1.3.6.1.2.1.138.1.6.1.1.13" // isisISAdjPriority
		rfc5643IfAreaID      = ".1.3.6.1.2.1.191.1.7.1.3"    // ospfv3IfAreaId
		rfc5643NbrWrongCol4  = ".1.3.6.1.2.1.191.1.9.1.4"    // ospfv3NbrAddressType
		rfc5643NbrAddress    = ".1.3.6.1.2.1.191.1.9.1.5"    // ospfv3NbrAddress
		rfc5643NbrPriority   = ".1.3.6.1.2.1.191.1.9.1.7"    // ospfv3NbrPriority (decoy=1!)
		rfc5643NbrState      = ".1.3.6.1.2.1.191.1.9.1.8"    // ospfv3NbrState
		rfc4750IfAreaID      = ".1.3.6.1.2.1.14.7.1.3"
		rfc4750NbrIPAddr     = ".1.3.6.1.2.1.14.10.1.1"
		rfc4750NbrRtrID      = ".1.3.6.1.2.1.14.10.1.3"
		rfc4750NbrState      = ".1.3.6.1.2.1.14.10.1.6"
	)

	// RFC 5643 index: ifIndex=10, instId=0, rtrId=3221225986 (192.0.2.2)
	ospfv3Idx := ".10.0.3221225986"
	agent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		// IS-IS: circuit 1 maps to ifIndex 10 (Ethernet1/10)
		{Name: rfc4444CircIfIndex + ".1", Type: gosnmp.Integer, Value: 10},
		// IS-IS: up adjacency (L2, lastUp=10000 with sysUpTime=70000 => 600s) and down adjacency
		{Name: rfc4444AdjState + ".1.1", Type: gosnmp.Integer, Value: 3},
		{Name: rfc4444AdjState + ".1.2", Type: gosnmp.Integer, Value: 1},
		{Name: rfc4444AdjNeighSysID + ".1.1", Type: gosnmp.OctetString, Value: []byte{0x02, 0x00, 0x5e, 0x00, 0x00, 0x02}},
		{Name: rfc4444AdjNeighSysID + ".1.2", Type: gosnmp.OctetString, Value: []byte{0x02, 0x00, 0x5e, 0x00, 0x00, 0x03}},
		{Name: rfc4444AdjWrongCol7 + ".1.1", Type: gosnmp.Integer, Value: 1},
		{Name: rfc4444AdjUsage + ".1.1", Type: gosnmp.Integer, Value: 2},
		{Name: rfc4444AdjUsage + ".1.2", Type: gosnmp.Integer, Value: 2},
		{Name: rfc4444AdjLastUpTime + ".1.1", Type: gosnmp.TimeTicks, Value: uint32(10000)},
		{Name: rfc4444AdjLastUpTime + ".1.2", Type: gosnmp.TimeTicks, Value: uint32(10000)},
		{Name: rfc4444AdjWrongCol13 + ".1.1", Type: gosnmp.Integer, Value: 64},
		// OSPFv2 addressless neighbor on ifIndex 512 in area 0.0.0.5
		{Name: rfc4750IfAreaID + ".0.0.0.0.512", Type: gosnmp.OctetString, Value: []byte("0.0.0.5")},
		{Name: rfc4750NbrIPAddr + ".203.0.113.5.512", Type: gosnmp.OctetString, Value: []byte("203.0.113.5")},
		{Name: rfc4750NbrRtrID + ".203.0.113.5.512", Type: gosnmp.OctetString, Value: []byte("203.0.113.5")},
		{Name: rfc4750NbrState + ".203.0.113.5.512", Type: gosnmp.Integer, Value: 8},
		// OSPFv3 interface area 0.0.0.1 (uint32 1) and neighbor with priority=1 decoy on col 7
		{Name: rfc5643IfAreaID + ".10.0", Type: gosnmp.Gauge32, Value: uint32(1)},
		{Name: rfc5643NbrWrongCol4 + ospfv3Idx, Type: gosnmp.Integer, Value: 2},
		{Name: rfc5643NbrAddress + ospfv3Idx, Type: gosnmp.OctetString, Value: []byte{0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2}},
		{Name: rfc5643NbrPriority + ospfv3Idx, Type: gosnmp.Integer, Value: 1},
		{Name: rfc5643NbrState + ospfv3Idx, Type: gosnmp.Integer, Value: 8},
	})
	client := connectFakeSNMPClient(t, agent)

	engine := &DiscoveryEngine{logger: logger.NewTestLogger()}
	ifNames := map[int32]string{10: "Ethernet1/10", 512: "Ethernet512"}
	truncated := map[string]bool{}
	failed := map[string]bool{}

	adjs := engine.collectIGPAdjacencies(nil, client, "sr:core-1", ifNames, 70000, truncated, failed)
	assert.Empty(t, truncated)
	assert.Empty(t, failed)
	require.Len(t, adjs, 4)

	byProto := map[string][]IGPAdjacencySnapshot{}
	for _, a := range adjs {
		byProto[a.Protocol] = append(byProto[a.Protocol], a)
	}

	require.Len(t, byProto["isis"], 2)
	assert.Equal(t, "Ethernet1/10", byProto["isis"][0].InterfaceName)
	assert.Equal(t, "L2", byProto["isis"][0].LevelOrArea)
	assert.Equal(t, "up", byProto["isis"][0].State)
	require.NotNil(t, byProto["isis"][0].UptimeSeconds)
	assert.Equal(t, int64(600), *byProto["isis"][0].UptimeSeconds)
	assert.Equal(t, "Ethernet1/10", byProto["isis"][1].InterfaceName)
	assert.Equal(t, "down", byProto["isis"][1].State)
	require.NotNil(t, byProto["isis"][1].UptimeSeconds)
	assert.Equal(t, int64(0), *byProto["isis"][1].UptimeSeconds)

	require.Len(t, byProto["ospf"], 1)
	assert.Equal(t, "Ethernet512", byProto["ospf"][0].InterfaceName)
	assert.Equal(t, "0.0.0.5", byProto["ospf"][0].LevelOrArea)
	assert.Equal(t, "full", byProto["ospf"][0].State)

	require.Len(t, byProto["ospfv3"], 1)
	assert.Equal(t, "Ethernet1/10", byProto["ospfv3"][0].InterfaceName)
	assert.Equal(t, "0.0.0.1", byProto["ospfv3"][0].LevelOrArea)
	assert.Equal(t, "192.0.2.2", byProto["ospfv3"][0].NeighborID)
	assert.Equal(t, "2001:db8::2", byProto["ospfv3"][0].NeighborIP)
	assert.Equal(t, "full", byProto["ospfv3"][0].State)

	// RFC 5643 requires strictly 3 index components (<ifIndex>.<instId>.<uint32 rtrId>).
	_, _, _, okFour := parseOSPFv3NbrCompositeIndex(rfc5643NbrState+".10.0.192.0.2.2", rfc5643NbrState)
	assert.False(t, okFour)
}

func TestParseOSPFAddressedLocalInterfaceResolution(t *testing.T) {
	const (
		rfc4750NbrIPAddr = ".1.3.6.1.2.1.14.10.1.1"
		rfc4750NbrRtrID  = ".1.3.6.1.2.1.14.10.1.3"
		rfc4750NbrState  = ".1.3.6.1.2.1.14.10.1.6"
	)

	ifNames := map[int32]string{11: "Ethernet1/11", 12: "Ethernet1/12"}
	areaByKey := map[string]string{"ip:192.0.2.1": "0.0.0.0", "ip:198.51.100.1": "0.0.0.1"}
	_, net0, err := net.ParseCIDR("192.0.2.1/30")
	require.NoError(t, err)
	_, net1, err := net.ParseCIDR("198.51.100.1/30")
	require.NoError(t, err)
	localIfs := []ospfLocalInterface{
		{LocalIP: "192.0.2.1", Network: net0, IfIndex: 11, IfName: "Ethernet1/11", Area: "0.0.0.0"},
		{LocalIP: "198.51.100.1", Network: net1, IfIndex: 12, IfName: "Ethernet1/12", Area: "0.0.0.1"},
	}

	ospf := parseOSPFNeighborsWithContext(
		[]gosnmp.SnmpPDU{
			{Name: rfc4750NbrIPAddr + ".192.0.2.2.0", Type: gosnmp.OctetString, Value: []byte("192.0.2.2")},
			{Name: rfc4750NbrIPAddr + ".198.51.100.2.0", Type: gosnmp.OctetString, Value: []byte("198.51.100.2")},
		},
		[]gosnmp.SnmpPDU{
			{Name: rfc4750NbrRtrID + ".192.0.2.2.0", Type: gosnmp.OctetString, Value: []byte("192.0.2.2")},
			{Name: rfc4750NbrRtrID + ".198.51.100.2.0", Type: gosnmp.OctetString, Value: []byte("198.51.100.2")},
		},
		[]gosnmp.SnmpPDU{
			{Name: rfc4750NbrState + ".192.0.2.2.0", Type: gosnmp.Integer, Value: 8},
			{Name: rfc4750NbrState + ".198.51.100.2.0", Type: gosnmp.Integer, Value: 4},
		},
		ifNames,
		areaByKey,
		localIfs,
	)

	require.Len(t, ospf, 2)
	assert.Equal(t, "Ethernet1/11", ospf[0].InterfaceName)
	assert.Equal(t, "0.0.0.0", ospf[0].LevelOrArea)
	assert.Equal(t, "full", ospf[0].State)
	assert.Equal(t, "Ethernet1/12", ospf[1].InterfaceName)
	assert.Equal(t, "0.0.0.1", ospf[1].LevelOrArea)
	assert.Equal(t, "twoWay", ospf[1].State)
}

func TestCollectBFDSessionsMatchesRFC7331AndSeparatesParallelLocalIPs(t *testing.T) {
	// Independent numeric OIDs from RFC 7331 (BFD-STD-MIB, bfdSessEntry = 1.3.6.1.2.1.222.1.2.1).
	const (
		rfc7331Discriminator = ".1.3.6.1.2.1.222.1.2.1.4"
		rfc7331RemoteDiscr   = ".1.3.6.1.2.1.222.1.2.1.5"
		rfc7331State         = ".1.3.6.1.2.1.222.1.2.1.11"
		rfc7331Diag          = ".1.3.6.1.2.1.222.1.2.1.13"
		rfc7331Interface     = ".1.3.6.1.2.1.222.1.2.1.18"
		rfc7331SrcAddr       = ".1.3.6.1.2.1.222.1.2.1.20"
		rfc7331DstAddr       = ".1.3.6.1.2.1.222.1.2.1.22"
	)

	// Two parallel sessions to the same remote IP (192.0.2.2) on Ethernet1/10
	// using distinct local source addresses (192.0.2.1 vs 192.0.2.9).
	agent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		{Name: rfc7331Discriminator + ".42", Type: gosnmp.Gauge32, Value: uint32(1042)},
		{Name: rfc7331Discriminator + ".43", Type: gosnmp.Gauge32, Value: uint32(1043)},
		{Name: rfc7331RemoteDiscr + ".42", Type: gosnmp.Gauge32, Value: uint32(2042)},
		{Name: rfc7331RemoteDiscr + ".43", Type: gosnmp.Gauge32, Value: uint32(2043)},
		{Name: rfc7331State + ".42", Type: gosnmp.Integer, Value: 4},
		{Name: rfc7331State + ".43", Type: gosnmp.Integer, Value: 2},
		{Name: rfc7331Diag + ".42", Type: gosnmp.Integer, Value: 0},
		{Name: rfc7331Diag + ".43", Type: gosnmp.Integer, Value: 1},
		{Name: rfc7331Interface + ".42", Type: gosnmp.Integer, Value: 10},
		{Name: rfc7331Interface + ".43", Type: gosnmp.Integer, Value: 10},
		{Name: rfc7331SrcAddr + ".42", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 1}},
		{Name: rfc7331SrcAddr + ".43", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 9}},
		{Name: rfc7331DstAddr + ".42", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 2}},
		{Name: rfc7331DstAddr + ".43", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 2}},
	})
	client := connectFakeSNMPClient(t, agent)

	truncated := map[string]bool{}
	failed := map[string]bool{}
	bfd := collectBFDSessions(client, map[int32]string{10: "Ethernet1/10"}, truncated, failed)

	assert.Empty(t, truncated)
	assert.Empty(t, failed)
	require.Len(t, bfd, 2)

	assert.Equal(t, "192.0.2.1", bfd[0].LocalIP)
	assert.Equal(t, "192.0.2.2", bfd[0].RemoteIP)
	assert.Equal(t, "Ethernet1/10", bfd[0].InterfaceName)
	require.NotNil(t, bfd[0].LocalDisc)
	assert.Equal(t, int64(1042), *bfd[0].LocalDisc)
	require.NotNil(t, bfd[0].RemoteDisc)
	assert.Equal(t, int64(2042), *bfd[0].RemoteDisc)
	assert.Equal(t, "up", bfd[0].State)
	assert.Equal(t, "code_0", bfd[0].Diagnostic)

	assert.Equal(t, "192.0.2.9", bfd[1].LocalIP)
	assert.Equal(t, "192.0.2.2", bfd[1].RemoteIP)
	assert.Equal(t, "Ethernet1/10", bfd[1].InterfaceName)
	assert.Equal(t, "down", bfd[1].State)
	assert.Equal(t, "code_1", bfd[1].Diagnostic)

	// Sessions missing local_ip (e.g. partial/failed bfdSessSrcAddr walk) must be rejected
	// rather than colliding on an empty local_ip, while complete sessions are preserved.
	incompleteAgent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		{Name: rfc7331State + ".101", Type: gosnmp.Integer, Value: 4},
		{Name: rfc7331State + ".102", Type: gosnmp.Integer, Value: 2},
		{Name: rfc7331State + ".103", Type: gosnmp.Integer, Value: 4},
		{Name: rfc7331Interface + ".101", Type: gosnmp.Integer, Value: 10},
		{Name: rfc7331Interface + ".102", Type: gosnmp.Integer, Value: 10},
		{Name: rfc7331Interface + ".103", Type: gosnmp.Integer, Value: 10},
		{Name: rfc7331SrcAddr + ".103", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 1}},
		{Name: rfc7331DstAddr + ".101", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 2}},
		{Name: rfc7331DstAddr + ".102", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 2}},
		{Name: rfc7331DstAddr + ".103", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 2}},
	})
	incompleteClient := connectFakeSNMPClient(t, incompleteAgent)

	bfdPartial := collectBFDSessions(incompleteClient, map[int32]string{10: "Ethernet1/10"}, map[string]bool{}, map[string]bool{})
	require.Len(t, bfdPartial, 1)
	assert.Equal(t, "192.0.2.1", bfdPartial[0].LocalIP)
	assert.Equal(t, "192.0.2.2", bfdPartial[0].RemoteIP)
}

func TestCollectL2VPNServicesMatchesRFC4382RFC5601AndRFC7257(t *testing.T) {
	// Independent numeric OIDs from RFC 4382 (MPLS-L3VPN-STD-MIB), RFC 5601 (PW-STD-MIB),
	// RFC 7257 (VPLS-GENERIC-MIB), and IEEE8021-SPB-MIB.
	const (
		rfc4382IfConfRowStatus = ".1.3.6.1.2.1.10.166.11.1.2.1.1.5"
		rfc4382VrfRD           = ".1.3.6.1.2.1.10.166.11.1.2.2.1.4"
		rfc4382VrfOperState    = ".1.3.6.1.2.1.10.166.11.1.2.2.1.6"
		rfc4382VrfActiveIfs    = ".1.3.6.1.2.1.10.166.11.1.2.2.1.7" // local active ifs, NOT PE count

		rfc5601PWPeerAddr    = ".1.3.6.1.2.1.10.246.1.2.1.9"
		rfc5601PWName        = ".1.3.6.1.2.1.10.246.1.2.1.32"
		rfc5601PWAdminStatus = ".1.3.6.1.2.1.10.246.1.2.1.37"
		rfc5601PWOperStatus  = ".1.3.6.1.2.1.10.246.1.2.1.38"

		rfc7257VPLSName        = ".1.3.6.1.2.1.10.274.1.2.1.2"
		rfc7257VPLSAdminStatus = ".1.3.6.1.2.1.10.274.1.2.1.4"
		rfc7257VPLSMacAging    = ".1.3.6.1.2.1.10.274.1.2.1.8" // TruthValue boolean (decoy=1!)
		rfc7257VPLSOperStatus  = ".1.3.6.1.2.1.10.274.1.3.1.1"
		rfc7257VPLSPeerCount   = ".1.3.6.1.2.1.10.274.1.3.1.2"
		rfc7257VPLSPwBind      = ".1.3.6.1.2.1.10.274.1.4.1.3"

		timetraSvcTlsFdbTableSize  = ".1.3.6.1.4.1.6527.3.1.2.4.2.3.1.3"
		timetraSvcTlsFdbNumEntries = ".1.3.6.1.4.1.6527.3.1.2.4.2.3.1.4"

		spbmTopSrvIsid = ".1.3.111.2.802.1.1.23.1.5.1.1.3"
	)

	agent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		// VRF "corp" with 2 active(1) interfaces, 1 notInService(2) interface, and activeIfs=2 -> PECount must stay 0.
		{Name: rfc4382IfConfRowStatus + ".4.99.111.114.112.10", Type: gosnmp.Integer, Value: 1},
		{Name: rfc4382IfConfRowStatus + ".4.99.111.114.112.11", Type: gosnmp.Integer, Value: 1},
		{Name: rfc4382IfConfRowStatus + ".4.99.111.114.112.12", Type: gosnmp.Integer, Value: 2},
		{Name: rfc4382VrfRD + ".4.99.111.114.112", Type: gosnmp.OctetString, Value: []byte("64500:100")},
		{Name: rfc4382VrfOperState + ".4.99.111.114.112", Type: gosnmp.Integer, Value: 1},
		{Name: rfc4382VrfActiveIfs + ".4.99.111.114.112", Type: gosnmp.Gauge32, Value: uint32(2)},
		// PW 7 and PW 8 (VPWS, both operationally up)
		{Name: rfc5601PWPeerAddr + ".7", Type: gosnmp.OctetString, Value: []byte{198, 51, 100, 9}},
		{Name: rfc5601PWName + ".7", Type: gosnmp.OctetString, Value: []byte("VPWS-7")},
		{Name: rfc5601PWAdminStatus + ".7", Type: gosnmp.Integer, Value: 1},
		{Name: rfc5601PWOperStatus + ".7", Type: gosnmp.Integer, Value: 1},
		{Name: rfc5601PWPeerAddr + ".8", Type: gosnmp.OctetString, Value: []byte{198, 51, 100, 10}},
		{Name: rfc5601PWName + ".8", Type: gosnmp.OctetString, Value: []byte("VPWS-8")},
		{Name: rfc5601PWAdminStatus + ".8", Type: gosnmp.Integer, Value: 1},
		{Name: rfc5601PWOperStatus + ".8", Type: gosnmp.Integer, Value: 1},
		// VPLS 1001 with active(1) PW 7, inactive notInService(2) PW 8, and Timetra FDB 950/1000
		{Name: rfc7257VPLSName + ".1001", Type: gosnmp.OctetString, Value: []byte("VPLS-1001")},
		{Name: rfc7257VPLSAdminStatus + ".1001", Type: gosnmp.Integer, Value: 1},
		{Name: rfc7257VPLSMacAging + ".1001", Type: gosnmp.Integer, Value: 1},
		{Name: rfc7257VPLSOperStatus + ".1001", Type: gosnmp.Integer, Value: 1},
		{Name: rfc7257VPLSPeerCount + ".1001", Type: gosnmp.Gauge32, Value: uint32(4)},
		{Name: rfc7257VPLSPwBind + ".1001.7", Type: gosnmp.Integer, Value: 1},
		{Name: rfc7257VPLSPwBind + ".1001.8", Type: gosnmp.Integer, Value: 2},
		{Name: timetraSvcTlsFdbTableSize + ".1001", Type: gosnmp.Integer, Value: 1000},
		{Name: timetraSvcTlsFdbNumEntries + ".1001", Type: gosnmp.Integer, Value: 950},
		// VPLS 1002 without peerCount or Timetra FDB -> PECount 0, MACFDBLimit nil
		{Name: rfc7257VPLSName + ".1002", Type: gosnmp.OctetString, Value: []byte("VPLS-1002")},
		{Name: rfc7257VPLSAdminStatus + ".1002", Type: gosnmp.Integer, Value: 1},
		{Name: rfc7257VPLSOperStatus + ".1002", Type: gosnmp.Integer, Value: 1},
		{Name: rfc7257VPLSPwBind + ".1002.7", Type: gosnmp.Integer, Value: 1},
		// SPBM ISID 100
		{Name: spbmTopSrvIsid + ".1.100", Type: gosnmp.Gauge32, Value: uint32(100)},
	})
	client := connectFakeSNMPClient(t, agent)

	engine := &DiscoveryEngine{logger: logger.NewTestLogger()}
	truncated := map[string]bool{}
	failed := map[string]bool{}
	services := engine.collectL2VPNServices(
		client,
		map[int32]string{10: "Ethernet1/10", 11: "Ethernet1/11", 12: "Ethernet1/12"},
		truncated,
		failed,
	)

	assert.Empty(t, truncated)
	assert.Empty(t, failed)
	require.Len(t, services, 6)

	byName := map[string]L2VPNServiceSnapshot{}
	for _, s := range services {
		byName[s.ServiceName] = s
	}

	vpls1 := byName["VPLS-1001"]
	assert.Equal(t, "vpls", vpls1.ServiceType)
	assert.Equal(t, 4, vpls1.PECount)
	require.NotNil(t, vpls1.MACFDBCount)
	assert.Equal(t, int64(950), *vpls1.MACFDBCount)
	require.NotNil(t, vpls1.MACFDBLimit)
	assert.Equal(t, int64(1000), *vpls1.MACFDBLimit)
	require.Len(t, vpls1.AttachmentCircuits, 1)
	assert.Equal(t, "198.51.100.9", vpls1.AttachmentCircuits[0].PeerIP)

	vpls2 := byName["VPLS-1002"]
	assert.Equal(t, 0, vpls2.PECount)
	assert.Nil(t, vpls2.MACFDBCount)
	assert.Nil(t, vpls2.MACFDBLimit)
	require.Len(t, vpls2.AttachmentCircuits, 1)

	vpls2JSON, err := json.Marshal(vpls2)
	require.NoError(t, err)
	assert.NotContains(t, string(vpls2JSON), "mac_fdb_count")

	vrf := byName["corp"]
	assert.Equal(t, "vrf", vrf.ServiceType)
	assert.Equal(t, "64500:100", vrf.VrfRD)
	assert.Equal(t, 0, vrf.PECount)
	require.Len(t, vrf.AttachmentCircuits, 2)
	assert.Equal(t, "Ethernet1/10", vrf.AttachmentCircuits[0].InterfaceName)
	assert.Equal(t, "Ethernet1/11", vrf.AttachmentCircuits[1].InterfaceName)

	vpws := byName["VPWS-7"]
	assert.Equal(t, "vpws", vpws.ServiceType)
	assert.Equal(t, 1, vpws.PECount)
	require.Len(t, vpws.AttachmentCircuits, 1)
	assert.Equal(t, "198.51.100.9", vpws.AttachmentCircuits[0].PeerIP)

	spbm := byName["SPBM-ISID-100"]
	assert.Equal(t, "spbm", spbm.ServiceType)
	assert.Equal(t, "unknown", spbm.OperState)
	assert.Equal(t, "unknown", spbm.AdminState)
	assert.Equal(t, 0, spbm.PECount)
	assert.Empty(t, spbm.AttachmentCircuits)
}

func TestRoutingPerTableCompletionAndFailureTracking(t *testing.T) {
	completed, allDone := buildRoutingCompletedTables(nil, map[string]bool{"bgp_peers": true}, map[string]bool{})
	assert.False(t, allDone)
	assert.Equal(t, []string{"igp_adjacencies", "bfd_sessions", "l2vpn_services"}, completed)

	cancelled, allCancelled := buildRoutingCompletedTables(context.Canceled, map[string]bool{}, map[string]bool{})
	assert.False(t, allCancelled)
	assert.Empty(t, cancelled)

	// Walk error on closed SNMP client must record per-table failure rather than silently succeeding.
	agent := startFakeSNMPAgent(t, nil)
	client := connectFakeSNMPClient(t, agent)
	require.NoError(t, agent.conn.Close())
	client.Timeout = 50 * time.Millisecond
	client.Retries = 0

	truncated := map[string]bool{}
	failed := map[string]bool{}
	_ = collectBFDSessions(client, nil, truncated, failed)
	assert.True(t, failed["bfd_sessions"])

	doneTables, complete := buildRoutingCompletedTables(nil, truncated, failed)
	assert.False(t, complete)
	assert.NotContains(t, doneTables, "bfd_sessions")

	// Bounded ipAddrTable walk enforces entry caps and surfaces truncation/errors to callers.
	ipAgent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		{Name: ".1.3.6.1.2.1.4.20.1.1.192.0.2.1", Type: gosnmp.IPAddress, Value: "192.0.2.1"},
		{Name: ".1.3.6.1.2.1.4.20.1.2.192.0.2.1", Type: gosnmp.Integer, Value: 10},
		{Name: ".1.3.6.1.2.1.4.20.1.3.192.0.2.1", Type: gosnmp.IPAddress, Value: "255.255.255.252"},
	})
	ipClient := connectFakeSNMPClient(t, ipAgent)
	engine := &DiscoveryEngine{logger: logger.NewTestLogger()}
	_, _, truncStatus := engine.walkIPAddrTableBounded(ipClient, 1)
	assert.True(t, truncStatus.truncated)
	assert.NoError(t, truncStatus.err)

	require.NoError(t, ipAgent.conn.Close())
	ipClient.Timeout = 50 * time.Millisecond
	ipClient.Retries = 0
	_, errStatus := engine.collectOSPFLocalInterfaces(nil, ipClient, "sr:core-1", nil, map[string]string{})
	assert.Error(t, errStatus.err)
}
