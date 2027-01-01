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
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/gosnmp/gosnmp"
)

// performHardwareDiscovery walks ENTITY-MIB, ENTITY-SENSOR-MIB, Cisco entity
// sensors, Juniper DOM, HOST-RESOURCES-MIB CPU, and Arista TCAM tables on a
// best-effort basis and publishes JetStream envelopes through
// HardwareTelemetryPublisher when supported by the engine's publisher.
func (e *DiscoveryEngine) performHardwareDiscovery(
	ctx context.Context, job *DiscoveryJob, client *gosnmp.GoSNMP, snmpTargetIP string,
) {
	hwPub, ok := e.publisher.(HardwareTelemetryPublisher)
	if !ok || client == nil {
		return
	}

	phase, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	client.Context = phase
	defer func() { client.Context = ctx }()

	deviceID := e.lookupLocalDeviceID(job, snmpTargetIP)
	if deviceID == "" {
		deviceID = snmpTargetIP
	}

	envelopes := e.collectHardwareEnvelopes(client, deviceID, snmpTargetIP, job)
	if len(envelopes) == 0 {
		return
	}

	if err := hwPub.PublishHardwareTelemetry(phase, envelopes); err != nil && e.logger != nil {
		e.logger.Debug().
			Str("job_id", job.ID).
			Str("target_ip", snmpTargetIP).
			Err(err).
			Msg("Failed to publish SNMP hardware telemetry envelopes")
	}
}

func (e *DiscoveryEngine) collectHardwareEnvelopes(
	client *gosnmp.GoSNMP, deviceID, snmpTargetIP string, job *DiscoveryJob,
) []HardwareMetricEnvelope {
	walkComplete := func(root string) ([]SNMPWalkEntry, bool) {
		entries, truncated, err := walkHardwareTable(client, root)
		if err != nil {
			return nil, true
		}
		if truncated {
			if e.logger != nil {
				e.logger.Warn().
					Str("target_ip", snmpTargetIP).
					Str("root_oid", root).
					Int("limit", maxHardwareWalkEntries).
					Msg("Skipping truncated hardware SNMP table walk to avoid publishing incomplete state")
			}
			return nil, true
		}
		return entries, false
	}

	entEntries, entIncomplete := walkComplete(oidEntPhysicalTable)
	entities := ParseEntityPhysicalTable(entEntries)
	ifNamesByIdx, entityToIfIndex := mapEntitiesToInterfaces(entities, deviceID, snmpTargetIP, job)

	var sensors []HardwareSensorSample
	if !entIncomplete {
		stdSensorEntries, _ := walkComplete(oidEntPhySensorTable)
		ciscoSensorEntries, _ := walkComplete(oidCiscoEntSensorTable)
		ciscoThrEntries, ciscoThrIncomplete := walkComplete(oidCiscoEntSensorThresholdTable)

		if !ciscoThrIncomplete {
			sensorEntries := make([]SNMPWalkEntry, 0, len(stdSensorEntries)+len(ciscoSensorEntries)+len(ciscoThrEntries))
			sensorEntries = append(sensorEntries, stdSensorEntries...)
			sensorEntries = append(sensorEntries, ciscoSensorEntries...)
			sensorEntries = append(sensorEntries, ciscoThrEntries...)
			sensors = ParseEntitySensorTable(sensorEntries, entities, entityToIfIndex)
		}
	}

	domSamples := collectOpticalDOMSamples(
		func(root string) []SNMPWalkEntry {
			entries, _ := walkComplete(root)
			return entries
		},
		sensors, entities, ifNamesByIdx, entityToIfIndex,
	)

	var resources []HardwareResourceSample
	if cpuEntries, cpuTrunc, cpuErr := walkHardwareTable(client, OIDHrProcessorLoad); cpuErr == nil {
		if cpuTrunc && e.logger != nil {
			e.logger.Warn().
				Str("target_ip", snmpTargetIP).
				Str("root_oid", OIDHrProcessorLoad).
				Int("limit", maxHardwareWalkEntries).
				Msg("Truncated single-column CPU load walk at entry limit")
		}
		resources = ParseHostResourcesCPU(cpuEntries)
	}
	if hrStorageEntries, _ := walkComplete(oidHrStorageTable); len(hrStorageEntries) > 0 {
		resources = append(resources, ParseHostResourcesMemory(hrStorageEntries)...)
	}
	var vendorResEntries []SNMPWalkEntry
	if entries, _ := walkComplete(oidCiscoMemoryPoolTable); len(entries) > 0 {
		vendorResEntries = append(vendorResEntries, entries...)
	}
	if entries, _ := walkComplete(oidCiscoCPUTotalTable); len(entries) > 0 {
		vendorResEntries = append(vendorResEntries, entries...)
	}
	if entries, _ := walkComplete(oidJnxOperatingTable); len(entries) > 0 {
		vendorResEntries = append(vendorResEntries, entries...)
	}
	resources = append(resources, ParseVendorModuleResources(vendorResEntries)...)
	if aristaEntries, _ := walkComplete(oidAristaHWUtilTable); len(aristaEntries) > 0 {
		resources = append(resources, ParseAristaHardwareUtilTable(aristaEntries)...)
	}

	observedAt := time.Now().UTC()
	out := buildEntityJetStreamEnvelopesWithTarget(deviceID, snmpTargetIP, entities, observedAt)
	out = append(out, buildSensorJetStreamEnvelopesWithTarget(deviceID, snmpTargetIP, sensors, observedAt)...)
	out = append(out, buildOpticalJetStreamEnvelopesWithTarget(deviceID, snmpTargetIP, domSamples, observedAt)...)
	out = append(out, buildResourceJetStreamEnvelopesWithTarget(deviceID, snmpTargetIP, resources, observedAt)...)
	return out
}

// mapEntitiesToInterfaces builds an inverted name->ifIndex index once (O(E+I))
// instead of scanning all interfaces for every physical entity (O(E*I)).
func mapEntitiesToInterfaces(
	entities map[string]HardwareEntitySnapshot,
	deviceID, snmpTargetIP string,
	job *DiscoveryJob,
) (map[int]string, map[string]int) {
	ifNamesByIdx := make(map[int]string)
	entityToIfIndex := make(map[string]int)
	if job != nil {
		job.mu.RLock()
		for _, iface := range job.Results.Interfaces {
			if iface != nil && (iface.DeviceID == deviceID || iface.DeviceIP == snmpTargetIP) && iface.IfIndex > 0 {
				ifNamesByIdx[int(iface.IfIndex)] = iface.IfName
			}
		}
		job.mu.RUnlock()
	}
	ifIndexByName := make(map[string]int, len(ifNamesByIdx))
	for ifIdx, name := range ifNamesByIdx {
		if name != "" {
			ifIndexByName[name] = ifIdx
		}
	}
	for idx, ent := range entities {
		if ifIdx, ok := ifIndexByName[ent.Name]; ok {
			entityToIfIndex[idx] = ifIdx
		} else if ifIdx, ok := ifIndexByName[ent.Description]; ok {
			entityToIfIndex[idx] = ifIdx
		}
	}
	return ifNamesByIdx, entityToIfIndex
}

func collectOpticalDOMSamples(
	walk func(string) []SNMPWalkEntry,
	sensors []HardwareSensorSample,
	entities map[string]HardwareEntitySnapshot,
	ifNamesByIdx map[int]string,
	entityToIfIndex map[string]int,
) []OpticalDOMSample {
	domSamples := ParseJuniperDOMTable(walk(oidJnxDomCurrentTable))
	for i := range domSamples {
		if name, ok := ifNamesByIdx[domSamples[i].IfIndex]; ok {
			domSamples[i].IfName = name
		}
	}
	EnrichOpticalDOMFromEntities(domSamples, entities, entityToIfIndex)
	if len(domSamples) == 0 {
		return ExtractOpticalDOMFromEntitySensors(sensors, entities, ifNamesByIdx)
	}
	seenIf := make(map[int]struct{}, len(domSamples))
	for _, s := range domSamples {
		seenIf[s.IfIndex] = struct{}{}
	}
	for _, s := range ExtractOpticalDOMFromEntitySensors(sensors, entities, ifNamesByIdx) {
		if _, exists := seenIf[s.IfIndex]; !exists {
			domSamples = append(domSamples, s)
		}
	}
	return domSamples
}

func walkHardwareTable(client *gosnmp.GoSNMP, rootOID string) ([]SNMPWalkEntry, bool, error) {
	if client == nil {
		return nil, false, fmt.Errorf("%w: nil SNMP client", ErrSNMPError)
	}

	root := strings.TrimPrefix(strings.TrimSpace(rootOID), ".")
	prevParts, ok := parseNumericOID(root)
	if !ok {
		return nil, false, fmt.Errorf("%w: invalid SNMP root OID %q", ErrSNMPError, rootOID)
	}
	rootPrefix := root + "."
	reqOID := "." + root

	entries := make([]SNMPWalkEntry, 0, 64)
	prevOID := root

	for {
		var (
			pkt *gosnmp.SnmpPacket
			err error
		)
		if client.Version == gosnmp.Version1 {
			pkt, err = client.GetNext([]string{reqOID})
		} else {
			pkt, err = client.GetBulk([]string{reqOID}, 0, client.MaxRepetitions)
		}
		if err != nil {
			return nil, false, err
		}
		if pkt == nil {
			return nil, false, fmt.Errorf("%w: nil SNMP response walking %s", ErrNoSNMPDataReturned, root)
		}
		if pkt.Error != gosnmp.NoError {
			if client.Version == gosnmp.Version1 && pkt.Error == gosnmp.NoSuchName {
				return entries, false, nil
			}
			return nil, false, fmt.Errorf("%w: protocol error walking %s: %s", ErrSNMPError, root, pkt.Error.String())
		}
		if len(pkt.Variables) == 0 {
			return nil, false, fmt.Errorf("%w: empty SNMP response walking %s", ErrNoSNMPDataReturned, root)
		}

		for _, pdu := range pkt.Variables {
			if pdu.Type == gosnmp.EndOfMibView {
				return entries, false, nil
			}
			if pdu.Type == gosnmp.NoSuchObject || pdu.Type == gosnmp.NoSuchInstance {
				return nil, false, fmt.Errorf("%w: unexpected SNMP exception %s walking %s", ErrSNMPError, pdu.Type.String(), root)
			}

			name := strings.TrimPrefix(strings.TrimSpace(pdu.Name), ".")
			nameParts, ok := parseNumericOID(name)
			if !ok {
				return nil, false, fmt.Errorf("%w: invalid OID %q walking %s", ErrSNMPError, pdu.Name, root)
			}
			if slices.Compare(nameParts, prevParts) <= 0 {
				return nil, false, fmt.Errorf("%w: non-increasing OID %s after %s walking %s", ErrSNMPError, name, prevOID, root)
			}
			if !strings.HasPrefix(name, rootPrefix) {
				return entries, false, nil
			}
			if len(entries) >= maxHardwareWalkEntries {
				return entries, true, nil
			}

			entries = append(entries, SNMPWalkEntry{
				OID:   name,
				Value: snmpPDUStringValue(pdu),
			})
			prevOID = name
			prevParts = nameParts
			reqOID = "." + name
		}
	}
}

func parseNumericOID(oid string) ([]uint64, bool) {
	if oid == "" {
		return nil, false
	}
	parts := strings.Split(oid, ".")
	out := make([]uint64, len(parts))
	for i, part := range parts {
		v, err := strconv.ParseUint(part, 10, 64)
		if err != nil {
			return nil, false
		}
		out[i] = v
	}
	return out, true
}

func snmpPDUStringValue(pdu gosnmp.SnmpPDU) string {
	switch v := pdu.Value.(type) {
	case string:
		return strings.TrimSpace(v)
	case []byte:
		return strings.TrimSpace(string(v))
	case int:
		return strconv.Itoa(v)
	case int64:
		return strconv.FormatInt(v, 10)
	case uint:
		return strconv.FormatUint(uint64(v), 10)
	case uint32:
		return strconv.FormatUint(uint64(v), 10)
	case uint64:
		return strconv.FormatUint(v, 10)
	default:
		return strings.TrimSpace(fmt.Sprint(v))
	}
}
