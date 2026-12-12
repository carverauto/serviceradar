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
	"strings"
)

func (e *DiscoveryEngine) collectRecursiveSNMPTargets(
	job *DiscoveryJob, knownTargets map[string]bool) map[string]bool {
	if job == nil {
		return map[string]bool{}
	}

	job.mu.RLock()
	defer job.mu.RUnlock()

	targets := make(map[string]bool)
	if job.Results == nil {
		return targets
	}
	identityToIP := recursiveNeighborIdentityIndex(job.Results)

	for _, link := range job.Results.TopologyLinks {
		if link == nil {
			continue
		}
		// Classification and normalization mutate the input. Do not change
		// a published observation while holding only the job read lock.
		candidate := *link
		candidate.Metadata = maps.Clone(link.Metadata)
		if !recursiveTopologyLinkEligible(&candidate) {
			continue
		}
		if ip := recursiveNeighborAddress(&candidate, identityToIP); ip != "" && !knownTargets[ip] {
			targets[ip] = true
		}
	}

	return targets
}

func recursiveTopologyLinkEligible(link *TopologyLink) bool {
	if link == nil {
		return false
	}

	if link.Metadata == nil {
		link.Metadata = make(map[string]string)
	}

	applySourceAdapterVersion(link)
	applyTopologyEvidenceClass(link)

	if strings.EqualFold(strings.TrimSpace(link.Metadata["candidate_only"]), "true") {
		return recursiveCandidateOnlyTopologyLinkEligible(link)
	}

	if recursiveWiredNeighborEligible(link) {
		return true
	}

	evidenceClass := normalizeTopologyEvidenceClass(link.Metadata["evidence_class"])

	switch evidenceClass {
	case evidenceClassDirectPhysical, evidenceClassDirectLogical, evidenceClassHostedVirtual:
		return true
	default:
		return false
	}
}

// UniFi (and similar controller) wired clients carry a management IPv4 but
// stay endpoint-attachment in the mapper job — ingest later classifies them
// as direct-physical. Recursion must use the same neighbor IP or a Catalyst
// on a non-seed VLAN is never SNMP'd.
func recursiveWiredNeighborEligible(link *TopologyLink) bool {
	if link == nil || link.Metadata == nil {
		return false
	}

	if !isIPv4(strings.TrimSpace(link.NeighborMgmtAddr)) {
		return false
	}

	source := strings.ToLower(strings.TrimSpace(link.Metadata["source"]))
	return strings.Contains(source, "wired-client")
}

func recursiveCandidateOnlyTopologyLinkEligible(link *TopologyLink) bool {
	if link == nil {
		return false
	}

	if !strings.EqualFold(strings.TrimSpace(link.Protocol), "SNMP-L2") {
		return false
	}

	if !strings.EqualFold(strings.TrimSpace(link.Metadata["source"]), "snmp-arp-only") {
		return false
	}

	if !strings.EqualFold(strings.TrimSpace(link.Metadata["confidence_reason"]), "single_identifier_inference") {
		return false
	}

	return isIPv4(strings.TrimSpace(link.NeighborMgmtAddr))
}

func recursiveNeighborIdentityIndex(results *DiscoveryResults) map[string]string {
	index := make(map[string]string)
	if results == nil {
		return index
	}

	for _, device := range results.Devices {
		if device == nil {
			continue
		}

		ip := strings.TrimSpace(device.IP)
		if ip == "" || !isIPv4(ip) {
			continue
		}

		if mac := NormalizeMAC(strings.TrimSpace(device.MAC)); mac != "" {
			recordUnique(index, "mac:"+mac, ip)
		}
		if id := strings.TrimSpace(device.DeviceID); id != "" {
			recordUnique(index, "id:"+id, ip)
		}
		for _, name := range []string{device.Hostname, device.SysName} {
			full, short := recursiveNames(name)
			if full != "" {
				recordUnique(index, "name:"+full, ip)
				recordUnique(index, "name:"+short, ip)
			}
		}
	}
	return index
}

// An explicit address supersedes aliases. Prefer unique strong identities
// to hostnames. Conflicting strong hints cannot be resolved by a name.
func recursiveNeighborAddress(link *TopologyLink, index map[string]string) string {
	if ip := strings.TrimSpace(link.NeighborMgmtAddr); isIPv4(ip) {
		return ip
	}
	identity := link.NeighborIdentity
	if identity == nil {
		identity = NormalizeTopologyLinkNeighborIdentity(link)
	}
	if identity == nil {
		return ""
	}
	if ip := strings.TrimSpace(identity.ManagementIP); isIPv4(ip) {
		return ip
	}
	id, hasID := index["id:"+strings.TrimSpace(identity.DeviceID)]
	mac, hasMAC := index["mac:"+NormalizeMAC(strings.TrimSpace(identity.ChassisID))]
	switch {
	case id != "" && mac != "" && id != mac:
		return ""
	case id != "":
		return id
	case hasID || hasMAC:
		return mac
	}
	full, short := recursiveNames(identity.SystemName)
	if ip, known := index["name:"+full]; known {
		return ip
	}
	return index["name:"+short]
}

func recursiveNames(value string) (string, string) {
	name := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(value)), ".")
	short, _, _ := strings.Cut(name, ".")
	return name, short
}

// processDevicesForSNMPTargets processes devices for SNMP targets with MAC-based deduplication
func (e *DiscoveryEngine) processDevicesForSNMPTargets(
	job *DiscoveryJob, devices []*DiscoveredDevice,
	allPotentialSNMPTargets map[string]bool, seenMACs map[string]string) {
	for _, device := range devices {
		if device == nil {
			continue
		}

		e.addOrUpdateDeviceToResults(job, device)

		if strings.EqualFold(strings.TrimSpace(device.Metadata["snmp_target_eligible"]), "false") {
			continue
		}

		if device.IP != "" {
			if device.MAC != "" {
				normalizedMAC := NormalizeMAC(device.MAC)
				if primaryIP, seen := seenMACs[normalizedMAC]; !seen {
					seenMACs[normalizedMAC] = device.IP
					allPotentialSNMPTargets[device.IP] = true

					e.logger.Debug().Str("job_id", job.ID).Str("hostname", device.Hostname).
						Str("mac", device.MAC).Str("ip", device.IP).
						Msg("Adding device to SNMP targets")
				} else {
					e.logger.Debug().Str("job_id", job.ID).Str("hostname", device.Hostname).
						Str("mac", device.MAC).Str("primary_ip", primaryIP).
						Str("skipped_ip", device.IP).
						Msg("Device already in SNMP targets, skipping IP")
				}
			} else {
				allPotentialSNMPTargets[device.IP] = true
			}
		}
	}
}
