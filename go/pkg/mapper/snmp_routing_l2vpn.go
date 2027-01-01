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

func (e *DiscoveryEngine) collectL2VPNServices(
	client *gosnmp.GoSNMP,
	ifNames map[int32]string,
) []L2VPNServiceSnapshot {
	return parseL2VPNServicesFromPDUs(
		ifNames,
		boundedRoutingPDUs(client, oidMPLSL3VPNVrfRD),
		boundedRoutingPDUs(client, oidMPLSL3VPNVrfOperState),
		boundedRoutingPDUs(client, oidMPLSL3VPNVrfActiveIfs),
		boundedRoutingPDUs(client, oidMPLSL3VPNIfConfRowStatus),
		boundedRoutingPDUs(client, oidPWName),
		boundedRoutingPDUs(client, oidPWOperStatus),
		boundedRoutingPDUs(client, oidPWAdminStatus),
		boundedRoutingPDUs(client, oidPWPeerAddr),
		boundedRoutingPDUs(client, oidVPLSConfigName),
		boundedRoutingPDUs(client, oidVPLSConfigAdminStatus),
		boundedRoutingPDUs(client, oidVPLSStatusOperStatus),
		boundedRoutingPDUs(client, oidVPLSStatusPeerCount),
		boundedRoutingPDUs(client, oidVPLSStatusMacCount),
		boundedRoutingPDUs(client, oidVPLSConfigMacLimit),
		boundedRoutingPDUs(client, oidVPLSPwBindRowStatus),
		boundedRoutingPDUs(client, oidSPBMTopSrvIsid),
	)
}

func parseL2VPNServicesFromPDUs(
	ifNames map[int32]string,
	vrfRDPDUs, vrfOperPDUs, vrfActiveIfsPDUs, vrfIfConfPDUs []gosnmp.SnmpPDU,
	pwNamePDUs, pwOperPDUs, pwAdminPDUs, pwPeerPDUs []gosnmp.SnmpPDU,
	vplsNamePDUs, vplsAdminPDUs, vplsOperPDUs, vplsPeerCountPDUs, vplsMacCountPDUs, vplsMacLimitPDUs, vplsBindPDUs []gosnmp.SnmpPDU,
	spbmIsidPDUs []gosnmp.SnmpPDU,
) []L2VPNServiceSnapshot {
	services := make([]L2VPNServiceSnapshot, 0)
	services = appendVRFServices(services, ifNames, vrfRDPDUs, vrfOperPDUs, vrfActiveIfsPDUs, vrfIfConfPDUs)

	pwStates := collectUpDownMap(pwOperPDUs, oidPWOperStatus)
	pwAdmin := collectUpDownMap(pwAdminPDUs, oidPWAdminStatus)
	pwPeers := make(map[string]string, len(pwPeerPDUs))
	for _, pdu := range pwPeerPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidPWPeerAddr); ok {
			if ip, ok := pduToIPString(pdu); ok {
				pwPeers[idx] = ip
			}
		}
	}
	for _, pdu := range pwNamePDUs {
		idx, ok := cutOIDPrefix(pdu.Name, oidPWName)
		if !ok {
			continue
		}
		name, _ := snmpStringValue(pdu)
		if strings.TrimSpace(name) == "" {
			name = "PW-" + idx
		}
		state := defaultState(pwStates[idx])
		admin := defaultState(pwAdmin[idx])
		circuits := []AttachmentCircuitSnapshot{}
		peCount := 0
		if peerIP := pwPeers[idx]; peerIP != "" {
			peCount = 1
			circuits = append(circuits, AttachmentCircuitSnapshot{PeerIP: peerIP, Status: state})
		}
		services = append(services, L2VPNServiceSnapshot{
			AttachmentCircuits: circuits,
			ServiceType:        "vpws",
			ServiceName:        strings.TrimSpace(name),
			ServiceID:          idx,
			OperState:          state,
			AdminState:         admin,
			Source:             "snmp",
			PECount:            peCount,
		})
	}

	services = appendVPLSServices(services, pwPeers, pwStates,
		vplsNamePDUs, vplsAdminPDUs, vplsOperPDUs, vplsPeerCountPDUs, vplsMacCountPDUs, vplsMacLimitPDUs, vplsBindPDUs)
	services = appendSPBMServices(services, spbmIsidPDUs)

	sort.Slice(services, func(i, j int) bool {
		if services[i].ServiceType != services[j].ServiceType {
			return services[i].ServiceType < services[j].ServiceType
		}
		return services[i].ServiceName < services[j].ServiceName
	})

	return services
}

func collectUpDownMap(pdus []gosnmp.SnmpPDU, base string) map[string]string {
	out := make(map[string]string, len(pdus))
	for _, pdu := range pdus {
		if idx, ok := cutOIDPrefix(pdu.Name, base); ok {
			if st, ok := pduToInt32(pdu); ok {
				if st == 1 {
					out[idx] = "up"
				} else {
					out[idx] = snmpStateDown
				}
			}
		}
	}
	return out
}

func defaultState(s string) string {
	if s == "" {
		return snmpStateUnknown
	}
	return s
}

func appendVRFServices(
	services []L2VPNServiceSnapshot, ifNames map[int32]string,
	vrfRDPDUs, vrfOperPDUs, vrfActiveIfsPDUs, vrfIfConfPDUs []gosnmp.SnmpPDU,
) []L2VPNServiceSnapshot {
	vrfStates := collectUpDownMap(vrfOperPDUs, oidMPLSL3VPNVrfOperState)
	vrfActiveCount := make(map[string]int, len(vrfActiveIfsPDUs))
	for _, pdu := range vrfActiveIfsPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidMPLSL3VPNVrfActiveIfs); ok {
			if c, ok := pduToInt32(pdu); ok && c >= 0 {
				vrfActiveCount[idx] = int(c)
			}
		}
	}
	vrfCircuits := make(map[string][]AttachmentCircuitSnapshot)
	for _, pdu := range vrfIfConfPDUs {
		parts, ok := oidSuffixParts(pdu.Name, oidMPLSL3VPNIfConfRowStatus)
		if !ok || len(parts) < 2 {
			continue
		}
		ifIdx, err := strconv.ParseInt(parts[len(parts)-1], 10, 32)
		if err != nil || ifIdx <= 0 {
			continue
		}
		vrfKey := strings.Join(parts[:len(parts)-1], ".")
		ifName := ifNames[int32(ifIdx)]
		if ifName == "" {
			ifName = "ifIndex-" + strconv.Itoa(int(ifIdx))
		}
		vrfCircuits[vrfKey] = append(vrfCircuits[vrfKey], AttachmentCircuitSnapshot{
			InterfaceName: ifName,
			Status:        snmpStateActive,
		})
	}
	for _, pdu := range vrfRDPDUs {
		idx, ok := cutOIDPrefix(pdu.Name, oidMPLSL3VPNVrfRD)
		if !ok {
			continue
		}
		rd, _ := snmpStringValue(pdu)
		state := defaultState(vrfStates[idx])
		circuits := vrfCircuits[idx]
		if circuits == nil {
			circuits = []AttachmentCircuitSnapshot{}
		}
		peCount := vrfActiveCount[idx]
		if peCount == 0 {
			peCount = len(circuits)
		}
		services = append(services, L2VPNServiceSnapshot{
			AttachmentCircuits: circuits,
			ServiceType:        "vrf",
			ServiceName:        decodeDisplayIndex(idx),
			ServiceID:          idx,
			VrfRD:              strings.TrimSpace(rd),
			OperState:          state,
			AdminState:         state,
			Source:             "snmp",
			PECount:            peCount,
		})
	}
	return services
}

func appendVPLSServices(
	services []L2VPNServiceSnapshot, pwPeers, pwStates map[string]string,
	vplsNamePDUs, vplsAdminPDUs, vplsOperPDUs, vplsPeerCountPDUs, vplsMacCountPDUs, vplsMacLimitPDUs, vplsBindPDUs []gosnmp.SnmpPDU,
) []L2VPNServiceSnapshot {
	vplsSlice := make([]L2VPNServiceSnapshot, 0, len(vplsNamePDUs))
	idxByID := make(map[string]int, len(vplsNamePDUs))
	ensureVPLS := func(idx string) *L2VPNServiceSnapshot {
		if i, ok := idxByID[idx]; ok {
			return &vplsSlice[i]
		}
		idxByID[idx] = len(vplsSlice)
		vplsSlice = append(vplsSlice, L2VPNServiceSnapshot{
			AttachmentCircuits: []AttachmentCircuitSnapshot{},
			ServiceType:        "vpls",
			ServiceName:        "VPLS-" + idx,
			ServiceID:          idx,
			OperState:          snmpStateUnknown,
			AdminState:         snmpStateUnknown,
			Source:             "snmp",
		})
		return &vplsSlice[len(vplsSlice)-1]
	}

	for _, pdu := range vplsNamePDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidVPLSConfigName); ok {
			if name, ok := snmpStringValue(pdu); ok && strings.TrimSpace(name) != "" {
				ensureVPLS(idx).ServiceName = strings.TrimSpace(name)
			}
		}
	}
	for _, pdu := range vplsAdminPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidVPLSConfigAdminStatus); ok {
			if st, ok := pduToInt32(pdu); ok {
				if st == 1 {
					ensureVPLS(idx).AdminState = "up"
				} else {
					ensureVPLS(idx).AdminState = snmpStateDown
				}
			}
		}
	}
	for _, pdu := range vplsOperPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidVPLSStatusOperStatus); ok {
			if st, ok := pduToInt32(pdu); ok {
				if st == 1 {
					ensureVPLS(idx).OperState = "up"
				} else {
					ensureVPLS(idx).OperState = snmpStateDown
				}
			}
		}
	}
	for _, pdu := range vplsPeerCountPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidVPLSStatusPeerCount); ok {
			if c, ok := pduToInt32(pdu); ok && c >= 0 {
				ensureVPLS(idx).PECount = int(c)
			}
		}
	}
	for _, pdu := range vplsMacCountPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidVPLSStatusMacCount); ok {
			if c, ok := pduToInt64(pdu); ok && c >= 0 {
				ensureVPLS(idx).MACFDBCount = c
			}
		}
	}
	for _, pdu := range vplsMacLimitPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidVPLSConfigMacLimit); ok {
			if lim, ok := pduToInt64(pdu); ok && lim > 0 {
				v := lim
				ensureVPLS(idx).MACFDBLimit = &v
			}
		}
	}
	for _, pdu := range vplsBindPDUs {
		parts, ok := oidSuffixParts(pdu.Name, oidVPLSPwBindRowStatus)
		if !ok || len(parts) < 2 {
			continue
		}
		vplsIdx, pwIdx := parts[0], parts[1]
		s := ensureVPLS(vplsIdx)
		s.AttachmentCircuits = append(s.AttachmentCircuits, AttachmentCircuitSnapshot{
			InterfaceName: "pw-" + pwIdx,
			PeerIP:        pwPeers[pwIdx],
			Status:        pwStates[pwIdx],
		})
	}
	for i := range vplsSlice {
		if vplsSlice[i].PECount == 0 && len(vplsSlice[i].AttachmentCircuits) > 0 {
			vplsSlice[i].PECount = len(vplsSlice[i].AttachmentCircuits)
		}
		services = append(services, vplsSlice[i])
	}
	return services
}

func appendSPBMServices(services []L2VPNServiceSnapshot, spbmIsidPDUs []gosnmp.SnmpPDU) []L2VPNServiceSnapshot {
	spbmSlice := make([]L2VPNServiceSnapshot, 0, len(spbmIsidPDUs))
	idxByIsid := make(map[string]int, len(spbmIsidPDUs))
	for _, pdu := range spbmIsidPDUs {
		parts, ok := oidSuffixParts(pdu.Name, oidSPBMTopSrvIsid)
		if !ok || len(parts) == 0 {
			continue
		}
		isid := parts[len(parts)-1]
		if v, ok := pduToInt64(pdu); ok && v > 0 {
			isid = strconv.FormatInt(v, 10)
		}
		idx, exists := idxByIsid[isid]
		if !exists {
			idx = len(spbmSlice)
			idxByIsid[isid] = idx
			spbmSlice = append(spbmSlice, L2VPNServiceSnapshot{
				AttachmentCircuits: []AttachmentCircuitSnapshot{},
				ServiceType:        "spbm",
				ServiceName:        "SPBM-ISID-" + isid,
				ServiceID:          isid,
				OperState:          "up",
				AdminState:         "up",
				Source:             "snmp",
			})
		}
		spbmSlice[idx].PECount++
		spbmSlice[idx].AttachmentCircuits = append(spbmSlice[idx].AttachmentCircuits, AttachmentCircuitSnapshot{
			InterfaceName: "spbm-" + strings.Join(parts, "."),
			Status:        "up",
		})
	}
	return append(services, spbmSlice...)
}

func decodeDisplayIndex(oidIndex string) string {
	parts := strings.Split(oidIndex, ".")
	if len(parts) < 2 {
		return oidIndex
	}
	n, err := strconv.Atoi(parts[0])
	if err != nil || n <= 0 || n != len(parts)-1 {
		return oidIndex
	}
	buf := make([]byte, n)
	for i := 0; i < n; i++ {
		b, convErr := strconv.Atoi(parts[i+1])
		if convErr != nil || b < 32 || b > 126 {
			return oidIndex
		}
		buf[i] = byte(b)
	}
	return string(buf)
}
