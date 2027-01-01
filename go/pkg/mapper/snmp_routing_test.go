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
	"net"
	"testing"

	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestParseBGPPeersFromPDUs(t *testing.T) {
	peerSuffix := ".198.51.100.2"
	peers := parseBGPPeersFromPDUs(
		[]gosnmp.SnmpPDU{{Name: oidBGPPeerState + peerSuffix, Type: gosnmp.Integer, Value: 6}},
		[]gosnmp.SnmpPDU{{Name: oidBGPPeerAdminStatus + peerSuffix, Type: gosnmp.Integer, Value: 2}},
		[]gosnmp.SnmpPDU{{Name: oidBGPPeerLocalAddr + peerSuffix, Type: gosnmp.OctetString, Value: []byte("192.0.2.1")}},
		[]gosnmp.SnmpPDU{{Name: oidBGPPeerRemoteAs + peerSuffix, Type: gosnmp.Integer, Value: 64500}},
		[]gosnmp.SnmpPDU{{Name: oidBGPPeerInUpdates + peerSuffix, Type: gosnmp.Counter32, Value: uint32(120)}},
		[]gosnmp.SnmpPDU{{Name: oidBGPPeerOutUpdates + peerSuffix, Type: gosnmp.Counter32, Value: uint32(45)}},
		[]gosnmp.SnmpPDU{{Name: oidBGPPeerFsmEstablishedTm + peerSuffix, Type: gosnmp.Gauge32, Value: uint32(3600)}},
	)

	require.Len(t, peers, 1)
	assert.Equal(t, "198.51.100.2", peers[0].PeerIP)
	assert.Equal(t, "192.0.2.1", peers[0].LocalIP)
	assert.Equal(t, int64(64500), peers[0].RemoteASN)
	assert.Equal(t, "established", peers[0].State)
	assert.Equal(t, int64(120), peers[0].UpdatesIn)
	assert.Equal(t, int64(45), peers[0].UpdatesOut)
	assert.Equal(t, int64(3600), peers[0].UptimeSeconds)
	assert.Equal(t, "snmp", peers[0].Source)
}

func TestParseVendorBGPv2IPv6AndMultiVRFPeers(t *testing.T) {
	// Cisco BGP v2 index: type=2 (IPv6), len=16, 2001:db8::2
	ipv6Suffix := ".2.16.32.1.13.184.0.0.0.0.0.0.0.0.0.0.0.2"
	peers := parseVendorBGPv2PeersFromPDUs(
		vendorBGPCisco,
		oidCiscoBGPPeer2State,
		oidCiscoBGPPeer2RemoteAs,
		oidCiscoBGPPeer2InUpdates,
		oidCiscoBGPPeer2OutUpdates,
		oidCiscoBGPPeer2Uptime,
		[]gosnmp.SnmpPDU{{Name: oidCiscoBGPPeer2State + ipv6Suffix, Type: gosnmp.Integer, Value: 6}},
		[]gosnmp.SnmpPDU{{Name: oidCiscoBGPPeer2RemoteAs + ipv6Suffix, Type: gosnmp.Integer, Value: 64501}},
		[]gosnmp.SnmpPDU{{Name: oidCiscoBGPPeer2InUpdates + ipv6Suffix, Type: gosnmp.Counter32, Value: uint32(75)}},
		[]gosnmp.SnmpPDU{{Name: oidCiscoBGPPeer2OutUpdates + ipv6Suffix, Type: gosnmp.Counter32, Value: uint32(30)}},
		[]gosnmp.SnmpPDU{{Name: oidCiscoBGPPeer2Uptime + ipv6Suffix, Type: gosnmp.Gauge32, Value: uint32(1800)}},
	)

	require.Len(t, peers, 1)
	assert.Equal(t, "default", peers[0].VRF)
	assert.Equal(t, "2001:db8::2", peers[0].PeerIP)
	assert.Equal(t, int64(64501), peers[0].RemoteASN)
	assert.Equal(t, "established", peers[0].State)
	assert.Equal(t, int64(75), peers[0].UpdatesIn)
	assert.Equal(t, int64(30), peers[0].UpdatesOut)
	assert.Equal(t, int64(1800), peers[0].UptimeSeconds)

	// Arista BGPv2 peers with identical remote IP in different routing instances (1=default, 2=vrf-2)
	aristaDefault := ".1.1.4.198.51.100.2"
	aristaVRF2 := ".2.1.4.198.51.100.2"
	aristaPeers := parseVendorBGPv2PeersFromPDUs(
		vendorBGPArista,
		oidAristaBGP4V2State,
		oidAristaBGP4V2RemoteAs,
		oidAristaBGP4V2InUpdates,
		oidAristaBGP4V2OutUpdates,
		"",
		[]gosnmp.SnmpPDU{
			{Name: oidAristaBGP4V2State + aristaDefault, Type: gosnmp.Integer, Value: 6},
			{Name: oidAristaBGP4V2State + aristaVRF2, Type: gosnmp.Integer, Value: 3},
		},
		[]gosnmp.SnmpPDU{
			{Name: oidAristaBGP4V2RemoteAs + aristaDefault, Type: gosnmp.Integer, Value: 64510},
			{Name: oidAristaBGP4V2RemoteAs + aristaVRF2, Type: gosnmp.Integer, Value: 64520},
		},
		nil,
		nil,
		nil,
	)
	require.Len(t, aristaPeers, 2)
	assert.Equal(t, "default", aristaPeers[0].VRF)
	assert.Equal(t, "198.51.100.2", aristaPeers[0].PeerIP)
	assert.Equal(t, int64(64510), aristaPeers[0].RemoteASN)
	assert.Equal(t, "established", aristaPeers[0].State)
	assert.Equal(t, "vrf-2", aristaPeers[1].VRF)
	assert.Equal(t, "198.51.100.2", aristaPeers[1].PeerIP)
	assert.Equal(t, int64(64520), aristaPeers[1].RemoteASN)
	assert.Equal(t, "active", aristaPeers[1].State)

	// Juniper BGPv2 peers with identical remote IP across routing instances (0=default, 12=vrf-12)
	juniperDefault := ".0.1.4.192.0.2.1.1.4.198.51.100.9"
	juniperVRF12 := ".12.1.4.203.0.113.1.1.4.198.51.100.9"
	juniperPeers := parseVendorBGPv2PeersFromPDUs(
		vendorBGPJuniper,
		oidJuniperBGPM2State,
		oidJuniperBGPM2RemoteAs,
		"",
		"",
		oidJuniperBGPM2Uptime,
		[]gosnmp.SnmpPDU{
			{Name: oidJuniperBGPM2State + juniperDefault, Type: gosnmp.Integer, Value: 6},
			{Name: oidJuniperBGPM2State + juniperVRF12, Type: gosnmp.Integer, Value: 6},
		},
		[]gosnmp.SnmpPDU{
			{Name: oidJuniperBGPM2RemoteAs + juniperDefault, Type: gosnmp.Integer, Value: 64500},
			{Name: oidJuniperBGPM2RemoteAs + juniperVRF12, Type: gosnmp.Integer, Value: 64599},
		},
		nil,
		nil,
		nil,
	)
	require.Len(t, juniperPeers, 2)
	assert.Equal(t, "default", juniperPeers[0].VRF)
	assert.Equal(t, "192.0.2.1", juniperPeers[0].LocalIP)
	assert.Equal(t, "vrf-12", juniperPeers[1].VRF)
	assert.Equal(t, "203.0.113.1", juniperPeers[1].LocalIP)
	assert.Equal(t, int64(64599), juniperPeers[1].RemoteASN)
}

func TestParseOSPFCompositeIndexAndOSPFv3(t *testing.T) {
	ifNames := map[int32]string{
		512: "Ethernet512",
		10:  "Ethernet1/10",
		11:  "Ethernet1/11",
		12:  "Ethernet1/12",
	}
	// Area map is indexed by LOCAL interface IP (as produced by collectOSPFAreaMap), not remote neighbor IP.
	areaByKey := map[string]string{
		"ip:192.0.2.1":    "0.0.0.0",
		"ip:198.51.100.1": "0.0.0.1",
		"if:512":          "0.0.0.5",
	}
	_, net0, err := net.ParseCIDR("192.0.2.1/30")
	require.NoError(t, err)
	_, net1, err := net.ParseCIDR("198.51.100.1/30")
	require.NoError(t, err)
	localIfs := []ospfLocalInterface{
		{LocalIP: "192.0.2.1", Network: net0, IfIndex: 11, IfName: "Ethernet1/11", Area: "0.0.0.0"},
		{LocalIP: "198.51.100.1", Network: net1, IfIndex: 12, IfName: "Ethernet1/12", Area: "0.0.0.1"},
	}

	// Addressed neighbors on different RFC 5737 subnets (area 0 and area 1) plus addressless ifIndex > 255
	ospf := parseOSPFNeighborsWithContext(
		[]gosnmp.SnmpPDU{
			{Name: oidOSPFNbrIPAddr + ".192.0.2.2.0", Type: gosnmp.OctetString, Value: []byte("192.0.2.2")},
			{Name: oidOSPFNbrIPAddr + ".198.51.100.2.0", Type: gosnmp.OctetString, Value: []byte("198.51.100.2")},
			{Name: oidOSPFNbrIPAddr + ".203.0.113.5.512", Type: gosnmp.OctetString, Value: []byte("203.0.113.5")},
		},
		[]gosnmp.SnmpPDU{
			{Name: oidOSPFNbrRtrID + ".192.0.2.2.0", Type: gosnmp.OctetString, Value: []byte("192.0.2.2")},
			{Name: oidOSPFNbrRtrID + ".198.51.100.2.0", Type: gosnmp.OctetString, Value: []byte("198.51.100.2")},
			{Name: oidOSPFNbrRtrID + ".203.0.113.5.512", Type: gosnmp.OctetString, Value: []byte("203.0.113.5")},
		},
		[]gosnmp.SnmpPDU{
			{Name: oidOSPFNbrState + ".192.0.2.2.0", Type: gosnmp.Integer, Value: 8},
			{Name: oidOSPFNbrState + ".198.51.100.2.0", Type: gosnmp.Integer, Value: 4},
			{Name: oidOSPFNbrState + ".203.0.113.5.512", Type: gosnmp.Integer, Value: 8},
		},
		ifNames,
		areaByKey,
		localIfs,
	)

	require.Len(t, ospf, 3)
	assert.Equal(t, "192.0.2.2", ospf[0].NeighborIP)
	assert.Equal(t, "Ethernet1/11", ospf[0].InterfaceName)
	assert.Equal(t, "0.0.0.0", ospf[0].LevelOrArea)
	assert.Equal(t, "full", ospf[0].State)

	assert.Equal(t, "198.51.100.2", ospf[1].NeighborIP)
	assert.Equal(t, "Ethernet1/12", ospf[1].InterfaceName)
	assert.Equal(t, "0.0.0.1", ospf[1].LevelOrArea)
	assert.Equal(t, "twoWay", ospf[1].State)

	assert.Equal(t, "203.0.113.5", ospf[2].NeighborIP)
	assert.Equal(t, "Ethernet512", ospf[2].InterfaceName)
	assert.Equal(t, "0.0.0.5", ospf[2].LevelOrArea)
	assert.Equal(t, "full", ospf[2].State)

	// OSPFv3 neighbor: ifIndex=10, instId=0, rtrId=3221225986 (192.0.2.2)
	ospfv3 := parseOSPFv3NeighborsFromPDUs(
		[]gosnmp.SnmpPDU{{Name: oidOSPFv3NbrRtrID + ".10.0.3221225986", Type: gosnmp.Gauge32, Value: uint32(3221225986)}},
		[]gosnmp.SnmpPDU{{Name: oidOSPFv3NbrAddress + ".10.0.3221225986", Type: gosnmp.OctetString, Value: []byte{0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2}}},
		[]gosnmp.SnmpPDU{{Name: oidOSPFv3NbrState + ".10.0.3221225986", Type: gosnmp.Integer, Value: 8}},
		ifNames,
	)
	require.Len(t, ospfv3, 1)
	assert.Equal(t, "ospfv3", ospfv3[0].Protocol)
	assert.Equal(t, "Ethernet1/10", ospfv3[0].InterfaceName)
	assert.Equal(t, "192.0.2.2", ospfv3[0].NeighborID)
	assert.Equal(t, "2001:db8::2", ospfv3[0].NeighborIP)
	assert.Equal(t, "full", ospfv3[0].State)
}

func TestParseISISBFDAndL2VPNServices(t *testing.T) {
	isis := parseISISAdjacenciesFromPDUs(
		[]gosnmp.SnmpPDU{
			{Name: oidISISAdjState + ".1.1", Type: gosnmp.Integer, Value: 3},
			{Name: oidISISAdjState + ".1.2", Type: gosnmp.Integer, Value: 1},
		},
		[]gosnmp.SnmpPDU{
			{Name: oidISISAdjNeighSysID + ".1.1", Type: gosnmp.OctetString, Value: []byte{0x02, 0x00, 0x5e, 0x00, 0x00, 0x02}},
			{Name: oidISISAdjNeighSysID + ".1.2", Type: gosnmp.OctetString, Value: []byte{0x02, 0x00, 0x5e, 0x00, 0x00, 0x03}},
		},
		[]gosnmp.SnmpPDU{
			{Name: oidISISAdjUsage + ".1.1", Type: gosnmp.Integer, Value: 2},
			{Name: oidISISAdjUsage + ".1.2", Type: gosnmp.Integer, Value: 2},
		},
		[]gosnmp.SnmpPDU{
			{Name: oidISISAdjLastUpTime + ".1.1", Type: gosnmp.TimeTicks, Value: uint32(10000)},
			{Name: oidISISAdjLastUpTime + ".1.2", Type: gosnmp.TimeTicks, Value: uint32(10000)},
		},
		70000,
	)
	require.Len(t, isis, 2)
	assert.Equal(t, "isis", isis[0].Protocol)
	assert.Equal(t, "L2", isis[0].LevelOrArea)
	assert.Equal(t, "up", isis[0].State)
	require.NotNil(t, isis[0].UptimeSeconds)
	assert.Equal(t, int64(600), *isis[0].UptimeSeconds)

	assert.Equal(t, "down", isis[1].State)
	require.NotNil(t, isis[1].UptimeSeconds)
	assert.Equal(t, int64(0), *isis[1].UptimeSeconds)

	bfd := parseBFDSessionsFromPDUs(
		[]gosnmp.SnmpPDU{
			{Name: oidBFDSessState + ".42", Type: gosnmp.Integer, Value: 4},
			{Name: oidBFDSessState + ".43", Type: gosnmp.Integer, Value: 1},
			{Name: oidBFDSessState + ".44", Type: gosnmp.Integer, Value: 4},
		},
		[]gosnmp.SnmpPDU{{Name: oidBFDSessDiag + ".42", Type: gosnmp.Integer, Value: 0}},
		[]gosnmp.SnmpPDU{
			{Name: oidBFDSessAddr + ".42", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 2}},
			{Name: oidBFDSessAddr + ".43", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 3}},
		},
		[]gosnmp.SnmpPDU{
			{Name: oidBFDSessDiscriminator + ".42", Type: gosnmp.Gauge32, Value: uint32(1042)},
			{Name: oidBFDSessDiscriminator + ".44", Type: gosnmp.Gauge32, Value: uint32(1044)},
		},
		[]gosnmp.SnmpPDU{
			{Name: oidBFDSessRemoteDiscr + ".42", Type: gosnmp.Gauge32, Value: uint32(2042)},
		},
		[]gosnmp.SnmpPDU{
			{Name: oidBFDSessInterface + ".42", Type: gosnmp.Integer, Value: 10},
		},
		map[int32]string{10: "Ethernet1/10"},
	)
	require.Len(t, bfd, 2)
	assert.Equal(t, "192.0.2.2", bfd[0].RemoteIP)
	assert.Equal(t, "Ethernet1/10", bfd[0].InterfaceName)
	require.NotNil(t, bfd[0].LocalDisc)
	assert.Equal(t, int64(1042), *bfd[0].LocalDisc)
	require.NotNil(t, bfd[0].RemoteDisc)
	assert.Equal(t, int64(2042), *bfd[0].RemoteDisc)
	assert.Equal(t, "up", bfd[0].State)
	assert.Equal(t, "192.0.2.3", bfd[1].RemoteIP)
	assert.Equal(t, "admindown", bfd[1].State)

	services := parseL2VPNServicesFromPDUs(
		map[int32]string{10: "Ethernet1/10"},
		[]gosnmp.SnmpPDU{{Name: oidMPLSL3VPNVrfRD + ".4.99.111.114.112", Type: gosnmp.OctetString, Value: []byte("64500:100")}},
		[]gosnmp.SnmpPDU{{Name: oidMPLSL3VPNVrfOperState + ".4.99.111.114.112", Type: gosnmp.Integer, Value: 1}},
		[]gosnmp.SnmpPDU{{Name: oidMPLSL3VPNVrfActiveIfs + ".4.99.111.114.112", Type: gosnmp.Gauge32, Value: uint32(2)}},
		[]gosnmp.SnmpPDU{{Name: oidMPLSL3VPNIfConfRowStatus + ".4.99.111.114.112.10", Type: gosnmp.Integer, Value: 1}},
		[]gosnmp.SnmpPDU{{Name: oidPWName + ".7", Type: gosnmp.OctetString, Value: []byte("VPWS-7")}},
		[]gosnmp.SnmpPDU{{Name: oidPWOperStatus + ".7", Type: gosnmp.Integer, Value: 1}},
		[]gosnmp.SnmpPDU{{Name: oidPWAdminStatus + ".7", Type: gosnmp.Integer, Value: 1}},
		[]gosnmp.SnmpPDU{{Name: oidPWPeerAddr + ".7", Type: gosnmp.OctetString, Value: []byte{198, 51, 100, 9}}},
		[]gosnmp.SnmpPDU{{Name: oidVPLSConfigName + ".1001", Type: gosnmp.OctetString, Value: []byte("VPLS-1001")}},
		[]gosnmp.SnmpPDU{{Name: oidVPLSConfigAdminStatus + ".1001", Type: gosnmp.Integer, Value: 1}},
		[]gosnmp.SnmpPDU{{Name: oidVPLSStatusOperStatus + ".1001", Type: gosnmp.Integer, Value: 1}},
		[]gosnmp.SnmpPDU{{Name: oidVPLSStatusPeerCount + ".1001", Type: gosnmp.Gauge32, Value: uint32(4)}},
		[]gosnmp.SnmpPDU{{Name: oidVPLSStatusMacCount + ".1001", Type: gosnmp.Gauge32, Value: uint32(950)}},
		[]gosnmp.SnmpPDU{{Name: oidVPLSConfigMacLimit + ".1001", Type: gosnmp.Gauge32, Value: uint32(1000)}},
		[]gosnmp.SnmpPDU{{Name: oidVPLSPwBindRowStatus + ".1001.7", Type: gosnmp.Integer, Value: 1}},
		[]gosnmp.SnmpPDU{{Name: oidSPBMTopSrvIsid + ".1.100", Type: gosnmp.Gauge32, Value: uint32(100)}},
	)

	require.Len(t, services, 4)
	byType := map[string]L2VPNServiceSnapshot{}
	for _, s := range services {
		byType[s.ServiceType] = s
	}

	vpls := byType["vpls"]
	assert.Equal(t, "VPLS-1001", vpls.ServiceName)
	assert.Equal(t, 4, vpls.PECount)
	assert.Equal(t, int64(950), vpls.MACFDBCount)
	require.NotNil(t, vpls.MACFDBLimit)
	assert.Equal(t, int64(1000), *vpls.MACFDBLimit)
	require.Len(t, vpls.AttachmentCircuits, 1)
	assert.Equal(t, "198.51.100.9", vpls.AttachmentCircuits[0].PeerIP)

	spbm := byType["spbm"]
	assert.Equal(t, "SPBM-ISID-100", spbm.ServiceName)
	assert.Equal(t, 1, spbm.PECount)

	vrf := byType["vrf"]
	assert.Equal(t, "corp", vrf.ServiceName)
	assert.Equal(t, "64500:100", vrf.VrfRD)
	assert.Equal(t, 2, vrf.PECount)
	require.Len(t, vrf.AttachmentCircuits, 1)
	assert.Equal(t, "Ethernet1/10", vrf.AttachmentCircuits[0].InterfaceName)

	vpws := byType["vpws"]
	assert.Equal(t, "VPWS-7", vpws.ServiceName)
	assert.Equal(t, 1, vpws.PECount)
}
