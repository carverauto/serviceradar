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
	"encoding/binary"
	"fmt"
	"net"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/gosnmp/gosnmp"
)

const (
	// RFC 4273 BGP4-MIB peer table columns.
	oidBGPPeerState            = ".1.3.6.1.2.1.15.3.1.2"
	oidBGPPeerAdminStatus      = ".1.3.6.1.2.1.15.3.1.3"
	oidBGPPeerLocalAddr        = ".1.3.6.1.2.1.15.3.1.5"
	oidBGPPeerRemoteAs         = ".1.3.6.1.2.1.15.3.1.9"
	oidBGPPeerInUpdates        = ".1.3.6.1.2.1.15.3.1.10"
	oidBGPPeerOutUpdates       = ".1.3.6.1.2.1.15.3.1.11"
	oidBGPPeerFsmEstablishedTm = ".1.3.6.1.2.1.15.3.1.16"

	// Vendor BGP v2 MIB columns (Cisco, Juniper, Arista) for IPv6 / VRF extensions.
	oidCiscoBGPPeer2State      = ".1.3.6.1.4.1.9.9.187.1.2.5.1.3"
	oidCiscoBGPPeer2AdminStat  = ".1.3.6.1.4.1.9.9.187.1.2.5.1.4"
	oidCiscoBGPPeer2RemoteAs   = ".1.3.6.1.4.1.9.9.187.1.2.5.1.11"
	oidCiscoBGPPeer2InUpdates  = ".1.3.6.1.4.1.9.9.187.1.2.5.1.12"
	oidCiscoBGPPeer2OutUpdates = ".1.3.6.1.4.1.9.9.187.1.2.5.1.13"
	oidCiscoBGPPeer2Uptime     = ".1.3.6.1.4.1.9.9.187.1.2.5.1.19"

	oidJuniperBGPM2State    = ".1.3.6.1.4.1.2636.5.1.1.2.1.1.1.2"
	oidJuniperBGPM2RemoteAs = ".1.3.6.1.4.1.2636.5.1.1.2.1.1.1.13"
	oidJuniperBGPM2Uptime   = ".1.3.6.1.4.1.2636.5.1.1.2.4.1.1.1"

	oidAristaBGP4V2State      = ".1.3.6.1.4.1.30065.3.21.1.2.1.1.11"
	oidAristaBGP4V2RemoteAs   = ".1.3.6.1.4.1.30065.3.21.1.2.1.1.10"
	oidAristaBGP4V2InUpdates  = ".1.3.6.1.4.1.30065.3.21.1.3.1.1.1"
	oidAristaBGP4V2OutUpdates = ".1.3.6.1.4.1.30065.3.21.1.3.1.1.2"

	// RFC 4444 ISIS-MIB adjacency table columns.
	oidISISAdjState      = ".1.3.6.1.2.1.138.1.6.1.1.2"
	oidISISAdjNeighSysID = ".1.3.6.1.2.1.138.1.6.1.1.6"
	oidISISAdjUsage      = ".1.3.6.1.2.1.138.1.6.1.1.7"
	oidISISAdjLastUpTime = ".1.3.6.1.2.1.138.1.6.1.1.13"

	// RFC 4750 OSPF-MIB interface and neighbor table columns.
	oidOSPFIfAreaID  = ".1.3.6.1.2.1.14.7.1.3"
	oidOSPFNbrIPAddr = ".1.3.6.1.2.1.14.10.1.1"
	oidOSPFNbrRtrID  = ".1.3.6.1.2.1.14.10.1.3"
	oidOSPFNbrState  = ".1.3.6.1.2.1.14.10.1.6"

	// RFC 5643 OSPFV3-MIB neighbor table columns.
	oidOSPFv3NbrRtrID   = ".1.3.6.1.2.1.191.1.9.1.4"
	oidOSPFv3NbrAddress = ".1.3.6.1.2.1.191.1.9.1.5"
	oidOSPFv3NbrState   = ".1.3.6.1.2.1.191.1.9.1.7"

	// RFC 7331 BFD-STD-MIB session table columns.
	oidBFDSessDiscriminator = ".1.3.6.1.2.1.222.1.2.1.1.3"
	oidBFDSessRemoteDiscr   = ".1.3.6.1.2.1.222.1.2.1.1.4"
	oidBFDSessState         = ".1.3.6.1.2.1.222.1.2.1.1.7"
	oidBFDSessDiag          = ".1.3.6.1.2.1.222.1.2.1.1.10"
	oidBFDSessInterface     = ".1.3.6.1.2.1.222.1.2.1.1.16"
	oidBFDSessAddr          = ".1.3.6.1.2.1.222.1.2.1.1.18"

	// RFC 4382 MPLS-L3VPN-STD-MIB VRF table columns.
	oidMPLSL3VPNIfConfRowStatus = ".1.3.6.1.2.1.10.166.11.1.2.1.1.5"
	oidMPLSL3VPNVrfRD           = ".1.3.6.1.2.1.10.166.11.1.2.2.1.4"
	oidMPLSL3VPNVrfOperState    = ".1.3.6.1.2.1.10.166.11.1.2.2.1.6"
	oidMPLSL3VPNVrfActiveIfs    = ".1.3.6.1.2.1.10.166.11.1.2.2.1.7"

	// RFC 5601 PW-STD-MIB VPWS pseudowire table columns.
	oidPWPeerAddr    = ".1.3.6.1.2.1.10.246.1.2.1.1.10"
	oidPWAdminStatus = ".1.3.6.1.2.1.10.246.1.2.1.1.37"
	oidPWOperStatus  = ".1.3.6.1.2.1.10.246.1.2.1.1.38"
	oidPWName        = ".1.3.6.1.2.1.10.246.1.2.1.1.45"

	// RFC 7257 VPLS-GENERIC-MIB service table columns.
	oidVPLSConfigName        = ".1.3.6.1.2.1.10.274.1.2.1.2"
	oidVPLSConfigAdminStatus = ".1.3.6.1.2.1.10.274.1.2.1.4"
	oidVPLSConfigMacLimit    = ".1.3.6.1.2.1.10.274.1.2.1.8"
	oidVPLSStatusOperStatus  = ".1.3.6.1.2.1.10.274.1.3.1.1"
	oidVPLSStatusPeerCount   = ".1.3.6.1.2.1.10.274.1.3.1.2"
	oidVPLSStatusMacCount    = ".1.3.6.1.2.1.10.274.1.3.1.4"
	oidVPLSPwBindRowStatus   = ".1.3.6.1.2.1.10.274.1.4.1.3"

	// IEEE8021-SPB-MIB SPBM topology service table.
	oidSPBMTopSrvIsid = ".1.3.111.2.802.1.1.23.1.5.1.1.3"
)

// BGPPeerSnapshot represents one BGP peer observed via SNMP.
type BGPPeerSnapshot struct {
	VRF           string `json:"vrf"`
	PeerIP        string `json:"peer_ip"`
	LocalIP       string `json:"local_ip,omitempty"`
	RemoteASN     int64  `json:"remote_asn,omitempty"`
	State         string `json:"state"`
	AdminStatus   string `json:"admin_status"`
	UpdatesIn     int64  `json:"updates_in"`
	UpdatesOut    int64  `json:"updates_out"`
	UptimeSeconds int64  `json:"uptime_seconds"`
	Source        string `json:"source"`
}

// IGPAdjacencySnapshot represents one IS-IS, OSPF, or OSPFv3 adjacency.
type IGPAdjacencySnapshot struct {
	Protocol      string `json:"protocol"`
	LevelOrArea   string `json:"level_or_area"`
	InterfaceName string `json:"interface_name"`
	NeighborID    string `json:"neighbor_id"`
	NeighborIP    string `json:"neighbor_ip,omitempty"`
	State         string `json:"state"`
	UptimeSeconds *int64 `json:"uptime_seconds,omitempty"`
	Source        string `json:"source"`
}

// BFDSessionSnapshot represents one BFD session row from BFD-STD-MIB.
type BFDSessionSnapshot struct {
	VRF           string `json:"vrf"`
	RemoteIP      string `json:"remote_ip"`
	InterfaceName string `json:"interface_name,omitempty"`
	LocalDisc     *int64 `json:"local_disc,omitempty"`
	RemoteDisc    *int64 `json:"remote_disc,omitempty"`
	State         string `json:"state"`
	Diagnostic    string `json:"diagnostic,omitempty"`
	Source        string `json:"source"`
}

// AttachmentCircuitSnapshot represents one attachment circuit / PE endpoint bound to an L2VPN/VRF.
type AttachmentCircuitSnapshot struct {
	InterfaceName string `json:"interface_name,omitempty"`
	PeerIP        string `json:"peer_ip,omitempty"`
	Status        string `json:"status,omitempty"`
}

// L2VPNServiceSnapshot represents a VRF/VPLS/VPWS/SPBM transport service row.
type L2VPNServiceSnapshot struct {
	ServiceType        string                      `json:"service_type"`
	ServiceName        string                      `json:"service_name"`
	ServiceID          string                      `json:"service_id,omitempty"`
	VrfRD              string                      `json:"vrf_rd,omitempty"`
	OperState          string                      `json:"oper_state"`
	AdminState         string                      `json:"admin_state"`
	PECount            int                         `json:"pe_count"`
	AttachmentCircuits []AttachmentCircuitSnapshot `json:"attachment_circuits"`
	MACFDBCount        int64                       `json:"mac_fdb_count"`
	MACFDBLimit        *int64                      `json:"mac_fdb_limit,omitempty"`
	Source             string                      `json:"source"`
}

// RoutingSnapshot aggregates control-plane SNMP tables for one device.
type RoutingSnapshot struct {
	DeviceUID      string                 `json:"device_uid"`
	TargetIP       string                 `json:"target_ip"`
	ObservedAt     time.Time              `json:"observed_at"`
	BGPPeers       []BGPPeerSnapshot      `json:"bgp_peers"`
	IGPAdjacencies []IGPAdjacencySnapshot `json:"igp_adjacencies"`
	BFDSessions    []BFDSessionSnapshot   `json:"bfd_sessions"`
	L2VPNServices  []L2VPNServiceSnapshot `json:"l2vpn_services"`
}

// RoutingSnapshotPublisher is an optional Publisher extension for routing
// control-plane SNMP observations.
type RoutingSnapshotPublisher interface {
	PublishRoutingSnapshot(ctx context.Context, snapshot *RoutingSnapshot) error
}

// bgpStateName maps RFC 4273 bgpPeerState integers.
func bgpStateName(state int32) string {
	switch state {
	case 1:
		return "idle"
	case 2:
		return "connect"
	case 3:
		return snmpStateActive
	case 4:
		return "opensent"
	case 5:
		return "openconfirm"
	case 6:
		return "established"
	default:
		return snmpStateUnknown
	}
}

// isisAdjStateName maps RFC 4444 isisISAdjState integers.
func isisAdjStateName(state int32) string {
	switch state {
	case 1:
		return snmpStateDown
	case 2:
		return "initializing"
	case 3:
		return "up"
	case 4:
		return "failed"
	default:
		return snmpStateUnknown
	}
}

// ospfNbrStateName maps RFC 4750 ospfNbrState integers.
func ospfNbrStateName(state int32) string {
	switch state {
	case 1:
		return snmpStateDown
	case 2:
		return "attempt"
	case 3:
		return "init"
	case 4:
		return "twoWay"
	case 5:
		return "exchangeStart"
	case 6:
		return "exchange"
	case 7:
		return "loading"
	case 8:
		return "full"
	default:
		return snmpStateUnknown
	}
}

// bfdSessStateName maps RFC 7331 bfdSessState integers.
func bfdSessStateName(state int32) string {
	switch state {
	case 1:
		return "admindown"
	case 2:
		return snmpStateDown
	case 3:
		return "init"
	case 4:
		return "up"
	case 5:
		return "failing"
	default:
		return snmpStateUnknown
	}
}

func trailingIPv4FromOID(oid, base string) (string, bool) {
	baseParts := strings.Split(strings.TrimPrefix(base, "."), ".")
	parts := strings.Split(strings.TrimPrefix(oid, "."), ".")
	if len(parts) < len(baseParts)+4 {
		return "", false
	}
	octets := parts[len(parts)-4:]
	for _, o := range octets {
		n, err := strconv.Atoi(o)
		if err != nil || n < 0 || n > 255 {
			return "", false
		}
	}
	return strings.Join(octets, "."), true
}

// decodeInetAddressSuffixWithPrefix parses an InetAddressType + InetAddress OID
// suffix at the end of `parts`, returning any leading index components alongside
// the decoded IP address.
func decodeInetAddressSuffixWithPrefix(parts []string) ([]string, string, bool) {
	if len(parts) < 5 {
		return nil, "", false
	}
	// Try IPv6 with length prefix (1 + 1 + 16 = 18) or direct (1 + 16 = 17)
	if len(parts) >= 18 {
		t, err1 := strconv.Atoi(parts[len(parts)-18])
		l, err2 := strconv.Atoi(parts[len(parts)-17])
		if err1 == nil && err2 == nil && t == 2 && l == 16 {
			if ip, ok := octetsToIP(parts[len(parts)-16:]); ok {
				return parts[:len(parts)-18], ip, true
			}
		}
	}
	if len(parts) >= 17 {
		t, err1 := strconv.Atoi(parts[len(parts)-17])
		if err1 == nil && t == 2 {
			if ip, ok := octetsToIP(parts[len(parts)-16:]); ok {
				return parts[:len(parts)-17], ip, true
			}
		}
	}
	// Try IPv4 with length prefix (1 + 1 + 4 = 6) or direct (1 + 4 = 5)
	if len(parts) >= 6 {
		t, err1 := strconv.Atoi(parts[len(parts)-6])
		l, err2 := strconv.Atoi(parts[len(parts)-5])
		if err1 == nil && err2 == nil && t == 1 && l == 4 {
			if ip, ok := octetsToIP(parts[len(parts)-4:]); ok {
				return parts[:len(parts)-6], ip, true
			}
		}
	}
	if len(parts) >= 5 {
		t, err1 := strconv.Atoi(parts[len(parts)-5])
		if err1 == nil && t == 1 {
			if ip, ok := octetsToIP(parts[len(parts)-4:]); ok {
				return parts[:len(parts)-5], ip, true
			}
		}
	}
	return nil, "", false
}

type vendorBGPFlavor int

const (
	vendorBGPCisco vendorBGPFlavor = iota
	vendorBGPJuniper
	vendorBGPArista
)

func decodeVendorBGPPeerIndex(flavor vendorBGPFlavor, oid, base string) (string, string, string, bool) {
	parts, ok := oidSuffixParts(oid, base)
	if !ok {
		return "", "", "", false
	}
	prefix, peerIP, ok := decodeInetAddressSuffixWithPrefix(parts)
	if !ok {
		return "", "", "", false
	}

	vrf := "default"
	localIP := ""

	switch flavor {
	case vendorBGPJuniper:
		if len(prefix) > 0 && prefix[0] != "" && prefix[0] != "0" {
			vrf = "vrf-" + prefix[0]
		}
		if len(prefix) > 1 {
			if _, decodedLocal, okLocal := decodeInetAddressSuffixWithPrefix(prefix[1:]); okLocal {
				localIP = decodedLocal
			}
		}
	case vendorBGPArista:
		if len(prefix) > 0 && prefix[0] != "" && prefix[0] != "0" && prefix[0] != "1" {
			vrf = "vrf-" + prefix[0]
		}
	case vendorBGPCisco:
		if len(prefix) > 0 && !(len(prefix) == 1 && prefix[0] == "0") {
			vrf = "vrf-" + strings.Join(prefix, ".")
		}
	}

	return vrf, localIP, peerIP, true
}

func octetsToIP(octets []string) (string, bool) {
	if len(octets) != 4 && len(octets) != 16 {
		return "", false
	}
	buf := make([]byte, len(octets))
	for i, o := range octets {
		v, err := strconv.Atoi(o)
		if err != nil || v < 0 || v > 255 {
			return "", false
		}
		buf[i] = byte(v)
	}
	return net.IP(buf).String(), true
}

func oidSuffixParts(oid, base string) ([]string, bool) {
	trimmedOID := strings.TrimPrefix(oid, ".")
	trimmedBase := strings.TrimPrefix(base, ".")
	if !strings.HasPrefix(trimmedOID, trimmedBase+".") {
		return nil, false
	}
	rest := strings.TrimPrefix(trimmedOID, trimmedBase+".")
	if rest == "" {
		return nil, false
	}
	return strings.Split(rest, "."), true
}

// parseOSPFNbrCompositeIndex decodes RFC 4750 ospfNbrEntry index
// `<ospfNbrIpAddr:4 octets>.<ospfNbrAddressLessIndex:uint32>`.
func parseOSPFNbrCompositeIndex(oid, base string) (string, int32, bool) {
	parts, ok := oidSuffixParts(oid, base)
	if !ok || len(parts) != 5 {
		return "", 0, false
	}
	ip, ok := octetsToIP(parts[0:4])
	if !ok {
		return "", 0, false
	}
	addrLessIdx, err := strconv.ParseInt(parts[4], 10, 32)
	if err != nil || addrLessIdx < 0 {
		return "", 0, false
	}
	return ip, int32(addrLessIdx), true
}

// parseOSPFv3NbrCompositeIndex decodes RFC 5643 ospfv3NbrEntry index
// `<ospfv3NbrIfIndex>.<ospfv3NbrIfInstId>.<ospfv3NbrRtrId>`.
func parseOSPFv3NbrCompositeIndex(oid, base string) (int32, int32, string, bool) {
	parts, ok := oidSuffixParts(oid, base)
	if !ok || len(parts) < 3 {
		return 0, 0, "", false
	}
	ifIdx, err1 := strconv.ParseInt(parts[0], 10, 32)
	instID, err2 := strconv.ParseInt(parts[1], 10, 32)
	if err1 != nil || err2 != nil || ifIdx <= 0 || instID < 0 {
		return 0, 0, "", false
	}
	var rtrID string
	switch len(parts) - 2 {
	case 1:
		v, err := strconv.ParseUint(parts[2], 10, 32)
		if err != nil {
			return 0, 0, "", false
		}
		buf := make([]byte, 4)
		binary.BigEndian.PutUint32(buf, uint32(v))
		rtrID = net.IP(buf).String()
	case 4:
		ip, ok := octetsToIP(parts[2:6])
		if !ok {
			return 0, 0, "", false
		}
		rtrID = ip
	default:
		return 0, 0, "", false
	}
	return int32(ifIdx), int32(instID), rtrID, true
}

func pduToInt64(pdu gosnmp.SnmpPDU) (int64, bool) {
	switch v := pdu.Value.(type) {
	case int:
		return int64(v), true
	case int32:
		return int64(v), true
	case int64:
		return v, true
	case uint:
		return int64(v), true
	case uint32:
		return int64(v), true
	case uint64:
		return int64(v), true
	default:
		return 0, false
	}
}

func pduToIPString(pdu gosnmp.SnmpPDU) (string, bool) {
	if raw, ok := pdu.Value.([]byte); ok {
		if len(raw) == 4 || len(raw) == 16 {
			return net.IP(raw).String(), true
		}
		s := strings.TrimSpace(string(raw))
		if net.ParseIP(s) != nil {
			return s, true
		}
	}
	if s, ok := snmpStringValue(pdu); ok {
		s = strings.TrimSpace(s)
		if s != "" {
			return s, true
		}
	}
	return "", false
}

// parseBGPPeersFromPDUs converts BGP4-MIB table PDUs into normalized peer snapshots.
func parseBGPPeersFromPDUs(
	statePDUs, adminPDUs, localAddrPDUs, remoteASPDUs, inUpdPDUs, outUpdPDUs, uptimePDUs []gosnmp.SnmpPDU,
) []BGPPeerSnapshot {
	peers := make(map[string]*BGPPeerSnapshot)
	ensure := func(ip string) *BGPPeerSnapshot {
		p, ok := peers[ip]
		if !ok {
			p = &BGPPeerSnapshot{
				VRF:         "default",
				PeerIP:      ip,
				State:       snmpStateUnknown,
				AdminStatus: "enabled",
				Source:      "snmp",
			}
			peers[ip] = p
		}
		return p
	}

	for _, pdu := range statePDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidBGPPeerState); ok {
			if st, ok := pduToInt32(pdu); ok {
				ensure(ip).State = bgpStateName(st)
			}
		}
	}
	for _, pdu := range adminPDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidBGPPeerAdminStatus); ok {
			if st, ok := pduToInt32(pdu); ok {
				if st == 1 {
					ensure(ip).AdminStatus = snmpStateDisabled
				} else {
					ensure(ip).AdminStatus = "enabled"
				}
			}
		}
	}
	for _, pdu := range localAddrPDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidBGPPeerLocalAddr); ok {
			if val, ok := pduToIPString(pdu); ok {
				ensure(ip).LocalIP = val
			}
		}
	}
	for _, pdu := range remoteASPDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidBGPPeerRemoteAs); ok {
			if asn, ok := pduToInt64(pdu); ok {
				ensure(ip).RemoteASN = asn
			}
		}
	}
	for _, pdu := range inUpdPDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidBGPPeerInUpdates); ok {
			if c, ok := pduToInt64(pdu); ok {
				ensure(ip).UpdatesIn = c
			}
		}
	}
	for _, pdu := range outUpdPDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidBGPPeerOutUpdates); ok {
			if c, ok := pduToInt64(pdu); ok {
				ensure(ip).UpdatesOut = c
			}
		}
	}
	for _, pdu := range uptimePDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidBGPPeerFsmEstablishedTm); ok {
			if up, ok := pduToInt64(pdu); ok {
				ensure(ip).UptimeSeconds = up
			}
		}
	}

	out := make([]BGPPeerSnapshot, 0, len(peers))
	for _, p := range peers {
		out = append(out, *p)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].PeerIP < out[j].PeerIP })
	return out
}

// parseVendorBGPv2PeersFromPDUs decodes Cisco, Juniper, or Arista BGP v2 MIB
// peer PDUs (supporting IPv4, IPv6, and per-instance VRFs) using the given base OIDs.
func parseVendorBGPv2PeersFromPDUs(
	flavor vendorBGPFlavor,
	stateBase, remoteASBase, inUpdBase, outUpdBase, uptimeBase string,
	statePDUs, remoteASPDUs, inUpdPDUs, outUpdPDUs, uptimePDUs []gosnmp.SnmpPDU,
) []BGPPeerSnapshot {
	peers := make(map[string]*BGPPeerSnapshot)
	ensure := func(vrf, localIP, ip string) *BGPPeerSnapshot {
		key := vrf + "|" + ip
		p, ok := peers[key]
		if !ok {
			p = &BGPPeerSnapshot{
				VRF:         vrf,
				PeerIP:      ip,
				LocalIP:     localIP,
				State:       snmpStateUnknown,
				AdminStatus: "enabled",
				Source:      "snmp",
			}
			peers[key] = p
		} else if p.LocalIP == "" && localIP != "" {
			p.LocalIP = localIP
		}
		return p
	}

	for _, pdu := range statePDUs {
		if vrf, localIP, ip, ok := decodeVendorBGPPeerIndex(flavor, pdu.Name, stateBase); ok {
			if st, ok := pduToInt32(pdu); ok {
				ensure(vrf, localIP, ip).State = bgpStateName(st)
			}
		}
	}
	for _, pdu := range remoteASPDUs {
		if vrf, localIP, ip, ok := decodeVendorBGPPeerIndex(flavor, pdu.Name, remoteASBase); ok {
			if asn, ok := pduToInt64(pdu); ok {
				ensure(vrf, localIP, ip).RemoteASN = asn
			}
		}
	}
	for _, pdu := range inUpdPDUs {
		if vrf, localIP, ip, ok := decodeVendorBGPPeerIndex(flavor, pdu.Name, inUpdBase); ok {
			if c, ok := pduToInt64(pdu); ok {
				ensure(vrf, localIP, ip).UpdatesIn = c
			}
		}
	}
	for _, pdu := range outUpdPDUs {
		if vrf, localIP, ip, ok := decodeVendorBGPPeerIndex(flavor, pdu.Name, outUpdBase); ok {
			if c, ok := pduToInt64(pdu); ok {
				ensure(vrf, localIP, ip).UpdatesOut = c
			}
		}
	}
	for _, pdu := range uptimePDUs {
		if vrf, localIP, ip, ok := decodeVendorBGPPeerIndex(flavor, pdu.Name, uptimeBase); ok {
			if up, ok := pduToInt64(pdu); ok {
				ensure(vrf, localIP, ip).UptimeSeconds = up
			}
		}
	}

	out := make([]BGPPeerSnapshot, 0, len(peers))
	for _, p := range peers {
		out = append(out, *p)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].VRF != out[j].VRF {
			return out[i].VRF < out[j].VRF
		}
		return out[i].PeerIP < out[j].PeerIP
	})
	return out
}

func mergeBGPPeerSnapshots(sets ...[]BGPPeerSnapshot) []BGPPeerSnapshot {
	byKey := make(map[string]BGPPeerSnapshot)
	for _, list := range sets {
		for _, peer := range list {
			key := peer.VRF + "|" + peer.PeerIP
			existing, ok := byKey[key]
			if !ok {
				byKey[key] = peer
				continue
			}
			if existing.State == snmpStateUnknown && peer.State != snmpStateUnknown {
				existing.State = peer.State
			}
			if existing.RemoteASN == 0 && peer.RemoteASN != 0 {
				existing.RemoteASN = peer.RemoteASN
			}
			if existing.LocalIP == "" && peer.LocalIP != "" {
				existing.LocalIP = peer.LocalIP
			}
			if existing.UpdatesIn == 0 && peer.UpdatesIn > 0 {
				existing.UpdatesIn = peer.UpdatesIn
			}
			if existing.UpdatesOut == 0 && peer.UpdatesOut > 0 {
				existing.UpdatesOut = peer.UpdatesOut
			}
			if existing.UptimeSeconds == 0 && peer.UptimeSeconds > 0 {
				existing.UptimeSeconds = peer.UptimeSeconds
			}
			byKey[key] = existing
		}
	}
	out := make([]BGPPeerSnapshot, 0, len(byKey))
	for _, p := range byKey {
		out = append(out, p)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].VRF != out[j].VRF {
			return out[i].VRF < out[j].VRF
		}
		return out[i].PeerIP < out[j].PeerIP
	})
	return out
}

// parseISISAdjacenciesFromPDUs converts ISIS-MIB PDUs into normalized adjacency snapshots.
func parseISISAdjacenciesFromPDUs(
	statePDUs, sysIDPDUs, usagePDUs, lastUpTimePDUs []gosnmp.SnmpPDU,
	sysUpTimeTicks int64,
) []IGPAdjacencySnapshot {
	suffix := func(oid, base string) string {
		if strings.HasPrefix(oid, base+".") {
			return strings.TrimPrefix(oid, base+".")
		}
		return ""
	}
	adjs := make(map[string]*IGPAdjacencySnapshot)
	ensure := func(idx string) *IGPAdjacencySnapshot {
		a, ok := adjs[idx]
		if !ok {
			a = &IGPAdjacencySnapshot{
				Protocol:      "isis",
				LevelOrArea:   "L1/L2",
				InterfaceName: "idx-" + idx,
				NeighborID:    idx,
				State:         snmpStateUnknown,
				Source:        "snmp",
			}
			adjs[idx] = a
		}
		return a
	}

	for _, pdu := range statePDUs {
		if idx := suffix(pdu.Name, oidISISAdjState); idx != "" {
			if st, ok := pduToInt32(pdu); ok {
				ensure(idx).State = isisAdjStateName(st)
			}
		}
	}
	for _, pdu := range sysIDPDUs {
		if idx := suffix(pdu.Name, oidISISAdjNeighSysID); idx != "" {
			if raw, ok := pdu.Value.([]byte); ok && len(raw) > 0 {
				ensure(idx).NeighborID = formatMACAddress(raw)
			}
		}
	}
	for _, pdu := range usagePDUs {
		if idx := suffix(pdu.Name, oidISISAdjUsage); idx != "" {
			if u, ok := pduToInt32(pdu); ok {
				switch u {
				case 1:
					ensure(idx).LevelOrArea = "L1"
				case 2:
					ensure(idx).LevelOrArea = "L2"
				case 3:
					ensure(idx).LevelOrArea = "L1/L2"
				}
			}
		}
	}
	if sysUpTimeTicks > 0 {
		for _, pdu := range lastUpTimePDUs {
			if idx := suffix(pdu.Name, oidISISAdjLastUpTime); idx != "" {
				if lastUp, ok := pduToInt64(pdu); ok && lastUp > 0 && sysUpTimeTicks >= lastUp {
					a := ensure(idx)
					if a.State == "up" {
						secs := (sysUpTimeTicks - lastUp) / 100
						a.UptimeSeconds = &secs
					}
				}
			}
		}
	}

	out := make([]IGPAdjacencySnapshot, 0, len(adjs))
	for _, a := range adjs {
		if a.State != "up" {
			zero := int64(0)
			a.UptimeSeconds = &zero
		}
		out = append(out, *a)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].NeighborID < out[j].NeighborID })
	return out
}

type ospfLocalInterface struct {
	LocalIP string
	Network *net.IPNet
	IfIndex int32
	IfName  string
	Area    string
}

func resolveOSPFAddressedLocalInterface(
	nbrIP string, localIfs []ospfLocalInterface, areaByKey map[string]string,
) (string, string) {
	parsed := net.ParseIP(nbrIP)
	if parsed == nil || parsed.To4() == nil {
		return "", ""
	}
	nbr4 := parsed.To4()

	var best *ospfLocalInterface
	bestOnes := -1
	for i := range localIfs {
		cand := &localIfs[i]
		if cand.Network == nil || !cand.Network.Contains(nbr4) {
			continue
		}
		ones, _ := cand.Network.Mask.Size()
		if best == nil ||
			ones > bestOnes ||
			(ones == bestOnes && cand.Area != "" && best.Area == "") ||
			(ones == bestOnes && (cand.Area != "") == (best.Area != "") && cand.LocalIP < best.LocalIP) {
			best = cand
			bestOnes = ones
		}
	}
	if best == nil {
		return "", ""
	}
	area := best.Area
	if area == "" && best.LocalIP != "" {
		area = areaByKey["ip:"+best.LocalIP]
	}
	if area == "" && best.IfIndex > 0 {
		area = areaByKey["if:"+strconv.Itoa(int(best.IfIndex))]
	}
	return best.IfName, area
}

func parseOSPFNeighborsWithContext(
	ipPDUs, rtrIDPDUs, statePDUs []gosnmp.SnmpPDU,
	ifNames map[int32]string,
	areaByKey map[string]string,
	localIfs []ospfLocalInterface,
) []IGPAdjacencySnapshot {
	adjs := make(map[string]*IGPAdjacencySnapshot)
	ensure := func(nbrIP string, addrLessIdx int32) *IGPAdjacencySnapshot {
		key := fmt.Sprintf("%s|%d", nbrIP, addrLessIdx)
		a, ok := adjs[key]
		if !ok {
			ifName := ""
			area := ""
			if addrLessIdx > 0 {
				if name, found := ifNames[addrLessIdx]; found && name != "" {
					ifName = name
				} else {
					ifName = "ifIndex-" + strconv.Itoa(int(addrLessIdx))
				}
				area = areaByKey["if:"+strconv.Itoa(int(addrLessIdx))]
			} else {
				ifName, area = resolveOSPFAddressedLocalInterface(nbrIP, localIfs, areaByKey)
			}
			a = &IGPAdjacencySnapshot{
				Protocol:      "ospf",
				LevelOrArea:   area,
				InterfaceName: ifName,
				NeighborID:    nbrIP,
				NeighborIP:    nbrIP,
				State:         snmpStateUnknown,
				Source:        "snmp",
			}
			adjs[key] = a
		}
		return a
	}

	for _, pdu := range statePDUs {
		if ip, addrLess, ok := parseOSPFNbrCompositeIndex(pdu.Name, oidOSPFNbrState); ok {
			if st, ok := pduToInt32(pdu); ok {
				ensure(ip, addrLess).State = ospfNbrStateName(st)
			}
		}
	}
	for _, pdu := range ipPDUs {
		if ip, addrLess, ok := parseOSPFNbrCompositeIndex(pdu.Name, oidOSPFNbrIPAddr); ok {
			if val, ok := pduToIPString(pdu); ok {
				ensure(ip, addrLess).NeighborIP = val
			} else {
				ensure(ip, addrLess).NeighborIP = ip
			}
		}
	}
	for _, pdu := range rtrIDPDUs {
		if ip, addrLess, ok := parseOSPFNbrCompositeIndex(pdu.Name, oidOSPFNbrRtrID); ok {
			if val, ok := pduToIPString(pdu); ok {
				ensure(ip, addrLess).NeighborID = val
			}
		}
	}

	out := make([]IGPAdjacencySnapshot, 0, len(adjs))
	for _, a := range adjs {
		out = append(out, *a)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].NeighborIP != out[j].NeighborIP {
			return out[i].NeighborIP < out[j].NeighborIP
		}
		return out[i].InterfaceName < out[j].InterfaceName
	})
	return out
}

// parseOSPFv3NeighborsFromPDUs converts RFC 5643 OSPFV3-MIB neighbor PDUs into
// normalized adjacency snapshots.
func parseOSPFv3NeighborsFromPDUs(
	rtrIDPDUs, addrPDUs, statePDUs []gosnmp.SnmpPDU,
	ifNames map[int32]string,
) []IGPAdjacencySnapshot {
	adjs := make(map[string]*IGPAdjacencySnapshot)
	ensure := func(ifIdx, instID int32, rtrID string) *IGPAdjacencySnapshot {
		key := fmt.Sprintf("%d|%d|%s", ifIdx, instID, rtrID)
		a, ok := adjs[key]
		if !ok {
			ifName := ifNames[ifIdx]
			if ifName == "" {
				ifName = "ifIndex-" + strconv.Itoa(int(ifIdx))
			}
			a = &IGPAdjacencySnapshot{
				Protocol:      "ospfv3",
				LevelOrArea:   fmt.Sprintf("inst-%d", instID),
				InterfaceName: ifName,
				NeighborID:    rtrID,
				State:         snmpStateUnknown,
				Source:        "snmp",
			}
			adjs[key] = a
		}
		return a
	}

	for _, pdu := range statePDUs {
		if ifIdx, instID, rtrID, ok := parseOSPFv3NbrCompositeIndex(pdu.Name, oidOSPFv3NbrState); ok {
			if st, ok := pduToInt32(pdu); ok {
				ensure(ifIdx, instID, rtrID).State = ospfNbrStateName(st)
			}
		}
	}
	for _, pdu := range addrPDUs {
		if ifIdx, instID, rtrID, ok := parseOSPFv3NbrCompositeIndex(pdu.Name, oidOSPFv3NbrAddress); ok {
			if ip, ok := pduToIPString(pdu); ok {
				ensure(ifIdx, instID, rtrID).NeighborIP = ip
			}
		}
	}
	for _, pdu := range rtrIDPDUs {
		if ifIdx, instID, rtrID, ok := parseOSPFv3NbrCompositeIndex(pdu.Name, oidOSPFv3NbrRtrID); ok {
			if val, ok := pduToIPString(pdu); ok {
				ensure(ifIdx, instID, rtrID).NeighborID = val
			} else if v, ok := pduToInt64(pdu); ok && v > 0 {
				buf := make([]byte, 4)
				binary.BigEndian.PutUint32(buf, uint32(v))
				ensure(ifIdx, instID, rtrID).NeighborID = net.IP(buf).String()
			}
		}
	}

	out := make([]IGPAdjacencySnapshot, 0, len(adjs))
	for _, a := range adjs {
		out = append(out, *a)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].InterfaceName != out[j].InterfaceName {
			return out[i].InterfaceName < out[j].InterfaceName
		}
		return out[i].NeighborID < out[j].NeighborID
	})
	return out
}

// parseBFDSessionsFromPDUs converts BFD-STD-MIB table PDUs into normalized session snapshots.
func parseBFDSessionsFromPDUs(
	statePDUs, diagPDUs, addrPDUs, localDiscPDUs, remoteDiscPDUs, ifIdxPDUs []gosnmp.SnmpPDU,
	ifNames map[int32]string,
) []BFDSessionSnapshot {
	sessions := make(map[string]*BFDSessionSnapshot)
	ensure := func(idx string) *BFDSessionSnapshot {
		s, ok := sessions[idx]
		if !ok {
			s = &BFDSessionSnapshot{
				VRF:    "default",
				State:  snmpStateUnknown,
				Source: "snmp",
			}
			sessions[idx] = s
		}
		return s
	}

	idxFrom := func(oid, base string) string {
		if strings.HasPrefix(oid, base+".") {
			return strings.TrimPrefix(oid, base+".")
		}
		return ""
	}

	for _, pdu := range statePDUs {
		if idx := idxFrom(pdu.Name, oidBFDSessState); idx != "" {
			if st, ok := pduToInt32(pdu); ok {
				ensure(idx).State = bfdSessStateName(st)
			}
		}
	}
	for _, pdu := range diagPDUs {
		if idx := idxFrom(pdu.Name, oidBFDSessDiag); idx != "" {
			if diag, ok := pduToInt32(pdu); ok {
				ensure(idx).Diagnostic = fmt.Sprintf("code_%d", diag)
			}
		}
	}
	for _, pdu := range addrPDUs {
		if idx := idxFrom(pdu.Name, oidBFDSessAddr); idx != "" {
			if ip, ok := pduToIPString(pdu); ok && net.ParseIP(ip) != nil {
				ensure(idx).RemoteIP = ip
			}
		}
	}
	for _, pdu := range localDiscPDUs {
		if idx := idxFrom(pdu.Name, oidBFDSessDiscriminator); idx != "" {
			if d, ok := pduToInt64(pdu); ok && d > 0 {
				val := d
				ensure(idx).LocalDisc = &val
			}
		}
	}
	for _, pdu := range remoteDiscPDUs {
		if idx := idxFrom(pdu.Name, oidBFDSessRemoteDiscr); idx != "" {
			if d, ok := pduToInt64(pdu); ok && d > 0 {
				val := d
				ensure(idx).RemoteDisc = &val
			}
		}
	}
	for _, pdu := range ifIdxPDUs {
		if idx := idxFrom(pdu.Name, oidBFDSessInterface); idx != "" {
			if ifIdx, ok := pduToInt32(pdu); ok && ifIdx > 0 {
				if name := ifNames[ifIdx]; name != "" {
					ensure(idx).InterfaceName = name
				} else {
					ensure(idx).InterfaceName = "ifIndex-" + strconv.Itoa(int(ifIdx))
				}
			}
		}
	}

	out := make([]BFDSessionSnapshot, 0, len(sessions))
	for _, s := range sessions {
		if net.ParseIP(s.RemoteIP) == nil {
			continue
		}
		out = append(out, *s)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].RemoteIP != out[j].RemoteIP {
			return out[i].RemoteIP < out[j].RemoteIP
		}
		return out[i].InterfaceName < out[j].InterfaceName
	})
	return out
}

func (e *DiscoveryEngine) collectOSPFAreaMap(client *gosnmp.GoSNMP) map[string]string {
	areas := make(map[string]string)
	for _, pdu := range collectFDBPDUs(client, oidOSPFIfAreaID) {
		ip, addrLess, ok := parseOSPFNbrCompositeIndex(pdu.Name, oidOSPFIfAreaID)
		if !ok {
			continue
		}
		area, ok := pduToIPString(pdu)
		if !ok || area == "" {
			continue
		}
		if addrLess > 0 {
			areas["if:"+strconv.Itoa(int(addrLess))] = area
		}
		if ip != "" && ip != "0.0.0.0" {
			areas["ip:"+ip] = area
		}
	}
	return areas
}

func (e *DiscoveryEngine) collectOSPFLocalInterfaces(
	job *DiscoveryJob, client *gosnmp.GoSNMP, deviceUID string, ifNames map[int32]string, areaByKey map[string]string,
) []ospfLocalInterface {
	out := make([]ospfLocalInterface, 0)
	addCIDR := func(rawCIDR string, ifIdx int32, ifName string) {
		ip, ipNet, err := net.ParseCIDR(strings.TrimSpace(rawCIDR))
		if err != nil || ip == nil || ip.To4() == nil || ipNet == nil {
			return
		}
		localIP := ip.To4().String()
		name := strings.TrimSpace(ifName)
		if name == "" && ifIdx > 0 {
			name = ifNames[ifIdx]
		}
		area := areaByKey["ip:"+localIP]
		if area == "" && ifIdx > 0 {
			area = areaByKey["if:"+strconv.Itoa(int(ifIdx))]
		}
		out = append(out, ospfLocalInterface{
			LocalIP: localIP,
			Network: ipNet,
			IfIndex: ifIdx,
			IfName:  name,
			Area:    area,
		})
	}

	if job != nil && job.Results != nil {
		job.mu.RLock()
		for _, iface := range job.Results.Interfaces {
			if iface == nil || iface.DeviceID != deviceUID || iface.Metadata == nil {
				continue
			}
			rawList := strings.TrimSpace(iface.Metadata["ip_cidrs"])
			if rawList == "" {
				continue
			}
			ifName := strings.TrimSpace(iface.IfName)
			if ifName == "" {
				ifName = strings.TrimSpace(iface.IfDescr)
			}
			for _, cidr := range strings.Split(rawList, ",") {
				addCIDR(cidr, iface.IfIndex, ifName)
			}
		}
		job.mu.RUnlock()
	}

	if len(out) == 0 && client != nil {
		if ipToIfIndex, ipToPrefixLen, err := e.walkIPAddrTable(client); err == nil {
			for ip, ifIdx := range ipToIfIndex {
				prefixLen, ok := ipToPrefixLen[ip]
				if !ok {
					continue
				}
				idx32 := safeInt32(ifIdx)
				addCIDR(fmt.Sprintf("%s/%d", ip, prefixLen), idx32, ifNames[idx32])
			}
		}
	}

	return out
}

func (e *DiscoveryEngine) collectAndPublishRoutingSnapshot(
	job *DiscoveryJob, client *gosnmp.GoSNMP, targetIP string,
) {
	pub, ok := e.publisher.(RoutingSnapshotPublisher)
	if !ok || pub == nil || client == nil || job == nil {
		return
	}

	deviceUID := e.lookupLocalDeviceID(job, targetIP)
	if deviceUID == "" {
		return
	}

	ifNames := e.knownInterfaceNamesByIndex(job, deviceUID)
	ospfAreas := e.collectOSPFAreaMap(client)
	ospfLocalIfs := e.collectOSPFLocalInterfaces(job, client, deviceUID, ifNames, ospfAreas)

	stdBGP := parseBGPPeersFromPDUs(
		collectFDBPDUs(client, oidBGPPeerState),
		collectFDBPDUs(client, oidBGPPeerAdminStatus),
		collectFDBPDUs(client, oidBGPPeerLocalAddr),
		collectFDBPDUs(client, oidBGPPeerRemoteAs),
		collectFDBPDUs(client, oidBGPPeerInUpdates),
		collectFDBPDUs(client, oidBGPPeerOutUpdates),
		collectFDBPDUs(client, oidBGPPeerFsmEstablishedTm),
	)
	ciscoBGP := parseVendorBGPv2PeersFromPDUs(
		vendorBGPCisco,
		oidCiscoBGPPeer2State,
		oidCiscoBGPPeer2RemoteAs,
		oidCiscoBGPPeer2InUpdates,
		oidCiscoBGPPeer2OutUpdates,
		oidCiscoBGPPeer2Uptime,
		collectFDBPDUs(client, oidCiscoBGPPeer2State),
		collectFDBPDUs(client, oidCiscoBGPPeer2RemoteAs),
		collectFDBPDUs(client, oidCiscoBGPPeer2InUpdates),
		collectFDBPDUs(client, oidCiscoBGPPeer2OutUpdates),
		collectFDBPDUs(client, oidCiscoBGPPeer2Uptime),
	)
	juniperBGP := parseVendorBGPv2PeersFromPDUs(
		vendorBGPJuniper,
		oidJuniperBGPM2State,
		oidJuniperBGPM2RemoteAs,
		"",
		"",
		oidJuniperBGPM2Uptime,
		collectFDBPDUs(client, oidJuniperBGPM2State),
		collectFDBPDUs(client, oidJuniperBGPM2RemoteAs),
		nil,
		nil,
		collectFDBPDUs(client, oidJuniperBGPM2Uptime),
	)
	aristaBGP := parseVendorBGPv2PeersFromPDUs(
		vendorBGPArista,
		oidAristaBGP4V2State,
		oidAristaBGP4V2RemoteAs,
		oidAristaBGP4V2InUpdates,
		oidAristaBGP4V2OutUpdates,
		"",
		collectFDBPDUs(client, oidAristaBGP4V2State),
		collectFDBPDUs(client, oidAristaBGP4V2RemoteAs),
		collectFDBPDUs(client, oidAristaBGP4V2InUpdates),
		collectFDBPDUs(client, oidAristaBGP4V2OutUpdates),
		nil,
	)
	bgpPeers := mergeBGPPeerSnapshots(stdBGP, ciscoBGP, juniperBGP, aristaBGP)

	var sysUpTimeTicks int64
	if pkt, getErr := client.Get([]string{oidSysUptime}); getErr == nil && pkt != nil && len(pkt.Variables) > 0 {
		if ticks, ok := pduToInt64(pkt.Variables[0]); ok && ticks > 0 {
			sysUpTimeTicks = ticks
		}
	}

	igp := parseISISAdjacenciesFromPDUs(
		collectFDBPDUs(client, oidISISAdjState),
		collectFDBPDUs(client, oidISISAdjNeighSysID),
		collectFDBPDUs(client, oidISISAdjUsage),
		collectFDBPDUs(client, oidISISAdjLastUpTime),
		sysUpTimeTicks,
	)
	igp = append(igp, parseOSPFNeighborsWithContext(
		collectFDBPDUs(client, oidOSPFNbrIPAddr),
		collectFDBPDUs(client, oidOSPFNbrRtrID),
		collectFDBPDUs(client, oidOSPFNbrState),
		ifNames,
		ospfAreas,
		ospfLocalIfs,
	)...)
	igp = append(igp, parseOSPFv3NeighborsFromPDUs(
		collectFDBPDUs(client, oidOSPFv3NbrRtrID),
		collectFDBPDUs(client, oidOSPFv3NbrAddress),
		collectFDBPDUs(client, oidOSPFv3NbrState),
		ifNames,
	)...)

	bfd := parseBFDSessionsFromPDUs(
		collectFDBPDUs(client, oidBFDSessState),
		collectFDBPDUs(client, oidBFDSessDiag),
		collectFDBPDUs(client, oidBFDSessAddr),
		collectFDBPDUs(client, oidBFDSessDiscriminator),
		collectFDBPDUs(client, oidBFDSessRemoteDiscr),
		collectFDBPDUs(client, oidBFDSessInterface),
		ifNames,
	)

	l2vpn := e.collectL2VPNServices(client, ifNames)

	if len(bgpPeers) == 0 && len(igp) == 0 && len(bfd) == 0 && len(l2vpn) == 0 {
		return
	}

	snapshot := &RoutingSnapshot{
		DeviceUID:      deviceUID,
		TargetIP:       targetIP,
		ObservedAt:     time.Now().UTC(),
		BGPPeers:       bgpPeers,
		IGPAdjacencies: igp,
		BFDSessions:    bfd,
		L2VPNServices:  l2vpn,
	}

	if err := pub.PublishRoutingSnapshot(job.ctx, snapshot); err != nil {
		e.logger.Debug().Str("job_id", job.ID).Str("target_ip", targetIP).Err(err).
			Msg("Failed to publish routing snapshot")
	}
}

func (e *DiscoveryEngine) collectL2VPNServices(
	client *gosnmp.GoSNMP,
	ifNames map[int32]string,
) []L2VPNServiceSnapshot {
	return parseL2VPNServicesFromPDUs(
		ifNames,
		collectFDBPDUs(client, oidMPLSL3VPNVrfRD),
		collectFDBPDUs(client, oidMPLSL3VPNVrfOperState),
		collectFDBPDUs(client, oidMPLSL3VPNVrfActiveIfs),
		collectFDBPDUs(client, oidMPLSL3VPNIfConfRowStatus),
		collectFDBPDUs(client, oidPWName),
		collectFDBPDUs(client, oidPWOperStatus),
		collectFDBPDUs(client, oidPWAdminStatus),
		collectFDBPDUs(client, oidPWPeerAddr),
		collectFDBPDUs(client, oidVPLSConfigName),
		collectFDBPDUs(client, oidVPLSConfigAdminStatus),
		collectFDBPDUs(client, oidVPLSStatusOperStatus),
		collectFDBPDUs(client, oidVPLSStatusPeerCount),
		collectFDBPDUs(client, oidVPLSStatusMacCount),
		collectFDBPDUs(client, oidVPLSConfigMacLimit),
		collectFDBPDUs(client, oidVPLSPwBindRowStatus),
		collectFDBPDUs(client, oidSPBMTopSrvIsid),
	)
}

func parseL2VPNServicesFromPDUs(
	ifNames map[int32]string,
	vrfRDPDUs, vrfOperPDUs, vrfActiveIfsPDUs, vrfIfConfPDUs []gosnmp.SnmpPDU,
	pwNamePDUs, pwOperPDUs, pwAdminPDUs, pwPeerPDUs []gosnmp.SnmpPDU,
	vplsNamePDUs, vplsAdminPDUs, vplsOperPDUs, vplsPeerCountPDUs, vplsMacCountPDUs, vplsMacLimitPDUs, vplsBindPDUs []gosnmp.SnmpPDU,
	spbmIsidPDUs []gosnmp.SnmpPDU,
) []L2VPNServiceSnapshot {
	services := make([]L2VPNServiceSnapshot, 0)

	services = appendVRFServices(services, ifNames, vrfRDPDUs, vrfOperPDUs, vrfActiveIfsPDUs, vrfIfConfPDUs)

	// VPWS (PW-STD-MIB)
	pwStates := make(map[string]string)
	for _, pdu := range pwOperPDUs {
		idx := strings.TrimPrefix(pdu.Name, oidPWOperStatus+".")
		if st, ok := pduToInt32(pdu); ok {
			if st == 1 {
				pwStates[idx] = "up"
			} else {
				pwStates[idx] = snmpStateDown
			}
		}
	}
	pwAdmin := make(map[string]string)
	for _, pdu := range pwAdminPDUs {
		idx := strings.TrimPrefix(pdu.Name, oidPWAdminStatus+".")
		if st, ok := pduToInt32(pdu); ok {
			if st == 1 {
				pwAdmin[idx] = "up"
			} else {
				pwAdmin[idx] = snmpStateDown
			}
		}
	}
	pwPeers := make(map[string]string)
	for _, pdu := range pwPeerPDUs {
		idx := strings.TrimPrefix(pdu.Name, oidPWPeerAddr+".")
		if ip, ok := pduToIPString(pdu); ok {
			pwPeers[idx] = ip
		}
	}
	for _, pdu := range pwNamePDUs {
		idx := strings.TrimPrefix(pdu.Name, oidPWName+".")
		name, _ := snmpStringValue(pdu)
		if strings.TrimSpace(name) == "" {
			name = "PW-" + idx
		}
		state := pwStates[idx]
		if state == "" {
			state = snmpStateUnknown
		}
		admin := pwAdmin[idx]
		if admin == "" {
			admin = snmpStateUnknown
		}
		circuits := []AttachmentCircuitSnapshot{}
		peCount := 0
		if peerIP := pwPeers[idx]; peerIP != "" {
			peCount = 1
			circuits = append(circuits, AttachmentCircuitSnapshot{
				PeerIP: peerIP,
				Status: state,
			})
		}
		services = append(services, L2VPNServiceSnapshot{
			ServiceType:        "vpws",
			ServiceName:        strings.TrimSpace(name),
			ServiceID:          idx,
			OperState:          state,
			AdminState:         admin,
			PECount:            peCount,
			AttachmentCircuits: circuits,
			Source:             "snmp",
		})
	}

	services = appendVPLSServices(services, pwPeers, pwStates,
		vplsNamePDUs, vplsAdminPDUs, vplsOperPDUs, vplsPeerCountPDUs, vplsMacCountPDUs, vplsMacLimitPDUs, vplsBindPDUs)

	// SPBM (IEEE8021-SPB-MIB)
	spbmByIsid := make(map[string]*L2VPNServiceSnapshot)
	for _, pdu := range spbmIsidPDUs {
		parts, ok := oidSuffixParts(pdu.Name, oidSPBMTopSrvIsid)
		if !ok || len(parts) == 0 {
			continue
		}
		isid := parts[len(parts)-1]
		if v, ok := pduToInt64(pdu); ok && v > 0 {
			isid = strconv.FormatInt(v, 10)
		}
		s, exists := spbmByIsid[isid]
		if !exists {
			s = &L2VPNServiceSnapshot{
				ServiceType:        "spbm",
				ServiceName:        "SPBM-ISID-" + isid,
				ServiceID:          isid,
				OperState:          "up",
				AdminState:         "up",
				AttachmentCircuits: []AttachmentCircuitSnapshot{},
				Source:             "snmp",
			}
			spbmByIsid[isid] = s
		}
		s.PECount++
		s.AttachmentCircuits = append(s.AttachmentCircuits, AttachmentCircuitSnapshot{
			InterfaceName: "spbm-" + strings.Join(parts, "."),
			Status:        "up",
		})
	}
	for _, s := range spbmByIsid {
		services = append(services, *s)
	}

	sort.Slice(services, func(i, j int) bool {
		if services[i].ServiceType != services[j].ServiceType {
			return services[i].ServiceType < services[j].ServiceType
		}
		return services[i].ServiceName < services[j].ServiceName
	})

	return services
}

func appendVRFServices(
	services []L2VPNServiceSnapshot, ifNames map[int32]string,
	vrfRDPDUs, vrfOperPDUs, vrfActiveIfsPDUs, vrfIfConfPDUs []gosnmp.SnmpPDU,
) []L2VPNServiceSnapshot {
	// VRF (MPLS-L3VPN-STD-MIB)
	vrfStates := make(map[string]string)
	for _, pdu := range vrfOperPDUs {
		idx := strings.TrimPrefix(pdu.Name, oidMPLSL3VPNVrfOperState+".")
		if st, ok := pduToInt32(pdu); ok {
			if st == 1 {
				vrfStates[idx] = "up"
			} else {
				vrfStates[idx] = snmpStateDown
			}
		}
	}
	vrfActiveCount := make(map[string]int)
	for _, pdu := range vrfActiveIfsPDUs {
		idx := strings.TrimPrefix(pdu.Name, oidMPLSL3VPNVrfActiveIfs+".")
		if c, ok := pduToInt32(pdu); ok && c >= 0 {
			vrfActiveCount[idx] = int(c)
		}
	}
	vrfCircuits := make(map[string][]AttachmentCircuitSnapshot)
	for _, pdu := range vrfIfConfPDUs {
		parts, ok := oidSuffixParts(pdu.Name, oidMPLSL3VPNIfConfRowStatus)
		if !ok || len(parts) < 2 {
			continue
		}
		ifIdx, err := strconv.ParseInt(parts[len(parts)-1], 10, 32)
		if err != nil || ifIdx <= 0 {
			continue
		}
		vrfKey := strings.Join(parts[:len(parts)-1], ".")
		ifName := ifNames[int32(ifIdx)]
		if ifName == "" {
			ifName = "ifIndex-" + strconv.Itoa(int(ifIdx))
		}
		vrfCircuits[vrfKey] = append(vrfCircuits[vrfKey], AttachmentCircuitSnapshot{
			InterfaceName: ifName,
			Status:        snmpStateActive,
		})
	}
	for _, pdu := range vrfRDPDUs {
		idx := strings.TrimPrefix(pdu.Name, oidMPLSL3VPNVrfRD+".")
		rd, _ := snmpStringValue(pdu)
		state := vrfStates[idx]
		if state == "" {
			state = snmpStateUnknown
		}
		circuits := vrfCircuits[idx]
		if circuits == nil {
			circuits = []AttachmentCircuitSnapshot{}
		}
		peCount := vrfActiveCount[idx]
		if peCount == 0 {
			peCount = len(circuits)
		}
		services = append(services, L2VPNServiceSnapshot{
			ServiceType:        "vrf",
			ServiceName:        decodeDisplayIndex(idx),
			ServiceID:          idx,
			VrfRD:              strings.TrimSpace(rd),
			OperState:          state,
			AdminState:         state,
			PECount:            peCount,
			AttachmentCircuits: circuits,
			Source:             "snmp",
		})
	}

	return services
}

func appendVPLSServices(
	services []L2VPNServiceSnapshot, pwPeers, pwStates map[string]string,
	vplsNamePDUs, vplsAdminPDUs, vplsOperPDUs, vplsPeerCountPDUs, vplsMacCountPDUs, vplsMacLimitPDUs, vplsBindPDUs []gosnmp.SnmpPDU,
) []L2VPNServiceSnapshot {
	// VPLS (VPLS-GENERIC-MIB)
	vplsMap := make(map[string]*L2VPNServiceSnapshot)
	ensureVPLS := func(idx string) *L2VPNServiceSnapshot {
		s, ok := vplsMap[idx]
		if !ok {
			s = &L2VPNServiceSnapshot{
				ServiceType:        "vpls",
				ServiceName:        "VPLS-" + idx,
				ServiceID:          idx,
				OperState:          snmpStateUnknown,
				AdminState:         snmpStateUnknown,
				AttachmentCircuits: []AttachmentCircuitSnapshot{},
				Source:             "snmp",
			}
			vplsMap[idx] = s
		}
		return s
	}
	for _, pdu := range vplsNamePDUs {
		if idx := strings.TrimPrefix(pdu.Name, oidVPLSConfigName+"."); idx != pdu.Name {
			if name, ok := snmpStringValue(pdu); ok && strings.TrimSpace(name) != "" {
				ensureVPLS(idx).ServiceName = strings.TrimSpace(name)
			}
		}
	}
	for _, pdu := range vplsAdminPDUs {
		if idx := strings.TrimPrefix(pdu.Name, oidVPLSConfigAdminStatus+"."); idx != pdu.Name {
			if st, ok := pduToInt32(pdu); ok {
				if st == 1 {
					ensureVPLS(idx).AdminState = "up"
				} else {
					ensureVPLS(idx).AdminState = snmpStateDown
				}
			}
		}
	}
	for _, pdu := range vplsOperPDUs {
		if idx := strings.TrimPrefix(pdu.Name, oidVPLSStatusOperStatus+"."); idx != pdu.Name {
			if st, ok := pduToInt32(pdu); ok {
				if st == 1 {
					ensureVPLS(idx).OperState = "up"
				} else {
					ensureVPLS(idx).OperState = snmpStateDown
				}
			}
		}
	}
	for _, pdu := range vplsPeerCountPDUs {
		if idx := strings.TrimPrefix(pdu.Name, oidVPLSStatusPeerCount+"."); idx != pdu.Name {
			if c, ok := pduToInt32(pdu); ok && c >= 0 {
				ensureVPLS(idx).PECount = int(c)
			}
		}
	}
	for _, pdu := range vplsMacCountPDUs {
		if idx := strings.TrimPrefix(pdu.Name, oidVPLSStatusMacCount+"."); idx != pdu.Name {
			if c, ok := pduToInt64(pdu); ok && c >= 0 {
				ensureVPLS(idx).MACFDBCount = c
			}
		}
	}
	for _, pdu := range vplsMacLimitPDUs {
		if idx := strings.TrimPrefix(pdu.Name, oidVPLSConfigMacLimit+"."); idx != pdu.Name {
			if lim, ok := pduToInt64(pdu); ok && lim > 0 {
				v := lim
				ensureVPLS(idx).MACFDBLimit = &v
			}
		}
	}
	addVPLSBindings(vplsBindPDUs, ensureVPLS, pwPeers, pwStates)
	for _, s := range vplsMap {
		if s.PECount == 0 && len(s.AttachmentCircuits) > 0 {
			s.PECount = len(s.AttachmentCircuits)
		}
		services = append(services, *s)
	}

	return services
}

func addVPLSBindings(
	vplsBindPDUs []gosnmp.SnmpPDU, ensureVPLS func(string) *L2VPNServiceSnapshot, pwPeers, pwStates map[string]string,
) {
	for _, pdu := range vplsBindPDUs {
		parts, ok := oidSuffixParts(pdu.Name, oidVPLSPwBindRowStatus)
		if !ok || len(parts) < 2 {
			continue
		}
		vplsIdx, pwIdx := parts[0], parts[1]
		s := ensureVPLS(vplsIdx)
		s.AttachmentCircuits = append(s.AttachmentCircuits, AttachmentCircuitSnapshot{
			InterfaceName: "pw-" + pwIdx,
			PeerIP:        pwPeers[pwIdx],
			Status:        pwStates[pwIdx],
		})
	}
}

func decodeDisplayIndex(oidIndex string) string {
	parts := strings.Split(oidIndex, ".")
	if len(parts) < 2 {
		return oidIndex
	}
	n, err := strconv.Atoi(parts[0])
	if err != nil || n <= 0 || n != len(parts)-1 {
		return oidIndex
	}
	buf := make([]byte, n)
	for i := 0; i < n; i++ {
		b, convErr := strconv.Atoi(parts[i+1])
		if convErr != nil || b < 32 || b > 126 {
			return oidIndex
		}
		buf[i] = byte(b)
	}
	return string(buf)
}
