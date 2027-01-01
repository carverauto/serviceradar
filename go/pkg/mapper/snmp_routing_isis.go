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

func isisAdjStateName(state int32) string {
	switch state {
	case 1:
		return snmpStateDown
	case 2:
		return "initializing"
	case 3:
		return "up"
	case 4:
		return "failed"
	default:
		return snmpStateUnknown
	}
}

func parseISISCircIfIndexMap(circIfIndexPDUs []gosnmp.SnmpPDU) map[string]int32 {
	out := make(map[string]int32, len(circIfIndexPDUs))
	for _, pdu := range circIfIndexPDUs {
		if circIdx, ok := cutOIDPrefix(pdu.Name, oidISISCircIfIndex); ok {
			if ifIdx, ok := pduToInt32(pdu); ok && ifIdx > 0 {
				out[circIdx] = ifIdx
			}
		}
	}
	return out
}

func resolveISISInterfaceName(adjSuffix string, circIfIndex map[string]int32, ifNames map[int32]string) string {
	circIdx := adjSuffix
	if dot := strings.IndexByte(adjSuffix, '.'); dot > 0 {
		circIdx = adjSuffix[:dot]
	}
	if ifIdx, ok := circIfIndex[circIdx]; ok && ifIdx > 0 {
		if name := ifNames[ifIdx]; name != "" {
			return name
		}
		return "ifIndex-" + strconv.Itoa(int(ifIdx))
	}
	return ""
}

func parseISISAdjacenciesFromPDUs(
	statePDUs, sysIDPDUs, usagePDUs, lastUpTimePDUs, circIfIndexPDUs []gosnmp.SnmpPDU,
	ifNames map[int32]string,
	sysUpTimeTicks int64,
) []IGPAdjacencySnapshot {
	circIfIndex := parseISISCircIfIndexMap(circIfIndexPDUs)
	out := make([]IGPAdjacencySnapshot, 0, len(statePDUs))
	idxByKey := make(map[string]int, len(statePDUs))
	ensure := func(idx string) *IGPAdjacencySnapshot {
		if i, ok := idxByKey[idx]; ok {
			return &out[i]
		}
		idxByKey[idx] = len(out)
		out = append(out, IGPAdjacencySnapshot{
			Protocol:      "isis",
			LevelOrArea:   "L1/L2",
			InterfaceName: resolveISISInterfaceName(idx, circIfIndex, ifNames),
			NeighborID:    idx,
			State:         snmpStateUnknown,
			Source:        "snmp",
		})
		return &out[len(out)-1]
	}

	for _, pdu := range statePDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidISISAdjState); ok {
			if st, ok := pduToInt32(pdu); ok {
				ensure(idx).State = isisAdjStateName(st)
			}
		}
	}
	for _, pdu := range sysIDPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidISISAdjNeighSysID); ok {
			if raw, ok := pdu.Value.([]byte); ok && len(raw) > 0 {
				if len(raw) == 6 {
					var mac [6]byte
					copy(mac[:], raw)
					ensure(idx).NeighborID = formatMAC6(mac)
				} else {
					ensure(idx).NeighborID = formatMACAddress(raw)
				}
			}
		}
	}
	for _, pdu := range usagePDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidISISAdjUsage); ok {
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
	if sysUpTimeTicks > 0 {
		for _, pdu := range lastUpTimePDUs {
			if idx, ok := cutOIDPrefix(pdu.Name, oidISISAdjLastUpTime); ok {
				if lastUp, ok := pduToInt64(pdu); ok && lastUp > 0 && sysUpTimeTicks >= lastUp {
					a := ensure(idx)
					if a.State == "up" {
						secs := (sysUpTimeTicks - lastUp) / 100
						a.UptimeSeconds = &secs
					}
				}
			}
		}
	}

	for i := range out {
		if out[i].State != "up" {
			zero := int64(0)
			out[i].UptimeSeconds = &zero
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].NeighborID < out[j].NeighborID })
	return out
}
