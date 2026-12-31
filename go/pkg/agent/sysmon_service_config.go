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

package agent

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/sysmon"
)

// loadConfig prefers a local file over cached settings or defaults.
// Local-only cgroup selectors are never persisted into the cache, whereas
// remote cgroup settings written by ApplyRemoteConfig are cached so restarts
// continue collecting until the next gateway sync.
func (s *SysmonService) loadConfig() (sysmon.Config, string) {
	if cfg, source := s.localConfig(); source != "" {
		return cfg, source
	}
	return s.cachedOrDefaultConfig()
}

func (s *SysmonService) localConfig() (sysmon.Config, string) {
	// Check the platform path before the agent config directory.
	localPath := s.platformConfigPath()
	if cfg, err := sysmon.LoadConfigFromFile(localPath); err == nil {
		s.logger.Info().Str("path", localPath).Msg("Loaded sysmon config from local file")
		return s.validateCgroups(*cfg, "local"), "local:" + localPath
	}

	// Try config directory if specified
	if s.configDir != "" {
		configPath := filepath.Join(s.configDir, "sysmon.json")
		if cfg, err := sysmon.LoadConfigFromFile(configPath); err == nil {
			s.logger.Info().Str("path", configPath).Msg("Loaded sysmon config from config directory")
			return s.validateCgroups(*cfg, "local"), "local:" + configPath
		}
	}

	return sysmon.Config{}, ""
}

func (s *SysmonService) cachedOrDefaultConfig() (sysmon.Config, string) {
	// Try cached config
	cachePath := s.getCachePath()
	if cachePath != "" {
		if cfg, err := sysmon.LoadConfigFromFile(cachePath); err == nil {
			s.logger.Info().Str("path", cachePath).Msg("Loaded sysmon config from cache")
			return s.validateCgroups(*cfg, "cached"), "cache:" + cachePath
		}
	}

	// Fall back to defaults
	s.logger.Info().Msg("Using default sysmon configuration")
	return sysmon.DefaultConfig(), configSourceDefault
}

// cacheableConfig strips local-only cgroup selectors before caching so they
// cannot outlive the local sysmon.json file. Remote and cached configs keep
// their validated cgroup settings.
func cacheableConfig(cfg sysmon.Config, source string) sysmon.Config {
	if strings.HasPrefix(source, "local:") {
		return withCgroups(cfg, sysmon.Config{})
	}
	return cfg
}

// cacheConfig writes the cacheable config to disk for restart resilience.
func (s *SysmonService) cacheConfig(cfg sysmon.Config) error {
	cachePath := s.getCachePath()
	if cachePath == "" {
		return nil
	}

	// Ensure cache directory exists
	cacheDir := filepath.Dir(cachePath)
	if err := os.MkdirAll(cacheDir, 0755); err != nil {
		return fmt.Errorf("failed to create cache directory: %w", err)
	}

	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return fmt.Errorf("failed to marshal config: %w", err)
	}

	// Write to cache file
	if err := os.WriteFile(cachePath, data, 0644); err != nil {
		return fmt.Errorf("failed to write cache file: %w", err)
	}

	s.logger.Debug().Str("path", cachePath).Msg("Cached sysmon config")
	return nil
}

// computeConfigHash generates a hash of the config for change detection.
func computeConfigHash(cfg sysmon.Config) string {
	data, err := json.Marshal(cfg)
	if err != nil {
		return ""
	}
	hash := sha256.Sum256(data)
	return hex.EncodeToString(hash[:])
}

// Start one watcher per service lifetime, including a disabled boot.
// The caller holds s.mu.
func (s *SysmonService) startConfigRefresh(ctx context.Context) {
	s.runCtx, s.stopRefresh = context.WithCancel(ctx)
	s.refreshDone = make(chan struct{})
	s.started = true
	go s.configRefreshLoop(s.runCtx, s.refreshDone)
}

// configRefreshLoop periodically checks for config updates.
func (s *SysmonService) configRefreshLoop(ctx context.Context, done chan<- struct{}) {
	defer close(done)

	// Add jitter to avoid thundering herd
	jitter := time.Duration(rand.Int63n(int64(refreshJitterMax)))
	interval := defaultRefreshInterval + jitter

	s.logger.Info().
		Dur("interval", interval).
		Dur("jitter", jitter).
		Msg("Starting sysmon config refresh loop")

	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			s.logger.Debug().Msg("Config refresh loop stopping due to context cancellation")
			return
		case <-ticker.C:
			s.checkConfigUpdate()
		}
	}
}

// Serialize local refresh with gateway updates. Read the current profile
// and apply the overlay in one critical section so a stale refresh cannot
// overwrite a newer gateway revision or its cache.
func (s *SysmonService) checkConfigUpdate() {
	s.mu.Lock()
	defer s.mu.Unlock()

	if !s.started {
		return
	}

	var effective, cacheable sysmon.Config
	var source string
	if s.configSource == configSourceRemote {
		local, _ := s.localConfig()
		effective = resolveRemoteCgroups(s.remoteConfig, local)
		cacheable = s.remoteConfig
		source = configSourceRemote
	} else {
		effective, source = s.loadConfig()
		cacheable = cacheableConfig(effective, source)
	}
	if err := s.applyConfigLocked(effective, cacheable, source); err != nil {
		s.logger.Error().Err(err).Msg("Failed to refresh sysmon config")
	}
}

// Resolve on each refresh because the preferred file can change on macOS.
func defaultSysmonConfigPath() string {
	switch runtime.GOOS {
	case "darwin":
		// Try Linux path first, then macOS-specific path
		if _, err := os.Stat(linuxConfigPath); err == nil {
			return linuxConfigPath
		}
		return darwinConfigPath
	case goosWindows:
		return filepath.Join(defaultConfigDir(), "sysmon.json")
	default:
		return linuxConfigPath
	}
}

// getCachePath returns the platform-specific cache path.
func (s *SysmonService) getCachePath() string {
	if s.cachePath != "" {
		return s.cachePath
	}

	switch runtime.GOOS {
	case "darwin":
		return darwinCachePath
	case goosWindows:
		return filepath.Join(defaultStateDir(), "cache", "sysmon-config.json")
	default:
		return linuxCachePath
	}
}

// Reconfigure updates the sysmon configuration at runtime.
func (s *SysmonService) Reconfigure(config *sysmon.ParsedConfig) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.collector == nil {
		return ErrCollectorNotInitialized
	}

	prev := s.config
	if err := s.collector.Reconfigure(config); err != nil {
		return fmt.Errorf("failed to reconfigure collector: %w", err)
	}

	s.config = config
	s.recordCgroupCutoffLocked(prev, config)
	s.logger.Info().Msg("Sysmon service reconfigured")
	return nil
}

// ApplyRemoteConfig updates the collector from gateway config and records remote ownership.
// Validated remote cgroup settings take precedence and are cached for restarts.
// When the remote profile leaves collect_cgroups false, an explicit local
// sysmon.json opt-in remains active in memory without being written to cache.
func (s *SysmonService) ApplyRemoteConfig(config sysmon.Config) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	remote := s.validateCgroups(config, "remote")
	local, _ := s.localConfig()
	effective := resolveRemoteCgroups(remote, local)
	if err := s.applyConfigLocked(effective, remote, configSourceRemote); err != nil {
		return err
	}
	s.remoteConfig = remote
	return nil
}

func parseServiceConfig(config sysmon.Config) (*sysmon.ParsedConfig, error) {
	if !config.Enabled {
		return &sysmon.ParsedConfig{Enabled: false}, nil
	}
	return config.Parse()
}

func (s *SysmonService) applyConfigLocked(config, cacheable sysmon.Config, source string) error {
	if s.runCtx != nil && s.runCtx.Err() != nil {
		return s.runCtx.Err()
	}

	newHash := computeConfigHash(config)
	cacheHash := computeConfigHash(cacheable)
	if s.configSource == source && s.configHash == newHash {
		if s.cacheHash != cacheHash {
			s.cacheHash = cacheHash
			if err := s.cacheConfig(cacheable); err != nil {
				s.logger.Warn().Err(err).Msg("Failed to cache sysmon config")
			}
		}
		return nil
	}

	parsed, err := parseServiceConfig(config)
	if err != nil {
		return fmt.Errorf("failed to parse sysmon config: %w", err)
	}

	prev := s.config
	if s.collector != nil {
		if err := s.collector.Reconfigure(parsed); err != nil {
			return fmt.Errorf("failed to reconfigure collector: %w", err)
		}
	} else if parsed.Enabled {
		collector, err := sysmon.NewCollector(parsed, s.collectorOptions()...)
		if err != nil {
			return fmt.Errorf("failed to create sysmon collector: %w", err)
		}

		ctx := s.runCtx
		if ctx == nil {
			// A gateway profile may also initialize a service before Start.
			ctx = context.Background()
		}
		if err := collector.Start(ctx); err != nil {
			return fmt.Errorf("failed to start sysmon collector: %w", err)
		}

		s.collector = collector
		if !s.started {
			s.startConfigRefresh(ctx)
		}
	}

	s.config = parsed
	s.recordCgroupCutoffLocked(prev, parsed)
	s.rawConfig = config
	s.configHash = newHash
	s.cacheHash = cacheHash
	s.configSource = source
	if err := s.cacheConfig(cacheable); err != nil {
		s.logger.Warn().Err(err).Msg("Failed to cache sysmon config")
	}
	s.logger.Info().Str("source", source).Bool("enabled", parsed.Enabled).Msg("Sysmon service reconfigured")
	return nil
}
