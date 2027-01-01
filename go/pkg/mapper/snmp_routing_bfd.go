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
	"net"
	"sort"
	"strconv"

	"github.com/gosnmp/gosnmp"
)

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

func collectBFDSessions(
	client *gosnmp.GoSNMP,
	ifNames map[int32]string,
	truncated, failedTables map[string]bool,
) []BFDSessionSnapshot {
	statePDUs, stateStatus := boundedRoutingPDUs(client, oidBFDSessState)
	if len(statePDUs) == 0 {
		recordL2TableStatus("bfd_sessions", truncated, failedTables, stateStatus)
		return nil
	}
	diagPDUs, diagStatus := boundedRoutingPDUs(client, oidBFDSessDiag)
	srcAddrPDUs, srcAddrStatus := boundedRoutingPDUs(client, oidBFDSessSrcAddr)
	dstAddrPDUs, dstAddrStatus := boundedRoutingPDUs(client, oidBFDSessDstAddr)
	localDiscPDUs, localDiscStatus := boundedRoutingPDUs(client, oidBFDSessDiscriminator)
	remoteDiscPDUs, remoteDiscStatus := boundedRoutingPDUs(client, oidBFDSessRemoteDiscr)
	ifIdxPDUs, ifIdxStatus := boundedRoutingPDUs(client, oidBFDSessInterface)

	recordL2TableStatus(
		"bfd_sessions",
		truncated,
		failedTables,
		stateStatus,
		diagStatus,
		srcAddrStatus,
		dstAddrStatus,
		localDiscStatus,
		remoteDiscStatus,
		ifIdxStatus,
	)

	return parseBFDSessionsFromPDUs(
		statePDUs,
		diagPDUs,
		srcAddrPDUs,
		dstAddrPDUs,
		localDiscPDUs,
		remoteDiscPDUs,
		ifIdxPDUs,
		ifNames,
		ifIdxStatus.err != nil,
	)
}

func parseBFDSessionsFromPDUs(
	statePDUs, diagPDUs, srcAddrPDUs, dstAddrPDUs, localDiscPDUs, remoteDiscPDUs, ifIdxPDUs []gosnmp.SnmpPDU,
	ifNames map[int32]string,
	ifIdxWalkFailed bool,
) []BFDSessionSnapshot {
	raw := make([]BFDSessionSnapshot, 0, len(statePDUs))
	idxByKey := make(map[string]int, len(statePDUs))
	ensure := func(idx string) *BFDSessionSnapshot {
		if i, ok := idxByKey[idx]; ok {
			return &raw[i]
		}
		idxByKey[idx] = len(raw)
		raw = append(raw, BFDSessionSnapshot{
			VRF:    "default",
			State:  snmpStateUnknown,
			Source: "snmp",
		})
		return &raw[len(raw)-1]
	}

	for _, pdu := range statePDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidBFDSessState); ok {
			if st, ok := pduToInt32(pdu); ok {
				ensure(idx).State = bfdSessStateName(st)
			}
		}
	}
	for _, pdu := range diagPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidBFDSessDiag); ok {
			if diag, ok := pduToInt32(pdu); ok {
				ensure(idx).Diagnostic = "code_" + strconv.Itoa(int(diag))
			}
		}
	}
	for _, pdu := range srcAddrPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidBFDSessSrcAddr); ok {
			if ip, ok := pduToIPString(pdu); ok && net.ParseIP(ip) != nil {
				ensure(idx).LocalIP = ip
			}
		}
	}
	for _, pdu := range dstAddrPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidBFDSessDstAddr); ok {
			if ip, ok := pduToIPString(pdu); ok && net.ParseIP(ip) != nil {
				ensure(idx).RemoteIP = ip
			}
		}
	}
	for _, pdu := range localDiscPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidBFDSessDiscriminator); ok {
			if d, ok := pduToInt64(pdu); ok && d > 0 {
				val := d
				ensure(idx).LocalDisc = &val
			}
		}
	}
	for _, pdu := range remoteDiscPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidBFDSessRemoteDiscr); ok {
			if d, ok := pduToInt64(pdu); ok && d > 0 {
				val := d
				ensure(idx).RemoteDisc = &val
			}
		}
	}
	for _, pdu := range ifIdxPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidBFDSessInterface); ok {
			if ifIdx, ok := pduToInt32(pdu); ok && ifIdx > 0 {
				if name := ifNames[ifIdx]; name != "" {
					ensure(idx).InterfaceName = name
				} else {
					ensure(idx).InterfaceName = "ifIndex-" + strconv.Itoa(int(ifIdx))
				}
			}
		}
	}

	return sortedBFDSessionsWithIdentity(raw, ifIdxWalkFailed)
}

type bfdIdentityKey struct {
	vrf           string
	localIP       string
	remoteIP      string
	interfaceName string
}

func sortedBFDSessionsWithIdentity(raw []BFDSessionSnapshot, ifIdxWalkFailed bool) []BFDSessionSnapshot {
	counts := make(map[bfdIdentityKey]int, len(raw))
	for _, s := range raw {
		if s.LocalIP == "" || s.RemoteIP == "" {
			continue
		}
		if ifIdxWalkFailed && s.InterfaceName == "" {
			continue
		}
		counts[bfdIdentityKey{
			vrf:           s.VRF,
			localIP:       s.LocalIP,
			remoteIP:      s.RemoteIP,
			interfaceName: s.InterfaceName,
		}]++
	}

	out := make([]BFDSessionSnapshot, 0, len(raw))
	for _, s := range raw {
		if s.LocalIP == "" || s.RemoteIP == "" {
			continue
		}
		if ifIdxWalkFailed && s.InterfaceName == "" {
			continue
		}
		key := bfdIdentityKey{
			vrf:           s.VRF,
			localIP:       s.LocalIP,
			remoteIP:      s.RemoteIP,
			interfaceName: s.InterfaceName,
		}
		if counts[key] != 1 {
			continue
		}
		out = append(out, s)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].RemoteIP != out[j].RemoteIP {
			return out[i].RemoteIP < out[j].RemoteIP
		}
		if out[i].LocalIP != out[j].LocalIP {
			return out[i].LocalIP < out[j].LocalIP
		}
		return out[i].InterfaceName < out[j].InterfaceName
	})
	return out
}
