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
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/gosnmp/gosnmp"
)

const (
	// Q-BRIDGE-MIB static VLAN name and port membership OIDs.
	oidDot1qVlanStaticName = ".1.3.6.1.2.1.17.7.1.4.3.1.1"

	// BRIDGE-MIB STP port table OIDs.
	oidDot1dStpPortPriority         = ".1.3.6.1.2.1.17.2.15.1.2"
	oidDot1dStpPortPathCost         = ".1.3.6.1.2.1.17.2.15.1.5"
	oidDot1dStpPortDesignatedRoot   = ".1.3.6.1.2.1.17.2.15.1.6"
	oidDot1dStpPortDesignatedBridge = ".1.3.6.1.2.1.17.2.15.1.8"
	oidDot1dStpDesignatedRoot       = ".1.3.6.1.2.1.17.2.5.0"

	// IF-MIB::ifStackStatus and IEEE8023-LAG-MIB dot3adAggPortSelectedAggID.
	oidIfStackStatus            = ".1.3.6.1.2.1.31.1.2.1.3"
	oidDot3adAggPortSelectedAgg = ".1.2.840.10006.300.43.1.2.1.1.12"

	defaultMaxL2VLANEntries = 4096
	defaultMaxL2STPEntries  = 4096
	defaultMaxL2ARPEntries  = 2048
	defaultMaxL2FDBEntries  = 4096
	defaultMaxL2LAGEntries  = 1024
)

// VLANEntry is a persisted Q-BRIDGE-MIB VLAN snapshot row.
type VLANEntry struct {
	VLANID        int32    `json:"vlan_id"`
	Name          string   `json:"name"`
	Status        string   `json:"status"`
	TaggedPorts   []string `json:"tagged_ports"`
	UntaggedPorts []string `json:"untagged_ports"`
	UniqueMACs    int      `json:"unique_mac_count"`
}

// STPPortEntry is a persisted BRIDGE-MIB STP port snapshot row.
type STPPortEntry struct {
	InstanceID       int32  `json:"instance_id"`
	IfIndex          int32  `json:"if_index,omitempty"`
	IfName           string `json:"if_name"`
	BridgePort       int32  `json:"bridge_port,omitempty"`
	PortRole         string `json:"port_role"`
	PortState        string `json:"port_state"`
	PathCost         int32  `json:"path_cost,omitempty"`
	Priority         int32  `json:"priority,omitempty"`
	DesignatedRoot   string `json:"designated_root,omitempty"`
	DesignatedBridge string `json:"designated_bridge,omitempty"`
	IsRootBridge     bool   `json:"is_root_bridge"`
}

// ARPEntry is a persisted IP-MIB ARP/NDP cache snapshot row.
type ARPEntry struct {
	VRF        string `json:"vrf"`
	IPAddress  string `json:"ip_address"`
	IPVersion  int    `json:"ip_version"`
	MACAddress string `json:"mac_address"`
	IfIndex    int32  `json:"if_index,omitempty"`
	IfName     string `json:"if_name,omitempty"`
	VLANID     int32  `json:"vlan_id,omitempty"`
	EntryType  string `json:"entry_type"`
}

// FDBEntry is a persisted dot1dTpFdb / dot1qTpFdb MAC table snapshot row.
type FDBEntry struct {
	VLANID      int32  `json:"vlan_id"`
	MACAddress  string `json:"mac_address"`
	IfIndex     int32  `json:"if_index,omitempty"`
	IfName      string `json:"if_name"`
	BridgePort  int32  `json:"bridge_port,omitempty"`
	EntryStatus string `json:"entry_status"`
}

// LAGMemberEntry represents one member interface bound to a LAG/Port-Channel.
type LAGMemberEntry struct {
	LAGIfIndex    int32  `json:"lag_if_index,omitempty"`
	LAGIfName     string `json:"lag_if_name"`
	MemberIfIndex int32  `json:"member_if_index,omitempty"`
	MemberIfName  string `json:"member_if_name"`
	LACPState     string `json:"lacp_state"`
	OperState     string `json:"oper_state"`
	Source        string `json:"source"`
}

// L2InventorySnapshot is a bounded, generation-tagged L2 switching snapshot
// for one polled device. When Truncated flags any table (or Complete is false),
// downstream TTL pruning MUST skip evicting rows for that table.
type L2InventorySnapshot struct {
	DeviceUID  string           `json:"device_uid"`
	TargetIP   string           `json:"target_ip"`
	Generation int64            `json:"generation"`
	ObservedAt time.Time        `json:"observed_at"`
	Complete   bool             `json:"complete"`
	Truncated  map[string]bool  `json:"truncated,omitempty"`
	VLANs      []VLANEntry      `json:"vlans"`
	STPPorts   []STPPortEntry   `json:"stp_ports"`
	ARPEntries []ARPEntry       `json:"arp_entries"`
	FDBEntries []FDBEntry       `json:"fdb_entries"`
	LAGMembers []LAGMemberEntry `json:"lag_members"`
}

// L2InventoryPublisher is an optional Publisher extension for persisting
// device L2 switching inventory snapshots (VLAN, STP, ARP/NDP, FDB, LAG).
type L2InventoryPublisher interface {
	PublishL2Inventory(ctx context.Context, snapshot *L2InventorySnapshot) error
}

// stpPortStateName maps RFC 4188 dot1dStpPortState integers to canonical names.
func stpPortStateName(state int32) string {
	switch state {
	case 1:
		return "disabled"
	case 2:
		return "blocking"
	case 3:
		return "listening"
	case 4:
		return "learning"
	case 5:
		return "forwarding"
	case 6:
		return "broken"
	default:
		return "unknown"
	}
}

// decodePortBitmap returns 1-indexed bridge port numbers set in a Q-BRIDGE-MIB
// PortList OCTET STRING (MSB of byte 0 is port 1).
func decodePortBitmap(raw []byte) []int32 {
	if len(raw) == 0 {
		return nil
	}
	ports := make([]int32, 0)
	for byteIdx, b := range raw {
		for bit := 0; bit < 8; bit++ {
			if (b & (0x80 >> bit)) != 0 {
				ports = append(ports, safeInt32(byteIdx*8+bit+1))
			}
		}
	}
	return ports
}

// parseIfStackOID extracts (higherIfIndex, lowerIfIndex) from an
// IF-MIB::ifStackStatus.<higher>.<lower> OID.
func parseIfStackOID(oid string) (int32, int32, bool) {
	baseParts := strings.Split(strings.TrimPrefix(oidIfStackStatus, "."), ".")
	parts := strings.Split(strings.TrimPrefix(oid, "."), ".")
	if len(parts) < len(baseParts)+2 {
		return 0, 0, false
	}
	higher, err := strconv.ParseInt(parts[len(baseParts)], 10, 32)
	if err != nil || higher <= 0 {
		return 0, 0, false
	}
	lower, err := strconv.ParseInt(parts[len(baseParts)+1], 10, 32)
	if err != nil || lower <= 0 {
		return 0, 0, false
	}
	return int32(higher), int32(lower), true
}

// parseDot3adAggPortOID extracts member ifIndex from
// IEEE8023-LAG-MIB::dot3adAggPortSelectedAggID.<ifIndex>.
func parseDot3adAggPortOID(oid string) (int32, bool) {
	baseParts := strings.Split(strings.TrimPrefix(oidDot3adAggPortSelectedAgg, "."), ".")
	parts := strings.Split(strings.TrimPrefix(oid, "."), ".")
	if len(parts) < len(baseParts)+1 {
		return 0, false
	}
	ifIdx, err := strconv.ParseInt(parts[len(baseParts)], 10, 32)
	if err != nil || ifIdx <= 0 {
		return 0, false
	}
	return int32(ifIdx), true
}

// extractLAGMembersFromPDUs resolves LAG membership from IEEE8023-LAG-MIB
// (preferred) and IF-MIB::ifStackTable PDUs.
func extractLAGMembersFromPDUs(
	ifNames map[int32]string,
	dot3adPDUs []gosnmp.SnmpPDU,
	ifStackPDUs []gosnmp.SnmpPDU,
) []LAGMemberEntry {
	seen := make(map[string]struct{})
	members := make([]LAGMemberEntry, 0)

	resolveName := func(ifIndex int32) string {
		if name, ok := ifNames[ifIndex]; ok && strings.TrimSpace(name) != "" {
			return strings.TrimSpace(name)
		}
		return "ifIndex-" + strconv.Itoa(int(ifIndex))
	}

	add := func(lagIdx, memberIdx int32, source string) {
		if lagIdx <= 0 || memberIdx <= 0 || lagIdx == memberIdx {
			return
		}
		lagName := resolveName(lagIdx)
		memberName := resolveName(memberIdx)
		key := lagName + "|" + memberName
		if _, exists := seen[key]; exists {
			return
		}
		seen[key] = struct{}{}
		members = append(members, LAGMemberEntry{
			LAGIfIndex:    lagIdx,
			LAGIfName:     lagName,
			MemberIfIndex: memberIdx,
			MemberIfName:  memberName,
			LACPState:     "selected",
			OperState:     "up",
			Source:        source,
		})
	}

	for _, pdu := range dot3adPDUs {
		memberIdx, ok := parseDot3adAggPortOID(pdu.Name)
		if !ok {
			continue
		}
		lagIdx, ok := pduToInt32(pdu)
		if ok && lagIdx > 0 {
			add(lagIdx, memberIdx, "dot3ad")
		}
	}

	for _, pdu := range ifStackPDUs {
		status, ok := pduToInt32(pdu)
		if !ok || status != 1 { // active(1)
			continue
		}
		higher, lower, ok := parseIfStackOID(pdu.Name)
		if !ok {
			continue
		}
		lagName := strings.ToLower(resolveName(higher))
		if strings.Contains(lagName, "port-channel") ||
			strings.HasPrefix(lagName, "po") ||
			strings.HasPrefix(lagName, "ae") ||
			strings.HasPrefix(lagName, "lag") ||
			strings.HasPrefix(lagName, "bond") {
			add(higher, lower, "ifStackTable")
		}
	}

	sort.Slice(members, func(i, j int) bool {
		if members[i].LAGIfName != members[j].LAGIfName {
			return members[i].LAGIfName < members[j].LAGIfName
		}
		return members[i].MemberIfName < members[j].MemberIfName
	})

	return members
}

func pduToInt32(pdu gosnmp.SnmpPDU) (int32, bool) {
	switch v := pdu.Value.(type) {
	case int:
		return safeInt32(v), true
	case int32:
		return v, true
	case int64:
		return int32(v), true
	case uint:
		return safeInt32(int(v)), true
	case uint32:
		return int32(v), true
	case uint64:
		return int32(v), true
	default:
		return 0, false
	}
}

func (e *DiscoveryEngine) collectAndPublishL2Snapshot(
	job *DiscoveryJob, client *gosnmp.GoSNMP, targetIP string,
) {
	pub, ok := e.publisher.(L2InventoryPublisher)
	if !ok || pub == nil || client == nil || job == nil {
		return
	}

	deviceUID := e.lookupLocalDeviceID(job, targetIP)
	if deviceUID == "" {
		return
	}

	ifNames := e.knownInterfaceNamesByIndex(job, deviceUID)
	bridgeToIf := e.collectBridgePortIfIndexMap(client)

	resolvePortName := func(bridgePort int32) (int32, string) {
		ifIdx := bridgeToIf[bridgePort]
		if ifIdx <= 0 {
			ifIdx = bridgePort
		}
		if name, found := ifNames[ifIdx]; found && name != "" {
			return ifIdx, name
		}
		return ifIdx, "port-" + strconv.Itoa(int(bridgePort))
	}

	// Collect FDB entries and unique MAC counts per VLAN.
	rawFDB := e.dot1dFDBEntriesFromPDUs(collectFDBPDUs(client, oidDot1dTpFdbPort))
	rawFDB = append(rawFDB, e.dot1qFDBEntriesFromPDUs(collectFDBPDUs(client, oidDot1qTpFdbPort))...)

	truncated := make(map[string]bool)
	fdbEntries := make([]FDBEntry, 0, len(rawFDB))
	vlanMACSets := make(map[int32]map[string]struct{})
	for _, entry := range rawFDB {
		mac := NormalizeMAC(entry.mac)
		if mac == "" {
			continue
		}
		ifIdx, ifName := resolvePortName(entry.bridgePort)
		if entry.vlanID > 0 {
			if vlanMACSets[entry.vlanID] == nil {
				vlanMACSets[entry.vlanID] = make(map[string]struct{})
			}
			vlanMACSets[entry.vlanID][mac] = struct{}{}
		}
		if len(fdbEntries) >= defaultMaxL2FDBEntries {
			truncated["fdb_entries"] = true
			continue
		}
		fdbEntries = append(fdbEntries, FDBEntry{
			VLANID:      entry.vlanID,
			MACAddress:  mac,
			IfIndex:     ifIdx,
			IfName:      ifName,
			BridgePort:  entry.bridgePort,
			EntryStatus: "learned",
		})
	}

	// Collect VLAN names and tagged/untagged membership.
	vlanMap := make(map[int32]*VLANEntry)
	ensureVLAN := func(vid int32) *VLANEntry {
		v, exists := vlanMap[vid]
		if !exists {
			v = &VLANEntry{VLANID: vid, Status: "active"}
			vlanMap[vid] = v
		}
		return v
	}

	_ = client.BulkWalk(oidDot1qVlanStaticName, func(pdu gosnmp.SnmpPDU) error {
		if vid, ok := parseVLANIDFromOID(pdu.Name); ok && vid > 0 {
			if name, ok := snmpStringValue(pdu); ok {
				ensureVLAN(vid).Name = strings.TrimSpace(name)
			}
		}
		return nil
	})

	egressByVLAN := make(map[int32][]string)
	untaggedByVLAN := make(map[int32][]string)
	_ = client.BulkWalk(oidDot1qVlanStaticEgress, func(pdu gosnmp.SnmpPDU) error {
		vid, ok := parseVLANIDFromOID(pdu.Name)
		if !ok || vid <= 0 {
			return nil
		}
		raw, ok := pdu.Value.([]byte)
		if !ok {
			return nil
		}
		for _, bp := range decodePortBitmap(raw) {
			_, name := resolvePortName(bp)
			egressByVLAN[vid] = append(egressByVLAN[vid], name)
		}
		ensureVLAN(vid)
		return nil
	})
	_ = client.BulkWalk(oidDot1qVlanStaticUntagged, func(pdu gosnmp.SnmpPDU) error {
		vid, ok := parseVLANIDFromOID(pdu.Name)
		if !ok || vid <= 0 {
			return nil
		}
		raw, ok := pdu.Value.([]byte)
		if !ok {
			return nil
		}
		for _, bp := range decodePortBitmap(raw) {
			_, name := resolvePortName(bp)
			untaggedByVLAN[vid] = append(untaggedByVLAN[vid], name)
		}
		ensureVLAN(vid)
		return nil
	})

	vlans := make([]VLANEntry, 0, len(vlanMap))
	for vid, v := range vlanMap {
		if len(vlans) >= defaultMaxL2VLANEntries {
			truncated["vlans"] = true
			break
		}
		untaggedSet := make(map[string]struct{}, len(untaggedByVLAN[vid]))
		for _, p := range untaggedByVLAN[vid] {
			untaggedSet[p] = struct{}{}
		}
		v.UntaggedPorts = untaggedByVLAN[vid]
		for _, p := range egressByVLAN[vid] {
			if _, isUntagged := untaggedSet[p]; !isUntagged {
				v.TaggedPorts = append(v.TaggedPorts, p)
			}
		}
		v.UniqueMACs = len(vlanMACSets[vid])
		vlans = append(vlans, *v)
	}
	sort.Slice(vlans, func(i, j int) bool { return vlans[i].VLANID < vlans[j].VLANID })

	// Collect STP ports.
	stpByPort := make(map[int32]*STPPortEntry)
	ensureSTP := func(bp int32) *STPPortEntry {
		s, exists := stpByPort[bp]
		if !exists {
			ifIdx, ifName := resolvePortName(bp)
			s = &STPPortEntry{
				InstanceID: 0,
				IfIndex:    ifIdx,
				IfName:     ifName,
				BridgePort: bp,
				PortRole:   "unknown",
				PortState:  "unknown",
			}
			stpByPort[bp] = s
		}
		return s
	}

	_ = client.BulkWalk(oidDot1dStpPortState, func(pdu gosnmp.SnmpPDU) error {
		if bp, ok := parseVLANIDFromOID(pdu.Name); ok && bp > 0 {
			if val, ok := pduToInt32(pdu); ok {
				ensureSTP(bp).PortState = stpPortStateName(val)
			}
		}
		return nil
	})
	_ = client.BulkWalk(oidDot1dStpPortPathCost, func(pdu gosnmp.SnmpPDU) error {
		if bp, ok := parseVLANIDFromOID(pdu.Name); ok && bp > 0 {
			if val, ok := pduToInt32(pdu); ok {
				ensureSTP(bp).PathCost = val
			}
		}
		return nil
	})
	_ = client.BulkWalk(oidDot1dStpPortPriority, func(pdu gosnmp.SnmpPDU) error {
		if bp, ok := parseVLANIDFromOID(pdu.Name); ok && bp > 0 {
			if val, ok := pduToInt32(pdu); ok {
				ensureSTP(bp).Priority = val
			}
		}
		return nil
	})

	stpPorts := make([]STPPortEntry, 0, len(stpByPort))
	for _, s := range stpByPort {
		if len(stpPorts) >= defaultMaxL2STPEntries {
			truncated["stp_ports"] = true
			break
		}
		stpPorts = append(stpPorts, *s)
	}
	sort.Slice(stpPorts, func(i, j int) bool { return stpPorts[i].BridgePort < stpPorts[j].BridgePort })

	// Collect ARP/NDP entries.
	arpEntries := make([]ARPEntry, 0)
	_ = client.BulkWalk(oidIPToMediaPhys, func(pdu gosnmp.SnmpPDU) error {
		ifIdx, ip, ok := parseIPToMediaSuffix(pdu.Name)
		if !ok || ip == "" {
			return nil
		}
		raw, ok := pdu.Value.([]byte)
		if !ok || len(raw) == 0 {
			return nil
		}
		mac := NormalizeMAC(formatMACAddress(raw))
		if mac == "" {
			return nil
		}
		if len(arpEntries) >= defaultMaxL2ARPEntries {
			truncated["arp_entries"] = true
			return nil
		}
		arpEntries = append(arpEntries, ARPEntry{
			VRF:        "default",
			IPAddress:  ip,
			IPVersion:  4,
			MACAddress: mac,
			IfIndex:    ifIdx,
			IfName:     ifNames[ifIdx],
			EntryType:  "dynamic",
		})
		return nil
	})

	// Collect LAG membership via IEEE8023-LAG-MIB + IF-MIB::ifStackTable.
	dot3adPDUs := collectFDBPDUs(client, oidDot3adAggPortSelectedAgg)
	ifStackPDUs := collectFDBPDUs(client, oidIfStackStatus)
	lagMembers := extractLAGMembersFromPDUs(ifNames, dot3adPDUs, ifStackPDUs)
	if len(lagMembers) > defaultMaxL2LAGEntries {
		lagMembers = lagMembers[:defaultMaxL2LAGEntries]
		truncated["lag_members"] = true
	}

	snapshot := &L2InventorySnapshot{
		DeviceUID:  deviceUID,
		TargetIP:   targetIP,
		Generation: time.Now().UnixNano(),
		ObservedAt: time.Now().UTC(),
		Complete:   len(truncated) == 0,
		Truncated:  truncated,
		VLANs:      vlans,
		STPPorts:   stpPorts,
		ARPEntries: arpEntries,
		FDBEntries: fdbEntries,
		LAGMembers: lagMembers,
	}

	if err := pub.PublishL2Inventory(job.ctx, snapshot); err != nil {
		e.logger.Debug().Str("job_id", job.ID).Str("target_ip", targetIP).Err(err).
			Msg("Failed to publish L2 inventory snapshot")
	}
}

func (e *DiscoveryEngine) knownInterfaceNamesByIndex(job *DiscoveryJob, deviceUID string) map[int32]string {
	out := make(map[int32]string)
	if job == nil || job.Results == nil {
		return out
	}
	job.mu.RLock()
	defer job.mu.RUnlock()
	for _, iface := range job.Results.Interfaces {
		if iface == nil || iface.DeviceID != deviceUID || iface.IfIndex <= 0 {
			continue
		}
		name := strings.TrimSpace(iface.IfName)
		if name == "" {
			name = strings.TrimSpace(iface.IfDescr)
		}
		if name != "" {
			out[iface.IfIndex] = name
		}
	}
	return out
}
