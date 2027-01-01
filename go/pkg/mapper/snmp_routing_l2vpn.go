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
	truncated, failedTables map[string]bool,
) []L2VPNServiceSnapshot {
	vrfRDPDUs, s1 := boundedRoutingPDUs(client, oidMPLSL3VPNVrfRD)
	vrfOperPDUs, s2 := boundedRoutingPDUs(client, oidMPLSL3VPNVrfOperState)
	vrfIfConfPDUs, s3 := boundedRoutingPDUs(client, oidMPLSL3VPNIfConfRowStatus)
	pwNamePDUs, s4 := boundedRoutingPDUs(client, oidPWName)
	pwOperPDUs, s5 := boundedRoutingPDUs(client, oidPWOperStatus)
	pwAdminPDUs, s6 := boundedRoutingPDUs(client, oidPWAdminStatus)
	pwPeerPDUs, s7 := boundedRoutingPDUs(client, oidPWPeerAddr)
	vplsNamePDUs, s8 := boundedRoutingPDUs(client, oidVPLSConfigName)
	vplsAdminPDUs, s9 := boundedRoutingPDUs(client, oidVPLSConfigAdminStatus)
	vplsOperPDUs, s10 := boundedRoutingPDUs(client, oidVPLSStatusOperStatus)
	vplsPeerCountPDUs, s11 := boundedRoutingPDUs(client, oidVPLSStatusPeerCount)
	vplsBindPDUs, s12 := boundedRoutingPDUs(client, oidVPLSPwBindRowStatus)
	vplsFdbLimitPDUs, s13 := boundedRoutingPDUs(client, oidTimetraSvcTlsFdbTableSize)
	vplsFdbCountPDUs, s14 := boundedRoutingPDUs(client, oidTimetraSvcTlsFdbNumEntries)
	spbmIsidPDUs, s15 := boundedRoutingPDUs(client, oidSPBMTopSrvIsid)

	recordL2TableStatus(
		"l2vpn_services",
		truncated,
		failedTables,
		s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15,
	)

	return parseL2VPNServicesFromPDUs(
		ifNames,
		vrfRDPDUs,
		vrfOperPDUs,
		vrfIfConfPDUs,
		pwNamePDUs,
		pwOperPDUs,
		pwAdminPDUs,
		pwPeerPDUs,
		vplsNamePDUs,
		vplsAdminPDUs,
		vplsOperPDUs,
		vplsPeerCountPDUs,
		vplsBindPDUs,
		vplsFdbLimitPDUs,
		vplsFdbCountPDUs,
		spbmIsidPDUs,
	)
}

func parseL2VPNServicesFromPDUs(
	ifNames map[int32]string,
	vrfRDPDUs, vrfOperPDUs, vrfIfConfPDUs []gosnmp.SnmpPDU,
	pwNamePDUs, pwOperPDUs, pwAdminPDUs, pwPeerPDUs []gosnmp.SnmpPDU,
	vplsNamePDUs, vplsAdminPDUs, vplsOperPDUs, vplsPeerCountPDUs, vplsBindPDUs,
	vplsFdbLimitPDUs, vplsFdbCountPDUs []gosnmp.SnmpPDU,
	spbmIsidPDUs []gosnmp.SnmpPDU,
) []L2VPNServiceSnapshot {
	services := make([]L2VPNServiceSnapshot, 0)
	services = appendVRFServices(services, ifNames, vrfRDPDUs, vrfOperPDUs, vrfIfConfPDUs)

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
		vplsNamePDUs, vplsAdminPDUs, vplsOperPDUs, vplsPeerCountPDUs, vplsBindPDUs,
		vplsFdbLimitPDUs, vplsFdbCountPDUs)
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
	vrfRDPDUs, vrfOperPDUs, vrfIfConfPDUs []gosnmp.SnmpPDU,
) []L2VPNServiceSnapshot {
	vrfStates := collectUpDownMap(vrfOperPDUs, oidMPLSL3VPNVrfOperState)
	vrfCircuits := make(map[string][]AttachmentCircuitSnapshot)
	for _, pdu := range vrfIfConfPDUs {
		rowStatus, statusOK := pduToInt32(pdu)
		if !statusOK || rowStatus != 1 {
			continue
		}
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
		services = append(services, L2VPNServiceSnapshot{
			AttachmentCircuits: circuits,
			ServiceType:        "vrf",
			ServiceName:        decodeDisplayIndex(idx),
			ServiceID:          idx,
			VrfRD:              strings.TrimSpace(rd),
			OperState:          state,
			AdminState:         state,
			Source:             "snmp",
		})
	}
	return services
}

func appendVPLSServices(
	services []L2VPNServiceSnapshot, pwPeers, pwStates map[string]string,
	vplsNamePDUs, vplsAdminPDUs, vplsOperPDUs, vplsPeerCountPDUs, vplsBindPDUs,
	vplsFdbLimitPDUs, vplsFdbCountPDUs []gosnmp.SnmpPDU,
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
	for _, pdu := range vplsBindPDUs {
		rowStatus, statusOK := pduToInt32(pdu)
		if !statusOK || rowStatus != 1 {
			continue
		}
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
	for _, pdu := range vplsFdbLimitPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidTimetraSvcTlsFdbTableSize); ok {
			if limit, ok := pduToInt64(pdu); ok && limit > 0 {
				v := limit
				ensureVPLS(idx).MACFDBLimit = &v
			}
		}
	}
	for _, pdu := range vplsFdbCountPDUs {
		if idx, ok := cutOIDPrefix(pdu.Name, oidTimetraSvcTlsFdbNumEntries); ok {
			if count, ok := pduToInt64(pdu); ok && count >= 0 {
				ensureVPLS(idx).MACFDBCount = count
			}
		}
	}
	return append(services, vplsSlice...)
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
