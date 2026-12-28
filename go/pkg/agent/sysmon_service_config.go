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
	"time"

	"github.com/carverauto/serviceradar/go/pkg/sysmon"
)

// loadConfig loads the sysmon configuration from local file or defaults.
// It also tracks the source of the config for logging/debugging.
func (s *SysmonService) loadConfig() (sysmon.Config, string) {
	// Try local config file first (highest priority)
	localPath := s.getLocalConfigPath()
	if localPath != "" {
		if cfg, err := sysmon.LoadConfigFromFile(localPath); err == nil {
			s.logger.Info().Str("path", localPath).Msg("Loaded sysmon config from local file")
			return *cfg, "local:" + localPath
		}
	}

	// Try config directory if specified
	if s.configDir != "" {
		configPath := filepath.Join(s.configDir, "sysmon.json")
		if cfg, err := sysmon.LoadConfigFromFile(configPath); err == nil {
			s.logger.Info().Str("path", configPath).Msg("Loaded sysmon config from config directory")
			return *cfg, "local:" + configPath
		}
	}

	// Try cached config
	cachePath := s.getCachePath()
	if cachePath != "" {
		if cfg, err := sysmon.LoadConfigFromFile(cachePath); err == nil {
			s.logger.Info().Str("path", cachePath).Msg("Loaded sysmon config from cache")
			return *cfg, "cache:" + cachePath
		}
	}

	// Fall back to defaults
	s.logger.Info().Msg("Using default sysmon configuration")
	return sysmon.DefaultConfig(), configSourceDefault
}

// cacheConfig writes the current config to the cache file for resilience.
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

	// Marshal config to JSON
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

// configRefreshLoop periodically checks for config updates.
func (s *SysmonService) configRefreshLoop(ctx context.Context) {
	defer close(s.refreshDone)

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
		case <-s.stopRefresh:
			s.logger.Debug().Msg("Config refresh loop stopping due to stop signal")
			return
		case <-ticker.C:
			s.checkConfigUpdate()
		}
	}
}

// checkConfigUpdate checks for config changes and reconfigures if needed.
func (s *SysmonService) checkConfigUpdate() {
	s.mu.RLock()
	currentHash := s.configHash
	currentSource := s.configSource
	s.mu.RUnlock()

	if currentSource == configSourceRemote {
		s.logger.Debug().Msg("Skipping sysmon config refresh while remote config is active")
		return
	}

	// Load fresh config
	newConfig, source := s.loadConfig()

	// Compute hash of new config
	newHash := computeConfigHash(newConfig)

	// Check if config changed
	if newHash == currentHash {
		s.logger.Debug().Msg("Sysmon config unchanged")
		return
	}

	s.logger.Info().
		Str("source", source).
		Str("old_hash", currentHash[:min(8, len(currentHash))]).
		Str("new_hash", newHash[:min(8, len(newHash))]).
		Msg("Sysmon config changed, reconfiguring")

	// Parse new config
	parsed, err := newConfig.Parse()
	if err != nil {
		s.logger.Error().Err(err).Msg("Failed to parse new config")
		return
	}

	// Check if sysmon should be disabled
	if !parsed.Enabled {
		s.logger.Info().Msg("Sysmon disabled in new config")
		// Don't stop the collector here, just log - let admin explicitly stop if needed
	}

	// Reconfigure the collector
	if err := s.Reconfigure(parsed); err != nil {
		s.logger.Error().Err(err).Msg("Failed to reconfigure collector")
		return
	}

	// Update stored state
	s.mu.Lock()
	s.rawConfig = newConfig
	s.configHash = newHash
	s.configSource = source
	s.mu.Unlock()

	// Cache the new config (best effort)
	if err := s.cacheConfig(newConfig); err != nil {
		s.logger.Warn().Err(err).Msg("Failed to cache new config")
	}
}

// getLocalConfigPath returns the platform-specific local config path.
func (s *SysmonService) getLocalConfigPath() string {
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

	if err := s.collector.Reconfigure(config); err != nil {
		return fmt.Errorf("failed to reconfigure collector: %w", err)
	}

	s.config = config
	s.logger.Info().Msg("Sysmon service reconfigured")
	return nil
}

// ApplyRemoteConfig updates the collector from gateway config and records remote ownership.
func (s *SysmonService) ApplyRemoteConfig(config sysmon.Config) error {
	parsed, err := config.Parse()
	if err != nil {
		return fmt.Errorf("failed to parse remote sysmon config: %w", err)
	}

	newHash := computeConfigHash(config)

	s.mu.Lock()
	if s.collector == nil {
		if !parsed.Enabled {
			s.config = parsed
			s.rawConfig = config
			s.configHash = newHash
			s.configSource = configSourceRemote
			s.mu.Unlock()

			if err := s.cacheConfig(config); err != nil {
				s.logger.Warn().Err(err).Msg("Failed to cache sysmon config")
			}

			return nil
		}

		collector, err := sysmon.NewCollector(parsed, s.collectorOptions()...)
		if err != nil {
			s.mu.Unlock()
			return fmt.Errorf("failed to create sysmon collector: %w", err)
		}

		if err := collector.Start(context.Background()); err != nil {
			s.mu.Unlock()
			return fmt.Errorf("failed to start sysmon collector: %w", err)
		}

		s.collector = collector
		s.config = parsed
		s.rawConfig = config
		s.configHash = newHash
		s.configSource = configSourceRemote
		s.started = true
		s.mu.Unlock()

		if err := s.cacheConfig(config); err != nil {
			s.logger.Warn().Err(err).Msg("Failed to cache sysmon config")
		}

		s.logger.Info().Msg("Sysmon service started from remote config")
		return nil
	}

	if s.configSource == configSourceRemote && s.configHash == newHash {
		s.mu.Unlock()
		return nil
	}

	if err := s.collector.Reconfigure(parsed); err != nil {
		s.mu.Unlock()
		return fmt.Errorf("failed to reconfigure collector: %w", err)
	}

	s.config = parsed
	s.rawConfig = config
	s.configHash = newHash
	s.configSource = configSourceRemote
	s.mu.Unlock()

	if err := s.cacheConfig(config); err != nil {
		s.logger.Warn().Err(err).Msg("Failed to cache sysmon config")
	}

	s.logger.Info().Msg("Sysmon service reconfigured")
	return nil
}
