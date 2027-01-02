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
	"net"
	"net/netip"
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

	// RFC 4444 ISIS-MIB circuit and adjacency table columns.
	oidISISCircIfIndex   = ".1.3.6.1.2.1.138.1.3.2.1.2"
	oidISISAdjState      = ".1.3.6.1.2.1.138.1.6.1.1.2"
	oidISISAdjNeighSysID = ".1.3.6.1.2.1.138.1.6.1.1.6"
	oidISISAdjUsage      = ".1.3.6.1.2.1.138.1.6.1.1.8"
	oidISISAdjLastUpTime = ".1.3.6.1.2.1.138.1.6.1.1.11"

	// RFC 4750 OSPF-MIB interface and neighbor table columns.
	oidOSPFIfAreaID  = ".1.3.6.1.2.1.14.7.1.3"
	oidOSPFNbrIPAddr = ".1.3.6.1.2.1.14.10.1.1"
	oidOSPFNbrRtrID  = ".1.3.6.1.2.1.14.10.1.3"
	oidOSPFNbrState  = ".1.3.6.1.2.1.14.10.1.6"

	// RFC 5643 OSPFV3-MIB interface and neighbor table columns.
	oidOSPFv3IfAreaID   = ".1.3.6.1.2.1.191.1.7.1.3"
	oidOSPFv3NbrRtrID   = ".1.3.6.1.2.1.191.1.9.1.3"
	oidOSPFv3NbrAddress = ".1.3.6.1.2.1.191.1.9.1.5"
	oidOSPFv3NbrState   = ".1.3.6.1.2.1.191.1.9.1.8"

	// RFC 7331 BFD-STD-MIB session table columns (bfdSessEntry = 1.3.6.1.2.1.222.1.2.1).
	oidBFDSessDiscriminator = ".1.3.6.1.2.1.222.1.2.1.4"
	oidBFDSessRemoteDiscr   = ".1.3.6.1.2.1.222.1.2.1.5"
	oidBFDSessState         = ".1.3.6.1.2.1.222.1.2.1.11"
	oidBFDSessDiag          = ".1.3.6.1.2.1.222.1.2.1.13"
	oidBFDSessInterface     = ".1.3.6.1.2.1.222.1.2.1.18"
	oidBFDSessSrcAddr       = ".1.3.6.1.2.1.222.1.2.1.20"
	oidBFDSessDstAddr       = ".1.3.6.1.2.1.222.1.2.1.22"

	// RFC 4382 MPLS-L3VPN-STD-MIB VRF table columns.
	oidMPLSL3VPNIfConfRowStatus = ".1.3.6.1.2.1.10.166.11.1.2.1.1.5"
	oidMPLSL3VPNVrfRD           = ".1.3.6.1.2.1.10.166.11.1.2.2.1.4"
	oidMPLSL3VPNVrfOperState    = ".1.3.6.1.2.1.10.166.11.1.2.2.1.6"

	// RFC 5601 PW-STD-MIB VPWS pseudowire table columns (pwEntry = 1.3.6.1.2.1.10.246.1.2.1).
	oidPWPeerAddr    = ".1.3.6.1.2.1.10.246.1.2.1.9"
	oidPWName        = ".1.3.6.1.2.1.10.246.1.2.1.32"
	oidPWAdminStatus = ".1.3.6.1.2.1.10.246.1.2.1.37"
	oidPWOperStatus  = ".1.3.6.1.2.1.10.246.1.2.1.38"

	// RFC 7257 VPLS-GENERIC-MIB service table columns.
	oidVPLSConfigName        = ".1.3.6.1.2.1.10.274.1.2.1.2"
	oidVPLSConfigAdminStatus = ".1.3.6.1.2.1.10.274.1.2.1.4"
	oidVPLSStatusOperStatus  = ".1.3.6.1.2.1.10.274.1.3.1.1"
	oidVPLSStatusPeerCount   = ".1.3.6.1.2.1.10.274.1.3.1.2"
	oidVPLSPwBindRowStatus   = ".1.3.6.1.2.1.10.274.1.4.1.3"

	// TIMETRA-SERV-MIB (Nokia SR OS) VPLS/TLS FDB table size and entry count (indexed by svcId).
	oidTimetraSvcTlsFdbTableSize  = ".1.3.6.1.4.1.6527.3.1.2.4.2.3.1.3"
	oidTimetraSvcTlsFdbNumEntries = ".1.3.6.1.4.1.6527.3.1.2.4.2.3.1.4"

	// IEEE8021-SPB-MIB SPBM topology service table.
	oidSPBMTopSrvIsid = ".1.3.111.2.802.1.1.23.1.5.1.1.3"

	// Bounded per-column walk cap for routing control-plane SNMP tables.
	defaultMaxRoutingWalkEntries = 4096
)

// BGPPeerSnapshot represents one BGP peer observed via SNMP.
type BGPPeerSnapshot struct {
	UpdatesIn     *int64 `json:"updates_in,omitempty"`
	UpdatesOut    *int64 `json:"updates_out,omitempty"`
	UptimeSeconds *int64 `json:"uptime_seconds,omitempty"`
	VRF           string `json:"vrf"`
	PeerIP        string `json:"peer_ip"`
	LocalIP       string `json:"local_ip,omitempty"`
	State         string `json:"state"`
	AdminStatus   string `json:"admin_status"`
	Source        string `json:"source"`
	RemoteASN     int64  `json:"remote_asn,omitempty"`
}

// IGPAdjacencySnapshot represents one IS-IS, OSPF, or OSPFv3 adjacency.
type IGPAdjacencySnapshot struct {
	UptimeSeconds *int64 `json:"uptime_seconds,omitempty"`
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
	LocalDisc     *int64 `json:"local_disc,omitempty"`
	RemoteDisc    *int64 `json:"remote_disc,omitempty"`
	VRF           string `json:"vrf"`
	LocalIP       string `json:"local_ip,omitempty"`
	RemoteIP      string `json:"remote_ip"`
	InterfaceName string `json:"interface_name,omitempty"`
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
// Fields ordered for minimal GC pointer scan (160 B, ptrdata 128 B).
type L2VPNServiceSnapshot struct {
	MACFDBCount        *int64                      `json:"mac_fdb_count,omitempty"`
	MACFDBLimit        *int64                      `json:"mac_fdb_limit,omitempty"`
	AttachmentCircuits []AttachmentCircuitSnapshot `json:"attachment_circuits"`
	ServiceType        string                      `json:"service_type"`
	ServiceName        string                      `json:"service_name"`
	ServiceID          string                      `json:"service_id,omitempty"`
	VrfRD              string                      `json:"vrf_rd,omitempty"`
	OperState          string                      `json:"oper_state"`
	AdminState         string                      `json:"admin_state"`
	Source             string                      `json:"source"`
	PECount            int                         `json:"pe_count"`
}

// RoutingSnapshot aggregates control-plane SNMP tables for one device.
type RoutingSnapshot struct {
	ObservedAt      time.Time              `json:"observed_at"`
	Truncated       map[string]bool        `json:"truncated,omitempty"`
	FailedTables    map[string]bool        `json:"failed_tables,omitempty"`
	DeviceUID       string                 `json:"device_uid"`
	TargetIP        string                 `json:"target_ip"`
	CompletedTables []string               `json:"completed_tables,omitempty"`
	BGPPeers        []BGPPeerSnapshot      `json:"bgp_peers"`
	IGPAdjacencies  []IGPAdjacencySnapshot `json:"igp_adjacencies"`
	BFDSessions     []BFDSessionSnapshot   `json:"bfd_sessions"`
	L2VPNServices   []L2VPNServiceSnapshot `json:"l2vpn_services"`
	Complete        bool                   `json:"complete"`
}

// RoutingSnapshotPublisher is an optional Publisher extension for routing
// control-plane SNMP observations.
type RoutingSnapshotPublisher interface {
	PublishRoutingSnapshot(ctx context.Context, snapshot *RoutingSnapshot) error
}

func boundedRoutingPDUs(client *gosnmp.GoSNMP, rootOID string) ([]gosnmp.SnmpPDU, l2WalkStatus) {
	pdus, truncated, err := boundedCollectPDUs(client, rootOID, defaultMaxRoutingWalkEntries)
	return pdus, l2WalkStatus{truncated: truncated, err: err}
}

func buildRoutingCompletedTables(ctxErr error, truncated, failedTables map[string]bool) ([]string, bool) {
	if ctxErr != nil {
		return []string{}, false
	}
	allTables := []string{"bgp_peers", "igp_adjacencies", "bfd_sessions", "l2vpn_services"}
	completed := make([]string, 0, len(allTables))
	for _, t := range allTables {
		if !truncated[t] && !failedTables[t] {
			completed = append(completed, t)
		}
	}
	return completed, len(completed) == len(allTables)
}

func oidSuffixParts(oid, base string) ([]string, bool) {
	rest, ok := cutOIDPrefix(oid, base)
	if !ok {
		return nil, false
	}
	return strings.Split(rest, "."), true
}

func trailingIPv4FromOID(oid, base string) (string, bool) {
	rest, ok := cutOIDPrefix(oid, base)
	if !ok {
		return "", false
	}
	// Walk backward across last 4 dot-separated decimal octets without splitting.
	var octets [4]byte
	end := len(rest)
	for i := 3; i >= 0; i-- {
		start := strings.LastIndexByte(rest[:end], '.')
		part := rest[start+1 : end]
		if part == "" || len(part) > 3 {
			return "", false
		}
		var v int
		for j := 0; j < len(part); j++ {
			c := part[j]
			if c < '0' || c > '9' {
				return "", false
			}
			v = v*10 + int(c-'0')
		}
		if v > 255 {
			return "", false
		}
		octets[i] = byte(v)
		if i > 0 {
			if start <= 0 {
				return "", false
			}
			end = start
		}
	}
	return netip.AddrFrom4(octets).String(), true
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
		if len(raw) == 4 {
			var b [4]byte
			copy(b[:], raw)
			return netip.AddrFrom4(b).String(), true
		}
		if len(raw) == 16 {
			var b [16]byte
			copy(b[:], raw)
			return netip.AddrFrom16(b).String(), true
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
	truncated := make(map[string]bool)
	failedTables := make(map[string]bool)
	bgpPeers := collectBGPPeers(client, truncated, failedTables)

	var sysUpTimeTicks int64
	if pkt, getErr := client.Get([]string{oidSysUptime}); getErr == nil && pkt != nil && len(pkt.Variables) > 0 {
		if ticks, ok := pduToInt64(pkt.Variables[0]); ok && ticks > 0 {
			sysUpTimeTicks = ticks
		}
	}

	igp := e.collectIGPAdjacencies(job, client, deviceUID, ifNames, sysUpTimeTicks, truncated, failedTables)
	bfd := collectBFDSessions(client, ifNames, truncated, failedTables)
	l2vpn := e.collectL2VPNServices(client, ifNames, truncated, failedTables)

	if len(bgpPeers) == 0 && len(igp) == 0 && len(bfd) == 0 && len(l2vpn) == 0 &&
		len(truncated) == 0 && len(failedTables) == 0 {
		return
	}

	var ctxErr error
	if job.ctx != nil {
		ctxErr = job.ctx.Err()
	}
	completedTables, allComplete := buildRoutingCompletedTables(ctxErr, truncated, failedTables)

	snapshot := &RoutingSnapshot{
		DeviceUID:       deviceUID,
		TargetIP:        targetIP,
		ObservedAt:      time.Now().UTC(),
		Complete:        allComplete,
		CompletedTables: completedTables,
		Truncated:       truncated,
		FailedTables:    failedTables,
		BGPPeers:        bgpPeers,
		IGPAdjacencies:  igp,
		BFDSessions:     bfd,
		L2VPNServices:   l2vpn,
	}

	if err := pub.PublishRoutingSnapshot(job.ctx, snapshot); err != nil {
		e.logger.Debug().Str("job_id", job.ID).Str("target_ip", targetIP).Err(err).
			Msg("Failed to publish routing snapshot")
	}
}
