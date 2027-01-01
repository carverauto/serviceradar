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
	"encoding/binary"
	"net"
	"net/netip"
	"sort"
	"strconv"
	"strings"

	"github.com/gosnmp/gosnmp"
)

type ospfNbrKey struct {
	nbrIP       string
	addrLessIdx int32
}

type ospfv3IfKey struct {
	ifIdx  int32
	instID int32
}

type ospfv3NbrKey struct {
	rtrID  string
	ifIdx  int32
	instID int32
}

type ospfLocalInterface struct {
	Network *net.IPNet
	LocalIP string
	IfName  string
	Area    string
	IfIndex int32
}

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

// parseOSPFNbrCompositeIndex decodes RFC 4750 ospfNbrEntry index
// `<ospfNbrIpAddr:4 octets>.<ospfNbrAddressLessIndex:uint32>`.
func parseOSPFNbrCompositeIndex(oid, base string) (string, int32, bool) {
	rest, ok := cutOIDPrefix(oid, base)
	if !ok {
		return "", 0, false
	}
	octets, tail, ok := parseIPv4OIDBytes(rest)
	if !ok || tail == "" {
		return "", 0, false
	}
	addrLess, rem, ok := nextOIDUint(tail)
	if !ok || rem != "" || addrLess > 0x7fffffff {
		return "", 0, false
	}
	return netip.AddrFrom4(octets).String(), int32(addrLess), true
}

// parseOSPFv3NbrCompositeIndex decodes RFC 5643 ospfv3NbrEntry index
// `<ospfv3NbrIfIndex>.<ospfv3NbrIfInstId>.<ospfv3NbrRtrId>`.
func parseOSPFv3NbrCompositeIndex(oid, base string) (int32, int32, string, bool) {
	parts, ok := oidSuffixParts(oid, base)
	if !ok || len(parts) != 3 {
		return 0, 0, "", false
	}
	ifIdx, err1 := strconv.ParseInt(parts[0], 10, 32)
	instID, err2 := strconv.ParseInt(parts[1], 10, 32)
	if err1 != nil || err2 != nil || ifIdx <= 0 || instID < 0 {
		return 0, 0, "", false
	}
	v, err := strconv.ParseUint(parts[2], 10, 32)
	if err != nil {
		return 0, 0, "", false
	}
	var buf [4]byte
	binary.BigEndian.PutUint32(buf[:], uint32(v))
	return int32(ifIdx), int32(instID), netip.AddrFrom4(buf).String(), true
}

func (e *DiscoveryEngine) collectIGPAdjacencies(
	job *DiscoveryJob, client *gosnmp.GoSNMP, deviceUID string, ifNames map[int32]string,
	sysUpTimeTicks int64, truncated, failedTables map[string]bool,
) []IGPAdjacencySnapshot {
	igp := make([]IGPAdjacencySnapshot, 0)
	statuses := make([]l2WalkStatus, 0, 12)

	isisState, isisStateStatus := boundedRoutingPDUs(client, oidISISAdjState)
	statuses = append(statuses, isisStateStatus)
	if len(isisState) > 0 {
		sysIDPDUs, sysIDStatus := boundedRoutingPDUs(client, oidISISAdjNeighSysID)
		usagePDUs, usageStatus := boundedRoutingPDUs(client, oidISISAdjUsage)
		lastUpPDUs, lastUpStatus := boundedRoutingPDUs(client, oidISISAdjLastUpTime)
		circIfIdxPDUs, circIfIdxStatus := boundedRoutingPDUs(client, oidISISCircIfIndex)
		statuses = append(statuses, sysIDStatus, usageStatus, lastUpStatus, circIfIdxStatus)
		igp = append(igp, parseISISAdjacenciesFromPDUs(
			isisState,
			sysIDPDUs,
			usagePDUs,
			lastUpPDUs,
			circIfIdxPDUs,
			ifNames,
			sysUpTimeTicks,
		)...)
	}

	ospfState, ospfStateStatus := boundedRoutingPDUs(client, oidOSPFNbrState)
	statuses = append(statuses, ospfStateStatus)
	if len(ospfState) > 0 {
		ospfAreas, areaStatus := e.collectOSPFAreaMap(client)
		ospfLocalIfs, localIfStatus := e.collectOSPFLocalInterfaces(job, client, deviceUID, ifNames, ospfAreas)
		ipPDUs, ipStatus := boundedRoutingPDUs(client, oidOSPFNbrIPAddr)
		rtrIDPDUs, rtrIDStatus := boundedRoutingPDUs(client, oidOSPFNbrRtrID)
		statuses = append(statuses, areaStatus, localIfStatus, ipStatus, rtrIDStatus)
		igp = append(igp, parseOSPFNeighborsWithContext(
			ipPDUs,
			rtrIDPDUs,
			ospfState,
			ifNames,
			ospfAreas,
			ospfLocalIfs,
		)...)
	}

	ospfv3State, ospfv3StateStatus := boundedRoutingPDUs(client, oidOSPFv3NbrState)
	statuses = append(statuses, ospfv3StateStatus)
	if len(ospfv3State) > 0 {
		ospfv3Areas, ospfv3AreaStatus := collectOSPFv3AreaMap(client)
		rtrIDPDUs, rtrIDStatus := boundedRoutingPDUs(client, oidOSPFv3NbrRtrID)
		addrPDUs, addrStatus := boundedRoutingPDUs(client, oidOSPFv3NbrAddress)
		statuses = append(statuses, ospfv3AreaStatus, rtrIDStatus, addrStatus)
		igp = append(igp, parseOSPFv3NeighborsFromPDUs(
			rtrIDPDUs,
			addrPDUs,
			ospfv3State,
			ifNames,
			ospfv3Areas,
		)...)
	}

	recordL2TableStatus("igp_adjacencies", truncated, failedTables, statuses...)
	return igp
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
	out := make([]IGPAdjacencySnapshot, 0, len(statePDUs))
	idxByKey := make(map[ospfNbrKey]int, len(statePDUs))
	ensure := func(nbrIP string, addrLessIdx int32) *IGPAdjacencySnapshot {
		key := ospfNbrKey{nbrIP: nbrIP, addrLessIdx: addrLessIdx}
		if i, ok := idxByKey[key]; ok {
			return &out[i]
		}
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
		idxByKey[key] = len(out)
		out = append(out, IGPAdjacencySnapshot{
			Protocol:      "ospf",
			LevelOrArea:   area,
			InterfaceName: ifName,
			NeighborID:    nbrIP,
			NeighborIP:    nbrIP,
			State:         snmpStateUnknown,
			Source:        "snmp",
		})
		return &out[len(out)-1]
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

	sort.Slice(out, func(i, j int) bool {
		if out[i].NeighborIP != out[j].NeighborIP {
			return out[i].NeighborIP < out[j].NeighborIP
		}
		return out[i].InterfaceName < out[j].InterfaceName
	})
	return out
}

func parseOSPFv3AreaMapFromPDUs(areaPDUs []gosnmp.SnmpPDU) map[ospfv3IfKey]string {
	areas := make(map[ospfv3IfKey]string, len(areaPDUs))
	for _, pdu := range areaPDUs {
		parts, ok := oidSuffixParts(pdu.Name, oidOSPFv3IfAreaID)
		if !ok || len(parts) != 2 {
			continue
		}
		ifIdx, err1 := strconv.ParseInt(parts[0], 10, 32)
		instID, err2 := strconv.ParseInt(parts[1], 10, 32)
		if err1 != nil || err2 != nil || ifIdx <= 0 || instID < 0 {
			continue
		}
		area := ""
		if v, ok := pduToInt64(pdu); ok && v >= 0 && v <= 0xffffffff {
			var buf [4]byte
			binary.BigEndian.PutUint32(buf[:], uint32(v))
			area = netip.AddrFrom4(buf).String()
		} else if ipStr, ok := pduToIPString(pdu); ok && ipStr != "" {
			area = ipStr
		}
		if area != "" {
			areas[ospfv3IfKey{ifIdx: int32(ifIdx), instID: int32(instID)}] = area
		}
	}
	return areas
}

func collectOSPFv3AreaMap(client *gosnmp.GoSNMP) (map[ospfv3IfKey]string, l2WalkStatus) {
	pdus, status := boundedRoutingPDUs(client, oidOSPFv3IfAreaID)
	return parseOSPFv3AreaMapFromPDUs(pdus), status
}

func parseOSPFv3NeighborsFromPDUs(
	rtrIDPDUs, addrPDUs, statePDUs []gosnmp.SnmpPDU,
	ifNames map[int32]string,
	areaByIfInst map[ospfv3IfKey]string,
) []IGPAdjacencySnapshot {
	out := make([]IGPAdjacencySnapshot, 0, len(statePDUs))
	idxByKey := make(map[ospfv3NbrKey]int, len(statePDUs))
	ensure := func(ifIdx, instID int32, rtrID string) *IGPAdjacencySnapshot {
		key := ospfv3NbrKey{rtrID: rtrID, ifIdx: ifIdx, instID: instID}
		if i, ok := idxByKey[key]; ok {
			return &out[i]
		}
		ifName := ifNames[ifIdx]
		if ifName == "" {
			ifName = "ifIndex-" + strconv.Itoa(int(ifIdx))
		}
		idxByKey[key] = len(out)
		out = append(out, IGPAdjacencySnapshot{
			Protocol:      "ospfv3",
			LevelOrArea:   areaByIfInst[ospfv3IfKey{ifIdx: ifIdx, instID: instID}],
			InterfaceName: ifName,
			NeighborID:    rtrID,
			State:         snmpStateUnknown,
			Source:        "snmp",
		})
		return &out[len(out)-1]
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
				var buf [4]byte
				binary.BigEndian.PutUint32(buf[:], uint32(v))
				ensure(ifIdx, instID, rtrID).NeighborID = netip.AddrFrom4(buf).String()
			}
		}
	}

	sort.Slice(out, func(i, j int) bool {
		if out[i].InterfaceName != out[j].InterfaceName {
			return out[i].InterfaceName < out[j].InterfaceName
		}
		return out[i].NeighborID < out[j].NeighborID
	})
	return out
}

func (e *DiscoveryEngine) collectOSPFAreaMap(client *gosnmp.GoSNMP) (map[string]string, l2WalkStatus) {
	areas := make(map[string]string)
	pdus, status := boundedRoutingPDUs(client, oidOSPFIfAreaID)
	for _, pdu := range pdus {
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
	return areas, status
}

func (e *DiscoveryEngine) collectOSPFLocalInterfaces(
	job *DiscoveryJob, client *gosnmp.GoSNMP, deviceUID string, ifNames map[int32]string, areaByKey map[string]string,
) ([]ospfLocalInterface, l2WalkStatus) {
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
			Network: ipNet,
			LocalIP: localIP,
			IfName:  name,
			Area:    area,
			IfIndex: ifIdx,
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

	var walkStatus l2WalkStatus
	if len(out) == 0 && client != nil {
		ipToIfIndex, ipToPrefixLen, status := e.walkIPAddrTableBounded(client, defaultMaxRoutingWalkEntries*4)
		walkStatus = status
		if status.err == nil {
			for ip, ifIdx := range ipToIfIndex {
				prefixLen, ok := ipToPrefixLen[ip]
				if !ok {
					continue
				}
				idx32 := safeInt32(ifIdx)
				addCIDR(ip+"/"+strconv.Itoa(prefixLen), idx32, ifNames[idx32])
			}
		}
	}

	return out, walkStatus
}
