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
	"context"
)

func (e *DiscoveryEngine) reconcileIdentity(job *DiscoveryJob) {
	if job == nil {
		return
	}

	job.mu.Lock()
	e.reconcileIdentityLocked(job)
	job.mu.Unlock()
}

func (e *DiscoveryEngine) reconcileIdentityLocked(job *DiscoveryJob) {
	e.deduplicateDevices(job)
	e.deduplicateInterfaces(job)
	job.reconcileLocalInterfaceNamesLocked()
	job.identityReconciled = true
}

// Only a successful run can supply a new interface inventory. Keep the
// partial observations on canceled and failed jobs for result inspection.
func (job *DiscoveryJob) readyToFinalizeLocked() bool {
	if job.Status.Status != DiscoveryStatusRunning {
		return false
	}
	if job.ctx != nil && job.ctx.Err() != nil {
		job.markCanceledLocked("Job canceled during discovery")
		return false
	}
	for _, step := range job.Results.Contract.StageTransitions {
		if step.Status == DiscoveryStageStatusFailed {
			job.Status.Status = DiscoveryStatusFailed
			job.Status.Error = step.Message
			job.Status.Progress = progressCompleted
			return false
		}
	}
	return true
}

func recursivePollingModes(discoveryType DiscoveryType) []snmpPollingMode {
	switch discoveryType {
	case DiscoveryTypeFull:
		return []snmpPollingMode{snmpPollingModeEnrichment, snmpPollingModeTopology}
	case DiscoveryTypeBasic, DiscoveryTypeInterfaces:
		return nil
	case DiscoveryTypeTopology:
		return []snmpPollingMode{snmpPollingModeTopology}
	default:
		return nil
	}
}

func (e *DiscoveryEngine) finalizeJobStatus(job *DiscoveryJob) {
	job.mu.Lock()
	if !job.readyToFinalizeLocked() {
		job.mu.Unlock()
		return
	}
	e.reconcileIdentityLocked(job)
	if !job.interfacesPublished && len(job.Results.Interfaces) > 0 {
		interfaces := append([]*DiscoveredInterface(nil), job.Results.Interfaces...)
		job.interfacesPublished = true
		ctx := job.ctx
		if ctx == nil {
			ctx = context.Background()
		}
		// The publisher can block. Allow an operator to cancel while it runs.
		job.mu.Unlock()
		e.publishInterfaces(ctx, job.ID, interfaces)
		job.mu.Lock()
	}
	defer job.mu.Unlock()
	if !job.readyToFinalizeLocked() {
		return
	}
	job.Status.Status = DiscoveryStatusCompleted
	job.Status.Progress = progressCompleted

	if len(job.Results.Devices) == 0 {
		job.Status.Error = "No SNMP devices found"
		e.logger.Info().Str("job_id", job.ID).Msg("Completed - no SNMP devices found")
		return
	}

	e.logger.Info().Str("job_id", job.ID).
		Int("devices", len(job.Results.Devices)).
		Int("interfaces", len(job.Results.Interfaces)).
		Int("topology_links", len(job.Results.TopologyLinks)).
		Msg("Completed successfully")
}
