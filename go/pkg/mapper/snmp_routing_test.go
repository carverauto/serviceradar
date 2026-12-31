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

func TestParseISISOSPFAndBFDSnapshots(t *testing.T) {
	isis := parseISISAdjacenciesFromPDUs(
		[]gosnmp.SnmpPDU{{Name: oidISISAdjState + ".1.1", Type: gosnmp.Integer, Value: 3}},
		[]gosnmp.SnmpPDU{{Name: oidISISAdjNeighSysID + ".1.1", Type: gosnmp.OctetString, Value: []byte{0x02, 0x00, 0x5e, 0x00, 0x00, 0x02}}},
		[]gosnmp.SnmpPDU{{Name: oidISISAdjUsage + ".1.1", Type: gosnmp.Integer, Value: 2}},
	)
	require.Len(t, isis, 1)
	assert.Equal(t, "isis", isis[0].Protocol)
	assert.Equal(t, "L2", isis[0].LevelOrArea)
	assert.Equal(t, "up", isis[0].State)

	ospf := parseOSPFNeighborsFromPDUs(
		[]gosnmp.SnmpPDU{{Name: oidOSPFNbrIPAddr + ".192.0.2.2.0", Type: gosnmp.OctetString, Value: []byte("192.0.2.2")}},
		[]gosnmp.SnmpPDU{{Name: oidOSPFNbrRtrID + ".192.0.2.2.0", Type: gosnmp.OctetString, Value: []byte("192.0.2.2")}},
		[]gosnmp.SnmpPDU{{Name: oidOSPFNbrState + ".192.0.2.2.0", Type: gosnmp.Integer, Value: 8}},
	)
	require.Len(t, ospf, 1)
	assert.Equal(t, "ospf", ospf[0].Protocol)
	assert.Equal(t, "full", ospf[0].State)

	bfd := parseBFDSessionsFromPDUs(
		[]gosnmp.SnmpPDU{{Name: oidBFDSessState + ".42", Type: gosnmp.Integer, Value: 4}},
		[]gosnmp.SnmpPDU{{Name: oidBFDSessDiag + ".42", Type: gosnmp.Integer, Value: 0}},
		[]gosnmp.SnmpPDU{{Name: oidBFDSessAddr + ".42", Type: gosnmp.OctetString, Value: []byte{192, 0, 2, 2}}},
	)
	require.Len(t, bfd, 1)
	assert.Equal(t, "192.0.2.2", bfd[0].RemoteIP)
	assert.Equal(t, "up", bfd[0].State)
}
