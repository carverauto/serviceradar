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
	"net/netip"
	"sort"
	"strconv"
	"strings"

	"github.com/gosnmp/gosnmp"
)

type vendorBGPFlavor int

const (
	vendorBGPCisco vendorBGPFlavor = iota
	vendorBGPJuniper
	vendorBGPArista
)

type bgpPeerKey struct {
	vrf    string
	peerIP string
}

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

func octetsToIP(octets []string) (string, bool) {
	switch len(octets) {
	case 4:
		var buf [4]byte
		for i, o := range octets {
			v, err := strconv.Atoi(o)
			if err != nil || v < 0 || v > 255 {
				return "", false
			}
			buf[i] = byte(v)
		}
		return netip.AddrFrom4(buf).String(), true
	case 16:
		var buf [16]byte
		for i, o := range octets {
			v, err := strconv.Atoi(o)
			if err != nil || v < 0 || v > 255 {
				return "", false
			}
			buf[i] = byte(v)
		}
		return netip.AddrFrom16(buf).String(), true
	default:
		return "", false
	}
}

// decodeInetAddressSuffixWithPrefix parses an InetAddressType + InetAddress OID
// suffix at the end of `parts`, returning any leading index components alongside
// the decoded IP address.
func decodeInetAddressSuffixWithPrefix(parts []string) ([]string, string, bool) {
	if len(parts) < 5 {
		return nil, "", false
	}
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
		if t, err := strconv.Atoi(parts[len(parts)-17]); err == nil && t == 2 {
			if ip, ok := octetsToIP(parts[len(parts)-16:]); ok {
				return parts[:len(parts)-17], ip, true
			}
		}
	}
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
		if t, err := strconv.Atoi(parts[len(parts)-5]); err == nil && t == 1 {
			if ip, ok := octetsToIP(parts[len(parts)-4:]); ok {
				return parts[:len(parts)-5], ip, true
			}
		}
	}
	return nil, "", false
}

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
		if len(prefix) > 0 && (len(prefix) > 1 || prefix[0] != "0") {
			vrf = "vrf-" + strings.Join(prefix, ".")
		}
	}

	return vrf, localIP, peerIP, true
}

func collectBGPPeers(client *gosnmp.GoSNMP, truncated, failedTables map[string]bool) []BGPPeerSnapshot {
	stdState, stdStateStatus := boundedRoutingPDUs(client, oidBGPPeerState)
	statuses := []l2WalkStatus{stdStateStatus}
	var stdBGP []BGPPeerSnapshot
	if len(stdState) > 0 {
		adminPDUs, adminStatus := boundedRoutingPDUs(client, oidBGPPeerAdminStatus)
		localAddrPDUs, localAddrStatus := boundedRoutingPDUs(client, oidBGPPeerLocalAddr)
		remoteASPDUs, remoteASStatus := boundedRoutingPDUs(client, oidBGPPeerRemoteAs)
		inUpdPDUs, inUpdStatus := boundedRoutingPDUs(client, oidBGPPeerInUpdates)
		outUpdPDUs, outUpdStatus := boundedRoutingPDUs(client, oidBGPPeerOutUpdates)
		uptimePDUs, uptimeStatus := boundedRoutingPDUs(client, oidBGPPeerFsmEstablishedTm)
		statuses = append(statuses,
			adminStatus, localAddrStatus, remoteASStatus, inUpdStatus, outUpdStatus, uptimeStatus,
		)
		stdBGP = parseBGPPeersFromPDUs(
			stdState,
			adminPDUs,
			localAddrPDUs,
			remoteASPDUs,
			inUpdPDUs,
			outUpdPDUs,
			uptimePDUs,
		)
	}

	// Short-circuit vendor BGP v2 column walks when the State table is empty.
	var ciscoBGP []BGPPeerSnapshot
	ciscoState, ciscoStateStatus := boundedRoutingPDUs(client, oidCiscoBGPPeer2State)
	statuses = append(statuses, ciscoStateStatus)
	if len(ciscoState) > 0 {
		remoteASPDUs, remoteASStatus := boundedRoutingPDUs(client, oidCiscoBGPPeer2RemoteAs)
		inUpdPDUs, inUpdStatus := boundedRoutingPDUs(client, oidCiscoBGPPeer2InUpdates)
		outUpdPDUs, outUpdStatus := boundedRoutingPDUs(client, oidCiscoBGPPeer2OutUpdates)
		uptimePDUs, uptimeStatus := boundedRoutingPDUs(client, oidCiscoBGPPeer2Uptime)
		statuses = append(statuses, remoteASStatus, inUpdStatus, outUpdStatus, uptimeStatus)
		ciscoBGP = parseVendorBGPv2PeersFromPDUs(
			vendorBGPCisco,
			oidCiscoBGPPeer2State, oidCiscoBGPPeer2RemoteAs,
			oidCiscoBGPPeer2InUpdates, oidCiscoBGPPeer2OutUpdates, oidCiscoBGPPeer2Uptime,
			ciscoState,
			remoteASPDUs,
			inUpdPDUs,
			outUpdPDUs,
			uptimePDUs,
		)
	}

	var juniperBGP []BGPPeerSnapshot
	jnxState, jnxStateStatus := boundedRoutingPDUs(client, oidJuniperBGPM2State)
	statuses = append(statuses, jnxStateStatus)
	if len(jnxState) > 0 {
		remoteASPDUs, remoteASStatus := boundedRoutingPDUs(client, oidJuniperBGPM2RemoteAs)
		uptimePDUs, uptimeStatus := boundedRoutingPDUs(client, oidJuniperBGPM2Uptime)
		statuses = append(statuses, remoteASStatus, uptimeStatus)
		juniperBGP = parseVendorBGPv2PeersFromPDUs(
			vendorBGPJuniper,
			oidJuniperBGPM2State, oidJuniperBGPM2RemoteAs, "", "", oidJuniperBGPM2Uptime,
			jnxState,
			remoteASPDUs,
			nil, nil,
			uptimePDUs,
		)
	}

	var aristaBGP []BGPPeerSnapshot
	aristaState, aristaStateStatus := boundedRoutingPDUs(client, oidAristaBGP4V2State)
	statuses = append(statuses, aristaStateStatus)
	if len(aristaState) > 0 {
		remoteASPDUs, remoteASStatus := boundedRoutingPDUs(client, oidAristaBGP4V2RemoteAs)
		inUpdPDUs, inUpdStatus := boundedRoutingPDUs(client, oidAristaBGP4V2InUpdates)
		outUpdPDUs, outUpdStatus := boundedRoutingPDUs(client, oidAristaBGP4V2OutUpdates)
		statuses = append(statuses, remoteASStatus, inUpdStatus, outUpdStatus)
		aristaBGP = parseVendorBGPv2PeersFromPDUs(
			vendorBGPArista,
			oidAristaBGP4V2State, oidAristaBGP4V2RemoteAs,
			oidAristaBGP4V2InUpdates, oidAristaBGP4V2OutUpdates, "",
			aristaState,
			remoteASPDUs,
			inUpdPDUs,
			outUpdPDUs,
			nil,
		)
	}

	recordL2TableStatus("bgp_peers", truncated, failedTables, statuses...)

	return mergeBGPPeerSnapshots(stdBGP, ciscoBGP, juniperBGP, aristaBGP)
}

// parseBGPPeersFromPDUs converts BGP4-MIB table PDUs into normalized peer snapshots.
func parseBGPPeersFromPDUs(
	statePDUs, adminPDUs, localAddrPDUs, remoteASPDUs, inUpdPDUs, outUpdPDUs, uptimePDUs []gosnmp.SnmpPDU,
) []BGPPeerSnapshot {
	out := make([]BGPPeerSnapshot, 0, len(statePDUs))
	idxByIP := make(map[string]int, len(statePDUs))
	ensure := func(ip string) *BGPPeerSnapshot {
		if idx, ok := idxByIP[ip]; ok {
			return &out[idx]
		}
		idxByIP[ip] = len(out)
		out = append(out, BGPPeerSnapshot{
			VRF:         "default",
			PeerIP:      ip,
			State:       snmpStateUnknown,
			AdminStatus: "enabled",
			Source:      "snmp",
		})
		return &out[len(out)-1]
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
				v := c
				ensure(ip).UpdatesIn = &v
			}
		}
	}
	for _, pdu := range outUpdPDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidBGPPeerOutUpdates); ok {
			if c, ok := pduToInt64(pdu); ok {
				v := c
				ensure(ip).UpdatesOut = &v
			}
		}
	}
	for _, pdu := range uptimePDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidBGPPeerFsmEstablishedTm); ok {
			if up, ok := pduToInt64(pdu); ok {
				v := up
				ensure(ip).UptimeSeconds = &v
			}
		}
	}

	sort.Slice(out, func(i, j int) bool { return out[i].PeerIP < out[j].PeerIP })
	return out
}

// parseVendorBGPv2PeersFromPDUs decodes Cisco, Juniper, or Arista BGP v2 MIB
// peer PDUs (supporting IPv4, IPv6, and per-instance VRFs).
func parseVendorBGPv2PeersFromPDUs(
	flavor vendorBGPFlavor,
	stateBase, remoteASBase, inUpdBase, outUpdBase, uptimeBase string,
	statePDUs, remoteASPDUs, inUpdPDUs, outUpdPDUs, uptimePDUs []gosnmp.SnmpPDU,
) []BGPPeerSnapshot {
	out := make([]BGPPeerSnapshot, 0, len(statePDUs))
	idxByKey := make(map[bgpPeerKey]int, len(statePDUs))
	ensure := func(vrf, localIP, ip string) *BGPPeerSnapshot {
		key := bgpPeerKey{vrf: vrf, peerIP: ip}
		if idx, ok := idxByKey[key]; ok {
			if out[idx].LocalIP == "" && localIP != "" {
				out[idx].LocalIP = localIP
			}
			return &out[idx]
		}
		idxByKey[key] = len(out)
		out = append(out, BGPPeerSnapshot{
			VRF:         vrf,
			PeerIP:      ip,
			LocalIP:     localIP,
			State:       snmpStateUnknown,
			AdminStatus: "enabled",
			Source:      "snmp",
		})
		return &out[len(out)-1]
	}

	apply := func(pdus []gosnmp.SnmpPDU, base string, fn func(*BGPPeerSnapshot, gosnmp.SnmpPDU)) {
		if base == "" || len(pdus) == 0 {
			return
		}
		for _, pdu := range pdus {
			if vrf, localIP, ip, ok := decodeVendorBGPPeerIndex(flavor, pdu.Name, base); ok {
				fn(ensure(vrf, localIP, ip), pdu)
			}
		}
	}

	apply(statePDUs, stateBase, func(p *BGPPeerSnapshot, pdu gosnmp.SnmpPDU) {
		if st, ok := pduToInt32(pdu); ok {
			p.State = bgpStateName(st)
		}
	})
	apply(remoteASPDUs, remoteASBase, func(p *BGPPeerSnapshot, pdu gosnmp.SnmpPDU) {
		if asn, ok := pduToInt64(pdu); ok {
			p.RemoteASN = asn
		}
	})
	apply(inUpdPDUs, inUpdBase, func(p *BGPPeerSnapshot, pdu gosnmp.SnmpPDU) {
		if c, ok := pduToInt64(pdu); ok {
			v := c
			p.UpdatesIn = &v
		}
	})
	apply(outUpdPDUs, outUpdBase, func(p *BGPPeerSnapshot, pdu gosnmp.SnmpPDU) {
		if c, ok := pduToInt64(pdu); ok {
			v := c
			p.UpdatesOut = &v
		}
	})
	apply(uptimePDUs, uptimeBase, func(p *BGPPeerSnapshot, pdu gosnmp.SnmpPDU) {
		if up, ok := pduToInt64(pdu); ok {
			v := up
			p.UptimeSeconds = &v
		}
	})

	sort.Slice(out, func(i, j int) bool {
		if out[i].VRF != out[j].VRF {
			return out[i].VRF < out[j].VRF
		}
		return out[i].PeerIP < out[j].PeerIP
	})
	return out
}

func mergeBGPPeerSnapshots(sets ...[]BGPPeerSnapshot) []BGPPeerSnapshot {
	out := make([]BGPPeerSnapshot, 0)
	idxByKey := make(map[bgpPeerKey]int)
	for _, list := range sets {
		for _, peer := range list {
			key := bgpPeerKey{vrf: peer.VRF, peerIP: peer.PeerIP}
			idx, ok := idxByKey[key]
			if !ok {
				idxByKey[key] = len(out)
				out = append(out, peer)
				continue
			}
			existing := &out[idx]
			if existing.State == snmpStateUnknown && peer.State != snmpStateUnknown {
				existing.State = peer.State
			}
			if existing.RemoteASN == 0 && peer.RemoteASN != 0 {
				existing.RemoteASN = peer.RemoteASN
			}
			if existing.LocalIP == "" && peer.LocalIP != "" {
				existing.LocalIP = peer.LocalIP
			}
			if existing.UpdatesIn == nil && peer.UpdatesIn != nil {
				v := *peer.UpdatesIn
				existing.UpdatesIn = &v
			}
			if existing.UpdatesOut == nil && peer.UpdatesOut != nil {
				v := *peer.UpdatesOut
				existing.UpdatesOut = &v
			}
			if existing.UptimeSeconds == nil && peer.UptimeSeconds != nil {
				v := *peer.UptimeSeconds
				existing.UptimeSeconds = &v
			}
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].VRF != out[j].VRF {
			return out[i].VRF < out[j].VRF
		}
		return out[i].PeerIP < out[j].PeerIP
	})
	return out
}
