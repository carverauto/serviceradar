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
	"time"

	"github.com/google/uuid"
)

func (e *DiscoveryEngine) StartDiscovery(ctx context.Context, params *DiscoveryParams) (string, error) {
	return e.enqueueDiscovery(ctx, params, "")
}

func (e *DiscoveryEngine) enqueueDiscovery(ctx context.Context, params *DiscoveryParams, scheduledName string) (string, error) {
	e.mu.Lock()
	defer e.mu.Unlock()

	select {
	case <-e.done:
		return "", ErrDiscoveryEngineStopped
	default:
	}

	// Validate params
	if len(params.Seeds) == 0 {
		return "", ErrNoSeedsProvided
	}

	// Generate a unique discovery ID
	discoveryID := generateDiscoveryID()

	// Create a job-specific cancellable context
	jobCtx, cancel := context.WithCancel(ctx)

	// Create a new discovery job
	results := &DiscoveryResults{
		DiscoveryID: discoveryID,
		Status: &DiscoveryStatus{
			DiscoveryID: discoveryID,
			Status:      DiscoveryStatusPending,
			Progress:    0,
			StartTime:   time.Now(),
		},
		Devices:       make([]*DiscoveredDevice, 0),
		Interfaces:    make([]*DiscoveredInterface, 0),
		TopologyLinks: make([]*TopologyLink, 0),
		Contract: DiscoveryContract{
			ScheduledJobName: scheduledName,
			AgentID:          params.AgentID,
			GatewayID:        params.GatewayID,
			TopologyContract: topologyContractV2,
			ParseDiagnostics: DiscoveryParseDiagnostics{
				ParseFailures:     make(map[string]int),
				UnknownTopLevel:   make(map[string]int),
				ParserMismatches:  make(map[string]int),
				LastFailureByType: make(map[string]string),
			},
		},
	}

	job := &DiscoveryJob{
		ID:           discoveryID,
		Params:       params,
		Results:      results,
		Status:       results.Status, // Point to the same status
		ctx:          jobCtx,
		cancelFunc:   cancel,
		deviceMap:    make(map[string]*DeviceInterfaceMap),
		interfaceMap: make(map[string]*DiscoveredInterface),
	}

	// Store the job
	e.activeJobs[discoveryID] = job

	// Enqueue the job
	select {
	case e.jobChan <- job:
		e.logger.Info().Str("discovery_id", discoveryID).Msg("Discovery job enqueued")
	default:
		cancel() // Clean up context
		delete(e.activeJobs, discoveryID)

		return "", ErrJobQueueFull
	}

	return discoveryID, nil
}

// generateDiscoveryID creates a unique RFC 9562 UUIDv7 for a discovery job,
// falling back to UUIDv4 if v7 generation fails.
func generateDiscoveryID() string {
	if id, err := uuid.NewV7(); err == nil {
		return id.String()
	}

	return uuid.NewString()
}

// GetDiscoveryStatus retrieves the status of a discovery operation
func (e *DiscoveryEngine) GetDiscoveryStatus(_ context.Context, discoveryID string) (*DiscoveryStatus, error) {
	e.mu.RLock()
	defer e.mu.RUnlock()

	if job, ok := e.activeJobs[discoveryID]; ok {
		// Status is updated under job.mu while the job runs. The engine lock
		// alone does not cover those writes.
		job.mu.RLock()
		statusCopy := *job.Status
		job.mu.RUnlock()

		return &statusCopy, nil
	}

	if results, ok := e.completedJobs[discoveryID]; ok {
		// Return a copy
		statusCopy := *results.Status

		return &statusCopy, nil
	}

	return nil, fmt.Errorf("%w: %s", ErrDiscoveryJobNotFound, discoveryID)
}

// GetDiscoveryResults retrieves the results of a completed discovery operation
func (e *DiscoveryEngine) GetDiscoveryResults(
	_ context.Context, discoveryID string, includeRawData bool) (*DiscoveryResults, error) {
	e.mu.RLock()
	defer e.mu.RUnlock()

	if results, ok := e.completedJobs[discoveryID]; ok {
		// Return a copy. If includeRawData is false, redact contract metadata
		// that is only intended for debug/trace responses.
		resultsCopy := *results
		statusCopy := *results.Status
		resultsCopy.Status = &statusCopy
		if !includeRawData {
			resultsCopy.Contract = DiscoveryContract{
				AgentID:          results.Contract.AgentID,
				GatewayID:        results.Contract.GatewayID,
				TopologyContract: results.Contract.TopologyContract,
			}
		}

		return &resultsCopy, nil
	}

	if job, ok := e.activeJobs[discoveryID]; ok {
		job.mu.RLock()
		status := job.Status.Status
		job.mu.RUnlock()

		return nil, fmt.Errorf("%w: %s, status: %s", ErrDiscoveryJobStillActive, discoveryID, status)
	}

	return nil, fmt.Errorf("%w: %s", ErrDiscoveryJobNotCompleted, discoveryID)
}

// CancelDiscovery is idempotent while a canceled job is retained. For a
// running job the worker publishes partial results after all writers drain.
func (e *DiscoveryEngine) CancelDiscovery(_ context.Context, id string) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	job, ok := e.activeJobs[id]
	if ok {
		if e.cancelJobLocked(job, "Job canceled by user") {
			return nil
		}
	} else if results := e.completedJobs[id]; results != nil && results.Status.Status == DiscoverStatusCanceled {
		return nil
	}
	return fmt.Errorf("%w: %s", ErrDiscoveryJobNotActive, id)
}

// Lifecycle transitions take e.mu before job.mu. Only the worker that
// claimed a job may publish it, except for cancellation before pickup.
func (e *DiscoveryEngine) cancelJobLocked(job *DiscoveryJob, message string) bool {
	job.mu.Lock()
	defer job.mu.Unlock()
	queued := job.Status.Status == DiscoveryStatusPending
	if job.Status.Status == DiscoverStatusCanceled {
		return true
	}
	if !queued && job.Status.Status != DiscoveryStatusRunning {
		return false
	}
	job.markCanceledLocked(message)
	job.cancelFunc()
	if queued {
		e.publishResultLocked(job)
	}
	return true
}

func (job *DiscoveryJob) markCanceledLocked(message string) {
	job.Status.Status = DiscoverStatusCanceled
	job.Status.Error = message
	job.Status.Progress = progressCompleted
	job.Status.EndTime = time.Now()
}

// Called with the engine and job write locks held.
func (e *DiscoveryEngine) publishResultLocked(job *DiscoveryJob) {
	if job.Status.EndTime.IsZero() {
		job.Status.EndTime = time.Now()
	}
	job.cancelFunc()
	e.completedJobs[job.ID] = job.Results
	delete(e.activeJobs, job.ID)
}

func (e *DiscoveryEngine) claimJob(job *DiscoveryJob) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.activeJobs[job.ID] != job {
		return false
	}
	job.mu.Lock()
	defer job.mu.Unlock()
	if job.Status.Status != DiscoveryStatusPending {
		return false
	}
	if job.ctx.Err() != nil {
		job.markCanceledLocked("Job canceled before pickup")
		e.publishResultLocked(job)
		return false
	}
	job.Status.Status = DiscoveryStatusRunning
	job.Status.Progress = progressInitial
	return true
}

func (e *DiscoveryEngine) finishJob(job *DiscoveryJob) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.activeJobs[job.ID] != job {
		return
	}
	job.mu.Lock()
	defer job.mu.Unlock()
	if job.Status.Status == DiscoveryStatusRunning {
		job.Status.Status = DiscoveryStatusFailed
		job.Status.Error = "Discovery ended before finalization"
	}
	e.publishResultLocked(job)
}

// worker processes discovery jobs from jobChan
func (e *DiscoveryEngine) worker(ctx context.Context, workerID int) {
	defer e.wg.Done()

	e.logger.Info().Int("worker_id", workerID).Msg("Discovery worker started")

	for {
		select {
		case <-ctx.Done(): // Main context canceled
			e.logger.Info().Int("worker_id", workerID).
				Msg("Discovery worker stopping due to main context cancellation")

			return
		case <-e.done: // Engine stopping
			e.logger.Info().Int("worker_id", workerID).
				Msg("Discovery worker stopping due to engine shutdown")

			return
		case job, ok := <-e.jobChan:
			if !ok { // jobChan was closed
				e.logger.Info().Int("worker_id", workerID).
					Msg("Discovery worker stopping as job channel was closed")

				return
			}

			if !e.claimJob(job) {
				continue
			}
			stop := context.AfterFunc(ctx, job.cancelFunc)
			e.runDiscoveryJob(job.ctx, job)
			stop()
			e.maybeExportDebugBundle(job)
			e.finishJob(job)
		}
	}
}
