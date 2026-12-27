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
	"time"
)

// publishTopologyLinks adds topology links to results and publishes them
func (e *DiscoveryEngine) publishTopologyLinks(job *DiscoveryJob, links []*TopologyLink, target, protocol string) {
	if len(links) == 0 {
		return
	}

	prepared := make([]*TopologyLink, 0, len(links))
	for _, link := range links {
		if link == nil {
			continue
		}
		if link.Metadata == nil {
			link.Metadata = make(map[string]string)
		}
		applySourceAdapterVersion(link)
		applyTopologyEvidenceClass(link)
		resolveLocalInterfaceName(job, link)
		NormalizeTopologyLinkNeighborIdentity(link)
		link.Metadata = withJobMetadata(job, link.Metadata)
		attachTopologyObservationV2(link)
		prepared = append(prepared, link)
	}

	job.mu.Lock()
	job.Results.TopologyLinks = append(job.Results.TopologyLinks, prepared...)
	job.mu.Unlock()
	if e.publisher == nil {
		return
	}
	for _, link := range prepared {
		if strings.EqualFold(strings.TrimSpace(link.Metadata["candidate_only"]), "true") {
			continue
		}
		// A publisher may normalize its argument again while a recursive
		// round is reading the completed observation.
		published := *link
		if err := e.publisher.PublishTopologyLink(job.ctx, &published); err != nil {
			e.logger.Error().Str("job_id", job.ID).Str("protocol", protocol).
				Str("target", target).Int32("if_index", link.LocalIfIndex).
				Err(err).Msg("Failed to publish link")
		}
	}
}

func resolveLocalInterfaceName(job *DiscoveryJob, link *TopologyLink) {
	if job == nil || link == nil || link.LocalIfIndex <= 0 || strings.TrimSpace(link.LocalIfName) != "" {
		return
	}
	job.mu.Lock()
	defer job.mu.Unlock()
	if job.Results != nil {
		link.inferredIfName = true
		link.LocalIfName = job.portNamesLocked().lookup(link)
	}
}

func (job *DiscoveryJob) reconcileLocalInterfaceNamesLocked() {
	for i, link := range job.Results.TopologyLinks {
		if link == nil || !link.inferredIfName {
			continue
		}
		name := job.portNamesLocked().lookup(link)
		if name == link.LocalIfName {
			continue
		}
		updated := *link
		updated.LocalIfName = name
		updated.Metadata = maps.Clone(link.Metadata)
		if link.Observation != nil {
			obs := *link.Observation
			obs.SourceEndpoint.IfName = name
			updated.Observation = &obs
		}
		attachTopologyObservationV2(&updated)
		job.Results.TopologyLinks[i] = &updated
	}
}

func applySourceAdapterVersion(link *TopologyLink) {
	if link == nil {
		return
	}
	if link.Metadata == nil {
		link.Metadata = make(map[string]string)
	}
	if strings.TrimSpace(link.Metadata["source_adapter_version"]) != "" {
		return
	}

	source := strings.ToLower(strings.TrimSpace(link.Metadata["source"]))
	protocol := strings.ToLower(strings.TrimSpace(link.Protocol))

	switch {
	case strings.HasPrefix(source, "unifi-api"):
		link.Metadata["source_adapter_version"] = sourceAdapterUniFiV1
		link.Metadata["source_adapter_family"] = "unifi"
	case strings.HasPrefix(source, "mikrotik-api"):
		link.Metadata["source_adapter_version"] = sourceAdapterMikroTikV1
		link.Metadata["source_adapter_family"] = "mikrotik"
	case protocol == protocolLLDP:
		link.Metadata["source_adapter_version"] = sourceAdapterLLDPV1
		link.Metadata["source_adapter_family"] = protocolLLDP
	case protocol == protocolCDP:
		link.Metadata["source_adapter_version"] = sourceAdapterCDPV1
		link.Metadata["source_adapter_family"] = protocolCDP
	case protocol == protocolSNMPL2 || strings.HasPrefix(source, "snmp-"):
		link.Metadata["source_adapter_version"] = sourceAdapterSNMPV1
		link.Metadata["source_adapter_family"] = discoveryModeSNMP
	default:
		link.Metadata["source_adapter_version"] = "unknown.v1"
		link.Metadata["source_adapter_family"] = "unknown"
	}
}

// withJobMetadata names the job on a finding. Every device, interface and link passes
// through it on its way into the job's results, so a discovery source reports only what
// it found.
func withJobMetadata(job *DiscoveryJob, metadata map[string]string) map[string]string {
	if metadata == nil {
		metadata = make(map[string]string)
	}
	applyJobOptionsMetadata(job, metadata)
	metadata["discovery_id"] = job.ID
	metadata["discovery_time"] = time.Now().Format(time.RFC3339)

	return metadata
}

func applyJobOptionsMetadata(job *DiscoveryJob, metadata map[string]string) {
	if job == nil || job.Params == nil || metadata == nil {
		return
	}

	for key, value := range job.Params.Options {
		if value == "" {
			continue
		}
		if jobOptionShouldStayOperational(key) {
			continue
		}
		metadata[key] = value
	}
}

func jobOptionShouldStayOperational(key string) bool {
	switch strings.TrimSpace(strings.ToLower(key)) {
	case proxmoxCandidateProbeOption:
		return true
	default:
		return false
	}
}
