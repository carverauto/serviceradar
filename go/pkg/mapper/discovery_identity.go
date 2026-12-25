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
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	maxRunReportErrorBytes = 256
	runReportStatusSuccess = "success"
	runReportStatusError   = "error"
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
		report := e.claimRunReportLocked(job)
		ctx := job.ctx
		job.mu.Unlock()
		e.publishRunReport(ctx, report)
		return
	}
	e.reconcileIdentityLocked(job)
	preReport := e.buildRunReportLocked(job)
	if !job.interfacesPublished && len(job.Results.Interfaces) > 0 {
		stampRunReportMetadataOnInterfacesLocked(job.Results.Interfaces, preReport)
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
	if !job.readyToFinalizeLocked() {
		report := e.claimRunReportLocked(job)
		ctx := job.ctx
		job.mu.Unlock()
		e.publishRunReport(ctx, report)
		return
	}
	job.Status.Status = DiscoveryStatusCompleted
	job.Status.Progress = progressCompleted

	if len(job.Results.Devices) == 0 {
		job.Status.Error = "No SNMP devices found"
		e.logger.Info().Str("job_id", job.ID).Msg("Completed - no SNMP devices found")
	} else {
		e.logger.Info().Str("job_id", job.ID).
			Int("devices", len(job.Results.Devices)).
			Int("interfaces", len(job.Results.Interfaces)).
			Int("topology_links", len(job.Results.TopologyLinks)).
			Msg("Completed successfully")
	}

	report := e.claimRunReportLocked(job)
	ctx := job.ctx
	job.mu.Unlock()
	e.publishRunReport(ctx, report)
}

func (e *DiscoveryEngine) recordSNMPTargetSysInfoSuccess(job *DiscoveryJob, targetIP string) {
	if job == nil || targetIP == "" {
		return
	}
	job.mu.Lock()
	defer job.mu.Unlock()
	if job.targetSNMPOutcomes == nil {
		job.targetSNMPOutcomes = make(map[string]*targetSNMPOutcome)
	}
	outcome := job.targetSNMPOutcomes[targetIP]
	if outcome == nil {
		outcome = &targetSNMPOutcome{}
		job.targetSNMPOutcomes[targetIP] = outcome
	}
	outcome.sysInfoOK = true
	outcome.sysInfoErr = ""
}

func (e *DiscoveryEngine) recordSNMPTargetFailure(job *DiscoveryJob, targetIP string, mode snmpPollingMode, err error) {
	if job == nil || targetIP == "" || err == nil {
		return
	}
	job.mu.Lock()
	defer job.mu.Unlock()
	if job.targetSNMPOutcomes == nil {
		job.targetSNMPOutcomes = make(map[string]*targetSNMPOutcome)
	}
	outcome := job.targetSNMPOutcomes[targetIP]
	if outcome == nil {
		outcome = &targetSNMPOutcome{}
		job.targetSNMPOutcomes[targetIP] = outcome
	}
	switch mode {
	case snmpPollingModeIdentity:
		outcome.sysInfoOK = false
		outcome.sysInfoErr = err.Error()
	case snmpPollingModeEnrichment:
		outcome.interfacesOK = false
		outcome.interfacesErr = err.Error()
	case snmpPollingModeTopology:
		if !outcome.sysInfoOK {
			outcome.sysInfoErr = err.Error()
		}
	}
}

func (e *DiscoveryEngine) recordSNMPTargetInterfaceSuccess(job *DiscoveryJob, targetIP string) {
	if job == nil || targetIP == "" {
		return
	}
	job.mu.Lock()
	defer job.mu.Unlock()
	if job.targetSNMPOutcomes == nil {
		job.targetSNMPOutcomes = make(map[string]*targetSNMPOutcome)
	}
	outcome := job.targetSNMPOutcomes[targetIP]
	if outcome == nil {
		outcome = &targetSNMPOutcome{}
		job.targetSNMPOutcomes[targetIP] = outcome
	}
	outcome.interfacesOK = true
	outcome.interfacesErr = ""
}

func (e *DiscoveryEngine) recordSNMPTargetInterfaceFailure(job *DiscoveryJob, targetIP string, err error) {
	if job == nil || targetIP == "" || err == nil {
		return
	}
	job.mu.Lock()
	defer job.mu.Unlock()
	if job.targetSNMPOutcomes == nil {
		job.targetSNMPOutcomes = make(map[string]*targetSNMPOutcome)
	}
	outcome := job.targetSNMPOutcomes[targetIP]
	if outcome == nil {
		outcome = &targetSNMPOutcome{}
		job.targetSNMPOutcomes[targetIP] = outcome
	}
	outcome.interfacesOK = false
	outcome.interfacesErr = err.Error()
}

func controllerOutcomeKey(kind, apiName, baseURL string) string {
	return kind + "|" + strings.TrimSpace(apiName) + "|" + normalizeURLKey(baseURL)
}

func controllerDisplayLabel(kind, apiName, baseURL string) string {
	if name := strings.TrimSpace(apiName); name != "" {
		return fmt.Sprintf("%s '%s'", kind, name)
	}
	if u := strings.TrimSpace(baseURL); u != "" {
		return fmt.Sprintf("%s '%s'", kind, u)
	}
	return kind
}

func (e *DiscoveryEngine) recordControllerAttempt(job *DiscoveryJob, kind, apiName, baseURL string) {
	if job == nil {
		return
	}
	key := controllerOutcomeKey(kind, apiName, baseURL)
	job.mu.Lock()
	defer job.mu.Unlock()
	if job.controllerOutcomes == nil {
		job.controllerOutcomes = make(map[string]*controllerOutcome)
	}
	if _, exists := job.controllerOutcomes[key]; !exists {
		job.controllerOutcomeOrder = append(job.controllerOutcomeOrder, key)
		job.controllerOutcomes[key] = &controllerOutcome{
			kind:  kind,
			label: controllerDisplayLabel(kind, apiName, baseURL),
		}
	}
}

func (e *DiscoveryEngine) recordControllerFailure(job *DiscoveryJob, kind, apiName, baseURL string, err error) {
	if job == nil || err == nil {
		return
	}
	key := controllerOutcomeKey(kind, apiName, baseURL)
	job.mu.Lock()
	defer job.mu.Unlock()
	if job.controllerOutcomes == nil {
		job.controllerOutcomes = make(map[string]*controllerOutcome)
	}
	entry, exists := job.controllerOutcomes[key]
	if !exists {
		job.controllerOutcomeOrder = append(job.controllerOutcomeOrder, key)
		entry = &controllerOutcome{
			kind:  kind,
			label: controllerDisplayLabel(kind, apiName, baseURL),
		}
		job.controllerOutcomes[key] = entry
	}
	entry.failed = true
	entry.lastErr = err.Error()
}

func (e *DiscoveryEngine) claimRunReportLocked(job *DiscoveryJob) *RunReport {
	if job == nil || job.runReportPublished {
		return nil
	}
	if job.Status != nil && job.Status.Status == DiscoverStatusCanceled {
		return nil
	}
	job.runReportPublished = true
	return e.buildRunReportLocked(job)
}

func (e *DiscoveryEngine) publishRunReport(ctx context.Context, report *RunReport) {
	if report == nil || e.publisher == nil {
		return
	}
	reporter, ok := e.publisher.(RunReportPublisher)
	if !ok {
		return
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if err := reporter.PublishRunReport(ctx, report); err != nil && e.logger != nil {
		e.logger.Error().
			Str("job_id", report.DiscoveryID).
			Str("mapper_job_id", report.JobID).
			Err(err).
			Msg("Failed to publish mapper run report")
	}
}

func stampRunReportMetadataOnInterfacesLocked(interfaces []*DiscoveredInterface, report *RunReport) {
	if report == nil || len(interfaces) == 0 {
		return
	}
	countStr := strconv.Itoa(report.InterfaceCount)
	for _, iface := range interfaces {
		if iface == nil {
			continue
		}
		if iface.Metadata == nil {
			iface.Metadata = make(map[string]string)
		}
		iface.Metadata["mapper_run_interface_count"] = countStr
		if report.Status == runReportStatusError && report.Error != "" {
			iface.Metadata["mapper_run_error"] = report.Error
		} else {
			delete(iface.Metadata, "mapper_run_error")
		}
	}
}

func (e *DiscoveryEngine) buildRunReportLocked(job *DiscoveryJob) *RunReport {
	var options map[string]string
	if job.Params != nil {
		options = job.Params.Options
	}

	jobName := strings.TrimSpace(options["mapper_job_name"])
	if jobName == "" && job.Results != nil {
		jobName = strings.TrimSpace(job.Results.Contract.ScheduledJobName)
	}

	var deviceCount, ifaceCount, linkCount int
	if job.Results != nil {
		deviceCount = len(job.Results.Devices)
		ifaceCount = len(job.Results.Interfaces)
		linkCount = len(job.Results.TopologyLinks)
	}

	totalSeeds, failedSeeds, seedErrors := evaluateSeedsLocked(job)
	totalControllers, failedControllers, controllerErrors := evaluateControllersLocked(job)

	statusFailed := job.Status != nil && job.Status.Status == DiscoveryStatusFailed
	isError := failedSeeds > 0 ||
		failedControllers > 0 ||
		(deviceCount == 0 && ifaceCount == 0 && linkCount == 0) ||
		statusFailed

	status := runReportStatusSuccess
	var errSummary string
	if isError {
		status = runReportStatusError
		var parts []string
		if failedSeeds > 0 {
			parts = append(parts, fmt.Sprintf("%d/%d seeds failed (%s)", failedSeeds, totalSeeds, formatLimitedDetails(seedErrors, 3)))
		}
		if failedControllers > 0 {
			parts = append(parts, formatLimitedDetails(controllerErrors, 3))
		}
		errSummary = strings.Join(parts, "; ")
		if errSummary == "" {
			if job.Status != nil && strings.TrimSpace(job.Status.Error) != "" {
				errSummary = strings.TrimSpace(job.Status.Error)
			} else {
				errSummary = "no devices, interfaces, or topology links discovered"
			}
		}
		errSummary = truncateUTF8Bytes(errSummary, maxRunReportErrorBytes)
	}

	completedAt := time.Now().UTC()
	if job.Status != nil && !job.Status.EndTime.IsZero() {
		completedAt = job.Status.EndTime.UTC()
	}

	return &RunReport{
		JobID:             strings.TrimSpace(options["mapper_job_id"]),
		JobName:           jobName,
		DiscoveryID:       job.ID,
		TriggerSource:     strings.TrimSpace(options["trigger_source"]),
		Status:            status,
		Error:             errSummary,
		InterfaceCount:    ifaceCount,
		DeviceCount:       deviceCount,
		TopologyLinkCount: linkCount,
		TotalSeeds:        totalSeeds,
		FailedSeeds:       failedSeeds,
		TotalControllers:  totalControllers,
		FailedControllers: failedControllers,
		CompletedAt:       completedAt.Format(time.RFC3339),
	}
}

func evaluateSeedsLocked(job *DiscoveryJob) (int, int, []string) {
	if job == nil || job.Params == nil || !shouldRunSNMPDiscovery(job) || len(job.Params.Seeds) == 0 {
		return 0, 0, nil
	}

	needsInterfaces := job.Params.Type == DiscoveryTypeFull || job.Params.Type == DiscoveryTypeInterfaces
	targetSucceeded := func(ip string) bool {
		outcome := job.targetSNMPOutcomes[ip]
		return outcome != nil && outcome.sysInfoOK && (!needsInterfaces || outcome.interfacesOK)
	}

	seen := make(map[string]struct{}, len(job.Params.Seeds))
	total := 0
	failed := 0
	var errs []string

	for _, rawSeed := range job.Params.Seeds {
		seed := strings.TrimSpace(rawSeed)
		if seed == "" {
			continue
		}

		if strings.Contains(seed, "/") {
			ip, ipNet, err := net.ParseCIDR(seed)
			if err != nil {
				key := "raw:" + seed
				if _, ok := seen[key]; ok {
					continue
				}
				seen[key] = struct{}{}
				total++
				failed++
				errs = append(errs, fmt.Sprintf("%s: invalid CIDR", seed))
				continue
			}

			ones, bits := ipNet.Mask.Size()
			if ones == bits {
				targetIP := ip.String()
				key := "ip:" + targetIP
				if _, ok := seen[key]; ok {
					continue
				}
				seen[key] = struct{}{}
				total++
				if !targetSucceeded(targetIP) {
					failed++
					errs = append(errs, fmt.Sprintf("%s: %s", seed, targetFailureReason(job.targetSNMPOutcomes[targetIP], needsInterfaces)))
				}
				continue
			}

			key := "cidr:" + ipNet.String()
			if _, ok := seen[key]; ok {
				continue
			}
			seen[key] = struct{}{}
			total++

			answered := false
			for targetIP := range job.targetSNMPOutcomes {
				parsed := net.ParseIP(targetIP)
				if parsed != nil && ipNet.Contains(parsed) && targetSucceeded(targetIP) {
					answered = true
					break
				}
			}
			if !answered {
				failed++
				errs = append(errs, fmt.Sprintf("%s: 0 devices found", seed))
			}
			continue
		}

		ip := net.ParseIP(seed)
		if ip == nil {
			key := "raw:" + seed
			if _, ok := seen[key]; ok {
				continue
			}
			seen[key] = struct{}{}
			total++
			failed++
			errs = append(errs, fmt.Sprintf("%s: invalid IP", seed))
			continue
		}

		targetIP := ip.String()
		key := "ip:" + targetIP
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		total++
		if !targetSucceeded(targetIP) {
			failed++
			errs = append(errs, fmt.Sprintf("%s: %s", targetIP, targetFailureReason(job.targetSNMPOutcomes[targetIP], needsInterfaces)))
		}
	}

	return total, failed, errs
}

func targetFailureReason(outcome *targetSNMPOutcome, needsInterfaces bool) string {
	if outcome == nil {
		return "no SNMP response"
	}
	if !outcome.sysInfoOK {
		if outcome.sysInfoErr != "" {
			return outcome.sysInfoErr
		}
		return "SNMP sysinfo failed"
	}
	if needsInterfaces && !outcome.interfacesOK {
		if outcome.interfacesErr != "" {
			return outcome.interfacesErr
		}
		return "interface query failed"
	}
	return "SNMP polling failed"
}

func evaluateControllersLocked(job *DiscoveryJob) (int, int, []string) {
	if job == nil || len(job.controllerOutcomeOrder) == 0 {
		return 0, 0, nil
	}

	total := len(job.controllerOutcomeOrder)
	failed := 0
	var errs []string
	for _, key := range job.controllerOutcomeOrder {
		entry := job.controllerOutcomes[key]
		if entry == nil || !entry.failed {
			continue
		}
		failed++
		errs = append(errs, fmt.Sprintf("%s failed: %s", entry.label, entry.lastErr))
	}
	return total, failed, errs
}

func formatLimitedDetails(details []string, maxItems int) string {
	if len(details) == 0 || maxItems <= 0 {
		return ""
	}
	if len(details) <= maxItems {
		return strings.Join(details, "; ")
	}
	return fmt.Sprintf("%s; +%d more", strings.Join(details[:maxItems], "; "), len(details)-maxItems)
}

func truncateUTF8Bytes(s string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	s = strings.ToValidUTF8(s, "")
	if len(s) <= maxBytes {
		return s
	}

	const ellipsis = "..."
	if maxBytes <= len(ellipsis) {
		cut := maxBytes
		for cut > 0 && !utf8.RuneStart(s[cut]) {
			cut--
		}
		return s[:cut]
	}

	limit := maxBytes - len(ellipsis)
	for limit > 0 && !utf8.RuneStart(s[limit]) {
		limit--
	}
	return s[:limit] + ellipsis
}
