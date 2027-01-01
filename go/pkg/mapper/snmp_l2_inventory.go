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
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/gosnmp/gosnmp"
)

const (
	snmpEnumOther     = "other"
	snmpStateUnknown  = "unknown"
	snmpStateDisabled = "disabled"
	snmpStateActive   = "active"
	snmpStateDown     = "down"
)

const (
	// Q-BRIDGE-MIB static VLAN name, membership, and status OIDs.
	oidDot1qVlanStaticName      = ".1.3.6.1.2.1.17.7.1.4.3.1.1"
	oidDot1qVlanStaticRowStatus = ".1.3.6.1.2.1.17.7.1.4.3.1.5"

	// BRIDGE-MIB / Q-BRIDGE-MIB FDB status OIDs.
	oidDot1dTpFdbStatus = ".1.3.6.1.2.1.17.4.3.1.3"
	oidDot1qTpFdbStatus = ".1.3.6.1.2.1.17.7.1.2.2.1.3"

	// BRIDGE-MIB STP port table and root bridge OIDs.
	oidDot1dStpPortPriority         = ".1.3.6.1.2.1.17.2.15.1.2"
	oidDot1dStpPortPathCost         = ".1.3.6.1.2.1.17.2.15.1.5"
	oidDot1dStpPortDesignatedRoot   = ".1.3.6.1.2.1.17.2.15.1.6"
	oidDot1dStpPortDesignatedBridge = ".1.3.6.1.2.1.17.2.15.1.8"
	oidDot1dStpDesignatedRoot       = ".1.3.6.1.2.1.17.2.5.0"

	// IP-MIB ARP/NDP entry type OIDs.
	oidIPToMediaType    = ".1.3.6.1.2.1.4.22.1.4"
	oidIPToPhysicalType = ".1.3.6.1.2.1.4.35.1.6"

	// IF-MIB::ifStackStatus and IEEE8023-LAG-MIB dot3ad OIDs.
	oidIfStackStatus              = ".1.3.6.1.2.1.31.1.2.1.3"
	oidDot3adAggPortSelectedAgg   = ".1.2.840.10006.300.43.1.2.1.1.12"
	oidDot3adAggPortActorOperStat = ".1.2.840.10006.300.43.1.2.1.1.20"

	defaultMaxL2VLANEntries = 4096
	defaultMaxL2STPEntries  = 4096
	defaultMaxL2ARPEntries  = 2048
	defaultMaxL2FDBEntries  = 4096
	defaultMaxL2LAGEntries  = 1024
)

var errWalkCapReached = errors.New("l2 walk cap reached")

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
// for one polled device. When Truncated or FailedTables flags any table (or
// Complete is false), downstream TTL pruning MUST skip evicting rows for that table.
type L2InventorySnapshot struct {
	DeviceUID       string           `json:"device_uid"`
	TargetIP        string           `json:"target_ip"`
	Generation      int64            `json:"generation"`
	ObservedAt      time.Time        `json:"observed_at"`
	Complete        bool             `json:"complete"`
	CompletedTables []string         `json:"completed_tables,omitempty"`
	Truncated       map[string]bool  `json:"truncated,omitempty"`
	FailedTables    map[string]bool  `json:"failed_tables,omitempty"`
	VLANs           []VLANEntry      `json:"vlans"`
	STPPorts        []STPPortEntry   `json:"stp_ports"`
	ARPEntries      []ARPEntry       `json:"arp_entries"`
	FDBEntries      []FDBEntry       `json:"fdb_entries"`
	LAGMembers      []LAGMemberEntry `json:"lag_members"`
}

// L2InventoryPublisher is an optional Publisher extension for persisting
// device L2 switching inventory snapshots (VLAN, STP, ARP/NDP, FDB, LAG).
type L2InventoryPublisher interface {
	PublishL2Inventory(ctx context.Context, snapshot *L2InventorySnapshot) error
}

// canonicalizeMAC formats a MAC address as lowercase colon-delimited hex
// (aa:bb:cc:dd:ee:ff) so mapper, core, and SRQL agree on one representation.
func canonicalizeMAC(raw string) string {
	norm := NormalizeMAC(raw)
	if len(norm) != 12 {
		return ""
	}
	return norm[0:2] + ":" + norm[2:4] + ":" + norm[4:6] + ":" +
		norm[6:8] + ":" + norm[8:10] + ":" + norm[10:12]
}

// stpPortStateName maps RFC 4188 dot1dStpPortState integers to canonical names.
func stpPortStateName(state int32) string {
	switch state {
	case 1:
		return snmpStateDisabled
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
		return snmpStateUnknown
	}
}

func fdbStatusName(status int32) string {
	switch status {
	case 1:
		return snmpEnumOther
	case 2:
		return "invalid"
	case 3:
		return "learned"
	case 4:
		return "self"
	case 5:
		return "mgmt"
	default:
		return snmpStateUnknown
	}
}

func vlanRowStatusName(status int32) string {
	switch status {
	case 1:
		return snmpStateActive
	case 2:
		return "suspended"
	case 3:
		return "not_ready"
	default:
		return snmpStateUnknown
	}
}

func arpEntryTypeName(entryType int32) string {
	switch entryType {
	case 1:
		return snmpEnumOther
	case 2:
		return "invalid"
	case 3:
		return "dynamic"
	case 4:
		return "static"
	case 5:
		return "local"
	default:
		return snmpStateUnknown
	}
}

func ifOperStatusName(status int32) string {
	switch status {
	case 1:
		return "up"
	case 2:
		return snmpStateDown
	case 3:
		return "testing"
	case 5:
		return "dormant"
	case 6:
		return "not_present"
	case 7:
		return "lower_layer_down"
	default:
		return snmpStateUnknown
	}
}

func lacpOperStateName(raw []byte) string {
	if len(raw) == 0 {
		return snmpStateUnknown
	}
	bits := raw[0]
	// IEEE 802.3ad LacpState BITS (MSB = bit 0):
	// bit 3 (0x10) = synchronization, bit 4 (0x08) = collecting, bit 5 (0x04) = distributing
	sync := (bits & 0x10) != 0
	collecting := (bits & 0x08) != 0
	distributing := (bits & 0x04) != 0
	switch {
	case sync && collecting && distributing:
		return snmpStateActive
	case sync:
		return "selected"
	case bits != 0:
		return "standby"
	default:
		return "detached"
	}
}

func formatBridgeID(raw []byte) string {
	if len(raw) == 0 {
		return ""
	}
	if len(raw) == 8 {
		priority := int(raw[0])<<8 | int(raw[1])
		return fmt.Sprintf("%d:%s", priority, formatMACAddress(raw[2:8]))
	}
	return strings.ToLower(hex.EncodeToString(raw))
}

func bridgeIDMatchesMAC(bridgeID string, bridgeMAC string) bool {
	if bridgeID == "" || bridgeMAC == "" {
		return false
	}
	canonMAC := canonicalizeMAC(bridgeMAC)
	if canonMAC == "" {
		return false
	}
	return strings.HasSuffix(strings.ToLower(bridgeID), canonMAC)
}

func deriveSTPPortRole(portState, designatedRoot, designatedBridge, switchBridgeID, switchBridgeMAC string) string {
	if portState == snmpStateDisabled {
		return snmpStateDisabled
	}
	if designatedBridge == "" && designatedRoot == "" {
		return snmpStateUnknown
	}
	localIsDesignated := (switchBridgeID != "" && strings.EqualFold(designatedBridge, switchBridgeID)) ||
		bridgeIDMatchesMAC(designatedBridge, switchBridgeMAC)
	if localIsDesignated {
		return "designated"
	}
	switch portState {
	case "forwarding", "learning", "listening":
		return "root"
	case "blocking":
		return "alternate"
	default:
		return snmpStateUnknown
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

// parseIPToPhysicalEntry decodes IP-MIB::ipNetToPhysical* OID indices for both
// IPv4 (inetAddressType = 1) and IPv6 (inetAddressType = 2).
func parseIPToPhysicalEntry(oidName, baseOID string) (int32, string, int, bool) {
	parts := strings.Split(strings.TrimPrefix(oidName, "."), ".")
	baseParts := strings.Split(strings.TrimPrefix(baseOID, "."), ".")
	if len(parts) < len(baseParts)+3 {
		return 0, "", 0, false
	}

	idxOffset := len(baseParts)
	ifIndexVal, err := strconv.ParseInt(parts[idxOffset], 10, 32)
	if err != nil || ifIndexVal <= 0 {
		return 0, "", 0, false
	}

	addrType, err := strconv.Atoi(parts[idxOffset+1])
	if err != nil {
		return 0, "", 0, false
	}

	rest := parts[idxOffset+2:]
	switch addrType {
	case 1:
		var octets []string
		switch {
		case len(rest) == 4:
			octets = rest
		case len(rest) >= 5:
			addrLen, lenErr := strconv.Atoi(rest[0])
			if lenErr != nil || addrLen != 4 {
				return 0, "", 0, false
			}
			octets = rest[1:5]
		default:
			return 0, "", 0, false
		}
		buf := make([]byte, 4)
		for i := 0; i < 4; i++ {
			v, convErr := strconv.Atoi(octets[i])
			if convErr != nil || v < 0 || v > 255 {
				return 0, "", 0, false
			}
			buf[i] = byte(v)
		}
		return int32(ifIndexVal), net.IP(buf).String(), 4, true

	case 2:
		var octets []string
		switch {
		case len(rest) == 16:
			octets = rest
		case len(rest) >= 17:
			addrLen, lenErr := strconv.Atoi(rest[0])
			if lenErr != nil || addrLen != 16 {
				return 0, "", 0, false
			}
			octets = rest[1:17]
		default:
			return 0, "", 0, false
		}
		buf := make([]byte, 16)
		for i := 0; i < 16; i++ {
			v, convErr := strconv.Atoi(octets[i])
			if convErr != nil || v < 0 || v > 255 {
				return 0, "", 0, false
			}
			buf[i] = byte(v)
		}
		return int32(ifIndexVal), net.IP(buf).String(), 6, true

	default:
		return 0, "", 0, false
	}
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
// IEEE8023-LAG-MIB::dot3adAggPortSelectedAggID.<ifIndex> or sibling port columns.
func parseDot3adAggPortOID(oid string) (int32, bool) {
	return parseDot3adPortIndexFromBase(oid, oidDot3adAggPortSelectedAgg)
}

func parseDot3adPortIndexFromBase(oid, base string) (int32, bool) {
	baseParts := strings.Split(strings.TrimPrefix(base, "."), ".")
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

// extractLAGMembersWithState resolves LAG membership from IEEE8023-LAG-MIB
// (preferred) and IF-MIB::ifStackTable PDUs, using observed interface oper
// status and LACP actor state rather than inventing "up"/"selected".
func extractLAGMembersWithState(
	ifNames map[int32]string,
	ifOperStates map[int32]string,
	lacpStates map[int32]string,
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

	resolveOper := func(ifIndex int32) string {
		if state, ok := ifOperStates[ifIndex]; ok && state != "" {
			return state
		}
		return snmpStateUnknown
	}

	resolveLACP := func(ifIndex int32) string {
		if state, ok := lacpStates[ifIndex]; ok && state != "" {
			return state
		}
		return snmpStateUnknown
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
			LACPState:     resolveLACP(memberIdx),
			OperState:     resolveOper(memberIdx),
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
		if !ok || status != 1 {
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

func boundedBulkWalk(client *gosnmp.GoSNMP, rootOID string, fn func(gosnmp.SnmpPDU) error) (bool, error) {
	err := client.BulkWalk(rootOID, fn)
	if errors.Is(err, errWalkCapReached) {
		return true, nil
	}
	return false, err
}

func boundedCollectPDUs(client *gosnmp.GoSNMP, rootOID string, maxEntries int) ([]gosnmp.SnmpPDU, bool, error) {
	pdus := make([]gosnmp.SnmpPDU, 0)
	truncated, err := boundedBulkWalk(client, rootOID, func(pdu gosnmp.SnmpPDU) error {
		if maxEntries > 0 && len(pdus) >= maxEntries {
			return errWalkCapReached
		}
		pdus = append(pdus, pdu)
		return nil
	})
	return pdus, truncated, err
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
	ifOperStates := e.knownInterfaceOperStatusByIndex(job, deviceUID)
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

	truncated := make(map[string]bool)
	failedTables := make(map[string]bool)

	fdbEntries, vlanMACSets := e.collectL2FDB(client, resolvePortName, truncated, failedTables)
	vlans := collectL2VLANs(client, resolvePortName, vlanMACSets, truncated, failedTables)
	stpPorts := collectL2STPPorts(client, resolvePortName, truncated, failedTables)
	arpEntries := collectL2ARPEntries(client, ifNames, truncated, failedTables)

	// Collect LAG membership via bounded walks + observed oper/LACP states.
	lacpStates := make(map[int32]string)
	_, _ = boundedBulkWalk(client, oidDot3adAggPortActorOperStat, func(pdu gosnmp.SnmpPDU) error {
		if len(lacpStates) >= defaultMaxL2LAGEntries*2 {
			return errWalkCapReached
		}
		if memberIdx, ok := parseDot3adPortIndexFromBase(pdu.Name, oidDot3adAggPortActorOperStat); ok {
			if raw, ok := pdu.Value.([]byte); ok {
				lacpStates[memberIdx] = lacpOperStateName(raw)
			}
		}
		return nil
	})
	dot3adPDUs, d3Trunc, d3Err := boundedCollectPDUs(client, oidDot3adAggPortSelectedAgg, defaultMaxL2LAGEntries)
	ifStackPDUs, isTrunc, isErr := boundedCollectPDUs(client, oidIfStackStatus, defaultMaxL2LAGEntries*4)
	recordL2TableStatus(
		"lag_members",
		truncated,
		failedTables,
		l2WalkStatus{truncated: d3Trunc, err: d3Err},
		l2WalkStatus{truncated: isTrunc, err: isErr},
	)
	lagMembers := extractLAGMembersWithState(ifNames, ifOperStates, lacpStates, dot3adPDUs, ifStackPDUs)
	if len(lagMembers) > defaultMaxL2LAGEntries {
		lagMembers = lagMembers[:defaultMaxL2LAGEntries]
		truncated["lag_members"] = true
	}

	var ctxErr error
	if job.ctx != nil {
		ctxErr = job.ctx.Err()
	}
	completedTables, allComplete := buildL2CompletedTables(ctxErr, truncated, failedTables)

	snapshot := &L2InventorySnapshot{
		DeviceUID:       deviceUID,
		TargetIP:        targetIP,
		Generation:      time.Now().UnixNano(),
		ObservedAt:      time.Now().UTC(),
		Complete:        allComplete,
		CompletedTables: completedTables,
		Truncated:       truncated,
		FailedTables:    failedTables,
		VLANs:           vlans,
		STPPorts:        stpPorts,
		ARPEntries:      arpEntries,
		FDBEntries:      fdbEntries,
		LAGMembers:      lagMembers,
	}

	if err := pub.PublishL2Inventory(job.ctx, snapshot); err != nil {
		e.logger.Debug().Str("job_id", job.ID).Str("target_ip", targetIP).Err(err).
			Msg("Failed to publish L2 inventory snapshot")
	}
}

type l2WalkStatus struct {
	truncated bool
	err       error
}

func recordL2TableStatus(table string, truncated, failedTables map[string]bool, walks ...l2WalkStatus) {
	for _, w := range walks {
		if w.truncated {
			truncated[table] = true
		}
		if w.err != nil {
			failedTables[table] = true
		}
	}
}

func buildL2CompletedTables(ctxErr error, truncated, failedTables map[string]bool) ([]string, bool) {
	if ctxErr != nil {
		return []string{}, false
	}
	allTables := []string{"vlans", "stp_ports", "arp_entries", "fdb_entries", "lag_members"}
	completed := make([]string, 0, len(allTables))
	for _, t := range allTables {
		if !truncated[t] && !failedTables[t] {
			completed = append(completed, t)
		}
	}
	return completed, len(completed) == len(allTables)
}

func collectFDBStatuses(client *gosnmp.GoSNMP) map[string]string {
	fdbStatusByKey := make(map[string]string)
	_, _ = boundedBulkWalk(client, oidDot1dTpFdbStatus, func(pdu gosnmp.SnmpPDU) error {
		if len(fdbStatusByKey) >= defaultMaxL2FDBEntries*2 {
			return errWalkCapReached
		}
		if mac, ok := macFromFDBOIDWithBase(pdu.Name, oidDot1dTpFdbStatus); ok {
			if st, ok := pduToInt32(pdu); ok {
				fdbStatusByKey["0|"+canonicalizeMAC(mac)] = fdbStatusName(st)
			}
		}
		return nil
	})
	_, _ = boundedBulkWalk(client, oidDot1qTpFdbStatus, func(pdu gosnmp.SnmpPDU) error {
		if len(fdbStatusByKey) >= defaultMaxL2FDBEntries*2 {
			return errWalkCapReached
		}
		if mac, vid, ok := macFromDot1qFDBOIDWithBase(pdu.Name, oidDot1qTpFdbStatus); ok {
			if st, ok := pduToInt32(pdu); ok {
				fdbStatusByKey[strconv.Itoa(int(vid))+"|"+canonicalizeMAC(mac)] = fdbStatusName(st)
			}
		}
		return nil
	})

	return fdbStatusByKey
}

type bridgePortResolver func(int32) (int32, string)

func (e *DiscoveryEngine) collectL2FDB(
	client *gosnmp.GoSNMP, resolvePortName bridgePortResolver, truncated, failedTables map[string]bool,
) ([]FDBEntry, map[int32]map[string]struct{}) {
	fdbStatusByKey := collectFDBStatuses(client)
	fdbEntries := make([]FDBEntry, 0)
	vlanMACSets := make(map[int32]map[string]struct{})
	seenFDB := make(map[string]struct{})

	appendFDB := func(vlanID int32, rawMAC string, bridgePort int32) error {
		if bridgePort <= 0 {
			return nil
		}
		mac := canonicalizeMAC(rawMAC)
		if mac == "" {
			return nil
		}
		ifIdx, ifName := resolvePortName(bridgePort)
		dedupKey := fmt.Sprintf("%d|%s|%s", vlanID, mac, ifName)
		if _, exists := seenFDB[dedupKey]; exists {
			return nil
		}
		if len(fdbEntries) >= defaultMaxL2FDBEntries {
			return errWalkCapReached
		}
		seenFDB[dedupKey] = struct{}{}
		statusKey := strconv.Itoa(int(vlanID)) + "|" + mac
		entryStatus := fdbStatusByKey[statusKey]
		if entryStatus == "" {
			entryStatus = snmpStateUnknown
		}
		if vlanID > 0 && entryStatus == "learned" {
			if vlanMACSets[vlanID] == nil {
				vlanMACSets[vlanID] = make(map[string]struct{})
			}
			vlanMACSets[vlanID][mac] = struct{}{}
		}
		fdbEntries = append(fdbEntries, FDBEntry{
			VLANID:      vlanID,
			MACAddress:  mac,
			IfIndex:     ifIdx,
			IfName:      ifName,
			BridgePort:  bridgePort,
			EntryStatus: entryStatus,
		})
		return nil
	}

	d1Trunc, d1Err := boundedBulkWalk(client, oidDot1dTpFdbPort, func(pdu gosnmp.SnmpPDU) error {
		bp, ok := e.getInt32FromPDU(pdu, "dot1dTpFdbPort")
		if !ok || bp <= 0 {
			return nil
		}
		mac, ok := macFromFDBOID(pdu.Name)
		if !ok {
			return nil
		}
		return appendFDB(0, mac, bp)
	})
	q1Trunc, q1Err := boundedBulkWalk(client, oidDot1qTpFdbPort, func(pdu gosnmp.SnmpPDU) error {
		bp, ok := e.getInt32FromPDU(pdu, "dot1qTpFdbPort")
		if !ok || bp <= 0 {
			return nil
		}
		mac, vid, ok := macFromDot1qFDBOID(pdu.Name)
		if !ok {
			return nil
		}
		return appendFDB(vid, mac, bp)
	})
	recordL2TableStatus(
		"fdb_entries",
		truncated,
		failedTables,
		l2WalkStatus{truncated: d1Trunc, err: d1Err},
		l2WalkStatus{truncated: q1Trunc, err: q1Err},
	)

	return fdbEntries, vlanMACSets
}

func collectL2VLANs(
	client *gosnmp.GoSNMP, resolvePortName bridgePortResolver, vlanMACSets map[int32]map[string]struct{},
	truncated, failedTables map[string]bool,
) []VLANEntry {
	vlanMap := make(map[int32]*VLANEntry)
	ensureVLAN := func(vid int32) (*VLANEntry, error) {
		if v, exists := vlanMap[vid]; exists {
			return v, nil
		}
		if len(vlanMap) >= defaultMaxL2VLANEntries {
			return nil, errWalkCapReached
		}
		v := &VLANEntry{
			VLANID:        vid,
			Status:        snmpStateUnknown,
			TaggedPorts:   []string{},
			UntaggedPorts: []string{},
		}
		vlanMap[vid] = v
		return v, nil
	}

	vNameTrunc, vNameErr := boundedBulkWalk(client, oidDot1qVlanStaticName, func(pdu gosnmp.SnmpPDU) error {
		if vid, ok := parseVLANIDFromOID(pdu.Name); ok && vid > 0 {
			v, err := ensureVLAN(vid)
			if err != nil {
				return err
			}
			if name, ok := snmpStringValue(pdu); ok {
				v.Name = strings.TrimSpace(name)
			}
		}
		return nil
	})
	vRowTrunc, vRowErr := boundedBulkWalk(client, oidDot1qVlanStaticRowStatus, func(pdu gosnmp.SnmpPDU) error {
		if vid, ok := parseVLANIDFromOID(pdu.Name); ok && vid > 0 {
			v, err := ensureVLAN(vid)
			if err != nil {
				return err
			}
			if st, ok := pduToInt32(pdu); ok {
				v.Status = vlanRowStatusName(st)
			}
		}
		return nil
	})

	egressByVLAN := make(map[int32][]string)
	untaggedByVLAN := make(map[int32][]string)
	walkPorts := func(oid string, ports map[int32][]string) (bool, error) {
		return boundedBulkWalk(client, oid, func(pdu gosnmp.SnmpPDU) error {
			vid, ok := parseVLANIDFromOID(pdu.Name)
			if !ok || vid <= 0 {
				return nil
			}
			if _, err := ensureVLAN(vid); err != nil {
				return err
			}
			raw, ok := pdu.Value.([]byte)
			if !ok {
				return nil
			}
			for _, bp := range decodePortBitmap(raw) {
				_, name := resolvePortName(bp)
				ports[vid] = append(ports[vid], name)
			}
			return nil
		})
	}
	vEgrTrunc, vEgrErr := walkPorts(oidDot1qVlanStaticEgress, egressByVLAN)
	vUntTrunc, vUntErr := walkPorts(oidDot1qVlanStaticUntagged, untaggedByVLAN)
	recordL2TableStatus(
		"vlans",
		truncated,
		failedTables,
		l2WalkStatus{truncated: vNameTrunc, err: vNameErr},
		l2WalkStatus{truncated: vRowTrunc, err: vRowErr},
		l2WalkStatus{truncated: vEgrTrunc, err: vEgrErr},
		l2WalkStatus{truncated: vUntTrunc, err: vUntErr},
	)

	vlans := make([]VLANEntry, 0, len(vlanMap))
	for vid, v := range vlanMap {
		untagged := untaggedByVLAN[vid]
		if untagged == nil {
			untagged = []string{}
		}
		untaggedSet := make(map[string]struct{}, len(untagged))
		for _, p := range untagged {
			untaggedSet[p] = struct{}{}
		}
		tagged := make([]string, 0)
		for _, p := range egressByVLAN[vid] {
			if _, isUntagged := untaggedSet[p]; !isUntagged {
				tagged = append(tagged, p)
			}
		}
		v.UntaggedPorts = untagged
		v.TaggedPorts = tagged
		v.UniqueMACs = len(vlanMACSets[vid])
		vlans = append(vlans, *v)
	}
	sort.Slice(vlans, func(i, j int) bool { return vlans[i].VLANID < vlans[j].VLANID })

	return vlans
}

func collectBridgeIdentity(client *gosnmp.GoSNMP) (string, string) {
	switchDesignatedRoot := ""
	switchBridgeMAC := ""
	if pkt, getErr := client.Get([]string{oidDot1dStpDesignatedRoot, oidDot1dBaseBridgeAddress}); getErr == nil && pkt != nil {
		for _, v := range pkt.Variables {
			raw, ok := v.Value.([]byte)
			if !ok || len(raw) == 0 {
				continue
			}
			switch strings.TrimPrefix(v.Name, ".") {
			case strings.TrimPrefix(oidDot1dStpDesignatedRoot, "."):
				switchDesignatedRoot = formatBridgeID(raw)
			case strings.TrimPrefix(oidDot1dBaseBridgeAddress, "."):
				switchBridgeMAC = canonicalizeMAC(formatMACAddress(raw))
			}
		}
	}
	return switchDesignatedRoot, switchBridgeMAC
}

func collectL2STPPorts(
	client *gosnmp.GoSNMP, resolvePortName bridgePortResolver, truncated, failedTables map[string]bool,
) []STPPortEntry {
	switchDesignatedRoot, switchBridgeMAC := collectBridgeIdentity(client)
	switchIsRootBridge := bridgeIDMatchesMAC(switchDesignatedRoot, switchBridgeMAC)

	stpByPort := make(map[int32]*STPPortEntry)
	ensureSTP := func(bp int32) (*STPPortEntry, error) {
		if s, exists := stpByPort[bp]; exists {
			return s, nil
		}
		if len(stpByPort) >= defaultMaxL2STPEntries {
			return nil, errWalkCapReached
		}
		ifIdx, ifName := resolvePortName(bp)
		s := &STPPortEntry{
			InstanceID:     0,
			IfIndex:        ifIdx,
			IfName:         ifName,
			BridgePort:     bp,
			PortRole:       snmpStateUnknown,
			PortState:      snmpStateUnknown,
			DesignatedRoot: switchDesignatedRoot,
			IsRootBridge:   switchIsRootBridge,
		}
		stpByPort[bp] = s
		return s, nil
	}

	for _, oid := range []string{
		oidDot1dStpPortState, oidDot1dStpPortPathCost, oidDot1dStpPortPriority,
		oidDot1dStpPortDesignatedRoot, oidDot1dStpPortDesignatedBridge,
	} {
		capped, err := boundedBulkWalk(client, oid, func(pdu gosnmp.SnmpPDU) error {
			bp, ok := parseVLANIDFromOID(pdu.Name)
			if !ok || bp <= 0 {
				return nil
			}
			port, err := ensureSTP(bp)
			if err != nil {
				return err
			}
			switch oid {
			case oidDot1dStpPortState:
				if val, ok := pduToInt32(pdu); ok {
					port.PortState = stpPortStateName(val)
				}
			case oidDot1dStpPortPathCost:
				if val, ok := pduToInt32(pdu); ok {
					port.PathCost = val
				}
			case oidDot1dStpPortPriority:
				if val, ok := pduToInt32(pdu); ok {
					port.Priority = val
				}
			case oidDot1dStpPortDesignatedRoot:
				if raw, ok := pdu.Value.([]byte); ok && len(raw) > 0 {
					port.DesignatedRoot = formatBridgeID(raw)
				}
			case oidDot1dStpPortDesignatedBridge:
				if raw, ok := pdu.Value.([]byte); ok && len(raw) > 0 {
					port.DesignatedBridge = formatBridgeID(raw)
				}
			}
			return nil
		})
		if capped {
			truncated["stp_ports"] = true
		}
		if err != nil {
			failedTables["stp_ports"] = true
		}
	}

	stpPorts := make([]STPPortEntry, 0, len(stpByPort))
	for _, s := range stpByPort {
		if bridgeIDMatchesMAC(s.DesignatedRoot, switchBridgeMAC) {
			s.IsRootBridge = true
		}
		s.PortRole = deriveSTPPortRole(
			s.PortState,
			s.DesignatedRoot,
			s.DesignatedBridge,
			switchDesignatedRoot,
			switchBridgeMAC,
		)
		stpPorts = append(stpPorts, *s)
	}
	sort.Slice(stpPorts, func(i, j int) bool { return stpPorts[i].BridgePort < stpPorts[j].BridgePort })

	return stpPorts
}

func collectL2ARPEntries(
	client *gosnmp.GoSNMP, ifNames map[int32]string, truncated, failedTables map[string]bool,
) []ARPEntry {
	arpTypeByKey := make(map[string]string)
	_, _ = boundedBulkWalk(client, oidIPToMediaType, func(pdu gosnmp.SnmpPDU) error {
		if len(arpTypeByKey) >= defaultMaxL2ARPEntries*2 {
			return errWalkCapReached
		}
		if _, ip, ok := parseIPToMediaSuffixWithBase(pdu.Name, oidIPToMediaType); ok && ip != "" {
			if st, ok := pduToInt32(pdu); ok {
				arpTypeByKey[ip] = arpEntryTypeName(st)
			}
		}
		return nil
	})
	_, _ = boundedBulkWalk(client, oidIPToPhysicalType, func(pdu gosnmp.SnmpPDU) error {
		if len(arpTypeByKey) >= defaultMaxL2ARPEntries*2 {
			return errWalkCapReached
		}
		if _, ip, _, ok := parseIPToPhysicalEntry(pdu.Name, oidIPToPhysicalType); ok && ip != "" {
			if st, ok := pduToInt32(pdu); ok {
				arpTypeByKey[ip] = arpEntryTypeName(st)
			}
		}
		return nil
	})

	arpEntries := make([]ARPEntry, 0)
	seenARP := make(map[string]struct{})
	appendARP := func(ifIdx int32, ip string, ipVersion int, rawMAC []byte) error {
		if ip == "" || len(rawMAC) == 0 {
			return nil
		}
		mac := canonicalizeMAC(formatMACAddress(rawMAC))
		if mac == "" {
			return nil
		}
		if _, exists := seenARP[ip]; exists {
			return nil
		}
		if len(arpEntries) >= defaultMaxL2ARPEntries {
			return errWalkCapReached
		}
		seenARP[ip] = struct{}{}
		entryType := arpTypeByKey[ip]
		if entryType == "" {
			entryType = snmpStateUnknown
		}
		arpEntries = append(arpEntries, ARPEntry{
			VRF:        "default",
			IPAddress:  ip,
			IPVersion:  ipVersion,
			MACAddress: mac,
			IfIndex:    ifIdx,
			IfName:     ifNames[ifIdx],
			EntryType:  entryType,
		})
		return nil
	}

	ipPhysTrunc, ipPhysErr := boundedBulkWalk(client, oidIPToPhysicalPhys, func(pdu gosnmp.SnmpPDU) error {
		ifIdx, ip, ipVer, ok := parseIPToPhysicalEntry(pdu.Name, oidIPToPhysicalPhys)
		if !ok {
			return nil
		}
		raw, ok := pdu.Value.([]byte)
		if !ok {
			return nil
		}
		return appendARP(ifIdx, ip, ipVer, raw)
	})
	ipMediaTrunc, ipMediaErr := boundedBulkWalk(client, oidIPToMediaPhys, func(pdu gosnmp.SnmpPDU) error {
		ifIdx, ip, ok := parseIPToMediaSuffix(pdu.Name)
		if !ok {
			return nil
		}
		raw, ok := pdu.Value.([]byte)
		if !ok {
			return nil
		}
		return appendARP(ifIdx, ip, 4, raw)
	})
	recordL2TableStatus(
		"arp_entries",
		truncated,
		failedTables,
		l2WalkStatus{truncated: ipPhysTrunc, err: ipPhysErr},
		l2WalkStatus{truncated: ipMediaTrunc, err: ipMediaErr},
	)

	return arpEntries
}

func macFromFDBOIDWithBase(oidName, baseOID string) (string, bool) {
	parts := strings.Split(strings.TrimPrefix(oidName, "."), ".")
	baseParts := strings.Split(strings.TrimPrefix(baseOID, "."), ".")
	if len(parts) < len(baseParts)+6 {
		return "", false
	}
	macBytes := make([]byte, 6)
	for i := 0; i < 6; i++ {
		val, err := strconv.Atoi(parts[len(baseParts)+i])
		if err != nil || val < 0 || val > 255 {
			return "", false
		}
		macBytes[i] = byte(val)
	}
	return formatMACAddress(macBytes), true
}

func macFromDot1qFDBOIDWithBase(oidName, baseOID string) (string, int32, bool) {
	parts := strings.Split(strings.TrimPrefix(oidName, "."), ".")
	baseParts := strings.Split(strings.TrimPrefix(baseOID, "."), ".")
	if len(parts) < len(baseParts)+7 {
		return "", 0, false
	}
	macBytes := make([]byte, 6)
	for i := 0; i < 6; i++ {
		val, err := strconv.Atoi(parts[len(parts)-6+i])
		if err != nil || val < 0 || val > 255 {
			return "", 0, false
		}
		macBytes[i] = byte(val)
	}
	fdbID, err := strconv.ParseInt(parts[len(parts)-7], 10, 32)
	if err != nil || fdbID < 0 {
		return "", 0, false
	}
	return formatMACAddress(macBytes), int32(fdbID), true
}

func parseIPToMediaSuffixWithBase(oidName, baseOID string) (int32, string, bool) {
	parts := strings.Split(strings.TrimPrefix(oidName, "."), ".")
	baseParts := strings.Split(strings.TrimPrefix(baseOID, "."), ".")
	if len(parts) < len(baseParts)+5 {
		return 0, "", false
	}
	idx := len(baseParts)
	ifIdx, err := strconv.ParseInt(parts[idx], 10, 32)
	if err != nil || ifIdx <= 0 {
		return 0, "", false
	}
	octets := parts[idx+1 : idx+5]
	for _, o := range octets {
		n, convErr := strconv.Atoi(o)
		if convErr != nil || n < 0 || n > 255 {
			return 0, "", false
		}
	}
	return int32(ifIdx), strings.Join(octets, "."), true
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

func (e *DiscoveryEngine) knownInterfaceOperStatusByIndex(job *DiscoveryJob, deviceUID string) map[int32]string {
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
		if iface.IfOperStatus > 0 {
			out[iface.IfIndex] = ifOperStatusName(iface.IfOperStatus)
		}
	}
	return out
}
