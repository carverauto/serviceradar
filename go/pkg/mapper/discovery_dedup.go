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
	"maps"
	"slices"
	"strings"
)

type deviceGroup struct {
	DeviceIDs map[string]struct{}
	MACs      map[string]struct{}
	IPs       map[string]struct{}
	SysName   string
}

func (e *DiscoveryEngine) deduplicateDevices(job *DiscoveryJob) {
	e.seedDeviceMapAlternateIPs(job)

	// Step 1: Group devices by shared identity attributes (MAC, IP, SysName)
	deviceGroups := e.buildDeviceGroups(job)

	// NOTE: We intentionally do NOT merge groups based on topology links.
	// Topology links represent adjacency (a cable between two devices), not
	// identity (proof that two discoveries are the same device). Merging on
	// adjacency causes "identity collapse" where distinct devices (gateway,
	// core switch, access points) get fused into a single mega-node, producing
	// the classic hairball graph instead of a proper tree topology.

	// Step 2: Rebuild the device list
	newDevices := e.rebuildDeviceList(job, deviceGroups)

	// Step 3: Update interfaces to point to the primary DeviceID
	e.updateInterfaceDeviceIDs(job, deviceGroups)

	// Update the results
	job.Results.Devices = newDevices
}

func (e *DiscoveryEngine) seedDeviceMapAlternateIPs(job *DiscoveryJob) {
	for _, device := range job.Results.Devices {
		if device == nil || device.DeviceID == "" {
			continue
		}

		entry, ok := job.deviceMap[device.DeviceID]
		if !ok || entry == nil {
			continue
		}

		for _, ip := range alternateIPsFromMetadata(device.Metadata) {
			if ip == "" {
				continue
			}
			entry.IPs[ip] = struct{}{}
		}
	}
}

func alternateIPsFromMetadata(metadata map[string]string) []string {
	if len(metadata) == 0 {
		return nil
	}

	ips := make([]string, 0, len(metadata))
	for key := range metadata {
		if strings.HasPrefix(key, "alt_ip:") {
			ip := strings.TrimPrefix(key, "alt_ip:")
			if ip != "" {
				ips = append(ips, ip)
			}
			continue
		}
		if strings.HasPrefix(key, "ip_alias:") {
			ip := strings.TrimPrefix(key, "ip_alias:")
			if ip != "" {
				ips = append(ips, ip)
			}
		}
	}

	return ips
}

// buildDeviceGroups groups devices by shared attributes (IPs, MACs, system names)
func (e *DiscoveryEngine) buildDeviceGroups(job *DiscoveryJob) map[string]*deviceGroup {
	deviceGroups := make(map[string]*deviceGroup) // Primary DeviceID -> group

	ids := slices.Sorted(maps.Keys(job.deviceMap))
	// Settle hardware identities before attaching address-only aliases.
	slices.SortStableFunc(ids, func(a, b string) int {
		return len(job.deviceMap[b].MACs) - len(job.deviceMap[a].MACs)
	})
	for _, deviceID := range ids {
		deviceEntry := job.deviceMap[deviceID]
		matchedGroupID := e.findMatchingGroup(deviceGroups, deviceEntry)

		if matchedGroupID == "" {
			// Create a new group
			deviceGroups[deviceID] = e.createNewDeviceGroup(deviceID, deviceEntry)
		} else {
			// Merge into existing group
			e.mergeIntoExistingGroup(deviceGroups[matchedGroupID], deviceID, deviceEntry)
		}
	}

	return deviceGroups
}

// Duplicates corroborate a claim. Disagreement is sticky across replay.
type uniqueClaim struct {
	value     string
	ambiguous bool
}

func (c *uniqueClaim) add(value string) {
	value = strings.TrimSpace(value)
	if value == "" {
		return
	}
	if c.value != "" && c.value != value {
		c.ambiguous = true
	}
	c.value = value
}

func (c uniqueClaim) unique() string {
	if c.ambiguous {
		return ""
	}
	return c.value
}

// Prefer matching hardware to a shared address. A weak observation
// spanning two distinct hardware owners must not choose one by map order.
func (*DiscoveryEngine) findMatchingGroup(groups map[string]*deviceGroup, device *DeviceInterfaceMap) string {
	var addresses, hardware uniqueClaim
	for id, group := range groups {
		for mac := range device.MACs {
			if _, found := group.MACs[mac]; mac != "" && found {
				hardware.add(id)
				break
			}
		}
		for ip := range device.IPs {
			if _, found := group.IPs[ip]; ip != "" && found {
				if !distinctHardwareMACSets(group.MACs, device.MACs) {
					addresses.add(id)
				}
				break
			}
		}
	}
	if hardware.value != "" {
		return hardware.unique()
	}
	return addresses.unique()
}

// createNewDeviceGroup creates a new device group for a device
func (*DiscoveryEngine) createNewDeviceGroup(deviceID string, deviceEntry *DeviceInterfaceMap) *deviceGroup {
	group := &deviceGroup{
		DeviceIDs: map[string]struct{}{deviceID: {}},
		MACs:      make(map[string]struct{}),
		IPs:       make(map[string]struct{}),
		SysName:   deviceEntry.SysName,
	}

	for mac := range deviceEntry.MACs {
		if mac == "" {
			continue
		}
		group.MACs[mac] = struct{}{}
	}

	for ip := range deviceEntry.IPs {
		if ip == "" {
			continue
		}
		group.IPs[ip] = struct{}{}
	}

	return group
}

// mergeIntoExistingGroup merges a device into an existing group
func (*DiscoveryEngine) mergeIntoExistingGroup(group *deviceGroup, deviceID string, deviceEntry *DeviceInterfaceMap) {
	group.DeviceIDs[deviceID] = struct{}{}

	for mac := range deviceEntry.MACs {
		if mac == "" {
			continue
		}
		group.MACs[mac] = struct{}{}
	}

	for ip := range deviceEntry.IPs {
		if ip == "" {
			continue
		}
		group.IPs[ip] = struct{}{}
	}

	if group.SysName == "" && deviceEntry.SysName != "" {
		group.SysName = deviceEntry.SysName
	}
}

// rebuildDeviceList rebuilds the device list with merged metadata
func (e *DiscoveryEngine) rebuildDeviceList(job *DiscoveryJob, deviceGroups map[string]*deviceGroup) []*DiscoveredDevice {
	newDevices := make([]*DiscoveredDevice, 0)

	for _, primaryDeviceID := range slices.Sorted(maps.Keys(deviceGroups)) {
		group := deviceGroups[primaryDeviceID]
		primaryDevice := e.findPrimaryDevice(job, primaryDeviceID)

		if primaryDevice == nil {
			continue
		}

		e.mergeDeviceMetadata(job, primaryDevice, group)
		newDevices = append(newDevices, primaryDevice)
	}

	return newDevices
}

// findPrimaryDevice finds the primary device by its ID
func (*DiscoveryEngine) findPrimaryDevice(job *DiscoveryJob, primaryDeviceID string) *DiscoveredDevice {
	for _, device := range job.Results.Devices {
		if device.DeviceID == primaryDeviceID {
			return device
		}
	}

	return nil
}

// mergeDeviceMetadata merges metadata from other devices in the group
func (e *DiscoveryEngine) mergeDeviceMetadata(job *DiscoveryJob, primaryDevice *DiscoveredDevice, group *deviceGroup) {
	for deviceID := range group.DeviceIDs {
		if deviceID == primaryDevice.DeviceID {
			continue
		}

		for _, device := range job.Results.Devices {
			if device.DeviceID == deviceID {
				e.copyMetadataToDevice(primaryDevice, device)
				e.addAlternateIPs(primaryDevice, group.IPs)
			}
		}
	}
}

// copyMetadataToDevice copies metadata from source device to target device
func (*DiscoveryEngine) copyMetadataToDevice(targetDevice, sourceDevice *DiscoveredDevice) {
	for k, v := range sourceDevice.Metadata {
		if _, exists := targetDevice.Metadata[k]; !exists {
			if targetDevice.Metadata == nil {
				targetDevice.Metadata = make(map[string]string)
			}

			targetDevice.Metadata[k] = v
		}
	}
}

// addAlternateIPs adds alternate IPs to device metadata
func (*DiscoveryEngine) addAlternateIPs(device *DiscoveredDevice, ips map[string]struct{}) {
	for ip := range ips {
		if ip != device.IP {
			device.Metadata = addAlternateIP(device.Metadata, ip)
		}
	}
}

// updateInterfaceDeviceIDs updates interfaces to point to the primary DeviceID
func (*DiscoveryEngine) updateInterfaceDeviceIDs(job *DiscoveryJob, deviceGroups map[string]*deviceGroup) {
	primaryByID := make(map[string]string)
	primaryByIP := make(map[string]string)
	for groupID, group := range deviceGroups {
		for id := range group.DeviceIDs {
			recordUnique(primaryByID, id, groupID)
		}
		for ip := range group.IPs {
			recordUnique(primaryByIP, ip, groupID)
		}
	}
	for _, iface := range job.Results.Interfaces {
		if iface == nil {
			continue
		}
		if id, known := primaryByID[strings.TrimSpace(iface.DeviceID)]; known {
			if id != "" {
				iface.DeviceID = id
			}
		} else if id := primaryByIP[strings.TrimSpace(iface.DeviceIP)]; id != "" {
			// Alternate addresses can identify an otherwise ungrouped interface.
			iface.DeviceID = id
		}
	}
	job.portNames = nil
}
