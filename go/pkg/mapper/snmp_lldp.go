/*
 * Copyright 2025 Carver Automation Corporation.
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
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"

	"github.com/gosnmp/gosnmp"
)

const (
	defaultLLDPPartsCount = 11
	// LLDP-MIB assigns different macAddress values to the two subtype enums.
	lldpChassisMAC = 4
	lldpPortMAC    = 3
)

// The walk visits whole columns at a time. Keep subtype evidence on the
// exact (timeMark, localPort, remIndex) row until all columns have arrived.
type lldpRemoteRow struct {
	TopologyLink
	chassisSubtype int32
	portSubtype    int32
}

type lldpRemoteTable map[string]*lldpRemoteRow

// processLLDPRemoteTableEntry processes a single LLDP remote table entry
func (e *DiscoveryEngine) processLLDPRemoteTableEntry(
	pdu gosnmp.SnmpPDU, linkMap lldpRemoteTable, targetIP string, job *DiscoveryJob) error {
	parts := strings.Split(pdu.Name, ".")
	if len(parts) < defaultLLDPPartsCount {
		return nil
	}

	// Extract timeMark.localPort.index from OID
	// Format: .1.0.8802.1.1.2.1.4.1.1.X.timeMark.localPort.index
	timeMark := parts[len(parts)-3]
	localPort := parts[len(parts)-2]
	index := parts[len(parts)-1]

	key := fmt.Sprintf("%s.%s.%s", timeMark, localPort, index)

	// Get the actual device ID from the discovered device
	job.mu.RLock()

	var localDeviceID string

	for _, device := range job.Results.Devices {
		if device.IP == targetIP {
			localDeviceID = device.DeviceID
			break
		}
	}

	job.mu.RUnlock()

	// Create topology link if not exists
	if _, exists := linkMap[key]; !exists {
		localPortIdx, _ := strconv.Atoi(localPort)
		linkMap[key] = &lldpRemoteRow{TopologyLink: TopologyLink{
			Protocol:      "LLDP",
			LocalDeviceIP: targetIP,
			LocalDeviceID: localDeviceID,
			LocalIfIndex:  safeInt32(localPortIdx),
			Metadata:      make(map[string]string),
		}}
	}

	e.processLLDPOIDSuffix(parts[len(parts)-4], pdu, linkMap[key])
	return nil
}

func (e *DiscoveryEngine) processLLDPOIDSuffix(column string, pdu gosnmp.SnmpPDU, row *lldpRemoteRow) {
	switch column {
	case "4":
		row.chassisSubtype, _ = e.getInt32FromPDU(pdu, "lldpRemChassisIdSubtype")
	case "5":
		row.NeighborChassisID, _ = snmpStringValue(pdu)
	case "6":
		row.portSubtype, _ = e.getInt32FromPDU(pdu, "lldpRemPortIdSubtype")
	case "7":
		row.NeighborPortID, _ = snmpStringValue(pdu)
	case "8":
		row.NeighborPortDescr, _ = snmpStringValue(pdu)
	case "9":
		row.NeighborSystemName, _ = snmpStringValue(pdu)
	}
}

const (
	// 5
	defaultByteLengthCheck = 5
)

// processLLDPManagementAddress processes LLDP management address entries.
// IEEE 802.1AB puts the neighbor IPv4 in the table INDEX (length-prefixed
// octets after AddressFamilyNumbers). lldpd/AgentX exposes that as INTEGER
// lldpRemManAddrIfSubtype rows. Cisco-ish agents still send a typed
// OctetString value; accept both.
func (*DiscoveryEngine) processLLDPManagementAddress(pdu gosnmp.SnmpPDU, linkMap lldpRemoteTable) error {
	// A neighbor may have several management addresses, and the two walks
	// can observe different neighbors. Never lend an address to another row.
	row := linkMap[lldpManagementAddressLinkKey(pdu.Name)]
	if row == nil || row.NeighborMgmtAddr != "" {
		return nil
	}

	row.NeighborMgmtAddr = lldpManagementIPv4FromOID(pdu.Name)
	if row.NeighborMgmtAddr == "" {
		row.NeighborMgmtAddr = lldpManagementIPv4FromPDUValue(pdu)
	}

	return nil
}

func lldpManagementIPv4FromPDUValue(pdu gosnmp.SnmpPDU) string {
	if pdu.Type != gosnmp.OctetString {
		return ""
	}

	bytes, ok := pdu.Value.([]byte)
	if !ok {
		return ""
	}

	if len(bytes) >= defaultByteLengthCheck && bytes[0] == 1 {
		return net.IPv4(bytes[1], bytes[2], bytes[3], bytes[4]).String()
	}

	if len(bytes) == 4 {
		return net.IPv4(bytes[0], bytes[1], bytes[2], bytes[3]).String()
	}

	return ""
}

func lldpManagementAddressLinkKey(oid string) string {
	parts := lldpManagementAddressIndexParts(oid)
	if len(parts) < 3 {
		return ""
	}

	return fmt.Sprintf("%s.%s.%s", parts[0], parts[1], parts[2])
}

func lldpManagementAddressIndexParts(oid string) []string {
	base := strings.TrimPrefix(oidLLDPRemManAddr, ".")
	trimmed := strings.TrimPrefix(oid, ".")
	prefix := base + "."
	if !strings.HasPrefix(trimmed, prefix) {
		return nil
	}

	return strings.Split(strings.TrimPrefix(trimmed, prefix), ".")
}

// lldpManagementIPv4FromOID reads the IPv4 management address from the
// lldpRemManAddrTable INDEX. Encoding is:
//
//	timeMark.localPort.remIndex.addrSubtype.addr
//
// where addrSubtype 1 is IPv4 and addr is either length-prefixed
// (`4.10.99.0.12`) as lldpd emits, or four raw octets.
func lldpManagementIPv4FromOID(oid string) string {
	parts := lldpManagementAddressIndexParts(oid)
	if len(parts) < 5 {
		return ""
	}

	if parts[3] != "1" {
		return ""
	}

	return parseLLDPIPv4Index(parts[4:])
}

func parseLLDPIPv4Index(parts []string) string {
	if len(parts) >= 5 && parts[0] == "4" {
		if ip := ipv4FromOIDParts(parts[1:5]); ip != "" {
			return ip
		}
	}

	if len(parts) >= 4 {
		return ipv4FromOIDParts(parts[:4])
	}

	return ""
}

func ipv4FromOIDParts(parts []string) string {
	if len(parts) != 4 {
		return ""
	}

	octets := make([]byte, 4)

	for i, part := range parts {
		n, err := strconv.Atoi(part)
		if err != nil || n < 0 || n > 255 {
			return ""
		}

		octets[i] = byte(n)
	}

	ip := net.IPv4(octets[0], octets[1], octets[2], octets[3])
	if ip.IsUnspecified() {
		return ""
	}

	return ip.String()
}

// isValidLLDPLink checks if a link has at least one neighbor identifier
func (*DiscoveryEngine) isValidLLDPLink(link *TopologyLink) bool {
	return link.NeighborChassisID != "" || link.NeighborSystemName != "" || link.NeighborPortID != ""
}

// addLLDPMetadata adds metadata to a link
func (*DiscoveryEngine) addLLDPMetadata(link *TopologyLink, jobID string) {
	link.Metadata["discovery_id"] = jobID
	link.Metadata["discovery_time"] = time.Now().Format(time.RFC3339)
	link.Metadata["protocol"] = "LLDP"
	link.Metadata["source"] = "lldp"
}

// finalizeLLDPLinks validates and finalizes LLDP links
func (e *DiscoveryEngine) finalizeLLDPLinks(
	linkMap lldpRemoteTable, job *DiscoveryJob) ([]*TopologyLink, error) {
	links := make([]*TopologyLink, 0, len(linkMap))

	for _, row := range linkMap {
		link := &row.TopologyLink
		link.NeighborChassisID = formatLLDPID(link.NeighborChassisID, row.chassisSubtype, lldpChassisMAC)
		link.NeighborPortID = formatLLDPID(link.NeighborPortID, row.portSubtype, lldpPortMAC)

		if !e.isValidLLDPLink(link) {
			continue
		}

		e.addLLDPMetadata(link, job.ID)
		links = append(links, link)
	}

	if len(links) == 0 {
		return nil, ErrNoLLDPNeighborsFound
	}

	return links, nil
}

// queryLLDP queries LLDP topology information
func (e *DiscoveryEngine) queryLLDP(client *gosnmp.GoSNMP, targetIP string, job *DiscoveryJob) ([]*TopologyLink, error) {
	linkMap := make(lldpRemoteTable)

	// Walk LLDP remote table
	err := client.BulkWalk(oidLLDPRemTable, func(pdu gosnmp.SnmpPDU) error {
		return e.processLLDPRemoteTableEntry(pdu, linkMap, targetIP, job)
	})
	if err != nil {
		return nil, fmt.Errorf("failed to walk LLDP table: %w", err)
	}

	// Walk LLDP management address table for neighbor IPs. A missing table
	// must not discard remTable neighbors — recursion needs the links even
	// when mgmt IPs are absent.
	if err = client.BulkWalk(oidLLDPRemManAddr, func(pdu gosnmp.SnmpPDU) error {
		return e.processLLDPManagementAddress(pdu, linkMap)
	}); err != nil && e.logger != nil {
		e.logger.Debug().Str("job_id", job.ID).Str("target_ip", targetIP).Err(err).
			Msg("LLDP management address walk failed")
	}

	return e.finalizeLLDPLinks(linkMap, job)
}
