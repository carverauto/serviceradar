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
	walk := func(root string) []SNMPWalkEntry {
		return walkHardwareTable(client, root)
	}

	entities := ParseEntityPhysicalTable(walk(oidEntPhysicalTable))
	ifNamesByIdx, entityToIfIndex := mapEntitiesToInterfaces(entities, deviceID, snmpTargetIP, job)

	sensorEntries := walk(oidEntPhySensorTable)
	sensorEntries = append(sensorEntries, walk(oidCiscoEntSensorTable)...)
	sensorEntries = append(sensorEntries, walk(oidCiscoEntSensorThresholdTable)...)
	sensors := ParseEntitySensorTable(sensorEntries, entities, entityToIfIndex)

	domSamples := collectOpticalDOMSamples(walk, sensors, entities, ifNamesByIdx, entityToIfIndex)

	resources := ParseHostResourcesCPU(walk(OIDHrProcessorLoad))
	resources = append(resources, ParseHostResourcesMemory(walk(oidHrStorageTable))...)
	vendorResEntries := walk(oidCiscoMemoryPoolTable)
	vendorResEntries = append(vendorResEntries, walk(oidCiscoCPUTotalTable)...)
	vendorResEntries = append(vendorResEntries, walk(oidJnxOperatingTable)...)
	resources = append(resources, ParseVendorModuleResources(vendorResEntries)...)
	resources = append(resources, ParseAristaHardwareUtilTable(walk(oidAristaHWUtilTable))...)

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

func walkHardwareTable(client *gosnmp.GoSNMP, rootOID string) []SNMPWalkEntry {
	var pdus []gosnmp.SnmpPDU
	var err error
	if client.Version == gosnmp.Version1 {
		pdus, err = client.WalkAll(rootOID)
	} else {
		pdus, err = client.BulkWalkAll(rootOID)
	}
	if err != nil || len(pdus) == 0 {
		return nil
	}
	limit := min(len(pdus), maxHardwareWalkEntries)
	entries := make([]SNMPWalkEntry, 0, limit)
	for _, pdu := range pdus[:limit] {
		if pdu.Type == gosnmp.NoSuchObject || pdu.Type == gosnmp.NoSuchInstance || pdu.Type == gosnmp.EndOfMibView {
			continue
		}
		entries = append(entries, SNMPWalkEntry{
			OID:   strings.TrimPrefix(strings.TrimSpace(pdu.Name), "."),
			Value: snmpPDUStringValue(pdu),
		})
	}
	return entries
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
