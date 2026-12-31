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
	"fmt"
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

	// Vendor BGP v2 MIB roots (Cisco, Juniper, Arista) for IPv6 / VRF extensions.
	oidCiscoBGPPeer2State = ".1.3.6.1.4.1.9.9.187.1.2.5.1.3"
	oidJuniperBGPM2State  = ".1.3.6.1.4.1.2636.5.1.1.2.1.1.1.2"
	oidAristaBGP4V2State  = ".1.3.6.1.4.1.30065.3.21.1.2.1.1.11"

	// RFC 4444 ISIS-MIB adjacency table columns.
	oidISISAdjState      = ".1.3.6.1.2.1.138.1.6.1.1.2"
	oidISISAdjNeighSysID = ".1.3.6.1.2.1.138.1.6.1.1.6"
	oidISISAdjUsage      = ".1.3.6.1.2.1.138.1.6.1.1.7"

	// RFC 4750 OSPF-MIB neighbor table columns.
	oidOSPFNbrIPAddr = ".1.3.6.1.2.1.14.10.1.1"
	oidOSPFNbrRtrID  = ".1.3.6.1.2.1.14.10.1.3"
	oidOSPFNbrState  = ".1.3.6.1.2.1.14.10.1.6"

	// RFC 5643 OSPFV3-MIB neighbor table columns.
	oidOSPFv3NbrRtrID = ".1.3.6.1.2.1.191.1.9.1.4"
	oidOSPFv3NbrState = ".1.3.6.1.2.1.191.1.9.1.7"

	// RFC 7331 BFD-STD-MIB session table columns.
	oidBFDSessState = ".1.3.6.1.2.1.222.1.2.1.1.7"
	oidBFDSessDiag  = ".1.3.6.1.2.1.222.1.2.1.1.10"
	oidBFDSessAddr  = ".1.3.6.1.2.1.222.1.2.1.1.18"

	// RFC 4382 MPLS-L3VPN-STD-MIB VRF table and RFC 5601 PW-STD-MIB pseudowire table.
	oidMPLSL3VPNVrfRD        = ".1.3.6.1.2.1.10.166.11.1.2.2.1.4"
	oidMPLSL3VPNVrfOperState = ".1.3.6.1.2.1.10.166.11.1.2.2.1.6"
	oidPWOperStatus          = ".1.3.6.1.2.1.10.246.1.2.1.1.38"
	oidPWName                = ".1.3.6.1.2.1.10.246.1.2.1.1.45"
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
	Source        string `json:"source"`
}

// BFDSessionSnapshot represents one BFD session row from BFD-STD-MIB.
type BFDSessionSnapshot struct {
	VRF        string `json:"vrf"`
	RemoteIP   string `json:"remote_ip"`
	State      string `json:"state"`
	Diagnostic string `json:"diagnostic,omitempty"`
	Source     string `json:"source"`
}

// L2VPNServiceSnapshot represents a VRF/VPLS/VPWS/SPBM transport service row.
type L2VPNServiceSnapshot struct {
	ServiceType string `json:"service_type"`
	ServiceName string `json:"service_name"`
	VrfRD       string `json:"vrf_rd,omitempty"`
	OperState   string `json:"oper_state"`
	Source      string `json:"source"`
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
		return "active"
	case 4:
		return "opensent"
	case 5:
		return "openconfirm"
	case 6:
		return "established"
	default:
		return "unknown"
	}
}

// isisAdjStateName maps RFC 4444 isisISAdjState integers.
func isisAdjStateName(state int32) string {
	switch state {
	case 1:
		return "down"
	case 2:
		return "initializing"
	case 3:
		return "up"
	case 4:
		return "failed"
	default:
		return "unknown"
	}
}

// ospfNbrStateName maps RFC 4750 ospfNbrState integers.
func ospfNbrStateName(state int32) string {
	switch state {
	case 1:
		return "down"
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
		return "unknown"
	}
}

// bfdSessStateName maps RFC 7331 bfdSessState integers.
func bfdSessStateName(state int32) string {
	switch state {
	case 1:
		return "adminDown"
	case 2:
		return "down"
	case 3:
		return "init"
	case 4:
		return "up"
	case 5:
		return "failing"
	default:
		return "unknown"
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
				State:       "unknown",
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
					ensure(ip).AdminStatus = "disabled"
				} else {
					ensure(ip).AdminStatus = "enabled"
				}
			}
		}
	}
	for _, pdu := range localAddrPDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidBGPPeerLocalAddr); ok {
			if val, ok := snmpStringValue(pdu); ok {
				ensure(ip).LocalIP = strings.TrimSpace(val)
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

// parseISISAdjacenciesFromPDUs converts ISIS-MIB PDUs into normalized adjacency snapshots.
func parseISISAdjacenciesFromPDUs(statePDUs, sysIDPDUs, usagePDUs []gosnmp.SnmpPDU) []IGPAdjacencySnapshot {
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
				State:         "unknown",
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

	out := make([]IGPAdjacencySnapshot, 0, len(adjs))
	for _, a := range adjs {
		out = append(out, *a)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].NeighborID < out[j].NeighborID })
	return out
}

// parseOSPFNeighborsFromPDUs converts OSPF-MIB neighbor PDUs into normalized adjacency snapshots.
func parseOSPFNeighborsFromPDUs(ipPDUs, rtrIDPDUs, statePDUs []gosnmp.SnmpPDU) []IGPAdjacencySnapshot {
	adjs := make(map[string]*IGPAdjacencySnapshot)
	ensure := func(key string) *IGPAdjacencySnapshot {
		a, ok := adjs[key]
		if !ok {
			a = &IGPAdjacencySnapshot{
				Protocol:      "ospf",
				LevelOrArea:   "0.0.0.0",
				InterfaceName: "",
				NeighborID:    key,
				State:         "unknown",
				Source:        "snmp",
			}
			adjs[key] = a
		}
		return a
	}

	for _, pdu := range statePDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidOSPFNbrState); ok {
			if st, ok := pduToInt32(pdu); ok {
				ensure(ip).State = ospfNbrStateName(st)
			}
		}
	}
	for _, pdu := range ipPDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidOSPFNbrIPAddr); ok {
			if val, ok := snmpStringValue(pdu); ok {
				ensure(ip).NeighborIP = strings.TrimSpace(val)
			} else {
				ensure(ip).NeighborIP = ip
			}
		}
	}
	for _, pdu := range rtrIDPDUs {
		if ip, ok := trailingIPv4FromOID(pdu.Name, oidOSPFNbrRtrID); ok {
			if val, ok := snmpStringValue(pdu); ok && strings.TrimSpace(val) != "" {
				ensure(ip).NeighborID = strings.TrimSpace(val)
			}
		}
	}

	out := make([]IGPAdjacencySnapshot, 0, len(adjs))
	for _, a := range adjs {
		out = append(out, *a)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].NeighborID < out[j].NeighborID })
	return out
}

// parseBFDSessionsFromPDUs converts BFD-STD-MIB table PDUs into normalized session snapshots.
func parseBFDSessionsFromPDUs(statePDUs, diagPDUs, addrPDUs []gosnmp.SnmpPDU) []BFDSessionSnapshot {
	sessions := make(map[string]*BFDSessionSnapshot)
	ensure := func(idx string) *BFDSessionSnapshot {
		s, ok := sessions[idx]
		if !ok {
			s = &BFDSessionSnapshot{
				VRF:      "default",
				RemoteIP: "bfd-" + idx,
				State:    "unknown",
				Source:   "snmp",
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
			if raw, ok := pdu.Value.([]byte); ok && len(raw) == 4 {
				ensure(idx).RemoteIP = fmt.Sprintf("%d.%d.%d.%d", raw[0], raw[1], raw[2], raw[3])
			}
		}
	}

	out := make([]BFDSessionSnapshot, 0, len(sessions))
	for _, s := range sessions {
		out = append(out, *s)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].RemoteIP < out[j].RemoteIP })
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

	bgpPeers := parseBGPPeersFromPDUs(
		collectFDBPDUs(client, oidBGPPeerState),
		collectFDBPDUs(client, oidBGPPeerAdminStatus),
		collectFDBPDUs(client, oidBGPPeerLocalAddr),
		collectFDBPDUs(client, oidBGPPeerRemoteAs),
		collectFDBPDUs(client, oidBGPPeerInUpdates),
		collectFDBPDUs(client, oidBGPPeerOutUpdates),
		collectFDBPDUs(client, oidBGPPeerFsmEstablishedTm),
	)

	igp := append(
		parseISISAdjacenciesFromPDUs(
			collectFDBPDUs(client, oidISISAdjState),
			collectFDBPDUs(client, oidISISAdjNeighSysID),
			collectFDBPDUs(client, oidISISAdjUsage),
		),
		parseOSPFNeighborsFromPDUs(
			collectFDBPDUs(client, oidOSPFNbrIPAddr),
			collectFDBPDUs(client, oidOSPFNbrRtrID),
			collectFDBPDUs(client, oidOSPFNbrState),
		)...,
	)

	bfd := parseBFDSessionsFromPDUs(
		collectFDBPDUs(client, oidBFDSessState),
		collectFDBPDUs(client, oidBFDSessDiag),
		collectFDBPDUs(client, oidBFDSessAddr),
	)

	l2vpn := e.collectL2VPNServices(client)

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

func (e *DiscoveryEngine) collectL2VPNServices(client *gosnmp.GoSNMP) []L2VPNServiceSnapshot {
	services := make([]L2VPNServiceSnapshot, 0)
	vrfStates := make(map[string]string)

	for _, pdu := range collectFDBPDUs(client, oidMPLSL3VPNVrfOperState) {
		name := strings.TrimPrefix(pdu.Name, oidMPLSL3VPNVrfOperState+".")
		if st, ok := pduToInt32(pdu); ok {
			if st == 1 {
				vrfStates[name] = "up"
			} else {
				vrfStates[name] = "down"
			}
		}
	}

	for _, pdu := range collectFDBPDUs(client, oidMPLSL3VPNVrfRD) {
		name := strings.TrimPrefix(pdu.Name, oidMPLSL3VPNVrfRD+".")
		rd, _ := snmpStringValue(pdu)
		state := vrfStates[name]
		if state == "" {
			state = "unknown"
		}
		services = append(services, L2VPNServiceSnapshot{
			ServiceType: "vrf",
			ServiceName: name,
			VrfRD:       strings.TrimSpace(rd),
			OperState:   state,
			Source:      "snmp",
		})
	}

	pwStates := make(map[string]string)
	for _, pdu := range collectFDBPDUs(client, oidPWOperStatus) {
		idx := strings.TrimPrefix(pdu.Name, oidPWOperStatus+".")
		if st, ok := pduToInt32(pdu); ok {
			if st == 1 {
				pwStates[idx] = "up"
			} else {
				pwStates[idx] = "down"
			}
		}
	}

	for _, pdu := range collectFDBPDUs(client, oidPWName) {
		idx := strings.TrimPrefix(pdu.Name, oidPWName+".")
		name, _ := snmpStringValue(pdu)
		if strings.TrimSpace(name) == "" {
			name = "PW-" + idx
		}
		state := pwStates[idx]
		if state == "" {
			state = "unknown"
		}
		services = append(services, L2VPNServiceSnapshot{
			ServiceType: "vpws",
			ServiceName: strings.TrimSpace(name),
			OperState:   state,
			Source:      "snmp",
		})
	}

	return services
}
