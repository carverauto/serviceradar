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
	"strings"

	"github.com/gosnmp/gosnmp"
)

// Zero-pointer comparable struct map keys eliminate fmt.Sprintf heap churn.
type fdbKey struct {
	mac    [6]byte
	vlanID int32
}

type fdbDedupKey struct {
	mac    [6]byte
	vlanID int32
	ifIdx  int32
}

// parseDot1qVlanFdbIDIndex parses `<timeMark>.<vlanIndex>` from a
// dot1qVlanFdbId OID suffix.
func parseDot1qVlanFdbIDIndex(oid, base string) (uint64, int32, bool) {
	rest, ok := cutOIDPrefix(oid, base)
	if !ok {
		return 0, 0, false
	}
	timeMark, tail, ok := nextOIDUint(rest)
	if !ok || tail == "" {
		return 0, 0, false
	}
	vlanIdx, rem, ok := nextOIDUint(tail)
	if !ok || rem != "" || vlanIdx == 0 || vlanIdx > 0x7fffffff {
		return 0, 0, false
	}
	return timeMark, int32(vlanIdx), true
}

func buildDot1qFdbIDToVLANs(pdus []gosnmp.SnmpPDU) map[int32][]int32 {
	type vlanMapping struct {
		timeMark uint64
		fdbID    int32
	}
	latestByVLAN := make(map[int32]vlanMapping)
	for _, pdu := range pdus {
		timeMark, vlanID, ok := parseDot1qVlanFdbIDIndex(pdu.Name, oidDot1qVlanFdbID)
		if !ok {
			continue
		}
		fdbID, ok := pduToInt32(pdu)
		if !ok || fdbID <= 0 {
			continue
		}
		if prev, exists := latestByVLAN[vlanID]; !exists || timeMark >= prev.timeMark {
			latestByVLAN[vlanID] = vlanMapping{timeMark: timeMark, fdbID: fdbID}
		}
	}
	out := make(map[int32][]int32, len(latestByVLAN))
	for vlanID, m := range latestByVLAN {
		out[m.fdbID] = append(out[m.fdbID], vlanID)
	}
	for fdbID := range out {
		sort.Slice(out[fdbID], func(i, j int) bool { return out[fdbID][i] < out[fdbID][j] })
	}
	return out
}

func collectDot1qFdbIDToVLANs(client *gosnmp.GoSNMP) (map[int32][]int32, l2WalkStatus) {
	pdus, truncated, err := boundedCollectPDUs(client, oidDot1qVlanFdbID, defaultMaxL2VLANEntries*2)
	return buildDot1qFdbIDToVLANs(pdus), l2WalkStatus{truncated: truncated, err: err}
}

func resolveDot1qVLANIDs(fdbID int32, fdbIDToVLANs map[int32][]int32) []int32 {
	if vids := fdbIDToVLANs[fdbID]; len(vids) > 0 {
		return vids
	}
	return nil
}

func collectFDBStatuses(client *gosnmp.GoSNMP) (map[fdbKey]string, l2WalkStatus, l2WalkStatus) {
	fdbStatusByKey := make(map[fdbKey]string)
	d1Trunc, d1Err := boundedBulkWalk(client, oidDot1dTpFdbStatus, func(pdu gosnmp.SnmpPDU) error {
		if len(fdbStatusByKey) >= defaultMaxL2FDBEntries*2 {
			return errWalkCapReached
		}
		if mac, ok := macFromFDBOIDBytes(pdu.Name, oidDot1dTpFdbStatus); ok {
			if st, ok := pduToInt32(pdu); ok {
				fdbStatusByKey[fdbKey{mac: mac, vlanID: 0}] = fdbStatusName(st)
			}
		}
		return nil
	})
	q1Trunc, q1Err := boundedBulkWalk(client, oidDot1qTpFdbStatus, func(pdu gosnmp.SnmpPDU) error {
		if len(fdbStatusByKey) >= defaultMaxL2FDBEntries*2 {
			return errWalkCapReached
		}
		if mac, fdbID, ok := macFromDot1qFDBOIDBytes(pdu.Name, oidDot1qTpFdbStatus); ok {
			if st, ok := pduToInt32(pdu); ok {
				fdbStatusByKey[fdbKey{mac: mac, vlanID: fdbID}] = fdbStatusName(st)
			}
		}
		return nil
	})
	return fdbStatusByKey, l2WalkStatus{truncated: d1Trunc, err: d1Err}, l2WalkStatus{truncated: q1Trunc, err: q1Err}
}

func (e *DiscoveryEngine) collectL2FDB(
	client *gosnmp.GoSNMP,
	resolvePortName bridgePortResolver,
	bridgePortStatus l2WalkStatus,
	truncated, failedTables map[string]bool,
) ([]FDBEntry, map[int32]map[string]struct{}) {
	fdbIDToVLANs, fdbMapStatus := collectDot1qFdbIDToVLANs(client)
	fdbStatusByKey, d1StatStatus, q1StatStatus := collectFDBStatuses(client)
	fdbEntries := make([]FDBEntry, 0)
	vlanMACSets := make(map[int32]map[string]struct{})
	seenFDB := make(map[fdbDedupKey]struct{})
	unmappedFDB := false

	appendFDB := func(vlanID, statusKey int32, mac [6]byte, bridgePort int32) error {
		if bridgePort <= 0 {
			return nil
		}
		ifIdx, ifName := resolvePortName(bridgePort)
		dKey := fdbDedupKey{mac: mac, vlanID: vlanID, ifIdx: ifIdx}
		if _, exists := seenFDB[dKey]; exists {
			return nil
		}
		if len(fdbEntries) >= defaultMaxL2FDBEntries {
			return errWalkCapReached
		}
		seenFDB[dKey] = struct{}{}
		entryStatus := fdbStatusByKey[fdbKey{mac: mac, vlanID: statusKey}]
		if entryStatus == "" {
			entryStatus = snmpStateUnknown
		}
		macStr := formatMAC6(mac)
		if vlanID > 0 && entryStatus == "learned" {
			set := vlanMACSets[vlanID]
			if set == nil {
				set = make(map[string]struct{})
				vlanMACSets[vlanID] = set
			}
			set[macStr] = struct{}{}
		}
		fdbEntries = append(fdbEntries, FDBEntry{
			MACAddress:  macStr,
			IfName:      ifName,
			EntryStatus: entryStatus,
			VLANID:      vlanID,
			IfIndex:     ifIdx,
			BridgePort:  bridgePort,
		})
		return nil
	}

	d1Trunc, d1Err := boundedBulkWalk(client, oidDot1dTpFdbPort, func(pdu gosnmp.SnmpPDU) error {
		bp, ok := e.getInt32FromPDU(pdu, "dot1dTpFdbPort")
		if !ok || bp <= 0 {
			return nil
		}
		mac, ok := macFromFDBOIDBytes(pdu.Name, oidDot1dTpFdbPort)
		if !ok {
			return nil
		}
		return appendFDB(0, 0, mac, bp)
	})
	q1Trunc, q1Err := boundedBulkWalk(client, oidDot1qTpFdbPort, func(pdu gosnmp.SnmpPDU) error {
		bp, ok := e.getInt32FromPDU(pdu, "dot1qTpFdbPort")
		if !ok || bp <= 0 {
			return nil
		}
		mac, fdbID, ok := macFromDot1qFDBOIDBytes(pdu.Name, oidDot1qTpFdbPort)
		if !ok {
			return nil
		}
		vids := resolveDot1qVLANIDs(fdbID, fdbIDToVLANs)
		if len(vids) == 0 {
			unmappedFDB = true
			return nil
		}
		for _, vid := range vids {
			if err := appendFDB(vid, fdbID, mac, bp); err != nil {
				return err
			}
		}
		return nil
	})
	recordL2TableStatus(
		"fdb_entries",
		truncated,
		failedTables,
		bridgePortStatus,
		fdbMapStatus,
		d1StatStatus,
		q1StatStatus,
		l2WalkStatus{truncated: d1Trunc, err: d1Err},
		l2WalkStatus{truncated: q1Trunc, err: q1Err},
	)
	if unmappedFDB {
		failedTables["fdb_entries"] = true
	}

	return fdbEntries, vlanMACSets
}

func collectL2VLANs(
	client *gosnmp.GoSNMP, resolvePortName bridgePortResolver, vlanMACSets map[int32]map[string]struct{},
	bridgePortStatus l2WalkStatus, truncated, failedTables map[string]bool,
) []VLANEntry {
	vlans := make([]VLANEntry, 0)
	idxByVID := make(map[int32]int)
	ensureVLAN := func(vid int32) (int, error) {
		if idx, exists := idxByVID[vid]; exists {
			return idx, nil
		}
		if len(vlans) >= defaultMaxL2VLANEntries {
			return -1, errWalkCapReached
		}
		idx := len(vlans)
		idxByVID[vid] = idx
		vlans = append(vlans, VLANEntry{
			VLANID:        vid,
			Status:        snmpStateUnknown,
			TaggedPorts:   []string{},
			UntaggedPorts: []string{},
		})
		return idx, nil
	}

	vNameTrunc, vNameErr := boundedBulkWalk(client, oidDot1qVlanStaticName, func(pdu gosnmp.SnmpPDU) error {
		if vid, ok := parseVLANIDFromOID(pdu.Name); ok && vid > 0 {
			idx, err := ensureVLAN(vid)
			if err != nil {
				return err
			}
			if name, ok := snmpStringValue(pdu); ok {
				vlans[idx].Name = strings.TrimSpace(name)
			}
		}
		return nil
	})
	vRowTrunc, vRowErr := boundedBulkWalk(client, oidDot1qVlanStaticRowStatus, func(pdu gosnmp.SnmpPDU) error {
		if vid, ok := parseVLANIDFromOID(pdu.Name); ok && vid > 0 {
			idx, err := ensureVLAN(vid)
			if err != nil {
				return err
			}
			if st, ok := pduToInt32(pdu); ok {
				vlans[idx].Status = vlanRowStatusName(st)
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
			list := ports[vid]
			walkPortBitmap(raw, func(bp int32) {
				_, name := resolvePortName(bp)
				list = append(list, name)
			})
			ports[vid] = list
			return nil
		})
	}
	vEgrTrunc, vEgrErr := walkPorts(oidDot1qVlanStaticEgress, egressByVLAN)
	vUntTrunc, vUntErr := walkPorts(oidDot1qVlanStaticUntagged, untaggedByVLAN)
	recordL2TableStatus(
		"vlans",
		truncated,
		failedTables,
		bridgePortStatus,
		l2WalkStatus{truncated: vNameTrunc, err: vNameErr},
		l2WalkStatus{truncated: vRowTrunc, err: vRowErr},
		l2WalkStatus{truncated: vEgrTrunc, err: vEgrErr},
		l2WalkStatus{truncated: vUntTrunc, err: vUntErr},
	)

	fdbComplete := !truncated["fdb_entries"] && !failedTables["fdb_entries"] && vlanMACSets != nil

	for i := range vlans {
		vid := vlans[i].VLANID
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
		vlans[i].UntaggedPorts = untagged
		vlans[i].TaggedPorts = tagged
		if fdbComplete {
			c := len(vlanMACSets[vid])
			vlans[i].UniqueMACs = &c
		}
	}
	sort.Slice(vlans, func(i, j int) bool { return vlans[i].VLANID < vlans[j].VLANID })

	return vlans
}

func collectBridgeIdentity(client *gosnmp.GoSNMP) (string, string, error) {
	switchDesignatedRoot := ""
	switchBridgeMAC := ""
	rootTrimmed := strings.TrimPrefix(oidDot1dStpDesignatedRoot, ".")
	macTrimmed := strings.TrimPrefix(oidDot1dBaseBridgeAddress, ".")
	pkt, getErr := client.Get([]string{oidDot1dStpDesignatedRoot, oidDot1dBaseBridgeAddress})
	if getErr != nil {
		return "", "", getErr
	}
	if pkt != nil {
		for _, v := range pkt.Variables {
			raw, ok := v.Value.([]byte)
			if !ok || len(raw) == 0 {
				continue
			}
			switch strings.TrimPrefix(v.Name, ".") {
			case rootTrimmed:
				switchDesignatedRoot = formatBridgeID(raw)
			case macTrimmed:
				if len(raw) == 6 {
					var mac [6]byte
					copy(mac[:], raw)
					switchBridgeMAC = formatMAC6(mac)
				} else {
					switchBridgeMAC = canonicalizeMAC(formatMACAddress(raw))
				}
			}
		}
	}
	return switchDesignatedRoot, switchBridgeMAC, nil
}

func collectL2STPPorts(
	client *gosnmp.GoSNMP, resolvePortName bridgePortResolver,
	bridgePortStatus l2WalkStatus, truncated, failedTables map[string]bool,
) []STPPortEntry {
	switchDesignatedRoot, canonBridgeMAC, bridgeIdentErr := collectBridgeIdentity(client)
	recordL2TableStatus("stp_ports", truncated, failedTables, bridgePortStatus, l2WalkStatus{err: bridgeIdentErr})
	switchIsRootBridge := bridgeIDMatchesMAC(switchDesignatedRoot, canonBridgeMAC)

	stpPorts := make([]STPPortEntry, 0)
	idxByPort := make(map[int32]int)
	ensureSTP := func(bp int32) (int, error) {
		if idx, exists := idxByPort[bp]; exists {
			return idx, nil
		}
		if len(stpPorts) >= defaultMaxL2STPEntries {
			return -1, errWalkCapReached
		}
		ifIdx, ifName := resolvePortName(bp)
		idx := len(stpPorts)
		idxByPort[bp] = idx
		stpPorts = append(stpPorts, STPPortEntry{
			IfName:         ifName,
			PortRole:       snmpStateUnknown,
			PortState:      snmpStateUnknown,
			DesignatedRoot: switchDesignatedRoot,
			InstanceID:     0,
			IfIndex:        ifIdx,
			BridgePort:     bp,
			IsRootBridge:   switchIsRootBridge,
		})
		return idx, nil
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
			idx, err := ensureSTP(bp)
			if err != nil {
				return err
			}
			port := &stpPorts[idx]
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

	for i := range stpPorts {
		if bridgeIDMatchesMAC(stpPorts[i].DesignatedRoot, canonBridgeMAC) {
			stpPorts[i].IsRootBridge = true
		}
		stpPorts[i].PortRole = deriveSTPPortRole(
			stpPorts[i].PortState,
			stpPorts[i].DesignatedBridge,
			canonBridgeMAC,
		)
	}
	sort.Slice(stpPorts, func(i, j int) bool { return stpPorts[i].BridgePort < stpPorts[j].BridgePort })

	return stpPorts
}
