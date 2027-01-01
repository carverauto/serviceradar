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
	"sort"
	"strconv"
	"strings"

	"github.com/gosnmp/gosnmp"
)

type arpEntryKey struct {
	ip      string
	ifIndex int32
}

type lagMemberKey struct {
	lagName    string
	memberName string
}

func collectL2ARPEntries(
	client *gosnmp.GoSNMP, ifNames map[int32]string, truncated, failedTables map[string]bool,
) []ARPEntry {
	arpTypeByKey := make(map[arpEntryKey]string)
	mediaTypeTrunc, mediaTypeErr := boundedBulkWalk(client, oidIPToMediaType, func(pdu gosnmp.SnmpPDU) error {
		if len(arpTypeByKey) >= defaultMaxL2ARPEntries*2 {
			return errWalkCapReached
		}
		if ifIdx, ip, ok := parseIPToMediaSuffixWithBase(pdu.Name, oidIPToMediaType); ok && ip != "" {
			if st, ok := pduToInt32(pdu); ok {
				arpTypeByKey[arpEntryKey{ip: ip, ifIndex: ifIdx}] = arpEntryTypeName(st)
			}
		}
		return nil
	})
	physTypeTrunc, physTypeErr := boundedBulkWalk(client, oidIPToPhysicalType, func(pdu gosnmp.SnmpPDU) error {
		if len(arpTypeByKey) >= defaultMaxL2ARPEntries*2 {
			return errWalkCapReached
		}
		if ifIdx, ip, _, ok := parseIPToPhysicalEntry(pdu.Name, oidIPToPhysicalType); ok && ip != "" {
			if st, ok := pduToInt32(pdu); ok {
				arpTypeByKey[arpEntryKey{ip: ip, ifIndex: ifIdx}] = arpEntryTypeName(st)
			}
		}
		return nil
	})

	arpEntries := make([]ARPEntry, 0)
	seenARP := make(map[arpEntryKey]struct{})
	appendARP := func(ifIdx int32, ip string, ipVersion int, rawMAC []byte) error {
		if ip == "" || len(rawMAC) == 0 {
			return nil
		}
		var mac string
		if len(rawMAC) == 6 {
			var b [6]byte
			copy(b[:], rawMAC)
			mac = formatMAC6(b)
		} else {
			mac = canonicalizeMAC(formatMACAddress(rawMAC))
		}
		if mac == "" {
			return nil
		}
		key := arpEntryKey{ip: ip, ifIndex: ifIdx}
		if _, exists := seenARP[key]; exists {
			return nil
		}
		if len(arpEntries) >= defaultMaxL2ARPEntries {
			return errWalkCapReached
		}
		seenARP[key] = struct{}{}
		entryType := arpTypeByKey[key]
		if entryType == "" {
			entryType = snmpStateUnknown
		}
		ifName := ifNames[ifIdx]
		if ifName == "" && ifIdx > 0 {
			ifName = "ifIndex-" + strconv.Itoa(int(ifIdx))
		}
		arpEntries = append(arpEntries, ARPEntry{
			VRF:        "default",
			IPAddress:  ip,
			MACAddress: mac,
			IfName:     ifName,
			EntryType:  entryType,
			IPVersion:  ipVersion,
			IfIndex:    ifIdx,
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
		ifIdx, ip, ok := parseIPToMediaSuffixWithBase(pdu.Name, oidIPToMediaPhys)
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
		l2WalkStatus{truncated: mediaTypeTrunc, err: mediaTypeErr},
		l2WalkStatus{truncated: physTypeTrunc, err: physTypeErr},
		l2WalkStatus{truncated: ipPhysTrunc, err: ipPhysErr},
		l2WalkStatus{truncated: ipMediaTrunc, err: ipMediaErr},
	)

	return arpEntries
}

func collectL2LAGMembers(
	client *gosnmp.GoSNMP,
	ifNames, ifOperStates map[int32]string,
	truncated, failedTables map[string]bool,
) []LAGMemberEntry {
	lacpStates := make(map[int32]string)
	lacpTrunc, lacpErr := boundedBulkWalk(client, oidDot3adAggPortActorOperStat, func(pdu gosnmp.SnmpPDU) error {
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
		l2WalkStatus{truncated: lacpTrunc, err: lacpErr},
		l2WalkStatus{truncated: d3Trunc, err: d3Err},
		l2WalkStatus{truncated: isTrunc, err: isErr},
	)
	lagMembers := extractLAGMembersWithState(ifNames, ifOperStates, lacpStates, dot3adPDUs, ifStackPDUs)
	if len(lagMembers) > defaultMaxL2LAGEntries {
		lagMembers = lagMembers[:defaultMaxL2LAGEntries]
		truncated["lag_members"] = true
	}
	return lagMembers
}

// extractLAGMembersWithState resolves LAG membership from IEEE8023-LAG-MIB
// (preferred) and IF-MIB::ifStackTable PDUs, using observed interface oper
// status and LACP actor state rather than inventing "up"/"selected".
func extractLAGMembersWithState(
	ifNames, ifOperStates, lacpStates map[int32]string,
	dot3adPDUs, ifStackPDUs []gosnmp.SnmpPDU,
) []LAGMemberEntry {
	seen := make(map[lagMemberKey]struct{})
	members := make([]LAGMemberEntry, 0)

	resolveName := func(ifIndex int32) string {
		if name, ok := ifNames[ifIndex]; ok && strings.TrimSpace(name) != "" {
			return strings.TrimSpace(name)
		}
		return "ifIndex-" + strconv.Itoa(int(ifIndex))
	}
	resolveState := func(m map[int32]string, ifIndex int32) string {
		if state, ok := m[ifIndex]; ok && state != "" {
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
		key := lagMemberKey{lagName: lagName, memberName: memberName}
		if _, exists := seen[key]; exists {
			return
		}
		seen[key] = struct{}{}
		members = append(members, LAGMemberEntry{
			LAGIfName:     lagName,
			MemberIfName:  memberName,
			LACPState:     resolveState(lacpStates, memberIdx),
			OperState:     resolveState(ifOperStates, memberIdx),
			Source:        source,
			LAGIfIndex:    lagIdx,
			MemberIfIndex: memberIdx,
		})
	}

	for _, pdu := range dot3adPDUs {
		memberIdx, ok := parseDot3adAggPortOID(pdu.Name)
		if !ok {
			continue
		}
		if lagIdx, ok := pduToInt32(pdu); ok && lagIdx > 0 {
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
