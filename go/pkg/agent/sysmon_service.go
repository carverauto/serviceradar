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

// Package agent pkg/agent/sysmon_service.go
package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/sysmon"
	"github.com/carverauto/serviceradar/proto"
)

const (
	// SysmonServiceName is the name used for sysmon in status reports.
	SysmonServiceName = "sysmon"

	// SysmonServiceType is the type identifier for sysmon services.
	SysmonServiceType = "sysmon"

	// Default config paths
	linuxConfigPath  = "/etc/serviceradar/sysmon.json"
	darwinConfigPath = "/usr/local/etc/serviceradar/sysmon.json"

	// Cache paths
	linuxCachePath  = "/var/lib/serviceradar/cache/sysmon-config.json"
	darwinCachePath = "/usr/local/var/serviceradar/cache/sysmon-config.json"

	// Config refresh settings
	defaultRefreshInterval = 5 * time.Minute
	refreshJitterMax       = 30 * time.Second

	// Config source values
	configSourceDefault = "default"
	configSourceRemote  = "remote"
	configSourceTest    = "test"
)

// ErrCollectorNotInitialized is returned when attempting to reconfigure before starting.
var ErrCollectorNotInitialized = fmt.Errorf("collector not initialized")
var errSyntheticSpikeUnsupported = fmt.Errorf("collector does not support synthetic spike injection")

type sysmonStatusSummary struct {
	Available    bool   `json:"available"`
	ResponseTime int64  `json:"response_time"`
	Status       string `json:"status"`
}

// SysmonService wraps the sysmon collector as an agent Service.
type SysmonService struct {
	mu                    sync.RWMutex
	collector             sysmon.Collector
	config                *sysmon.ParsedConfig
	agentID               string
	partition             string
	logger                logger.Logger
	started               bool
	configDir             string
	platformConfigPath    func() string
	cachePath             string
	lastDockerObservation int64
	dockerCutoff          int64

	// Config refresh
	rawConfig    sysmon.Config   // Original effective config for hash comparison
	remoteConfig sysmon.Config   // Validated gateway config (excludes local-only cgroup fallback)
	configHash   string          // Hash of current effective config for change detection
	cacheHash    string          // Hash of current cacheable config
	runCtx       context.Context // Lifetime shared by refresh and collectors enabled after boot
	stopRefresh  context.CancelFunc
	refreshDone  chan struct{} // Signal that refresh loop has stopped
	configSource string        // Host settings source ("default", "local:...", "cache:...", or "remote")

	// Test support
	testConfig *sysmon.Config // Override config for testing (uses faster intervals)
}

// SysmonServiceConfig holds configuration for the sysmon service.
type SysmonServiceConfig struct {
	AgentID   string
	Partition string
	ConfigDir string
	// CachePath overrides the default platform cache location.
	// Use this in tests to isolate cache state.
	CachePath string
	Logger    logger.Logger
	// TestConfig overrides the default sysmon config for testing.
	// Use this in tests to set a fast sample interval (e.g., 100ms).
	TestConfig *sysmon.Config
}

// NewSysmonService creates a new sysmon service.
func NewSysmonService(cfg SysmonServiceConfig) (*SysmonService, error) {
	s := &SysmonService{
		agentID:            cfg.AgentID,
		partition:          cfg.Partition,
		configDir:          cfg.ConfigDir,
		platformConfigPath: defaultSysmonConfigPath,
		cachePath:          cfg.CachePath,
		logger:             cfg.Logger,
		testConfig:         cfg.TestConfig,
	}

	if s.logger == nil {
		s.logger = logger.NewTestLogger()
	}

	return s, nil
}

// Name returns the service name.
func (s *SysmonService) Name() string {
	return SysmonServiceName
}

// Start initializes and starts the sysmon collector.
func (s *SysmonService) Start(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.started {
		return nil
	}

	// Use test config if provided (for fast test execution)
	var config sysmon.Config
	var source string
	if s.testConfig != nil {
		config = *s.testConfig
		source = configSourceTest
	} else {
		// Load configuration (local file takes precedence)
		config, source = s.loadConfig()
	}

	parsed, err := parseServiceConfig(config)
	if err != nil {
		return fmt.Errorf("failed to parse sysmon config: %w", err)
	}

	s.recordCgroupCutoffLocked(s.config, parsed)
	s.config = parsed
	s.rawConfig = config
	s.configHash = computeConfigHash(config)
	s.configSource = source

	// Keep watching for local enablement without creating a collector while disabled.
	if !parsed.Enabled {
		s.startConfigRefresh(ctx)
		s.logger.Info().Msg("Sysmon is disabled in configuration")
		return nil
	}

	// Create the collector
	collector, err := sysmon.NewCollector(parsed, s.collectorOptions()...)
	if err != nil {
		return fmt.Errorf("failed to create sysmon collector: %w", err)
	}

	s.collector = collector

	// Start the collector
	if err := collector.Start(ctx); err != nil {
		return fmt.Errorf("failed to start sysmon collector: %w", err)
	}

	// Cache the config for resilience (best effort)
	if err := s.cacheConfig(config); err != nil {
		s.logger.Warn().Err(err).Msg("Failed to cache sysmon config")
	}

	s.startConfigRefresh(ctx)

	s.logger.Info().
		Str("source", source).
		Str("config_hash", s.configHash[:min(8, len(s.configHash))]).
		Str("sample_interval", parsed.SampleInterval.String()).
		Bool("cpu", parsed.CollectCPU).
		Bool("memory", parsed.CollectMemory).
		Bool("disk", parsed.CollectDisk).
		Bool("network", parsed.CollectNetwork).
		Bool("processes", parsed.CollectProcesses).
		Int("process_limit", parsed.ProcessLimit).
		Msg("Sysmon service started")

	return nil
}

// Stop halts the sysmon collector and config refresh loop.
func (s *SysmonService) Stop(ctx context.Context) error {
	s.mu.Lock()

	if !s.started {
		s.mu.Unlock()
		return nil
	}

	// Detach this run before waiting. A subsequent disabled start must
	// never return samples from, or reconfigure, a stopped collector.
	s.started = false
	if s.stopRefresh != nil {
		s.stopRefresh()
	}
	done, collector := s.refreshDone, s.collector
	s.collector = nil
	s.recordCgroupCutoffLocked(s.config, nil)
	s.mu.Unlock()

	awaitConfigRefreshLoop(ctx, done, s.logger, "Timeout waiting for config refresh loop to stop")
	if collector != nil {
		if err := collector.Stop(); err != nil {
			return fmt.Errorf("failed to stop sysmon collector: %w", err)
		}
	}

	s.logger.Info().Msg("Sysmon service stopped")
	return nil
}

// GetStatus returns the current sysmon status as a StatusResponse.
func (s *SysmonService) GetStatus(ctx context.Context) (*proto.StatusResponse, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	start := time.Now()

	if !s.enabledLocked() || s.collector == nil {
		return &proto.StatusResponse{
			Available:    false,
			ServiceName:  SysmonServiceName,
			ServiceType:  SysmonServiceType,
			ResponseTime: time.Since(start).Nanoseconds(),
		}, nil
	}

	// Get latest metrics
	sample := s.collector.Latest()
	if sample == nil {
		// Try a fresh collection. The sample itself is not used here; status JSON
		// is lightweight and full samples ship via the protobuf metrics envelope.
		// We only care whether the collection succeeds.
		if _, err := s.collector.Collect(ctx); err != nil {
			return &proto.StatusResponse{
				Available:    false,
				Message:      []byte(fmt.Sprintf(`{"error": %q}`, err.Error())),
				ServiceName:  SysmonServiceName,
				ServiceType:  SysmonServiceType,
				ResponseTime: time.Since(start).Nanoseconds(),
			}, nil
		}
	}

	// Status JSON is deliberately lightweight. Full sysmon samples are shipped
	// only through the protobuf metrics envelope drained by the push loop.
	payload := sysmonStatusSummary{
		Available:    true,
		ResponseTime: time.Since(start).Nanoseconds(),
		Status:       "collecting",
	}

	messageBytes, err := json.Marshal(payload)
	if err != nil {
		s.logger.Error().Err(err).Msg("Failed to marshal sysmon payload")
		return &proto.StatusResponse{
			Available:    false,
			Message:      []byte(fmt.Sprintf(`{"error": "serialization error: %s"}`, err.Error())),
			ServiceName:  SysmonServiceName,
			ServiceType:  SysmonServiceType,
			ResponseTime: time.Since(start).Nanoseconds(),
		}, nil
	}

	return &proto.StatusResponse{
		Available:    true,
		Message:      messageBytes,
		ServiceName:  SysmonServiceName,
		ServiceType:  SysmonServiceType,
		ResponseTime: time.Since(start).Nanoseconds(),
	}, nil
}

// InjectSyntheticSpike writes synthetic spike samples into the collector buffer
// so the next push ships them through the real metric path and fires the anomaly
// detector against the established baseline — a one-shot, on-demand way to
// validate the edge->core->persist->surface chain without waiting for a real
// anomaly. Test/debug affordance, triggered by the `sysmon.debug_spike`
// control-stream command.
func (s *SysmonService) InjectSyntheticSpike(metric string, value float64, samples int) (int, error) {
	s.mu.RLock()
	collector := s.collector
	s.mu.RUnlock()

	if collector == nil {
		return 0, ErrCollectorNotInitialized
	}

	injector, ok := collector.(*sysmon.DefaultCollector)
	if !ok {
		return 0, errSyntheticSpikeUnsupported
	}

	return injector.InjectSpike(metric, value, samples)
}

func (s *SysmonService) collectorOptions() []sysmon.CollectorOption {
	opts := []sysmon.CollectorOption{
		sysmon.WithLogger(s.logger),
		sysmon.WithAgentID(s.agentID),
	}

	if s.partition != "" {
		opts = append(opts, sysmon.WithPartition(s.partition))
	}

	return opts
}

// IsEnabled returns whether sysmon collection is enabled.
func (s *SysmonService) IsEnabled() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.enabledLocked()
}

func (s *SysmonService) enabledLocked() bool {
	return s.started && s.config != nil && s.config.Enabled && (s.runCtx == nil || s.runCtx.Err() == nil)
}

// GetLatestSample returns the most recent metric sample.
func (s *SysmonService) GetLatestSample() *sysmon.MetricSample {
	s.mu.RLock()
	defer s.mu.RUnlock()

	if s.collector == nil {
		return nil
	}
	return s.collector.Latest()
}

// DrainMetrics returns all buffered metric samples since the last call.
func (s *SysmonService) DrainMetrics() []*sysmon.MetricSample {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.collector == nil {
		return nil
	}
	samples := s.collector.Drain()
	s.appendDockerResources(samples)
	return samples
}

// GetConfigSource returns the source of the current configuration.
// Returns one of: "local:<path>", "cache:<path>", "default", "remote", "test", or "" if not started.
func (s *SysmonService) GetConfigSource() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.configSource
}

// GetConfigHash returns the hash of the current configuration.
func (s *SysmonService) GetConfigHash() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.configHash
}

// configRefreshStopTimeout bounds how long Stop waits for a service's config
// refresh loop to exit.
const configRefreshStopTimeout = 5 * time.Second

// awaitConfigRefreshLoop waits for a service's config refresh loop to report
// that it exited, giving up with timeoutMsg when ctx ends or after
// configRefreshStopTimeout. A nil done means no loop was started.
func awaitConfigRefreshLoop(ctx context.Context, done <-chan struct{}, log logger.Logger, timeoutMsg string) {
	if done == nil {
		return
	}

	select {
	case <-done:
	case <-ctx.Done():
		log.Warn().Msg(timeoutMsg)
	case <-time.After(configRefreshStopTimeout):
		log.Warn().Msg(timeoutMsg)
	}
}
