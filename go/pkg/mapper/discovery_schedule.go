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
	"maps"
	"reflect"
	"strings"
	"time"
)

// scheduleJobs starts tickers for each enabled scheduled job
func (e *DiscoveryEngine) scheduleJobs(ctx context.Context) {
	e.logger.Info().Msg("Starting scheduled jobs")

	e.mu.RLock()
	jobs := e.config.ScheduledJobs
	e.mu.RUnlock()

	for _, jobConfig := range jobs {
		if !jobConfig.Enabled {
			e.logger.Info().Str("job", jobConfig.Name).Msg("Scheduled job is disabled, skipping")
			continue
		}

		interval, err := time.ParseDuration(jobConfig.Interval)
		if err != nil {
			e.logger.Error().Str("job", jobConfig.Name).Err(err).
				Msg("Invalid interval for job, skipping")

			continue
		}

		if interval <= 0 {
			e.logger.Error().Str("job", jobConfig.Name).
				Msg("Invalid interval for job: must be positive, skipping")

			continue
		}

		if _, err := e.buildDiscoveryParamsForJob(jobConfig); err != nil {
			e.logger.Error().Str("job", jobConfig.Name).Err(err).
				Msg("Invalid job configuration, skipping")
			continue
		}

		// Start the job immediately
		_, _ = e.RunScheduledJob(ctx, jobConfig.Name)

		// Create ticker for periodic execution
		ticker := time.NewTicker(interval)

		e.mu.Lock()
		e.schedulers[jobConfig.Name] = ticker
		e.mu.Unlock()

		e.wg.Add(1)

		go func(name string) {
			defer e.wg.Done()

			e.logger.Info().Str("job", name).Dur("interval", interval).Msg("Scheduler started for job")

			for {
				select {
				case <-ctx.Done():
					e.logger.Info().Str("job", name).Msg("Scheduler stopping due to context cancellation")
					ticker.Stop()

					return
				case <-e.done:
					e.logger.Info().Str("job", name).Msg("Scheduler stopping due to engine shutdown")
					ticker.Stop()

					return
				case <-ticker.C:
					_, _ = e.RunScheduledJob(ctx, name)
				}
			}
		}(jobConfig.Name)
	}

	e.logger.Info().Msg("All scheduled jobs initialized")
}

// RefreshTargetCredentials adopts next when it differs from the running
// configuration only in per-target credentials. It leaves every timer alone and
// reports false, changing nothing, when any other setting differs. The caller
// must not modify next afterwards: queued and running work keeps the job
// definitions it started with, and later runs read the new ones.
func (e *DiscoveryEngine) RefreshTargetCredentials(next *Config) bool {
	if err := validateConfig(next); err != nil {
		return false
	}

	e.mu.Lock()
	defer e.mu.Unlock()

	if !reflect.DeepEqual(withoutTargetCredentials(e.config), withoutTargetCredentials(next)) {
		return false
	}

	e.config.ScheduledJobs = next.ScheduledJobs

	return true
}

func withoutTargetCredentials(config *Config) Config {
	stripped := *config
	stripped.ScheduledJobs = make([]*ScheduledJob, len(config.ScheduledJobs))

	for i, job := range config.ScheduledJobs {
		jobCopy := *job
		jobCopy.Credentials.TargetSpecific = nil
		stripped.ScheduledJobs[i] = &jobCopy
	}

	return stripped
}

// RunScheduledJob triggers a named scheduled job immediately.
func (e *DiscoveryEngine) RunScheduledJob(ctx context.Context, name string) (string, error) {
	params, err := e.scheduledJobParams(name)
	if err != nil {
		return "", err
	}

	return e.startScheduledJob(ctx, name, params)
}

// RunScheduledJobWithSeeds triggers a named scheduled job immediately with an override seed set.
func (e *DiscoveryEngine) RunScheduledJobWithSeeds(ctx context.Context, name string, seeds []string) (string, error) {
	return e.RunScheduledJobWithOptions(ctx, name, seeds, nil)
}

// RunScheduledJobWithOptions triggers a named scheduled job immediately with an
// optional override seed set and per-run option overrides without mutating the
// stored scheduled job configuration.
func (e *DiscoveryEngine) RunScheduledJobWithOptions(
	ctx context.Context, name string, seeds []string, optionsOverride map[string]string,
) (string, error) {
	params, err := e.scheduledJobParams(name)
	if err != nil {
		return "", err
	}

	overrideSeeds := normalizeOverrideSeeds(seeds)
	if len(overrideSeeds) > 0 {
		params.Seeds = overrideSeeds
	}

	if len(optionsOverride) > 0 {
		cloned := maps.Clone(params.Options)
		if cloned == nil {
			cloned = make(map[string]string, len(optionsOverride))
		}
		for k, v := range optionsOverride {
			if strings.TrimSpace(v) != "" {
				cloned[k] = v
			}
		}
		params.Options = cloned
	}

	return e.startScheduledJob(ctx, name, params)
}

// scheduledJobParams builds parameters for one run from the current configuration.
func (e *DiscoveryEngine) scheduledJobParams(name string) (*DiscoveryParams, error) {
	e.mu.RLock()
	jobs := e.config.ScheduledJobs
	e.mu.RUnlock()

	for _, jobConfig := range jobs {
		if jobConfig.Name == name {
			return e.buildDiscoveryParamsForJob(jobConfig)
		}
	}

	return nil, ErrScheduledJobNotFound
}

func (e *DiscoveryEngine) buildDiscoveryParamsForJob(jobConfig *ScheduledJob) (*DiscoveryParams, error) {
	if jobConfig == nil {
		return nil, ErrConfigNil
	}

	timeout := e.config.Timeout
	if jobConfig.Timeout != "" {
		parsed, err := time.ParseDuration(jobConfig.Timeout)
		if err != nil {
			e.logger.Warn().Str("job", jobConfig.Name).Err(err).
				Msg("Invalid timeout for job, using default config timeout")
		} else {
			timeout = parsed
		}
	}

	// Map job type to DiscoveryType
	var discoveryType DiscoveryType

	switch jobConfig.Type {
	case "full":
		discoveryType = DiscoveryTypeFull
	case "basic":
		discoveryType = DiscoveryTypeBasic
	case "interfaces":
		discoveryType = DiscoveryTypeInterfaces
	case "topology":
		discoveryType = DiscoveryTypeTopology
	default:
		return nil, ErrJobInvalidType
	}

	params := &DiscoveryParams{
		Seeds:       jobConfig.Seeds,
		Type:        discoveryType,
		Mode:        resolveDiscoveryMode(jobConfig),
		Credentials: &(jobConfig.Credentials),
		Options:     maps.Clone(jobConfig.Options),
		Concurrency: jobConfig.Concurrency,
		Timeout:     timeout,
		Retries:     jobConfig.Retries,
		AgentID:     e.config.StreamConfig.AgentID,
		GatewayID:   e.config.StreamConfig.GatewayID,
	}

	return params, nil
}

func resolveDiscoveryMode(jobConfig *ScheduledJob) string {
	if jobConfig == nil {
		return ""
	}

	mode := strings.TrimSpace(strings.ToLower(jobConfig.DiscoveryMode))
	if mode != "" {
		return mode
	}

	if jobConfig.Options == nil {
		return ""
	}

	if mode = strings.TrimSpace(strings.ToLower(jobConfig.Options["discovery_mode"])); mode != "" {
		return mode
	}
	if mode = strings.TrimSpace(strings.ToLower(jobConfig.Options["mode"])); mode != "" {
		return mode
	}
	if strings.EqualFold(strings.TrimSpace(jobConfig.Options["snmp_only"]), "true") {
		return discoveryModeSNMP
	}

	return ""
}

func normalizeOverrideSeeds(seeds []string) []string {
	if len(seeds) == 0 {
		return nil
	}

	normalized := make([]string, 0, len(seeds))
	seen := make(map[string]struct{}, len(seeds))
	for _, seed := range seeds {
		seed = strings.TrimSpace(seed)
		if seed == "" {
			continue
		}
		if _, ok := seen[seed]; ok {
			continue
		}
		seen[seed] = struct{}{}
		normalized = append(normalized, seed)
	}

	return normalized
}

// startScheduledJob initiates a discovery job.
func (e *DiscoveryEngine) startScheduledJob(ctx context.Context, name string, params *DiscoveryParams) (string, error) {
	e.logger.Info().Str("job", name).Msg("Starting scheduled job")

	discoveryID, err := e.enqueueDiscovery(ctx, params, name)
	if err != nil {
		e.logger.Error().Str("job", name).Err(err).Msg("Failed to start scheduled job")
		return "", err
	}

	e.logger.Info().Str("job", name).Str("discovery_id", discoveryID).
		Msg("Scheduled job started with discovery ID")

	return discoveryID, nil
}
