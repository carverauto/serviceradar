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
	"errors"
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
	// Q-BRIDGE-MIB current VLAN-to-FDB mapping, static VLAN name, membership, and status OIDs.
	oidDot1qVlanFdbID           = ".1.3.6.1.2.1.17.7.1.4.2.1.3"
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
	UniqueMACs    *int     `json:"unique_mac_count,omitempty"`
	Name          string   `json:"name"`
	Status        string   `json:"status"`
	TaggedPorts   []string `json:"tagged_ports"`
	UntaggedPorts []string `json:"untagged_ports"`
	VLANID        int32    `json:"vlan_id"`
}

// STPPortEntry is a persisted BRIDGE-MIB STP port snapshot row.
// Fields ordered for minimal size (104 B) and GC pointer scan (ptrdata 72 B).
type STPPortEntry struct {
	IfName           string `json:"if_name"`
	PortRole         string `json:"port_role"`
	PortState        string `json:"port_state"`
	DesignatedRoot   string `json:"designated_root,omitempty"`
	DesignatedBridge string `json:"designated_bridge,omitempty"`
	InstanceID       int32  `json:"instance_id"`
	IfIndex          int32  `json:"if_index,omitempty"`
	BridgePort       int32  `json:"bridge_port,omitempty"`
	PathCost         int32  `json:"path_cost,omitempty"`
	Priority         int32  `json:"priority,omitempty"`
	IsRootBridge     bool   `json:"is_root_bridge"`
}

// ARPEntry is a persisted IP-MIB ARP/NDP cache snapshot row.
// Fields ordered for minimal size (96 B, 0 pad) and GC pointer scan (ptrdata 72 B).
type ARPEntry struct {
	VRF        string `json:"vrf"`
	IPAddress  string `json:"ip_address"`
	MACAddress string `json:"mac_address"`
	IfName     string `json:"if_name,omitempty"`
	EntryType  string `json:"entry_type"`
	IPVersion  int    `json:"ip_version"`
	IfIndex    int32  `json:"if_index,omitempty"`
	VLANID     int32  `json:"vlan_id,omitempty"`
}

// FDBEntry is a persisted dot1dTpFdb / dot1qTpFdb MAC table snapshot row.
// Fields ordered into a single 64 B cache line (ptrdata 40 B).
type FDBEntry struct {
	MACAddress  string `json:"mac_address"`
	IfName      string `json:"if_name"`
	EntryStatus string `json:"entry_status"`
	VLANID      int32  `json:"vlan_id"`
	IfIndex     int32  `json:"if_index,omitempty"`
	BridgePort  int32  `json:"bridge_port,omitempty"`
}

// LAGMemberEntry represents one member interface bound to a LAG/Port-Channel.
// Fields ordered for minimal size (88 B, 0 pad) and GC pointer scan (ptrdata 72 B).
type LAGMemberEntry struct {
	LAGIfName     string `json:"lag_if_name"`
	MemberIfName  string `json:"member_if_name"`
	LACPState     string `json:"lacp_state"`
	OperState     string `json:"oper_state"`
	Source        string `json:"source"`
	LAGIfIndex    int32  `json:"lag_if_index,omitempty"`
	MemberIfIndex int32  `json:"member_if_index,omitempty"`
}

// L2InventorySnapshot is a bounded, generation-tagged L2 switching snapshot
// for one polled device. When Truncated or FailedTables flags any table (or
// Complete is false), downstream TTL pruning MUST skip evicting rows for that table.
type L2InventorySnapshot struct {
	ObservedAt      time.Time        `json:"observed_at"`
	Truncated       map[string]bool  `json:"truncated,omitempty"`
	FailedTables    map[string]bool  `json:"failed_tables,omitempty"`
	DeviceUID       string           `json:"device_uid"`
	TargetIP        string           `json:"target_ip"`
	CompletedTables []string         `json:"completed_tables,omitempty"`
	VLANs           []VLANEntry      `json:"vlans"`
	STPPorts        []STPPortEntry   `json:"stp_ports"`
	ARPEntries      []ARPEntry       `json:"arp_entries"`
	FDBEntries      []FDBEntry       `json:"fdb_entries"`
	LAGMembers      []LAGMemberEntry `json:"lag_members"`
	Generation      int64            `json:"generation"`
	Complete        bool             `json:"complete"`
}

// L2InventoryPublisher is an optional Publisher extension for persisting
// device L2 switching inventory snapshots (VLAN, STP, ARP/NDP, FDB, LAG).
type L2InventoryPublisher interface {
	PublishL2Inventory(ctx context.Context, snapshot *L2InventorySnapshot) error
}

type l2WalkStatus struct {
	truncated bool
	err       error
}

type bridgePortResolver func(int32) (int32, string)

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

	ifNames, ifOperStates := e.knownInterfaceMetadataByIndex(job, deviceUID)
	bridgeToIf, bridgePortStatus := e.collectBridgePortIfIndexMapWithStatus(client)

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

	fdbEntries, vlanMACSets := e.collectL2FDB(client, resolvePortName, bridgePortStatus, truncated, failedTables)
	vlans := collectL2VLANs(client, resolvePortName, vlanMACSets, bridgePortStatus, truncated, failedTables)
	stpPorts := collectL2STPPorts(client, resolvePortName, bridgePortStatus, truncated, failedTables)
	arpEntries := collectL2ARPEntries(client, ifNames, truncated, failedTables)
	lagMembers := collectL2LAGMembers(client, ifNames, ifOperStates, truncated, failedTables)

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

func (e *DiscoveryEngine) knownInterfaceNamesByIndex(job *DiscoveryJob, deviceUID string) map[int32]string {
	names, _ := e.knownInterfaceMetadataByIndex(job, deviceUID)
	return names
}

// knownInterfaceMetadataByIndex gathers interface names and oper states in a
// single pass under job.mu.RLock().
func (e *DiscoveryEngine) knownInterfaceMetadataByIndex(
	job *DiscoveryJob, deviceUID string,
) (map[int32]string, map[int32]string) {
	names := make(map[int32]string)
	operStates := make(map[int32]string)
	if job == nil || job.Results == nil {
		return names, operStates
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
			names[iface.IfIndex] = name
		}
		if iface.IfOperStatus > 0 {
			operStates[iface.IfIndex] = ifOperStatusName(iface.IfOperStatus)
		}
	}
	return names, operStates
}
