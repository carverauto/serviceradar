/*
 * Copyright 2026 Carver Automation Corporation.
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
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
)

const (
	boolTrue  = "true"
	boolFalse = "false"
)

const (
	addonID      = "nats-leaf"
	addonVersion = "0.1.1"
	capability   = "nats-leaf:v1"

	defaultValidateTimeout = 10 * time.Second
	defaultStartupTimeout  = 10 * time.Second
	startupPollInterval    = 100 * time.Millisecond
	maxStderrCapture       = 4096
)

var (
	errValidationFailed = errors.New("nats-server config validation failed")
	errStartupExited    = errors.New("nats-server exited during startup")
	errStartupTimeout   = errors.New("nats-server failed healthz startup probe")
)

type Options struct {
	NatsBinary        string
	RuntimeDir        string
	AllowedStoreRoots []string
	StartupTimeout    time.Duration
	ValidateTimeout   time.Duration
	HTTPClient        *http.Client
}

type boundedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *boundedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.buf.Len() < maxStderrCapture {
		remaining := maxStderrCapture - b.buf.Len()
		if len(p) > remaining {
			_, _ = b.buf.Write(p[:remaining])
		} else {
			_, _ = b.buf.Write(p)
		}
	}
	return len(p), nil
}

func (b *boundedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return strings.TrimSpace(b.buf.String())
}

type managedProcess struct {
	cmd    *exec.Cmd
	pid    int
	done   chan struct{}
	stderr *boundedBuffer

	mu  sync.Mutex
	err error
}

type Launcher struct {
	opts       Options
	httpClient *http.Client

	mu           sync.Mutex
	activeCfg    *Config
	activeDigest string
	activeDir    string
	activeProc   *managedProcess
	lastFailure  string
	shuttingDown bool
}

func NewLauncher(opts Options) *Launcher {
	if opts.StartupTimeout <= 0 {
		opts.StartupTimeout = defaultStartupTimeout
	}
	if opts.ValidateTimeout <= 0 {
		opts.ValidateTimeout = defaultValidateTimeout
	}
	if len(opts.AllowedStoreRoots) == 0 {
		opts.AllowedStoreRoots = []string{defaultAllowedStoreRoot}
	}
	client := opts.HTTPClient
	if client == nil {
		client = newLoopbackHTTPClient()
	}
	return &Launcher{
		opts:       opts,
		httpClient: client,
	}
}

func (l *Launcher) resolveNatsBinary() (string, error) {
	if l.opts.NatsBinary != "" {
		return l.opts.NatsBinary, nil
	}
	exe, err := os.Executable()
	if err != nil {
		return "", fmt.Errorf("failed to resolve launcher executable path: %w", err)
	}
	return filepath.Join(filepath.Dir(exe), "nats-server"), nil
}

func (l *Launcher) runtimeBaseDir() string {
	if l.opts.RuntimeDir != "" {
		return l.opts.RuntimeDir
	}
	if env := os.Getenv("SERVICERADAR_ADDON_RUNTIME_DIR"); env != "" {
		return env
	}
	return filepath.Join(os.TempDir(), fmt.Sprintf("serviceradar-nats-leaf-%d", os.Getpid()))
}

func (l *Launcher) Info(context.Context) (addon.Info, error) {
	return addon.Info{
		ID:           addonID,
		Version:      addonVersion,
		Capabilities: []string{capability},
	}, nil
}

func (l *Launcher) Configure(ctx context.Context, configJSON []byte) (addon.ConfigureResult, error) {
	cfg, err := parseAndValidateConfig(configJSON)
	if err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error())}, nil
	}
	secrets := cfg.secrets()

	if err := ensureStoreDir(cfg.StoreDir, l.opts.AllowedStoreRoots); err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}
	if err := validateLocalAuthFileRuntime(cfg.LocalAuthFile); err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}

	digest, err := cfg.canonicalDigest()
	if err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}

	natsBin, err := l.resolveNatsBinary()
	if err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}

	l.mu.Lock()
	defer l.mu.Unlock()

	if l.shuttingDown {
		return addon.ConfigureResult{Accepted: false, Error: "launcher is shutting down"}, nil
	}

	// No-op when canonical digest matches active healthy process.
	if l.activeCfg != nil && l.activeDigest == digest && l.isProcessAliveLocked() {
		return addon.ConfigureResult{ConfigHash: digest, Accepted: true}, nil
	}

	runtimeDir := l.runtimeBaseDir()
	if err := ensurePrivateDir(runtimeDir); err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}

	// Stage candidate files in a private 0700 directory and validate with
	// nats-server -t before touching the active config or running process.
	candidateDir, err := os.MkdirTemp(runtimeDir, "candidate-*")
	if err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}
	defer func() { _ = os.RemoveAll(candidateDir) }()

	candidateRT, candidateFiles, err := buildRuntimePlan(candidateDir, cfg)
	if err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}
	if err := materializeFiles(candidateDir, candidateFiles); err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}
	if err := l.validateWithNats(ctx, natsBin, candidateRT.ConfigPath); err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}

	activeDir := filepath.Join(runtimeDir, "active")
	running := l.isProcessAliveLocked()

	if running && !needsRestart(l.activeCfg, cfg) {
		activeRT, activeFiles, err := buildRuntimePlan(activeDir, cfg)
		if err != nil {
			return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
		}
		if err := materializeFiles(activeDir, activeFiles); err != nil {
			return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
		}
		if err := l.activeProc.cmd.Process.Signal(syscall.SIGHUP); err != nil {
			return addon.ConfigureResult{Accepted: false, Error: redactSecrets(fmt.Sprintf("live reload signal failed: %v", err), secrets...)}, nil
		}
		l.activeCfg = cfg
		l.activeDigest = digest
		l.activeDir = activeRT.ConfigPath
		l.lastFailure = ""
		return addon.ConfigureResult{ConfigHash: digest, Accepted: true}, nil
	}

	if running {
		l.stopProcessLocked(ctx, natsBin, l.activeProc, l.activeCfg.shutdownWaitDuration())
		l.activeProc = nil
	}

	if err := checkPortAvailable(ctx, "client", cfg.LocalListen); err != nil {
		l.lastFailure = redactSecrets(err.Error(), secrets...)
		return addon.ConfigureResult{Accepted: false, Error: l.lastFailure}, nil
	}
	if err := checkPortAvailable(ctx, "monitor", cfg.MonitorListen); err != nil {
		l.lastFailure = redactSecrets(err.Error(), secrets...)
		return addon.ConfigureResult{Accepted: false, Error: l.lastFailure}, nil
	}
	if cfg.MQTT != nil && cfg.MQTT.Enabled {
		mqttAddr := fmt.Sprintf("127.0.0.1:%d", cfg.MQTT.Port)
		if err := checkPortAvailable(ctx, "mqtt", mqttAddr); err != nil {
			l.lastFailure = redactSecrets(err.Error(), secrets...)
			return addon.ConfigureResult{Accepted: false, Error: l.lastFailure}, nil
		}
	}

	activeRT, activeFiles, err := buildRuntimePlan(activeDir, cfg)
	if err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}
	if err := materializeFiles(activeDir, activeFiles); err != nil {
		return addon.ConfigureResult{Accepted: false, Error: redactSecrets(err.Error(), secrets...)}, nil
	}

	proc, err := startNatsProcess(ctx, natsBin, activeRT.ConfigPath)
	if err != nil {
		l.lastFailure = redactSecrets(err.Error(), secrets...)
		return addon.ConfigureResult{Accepted: false, Error: l.lastFailure}, nil
	}

	if err := l.waitForStartup(ctx, proc, cfg); err != nil {
		l.stopProcessLocked(ctx, natsBin, proc, 5*time.Second)
		l.lastFailure = redactSecrets(err.Error(), secrets...)
		return addon.ConfigureResult{Accepted: false, Error: l.lastFailure}, nil
	}

	l.activeCfg = cfg
	l.activeDigest = digest
	l.activeDir = activeRT.ConfigPath
	l.activeProc = proc
	l.lastFailure = ""
	return addon.ConfigureResult{ConfigHash: digest, Accepted: true}, nil
}

func (l *Launcher) validateWithNats(ctx context.Context, natsBin, confPath string) error {
	valCtx, cancel := context.WithTimeout(ctx, l.opts.ValidateTimeout)
	defer cancel()

	cmd := exec.CommandContext(valCtx, natsBin, "-c", confPath, "-t")
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	if err := cmd.Run(); err != nil {
		detail := strings.TrimSpace(out.String())
		if detail != "" {
			return fmt.Errorf("%w: %s", errValidationFailed, detail)
		}
		return fmt.Errorf("%w: %w", errValidationFailed, err)
	}
	return nil
}

func startNatsProcess(_ context.Context, natsBin, confPath string) (*managedProcess, error) {
	// Detach from the Configure RPC context so the managed nats-server outlives
	// the RPC call; stopProcessLocked handles graceful lame-duck shutdown.
	cmd := exec.CommandContext(context.Background(), natsBin, "-c", confPath)
	stderr := &boundedBuffer{}
	cmd.Stdout = stderr
	cmd.Stderr = stderr
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("failed to start nats-server: %w", err)
	}
	proc := &managedProcess{
		cmd:    cmd,
		pid:    cmd.Process.Pid,
		done:   make(chan struct{}),
		stderr: stderr,
	}
	go func() {
		err := cmd.Wait()
		proc.mu.Lock()
		proc.err = err
		proc.mu.Unlock()
		close(proc.done)
	}()
	return proc, nil
}

func (l *Launcher) waitForStartup(ctx context.Context, proc *managedProcess, cfg *Config) error {
	waitCtx, cancel := context.WithTimeout(ctx, l.opts.StartupTimeout)
	defer cancel()

	baseURL := monitorProbeBaseURL(cfg.MonitorListen)
	ticker := time.NewTicker(startupPollInterval)
	defer ticker.Stop()

	for {
		select {
		case <-proc.done:
			proc.mu.Lock()
			exitErr := proc.err
			proc.mu.Unlock()
			stderr := proc.stderr.String()
			if stderr != "" {
				return fmt.Errorf("%w: %s", errStartupExited, stderr)
			}
			return fmt.Errorf("%w: %w", errStartupExited, exitErr)
		case <-waitCtx.Done():
			return fmt.Errorf("%w within %s", errStartupTimeout, l.opts.StartupTimeout)
		case <-ticker.C:
			snap := probeMonitor(waitCtx, l.httpClient, baseURL, cfg.UpstreamURL)
			if snap.JetStreamReady {
				return nil
			}
		}
	}
}

func (l *Launcher) stopProcessLocked(ctx context.Context, natsBin string, proc *managedProcess, waitTimeout time.Duration) {
	if proc == nil {
		return
	}
	select {
	case <-proc.done:
		return
	default:
	}

	// Trigger graceful lame-duck drain first; fall back to SIGTERM if the
	// signal helper fails or is unavailable.
	ldmTriggered := false
	if natsBin != "" {
		sigCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		cmd := exec.CommandContext(sigCtx, natsBin, "--signal", fmt.Sprintf("ldm=%d", proc.pid))
		if err := cmd.Run(); err == nil {
			ldmTriggered = true
		}
		cancel()
	}
	if !ldmTriggered {
		_ = proc.cmd.Process.Signal(syscall.SIGTERM)
	}

	timer := time.NewTimer(waitTimeout)
	defer timer.Stop()

	select {
	case <-proc.done:
		return
	case <-ctx.Done():
		_ = proc.cmd.Process.Signal(syscall.SIGKILL)
		<-proc.done
	case <-timer.C:
		_ = proc.cmd.Process.Signal(syscall.SIGKILL)
		<-proc.done
	}
}

func (l *Launcher) isProcessAliveLocked() bool {
	if l.activeProc == nil {
		return false
	}
	select {
	case <-l.activeProc.done:
		return false
	default:
		return true
	}
}

func (l *Launcher) Health(ctx context.Context) (addon.Health, error) {
	h, details := l.HealthDetails(ctx)
	h.Details = details
	return h, nil
}

// HealthDetails returns the add-on Health status together with structured,
// redacted telemetry details (config_hash, store_dir, jetstream_ready,
// upstream_connected, leaf_remotes, file_store_bytes, memory_store_bytes,
// store_dir_bytes, state).
func (l *Launcher) HealthDetails(ctx context.Context) (addon.Health, map[string]string) {
	l.mu.Lock()
	cfg := l.activeCfg
	digest := l.activeDigest
	proc := l.activeProc
	lastFailure := l.lastFailure
	l.mu.Unlock()

	if cfg == nil {
		details := map[string]string{"state": "unconfigured"}
		if lastFailure != "" {
			return addon.Health{
				Status:            addon.HealthUnhealthy,
				Version:           addonVersion,
				DegradationReason: lastFailure,
			}, map[string]string{"state": "failed"}
		}
		return addon.Health{
			Status:            addon.HealthDegraded,
			Version:           addonVersion,
			DegradationReason: "unconfigured: awaiting configuration",
		}, details
	}

	details := map[string]string{
		"config_hash": digest,
		"store_dir":   cfg.StoreDir,
	}

	if proc == nil {
		details["state"] = "failed"
		details["jetstream_ready"] = boolFalse
		details["upstream_connected"] = boolFalse
		reason := lastFailure
		if reason == "" {
			reason = "failed: nats-server process not running"
		}
		return addon.Health{
			Status:            addon.HealthUnhealthy,
			Version:           addonVersion,
			DegradationReason: redactSecrets(reason, cfg.secrets()...),
		}, details
	}

	select {
	case <-proc.done:
		proc.mu.Lock()
		exitErr := proc.err
		proc.mu.Unlock()
		details["state"] = "failed"
		details["jetstream_ready"] = boolFalse
		details["upstream_connected"] = boolFalse
		stderr := proc.stderr.String()
		reason := fmt.Sprintf("failed: nats-server exited (%v)", exitErr)
		if stderr != "" {
			reason = fmt.Sprintf("failed: nats-server exited (%s)", stderr)
		}
		return addon.Health{
			Status:            addon.HealthUnhealthy,
			Version:           addonVersion,
			DegradationReason: redactSecrets(reason, cfg.secrets()...),
		}, details
	default:
	}

	baseURL := monitorProbeBaseURL(cfg.MonitorListen)
	snap := probeMonitor(ctx, l.httpClient, baseURL, cfg.UpstreamURL)
	storeBytes := dirSizeBytes(cfg.StoreDir)

	details["jetstream_ready"] = strconv.FormatBool(snap.JetStreamReady)
	details["upstream_connected"] = strconv.FormatBool(snap.UpstreamConnected)
	details["leaf_remotes"] = strconv.Itoa(snap.LeafRemotes)
	details["file_store_bytes"] = strconv.FormatInt(snap.FileStoreBytes, 10)
	details["memory_store_bytes"] = strconv.FormatInt(snap.MemoryStoreBytes, 10)
	details["store_dir_bytes"] = strconv.FormatInt(storeBytes, 10)

	if snap.JetStreamReady {
		// Upstream WAN disconnects intentionally keep local HealthHealthy so the
		// rollout controller never rolls back a healthy leaf buffering telemetry.
		details["state"] = "running"
		return addon.Health{
			Status:  addon.HealthHealthy,
			Version: addonVersion,
		}, details
	}

	details["state"] = "degraded"
	reason := "degraded: jetstream healthz not ready"
	if snap.HealthzError != "" {
		reason = redactSecrets("degraded: "+snap.HealthzError, cfg.secrets()...)
	}
	return addon.Health{
		Status:            addon.HealthDegraded,
		Version:           addonVersion,
		DegradationReason: reason,
	}, details
}

// Shutdown drains the child nats-server via lame-duck mode (SIGTERM fallback),
// waits up to lame_duck_duration + grace, and removes materialized runtime
// secrets while leaving store_dir untouched.
func (l *Launcher) Shutdown(ctx context.Context) error {
	l.mu.Lock()
	l.shuttingDown = true
	proc := l.activeProc
	cfg := l.activeCfg
	l.activeProc = nil
	runtimeDir := l.runtimeBaseDir()
	l.mu.Unlock()

	if proc != nil {
		natsBin, _ := l.resolveNatsBinary()
		l.stopProcessLocked(ctx, natsBin, proc, cfg.shutdownWaitDuration())
	}

	if err := os.RemoveAll(runtimeDir); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

func (l *Launcher) activePID() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.activeProc == nil {
		return 0
	}
	return l.activeProc.pid
}

func (l *Launcher) activeShutdownTimeout() time.Duration {
	l.mu.Lock()
	cfg := l.activeCfg
	l.mu.Unlock()
	return cfg.shutdownWaitDuration()
}
