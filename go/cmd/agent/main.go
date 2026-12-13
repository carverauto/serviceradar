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

package main

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	_ "net/http/pprof"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent"
	agentgateway "github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/go/pkg/lifecycle"
	"github.com/carverauto/serviceradar/go/pkg/logger"
)

//go:embed config.json
var defaultConfig []byte

// Version is set at build time via ldflags
//
//nolint:gochecknoglobals // Required for build-time ldflags injection
var Version = "dev"

var errConfigFileMissing = errors.New("config file not found")
var errConfigTrailingData = errors.New("config has trailing data")
var errShutdownTimeout = errors.New("shutdown timed out")

func main() {
	if err := runMain(); err != nil {
		log.Fatalf("Fatal error: %v", err)
	}
}

// run starts the agent and blocks until it shuts down. A receive on stop (from
// the Windows service manager) triggers the same graceful shutdown as SIGTERM;
// a nil stop channel never fires.
func run(stop <-chan struct{}) error {
	// Parse command line flags
	configPath := flag.String("config", agent.DefaultConfigPath(), "Path to agent config file")
	showVersion := flag.Bool("version", false, "Print agent version and exit")
	runHealthcheck := flag.Bool("healthcheck", false, "Check that a live serviceradar-agent process is running in /proc and exit")
	flag.Parse()

	if *showVersion {
		_, err := fmt.Fprintln(os.Stdout, Version)
		return err
	}

	if *runHealthcheck {
		return checkLiveAgentProcess("/proc", os.Getpid())
	}

	// Setup a context we can use for loading the config and running the server
	ctx := context.Background()

	// Load configuration from file (no KV dependency)
	cfg, err := loadConfig(*configPath)
	if err != nil {
		return fmt.Errorf("failed to load config: %w", err)
	}

	// Ensure the agent package reports the same build version during enrollment.
	agent.Version = Version

	// Create logger from loaded config
	logConfig := cfg.Logging
	if logConfig == nil {
		logConfig = &logger.Config{
			Level:  "info",
			Output: "stdout",
		}
	}

	// Self-telemetry "auto" semantics (refactor-otel-signal-correlation
	// 10.5): when agent.local_otlp_endpoint names a co-resident collector
	// and the OTel logging block is enabled without an explicit endpoint,
	// the agent's own logs export to the local collector.
	agent.ApplyLocalOtlpLoggerEndpoint(logConfig, cfg.LocalOtlpEndpoint)

	agentLogger, err := lifecycle.CreateComponentLogger(ctx, "agent", logConfig)
	if err != nil {
		return fmt.Errorf("failed to initialize logger: %w", err)
	}

	// Create agent server
	server, err := agent.NewServer(ctx, cfg.CheckersDir, cfg, agentLogger)
	if err != nil {
		if shutdownErr := lifecycle.ShutdownLogger(); shutdownErr != nil {
			log.Printf("Failed to shutdown logger: %v", shutdownErr)
		}
		return fmt.Errorf("failed to create server: %w", err)
	}

	// Gateway address is required - agents must push status to gateway
	if cfg.GatewayAddr == "" {
		return agentgateway.ErrGatewayAddrRequired
	}

	return runPushMode(ctx, server, cfg, agentLogger, stop)
}

// loadConfig loads agent configuration from file, falling back to embedded defaults.
func loadConfig(configPath string) (*agent.ServerConfig, error) {
	var cfg agent.ServerConfig

	// Try to read config file
	data, err := os.ReadFile(configPath)
	if err != nil {
		if os.IsNotExist(err) {
			if os.Getenv("SR_ALLOW_EMBEDDED_DEFAULT_CONFIG") != "true" {
				return nil, fmt.Errorf(
					"%w at %s (set SR_ALLOW_EMBEDDED_DEFAULT_CONFIG=true to use embedded defaults)",
					errConfigFileMissing,
					configPath,
				)
			}
			// Fall back to embedded default config (explicitly allowed)
			data = defaultConfig
		} else {
			return nil, fmt.Errorf("failed to read config file: %w", err)
		}
	}

	dec := json.NewDecoder(bytes.NewReader(data))
	if err := dec.Decode(&cfg); err != nil {
		return nil, fmt.Errorf("failed to parse config: %w", err)
	}
	if err := dec.Decode(&struct{}{}); err == nil {
		return nil, fmt.Errorf("failed to parse config: %w", errConfigTrailingData)
	} else if !errors.Is(err, io.EOF) {
		return nil, fmt.Errorf("failed to parse config: %w", err)
	}

	return &cfg, nil
}

// runPushMode runs the agent in push mode, pushing status to the gateway.
func runPushMode(
	ctx context.Context,
	server *agent.Server,
	cfg *agent.ServerConfig,
	log logger.Logger,
	stop <-chan struct{},
) error {
	log.Info().
		Str("gateway_addr", cfg.GatewayAddr).
		Str("agent_id", cfg.AgentID).
		Msg("Starting agent in push mode")

	// Create gateway client (PushLoop handles connect/enroll/config polling)
	gatewayClient := agentgateway.NewGatewayClient(cfg.GatewayAddr, cfg.GatewaySecurity, log)
	defer func() {
		if err := gatewayClient.Disconnect(); err != nil {
			log.Warn().Err(err).Msg("Error disconnecting from gateway")
		}
	}()

	// Create push loop
	interval := time.Duration(cfg.PushInterval)
	if interval <= 0 {
		// Let NewPushLoop apply its default interval
		interval = 0
	} else {
		// Safety bounds against misconfiguration
		const (
			minPushInterval = 1 * time.Second
			maxPushInterval = 1 * time.Hour
		)
		if interval < minPushInterval {
			interval = minPushInterval
		} else if interval > maxPushInterval {
			interval = maxPushInterval
		}
	}
	pushLoop := agent.NewPushLoop(server, gatewayClient, interval, log)
	// The spool and sender always run. A spool that cannot be opened does not
	// stop the agent: it is reported (spool_unavailable) and its producers have
	// no spool to emit edge records into.
	edgeSpool, edgeAdmission, edgeBudget, spoolErr := openEdgeRecordSpool(cfg)
	pushLoop.SetEdgeSpoolStatus(spoolErr)
	if spoolErr != nil {
		log.Error().Err(spoolErr).Str("spool_dir", cfg.EdgeRecordSpoolDir()).
			Msg("Edge record spool unavailable; the agent is off the edge-record pipeline")
	} else {
		defer func() { _ = edgeSpool.Close() }()
		attachEdgeSpoolMetrics(server, edgeSpool, edgeAdmission)
		pushLoop.SetEdgeSpoolBudget(edgeBudget.Apply)
		pushLoop.SetEdgeSpoolStatusSampler(edgeSpoolStatusSampler(edgeSpool, edgeBudget))
		edgeSpool.SetRecoveryGrantProvider(pushLoop.EdgeRecoveryProductionCapability)
		edgeSpool.SetRecoveryPeerProvider(pushLoop.EdgeRecoveryProtocolVersion)
		edgeSpool.SetLatePeerProvider(pushLoop.EdgeLateAdmissionProtocolVersion)
		pushLoop.SetEdgeSweepSpool(edgeSpool)
		pushLoop.SetEdgeMetricsSpool(edgeSpool)
		pushLoop.SetEdgeTelemetrySpool(edgeSpool)
		pushLoop.SetEdgePluginResultSpool(edgeSpool)
		pushLoop.SetEdgeDiscoverySpool(edgeSpool)
		pushLoop.SetEdgeSyncSpool(edgeSpool)
	}
	if cfg.StatusDebounceInterval > 0 {
		pushLoop.SetStatusDebounceInterval(time.Duration(cfg.StatusDebounceInterval))
	}
	if cfg.StatusHeartbeatInterval > 0 {
		pushLoop.SetStatusHeartbeatInterval(time.Duration(cfg.StatusHeartbeatInterval))
	}

	// Create a cancellable context for the push loop
	pushCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	startPprofServer(pushCtx, server, log)

	// Start the server's services (checkers, sweep, etc.)
	if err := server.Start(pushCtx); err != nil {
		return fmt.Errorf("failed to start agent services: %w", err)
	}

	// Handle shutdown signals
	sigChan := make(chan os.Signal, 1)
	signal.Notify(sigChan, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigChan)

	// Start push loop in a goroutine
	errChan := make(chan error, 1)
	go func() {
		errChan <- pushLoop.Start(pushCtx)
	}()

	// Drain the edge-record spool to the gateway (a no-op when it did not open).
	go runEdgeRecordSender(pushCtx, cfg, edgeSpool, log)

	// Wait for shutdown signal or error
	select {
	case sig := <-sigChan:
		log.Info().Str("signal", sig.String()).Msg("Received shutdown signal")

		return shutdownGracefully(cancel, pushLoop, server, errChan, log)

	case <-stop:
		log.Info().Msg("Received service stop request")

		return shutdownGracefully(cancel, pushLoop, server, errChan, log)

	case err := <-errChan:
		if err != nil && !errors.Is(err, context.Canceled) {
			stopCtx, stopCancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer stopCancel()
			if stopErr := server.Stop(stopCtx); stopErr != nil {
				log.Error().Err(stopErr).Msg("Error stopping agent services")
			}
			return fmt.Errorf("push loop error: %w", err)
		}

		stopCtx, stopCancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer stopCancel()
		if stopErr := server.Stop(stopCtx); stopErr != nil {
			log.Error().Err(stopErr).Msg("Error stopping agent services")
		}
	}

	log.Info().Msg("Agent shutdown complete")
	return nil
}

// shutdownGracefully stops the push loop and the agent's services.
func shutdownGracefully(
	cancel context.CancelFunc,
	pushLoop *agent.PushLoop,
	server *agent.Server,
	errChan <-chan error,
	log logger.Logger,
) error {
	// Bound shutdown so the process can't hang forever (includes pushLoop.Stop()).
	const shutdownTimeout = 10 * time.Second
	shutdownCtx, shutdownCancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer shutdownCancel()
	shutdownDone := make(chan struct{})

	go func() {
		defer close(shutdownDone)

		cancel()
		if err := pushLoop.Stop(shutdownCtx); err != nil {
			log.Warn().Err(err).Msg("Push loop stop did not complete before timeout")
		}
		select {
		case err := <-errChan:
			if err != nil && !errors.Is(err, context.Canceled) {
				log.Debug().Err(err).Msg("Push loop exited with error during shutdown")
			}
		case <-shutdownCtx.Done():
			return
		}

		if err := server.Stop(shutdownCtx); err != nil {
			log.Error().Err(err).Msg("Error stopping agent services")
		}
	}()

	select {
	case <-shutdownDone:
	case <-shutdownCtx.Done():
		return fmt.Errorf("%w after %s", errShutdownTimeout, shutdownTimeout)
	}

	log.Info().Msg("Agent shutdown complete")

	return nil
}

func startPprofServer(ctx context.Context, server *agent.Server, log logger.Logger) {
	addr := os.Getenv("SERVICERADAR_AGENT_PPROF_ADDR")
	if addr == "" {
		return
	}

	mux := http.NewServeMux()
	mux.Handle("/debug/pprof/", http.DefaultServeMux)
	mux.HandleFunc("/metrics", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/plain; version=0.0.4")
		if err := server.WritePrometheusMetrics(w); err != nil {
			log.Error().Err(err).Msg("Agent metrics render failed")
			http.Error(w, "failed to render metrics", http.StatusInternalServerError)
		}
	})

	srv := &http.Server{
		Addr:              addr,
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
	}

	go func() {
		<-ctx.Done()

		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()

		if err := srv.Shutdown(shutdownCtx); err != nil {
			log.Warn().Err(err).Msg("Agent pprof server shutdown failed")
		}
	}()

	go func() {
		log.Info().Str("addr", addr).Msg("Agent pprof server starting")

		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Error().Err(err).Str("addr", addr).Msg("Agent pprof server failed")
		}
	}()
}
