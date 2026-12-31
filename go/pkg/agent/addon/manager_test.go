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

package addon

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
)

var (
	errFirstExit  = errors.New("first exit")
	errSecondExit = errors.New("second exit")
	errBrokerDown = errors.New("synthetic broker outage")
)

// sampleAddonBinEnv names the compiled reference add-on used across the e2e
// tests. The build system may supply it; otherwise TestMain builds the add-on
// once and publishes its path here, so every test resolves the same binary.
const sampleAddonBinEnv = "SERVICERADAR_SAMPLE_ADDON_BIN"

func TestMain(m *testing.M) {
	if dir := os.Getenv(handshakeAddonDirEnv); dir != "" {
		serveHandshakeAddon(dir)
		return
	}
	if dir := os.Getenv(stopAddonDirEnv); dir != "" {
		serveStopAddon(dir)
		return
	}
	if bin := resolveSampleAddonBin(); bin != "" {
		_ = os.Setenv(sampleAddonBinEnv, bin)
	}
	os.Exit(m.Run())
}

// sampleAddonBin returns the compiled reference add-on, or "" when no binary
// could be produced (e.g. a sandbox without the Go toolchain), in which case the
// dependent tests skip rather than fail.
func sampleAddonBin() string {
	return resolveBinPath(os.Getenv(sampleAddonBinEnv))
}

// resolveBinPath resolves a reference add-on path supplied by the build system or
// the environment, returning "" when it does not point at an existing file.
//
// Bazel supplies these as $(rootpath ...), which is relative to the RUNFILES ROOT --
// but a go_test's working directory is its own package directory, so filepath.Abs
// resolves them against go/pkg/agent/addon/ and misses. TEST_SRCDIR/TEST_WORKSPACE is
// the runfiles root, so try that first; "_main" covers bzlmod's default workspace name
// when TEST_WORKSPACE is unset. The CWD-relative attempt remains last so a plain
// `go test` run with an absolute or relative override keeps working.
func resolveBinPath(bin string) string {
	if bin == "" {
		return ""
	}

	if filepath.IsAbs(bin) {
		if _, err := os.Stat(bin); err == nil {
			return bin
		}

		return ""
	}

	if srcDir := strings.TrimSpace(os.Getenv("TEST_SRCDIR")); srcDir != "" {
		for _, workspace := range []string{strings.TrimSpace(os.Getenv("TEST_WORKSPACE")), "_main"} {
			if workspace == "" {
				continue
			}

			if candidate := filepath.Join(srcDir, workspace, bin); fileExists(candidate) {
				return candidate
			}
		}
	}

	if abs, err := filepath.Abs(bin); err == nil && fileExists(abs) {
		return abs
	}

	return ""
}

func fileExists(path string) bool {
	info, err := os.Stat(path)

	return err == nil && !info.IsDir()
}

// resolveSampleAddonBin prefers a prebuilt binary supplied via
// SERVICERADAR_SAMPLE_ADDON_BIN (e.g. a Bazel data dependency) and otherwise
// compiles the reference add-on with the Go toolchain.
func resolveSampleAddonBin() string {
	if bin := sampleAddonBin(); bin != "" {
		return bin
	}
	// Fall through to building when the supplied path cannot be resolved.

	if _, err := exec.LookPath("go"); err != nil {
		return ""
	}

	dir, err := os.MkdirTemp("", "sr-addon-test")
	if err != nil {
		return ""
	}

	bin := filepath.Join(dir, "serviceradar-sample-addon")
	cmd := exec.CommandContext(context.Background(), "go", "build", "-o", bin, "github.com/carverauto/serviceradar/go/cmd/serviceradar-sample-addon")
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		_ = os.RemoveAll(dir)
		return ""
	}
	return bin
}

func requireSampleAddon(t *testing.T) {
	t.Helper()
	if sampleAddonBin() == "" {
		t.Skip("reference add-on binary unavailable (no SERVICERADAR_SAMPLE_ADDON_BIN and no Go toolchain)")
	}
}

func testConfig(t *testing.T) Config {
	t.Helper()
	return Config{
		RuntimeDir:            t.TempDir(),
		HealthInterval:        100 * time.Millisecond,
		HealthTimeout:         2 * time.Second,
		UnhealthyThreshold:    3,
		ConfigureTimeout:      2 * time.Second,
		RestartBackoffInitial: 50 * time.Millisecond,
		RestartBackoffMax:     500 * time.Millisecond,
		RestartLimitPerMinute: 5,
	}
}

func statusByID(m *Manager, id string) (Status, bool) {
	for _, s := range m.Status() {
		if s.ID == id {
			return s, true
		}
	}
	return Status{}, false
}

func statusHasCapability(status Status, capability string) bool {
	for _, candidate := range status.Capabilities {
		if candidate == capability {
			return true
		}
	}
	return false
}

func waitForState(t *testing.T, m *Manager, id string, timeout time.Duration) Status {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if s, ok := statusByID(m, id); ok && s.State == StateRunning {
			return s
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("addon %s did not reach state %s within %s; status=%+v", id, StateRunning, timeout, m.Status())
	return Status{}
}

func waitForLifecycleState(t *testing.T, m *Manager, id string, state State, timeout time.Duration) Status {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if s, ok := statusByID(m, id); ok && s.State == state {
			return s
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("addon %s did not reach state %s within %s; status=%+v", id, state, timeout, m.Status())
	return Status{}
}

func stopManager(t *testing.T, m *Manager) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := m.Stop(ctx); err != nil {
		t.Errorf("stop manager: %v", err)
	}
}

func TestManagerLaunchesConfiguresAndSupervises(t *testing.T) {
	requireSampleAddon(t)

	mgr := NewManager(testConfig(t))
	t.Cleanup(func() { stopManager(t, mgr) })

	err := mgr.Apply(context.Background(), []Spec{{
		ID:           "sample",
		Version:      "0.1.0",
		BinaryPath:   sampleAddonBin(),
		ConfigJSON:   []byte(`{"message":"hi"}`),
		Capabilities: []string{"sample"},
	}})
	if err != nil {
		t.Fatalf("apply: %v", err)
	}

	s := waitForState(t, mgr, "sample", 15*time.Second)
	if s.Version != "0.1.0" {
		t.Fatalf("expected the delivered version 0.1.0, got %q", s.Version)
	}
	if s.ConfigHash == "" {
		t.Fatalf("expected a config hash after Configure, got empty")
	}

	// Confirm the add-on stays running across several health cycles.
	time.Sleep(400 * time.Millisecond)
	s, ok := statusByID(mgr, "sample")
	if !ok {
		t.Fatalf("sample addon missing from status")
	}
	if s.State != StateRunning {
		t.Fatalf("expected running after health cycles, got %s (last_error=%q)", s.State, s.LastError)
	}
	if s.LastHealthAt.IsZero() {
		t.Fatalf("expected a health timestamp to be recorded")
	}
}

func TestRunnerRunOnceUsesSingleSpecSnapshot(t *testing.T) {
	initial := Spec{
		ID:         "sample",
		BinaryPath: filepath.Join(t.TempDir(), "missing-addon"),
		ConfigJSON: []byte("{}"),
	}
	r := newRunner(initial, applyDefaults(Config{RuntimeDir: t.TempDir()}))

	snapshotCaptured := make(chan struct{})
	continueStartup := make(chan struct{})
	r.localOtlpEndpoint = func() string {
		close(snapshotCaptured)
		<-continueStartup
		return ""
	}

	runDone := make(chan error, 1)
	go func() {
		runDone <- r.runOnce(t.Context())
	}()

	<-snapshotCaptured
	updated := initial
	updated.Resources = Resources{MemoryMaxBytes: 64 << 20}
	r.update(updated)
	close(continueStartup)

	if err := <-runDone; err == nil {
		t.Fatal("runOnce() with a missing binary returned nil")
	}
	if got := r.snapshot().ResourceLimitErr; got != "" {
		t.Fatalf("runOnce() mixed updated resources into the captured spec: %q", got)
	}
}

func TestManagerKeepsLegacyAddonNonTelemetry(t *testing.T) {
	requireSampleAddon(t)

	var telemetryBatches atomic.Int64
	cfg := testConfig(t)
	cfg.TelemetryHandler = func(_ string, _ *coreaddon.TelemetryBatch) {
		telemetryBatches.Add(1)
	}

	mgr := NewManager(cfg)
	t.Cleanup(func() { stopManager(t, mgr) })

	err := mgr.Apply(context.Background(), []Spec{{
		ID:         "sample",
		Version:    "0.1.0",
		BinaryPath: sampleAddonBin(),
		ConfigJSON: []byte(`{"message":"legacy"}`),
	}})
	if err != nil {
		t.Fatalf("apply: %v", err)
	}

	s := waitForState(t, mgr, "sample", 15*time.Second)
	if statusHasCapability(s, coreaddon.CapabilityNativeTelemetryV1) {
		t.Fatalf("legacy addon unexpectedly reported telemetry capability: %+v", s.Capabilities)
	}

	time.Sleep(250 * time.Millisecond)
	if got := telemetryBatches.Load(); got != 0 {
		t.Fatalf("legacy addon emitted telemetry batches = %d, want 0", got)
	}
}

func TestManagerStopsRemovedAddon(t *testing.T) {
	requireSampleAddon(t)

	mgr := NewManager(testConfig(t))
	t.Cleanup(func() { stopManager(t, mgr) })

	if err := mgr.Apply(context.Background(), []Spec{{
		ID:         "sample",
		BinaryPath: sampleAddonBin(),
		ConfigJSON: []byte("{}"),
	}}); err != nil {
		t.Fatalf("apply: %v", err)
	}
	waitForState(t, mgr, "sample", 15*time.Second)

	if err := mgr.Apply(context.Background(), nil); err != nil {
		t.Fatalf("apply empty: %v", err)
	}
	if s, ok := statusByID(mgr, "sample"); ok {
		t.Fatalf("expected sample addon to be removed, still present: %+v", s)
	}
}

func TestManagerRunsCommandByAssignmentID(t *testing.T) {
	requireSampleAddon(t)

	mgr := NewManager(testConfig(t))
	t.Cleanup(func() { stopManager(t, mgr) })

	if err := mgr.Apply(context.Background(), []Spec{{
		AssignmentID: "assignment-1",
		ID:           "sample",
		Version:      "0.1.0",
		BinaryPath:   sampleAddonBin(),
		ConfigJSON:   []byte(`{"message":"command"}`),
		Capabilities: []string{coreaddon.CapabilityProducerScheduleV1},
	}}); err != nil {
		t.Fatalf("apply: %v", err)
	}
	waitForState(t, mgr, "sample", 15*time.Second)

	result, err := mgr.RunCommand(context.Background(), CommandInvocation{
		AssignmentID: "assignment-1",
		CommandID:    "command-1",
		CommandType:  coreaddon.CommandTypeAddonRunCommand,
		ActionID:     "advisory.refresh",
		Schema:       coreaddon.ProducerScheduleRunSchemaV1,
		PayloadJSON:  []byte(`{"schema":"serviceradar.producer_schedule_run.v1","action_id":"advisory.refresh"}`),
		Timeout:      5 * time.Second,
	})
	if err != nil {
		t.Fatalf("run command: %v", err)
	}
	if !result.Success {
		t.Fatalf("command success = false, message=%q", result.Message)
	}
	if got := string(result.PayloadJSON); !strings.Contains(got, `"action_id":"advisory.refresh"`) {
		t.Fatalf("unexpected command payload: %s", got)
	}
}

func TestManagerApplyAfterStopFails(t *testing.T) {
	mgr := NewManager(testConfig(t))
	stopManager(t, mgr)
	if err := mgr.Apply(context.Background(), nil); err == nil {
		t.Fatalf("expected ErrManagerClosed after Stop")
	}
}

func TestManagerCircuitBreakerCooldownPreventsImmediateRelaunch(t *testing.T) {
	cfg := testConfig(t)
	cfg.RestartBackoffInitial = 5 * time.Millisecond
	cfg.RestartBackoffMax = 10 * time.Millisecond
	cfg.RestartLimitPerMinute = 1
	cfg.CircuitBreakerCooldown = 150 * time.Millisecond

	mgr := NewManager(cfg)
	t.Cleanup(func() { stopManager(t, mgr) })

	spec := Spec{
		ID:         "broken",
		BinaryPath: filepath.Join(t.TempDir(), "missing-addon"),
		ConfigJSON: []byte(`{"generation":1}`),
	}
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply broken addon: %v", err)
	}

	circuitOpen := waitForLifecycleState(t, mgr, "broken", StateCircuitOpen, 2*time.Second)
	if circuitOpen.LastError == "" {
		t.Fatalf("expected circuit-open status to include last error: %+v", circuitOpen)
	}
	if circuitOpen.LastExitedAt.IsZero() {
		t.Fatalf("expected circuit-open status to record LastExitedAt: %+v", circuitOpen)
	}

	protoStatuses := ToProtoStatuses([]Status{circuitOpen})
	if len(protoStatuses) != 1 {
		t.Fatalf("expected one proto status, got %d", len(protoStatuses))
	}
	if got := protoStatuses[0].GetState(); got != string(StateCircuitOpen) {
		t.Fatalf("proto state = %q, want %q", got, StateCircuitOpen)
	}
	if protoStatuses[0].GetLastError() == "" {
		t.Fatal("expected circuit-open proto status to surface last_error")
	}

	mgr.mu.Lock()
	firstRunner := mgr.runners["broken"]
	mgr.mu.Unlock()
	if firstRunner == nil {
		t.Fatal("expected circuit-open runner to remain tracked")
	}

	spec.ConfigJSON = []byte(`{"generation":2}`)
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply during cooldown: %v", err)
	}

	mgr.mu.Lock()
	duringCooldown := mgr.runners["broken"]
	updatedConfig := append([]byte(nil), duringCooldown.spec.ConfigJSON...)
	mgr.mu.Unlock()
	if duringCooldown != firstRunner {
		t.Fatal("runner relaunched before circuit-breaker cooldown elapsed")
	}
	if string(updatedConfig) != string(spec.ConfigJSON) {
		t.Fatalf("config during cooldown = %s, want %s", updatedConfig, spec.ConfigJSON)
	}
	stillOpen := waitForLifecycleState(t, mgr, "broken", StateCircuitOpen, 200*time.Millisecond)
	if stillOpen.RestartCount != circuitOpen.RestartCount {
		t.Fatalf("restart count changed during cooldown: got %d, want %d", stillOpen.RestartCount, circuitOpen.RestartCount)
	}

	time.Sleep(cfg.CircuitBreakerCooldown + 50*time.Millisecond)
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply after cooldown: %v", err)
	}

	mgr.mu.Lock()
	afterCooldown := mgr.runners["broken"]
	mgr.mu.Unlock()
	if afterCooldown == nil {
		t.Fatal("expected runner after cooldown")
	}
	if afterCooldown == firstRunner {
		t.Fatal("runner was not relaunched after circuit-breaker cooldown elapsed")
	}
}

func TestManagerKeepsCircuitOpenRunnerUntilCooldownExpires(t *testing.T) {
	cfg := testConfig(t)
	cfg.RestartLimitPerMinute = 1
	mgr := NewManager(cfg)
	t.Cleanup(func() { stopManager(t, mgr) })

	spec := Spec{ID: "sample", BinaryPath: "/bin/false", ConfigJSON: []byte("{}")}
	circuit := newRunner(spec, mgr.cfg)
	circuit.status.State = StateCircuitOpen
	circuit.status.LastError = "addon exited"
	circuit.status.DegradationReason = "addon exited"
	circuit.circuitUntil = time.Now().UTC().Add(time.Minute)
	close(circuit.done)
	mgr.runners[spec.ID] = circuit

	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply during cooldown: %v", err)
	}
	if got := mgr.runners[spec.ID]; got != circuit {
		t.Fatalf("expected circuit-open runner to remain during cooldown")
	}
	if s, ok := statusByID(mgr, spec.ID); !ok || s.State != StateCircuitOpen || s.LastError == "" {
		t.Fatalf("expected circuit_open status with last_error, got status=%+v ok=%v", s, ok)
	}

	circuit.circuitUntil = time.Now().UTC().Add(-time.Millisecond)
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply after cooldown: %v", err)
	}
	if got := mgr.runners[spec.ID]; got == circuit {
		t.Fatalf("expected manager to re-arm by replacing runner after cooldown")
	}
}

func TestRestartBackoffResetRequiresHealthyRuntime(t *testing.T) {
	cfg := testConfig(t)
	cfg.RestartBackoffMax = 100 * time.Millisecond
	r := newRunner(Spec{ID: "sample"}, cfg)

	now := time.Now().UTC()
	runStart := now.Add(-time.Second)
	if r.runWasStable(runStart, now) {
		t.Fatal("run with no healthy probe must not reset restart backoff")
	}

	r.healthySince = now.Add(-50 * time.Millisecond)
	if r.runWasStable(runStart, now) {
		t.Fatal("recent healthy probe below stability window must not reset restart backoff")
	}

	r.healthySince = now.Add(-150 * time.Millisecond)
	if !r.runWasStable(runStart, now) {
		t.Fatal("healthy runtime beyond stability window should reset restart backoff")
	}

	r.healthySince = runStart.Add(-time.Millisecond)
	if r.runWasStable(runStart, now) {
		t.Fatal("healthy probe from a previous run must not reset current restart backoff")
	}
}

func TestHealthySinceResetsWhenAddonDegrades(t *testing.T) {
	r := newRunner(Spec{ID: "sample"}, testConfig(t))

	r.setHealthy(123, coreaddon.Health{Status: coreaddon.HealthHealthy})
	if r.healthySince.IsZero() {
		t.Fatal("healthy probe should start the stability window")
	}

	firstHealthy := r.healthySince
	r.setHealthy(123, coreaddon.Health{Status: coreaddon.HealthHealthy})
	if !r.healthySince.Equal(firstHealthy) {
		t.Fatal("subsequent healthy probes must not restart the stability window")
	}

	r.setHealthy(123, coreaddon.Health{
		Status:            coreaddon.HealthDegraded,
		DegradationReason: "waiting for feed",
	})
	if !r.healthySince.IsZero() {
		t.Fatal("degraded health should clear the stability window")
	}
}

// The add-on protocol has three health levels and the control plane gates
// rollouts on the reported state, so Degraded must not arrive as "unhealthy".
// Collapsing them wedged powerdns and anomaly rollouts indefinitely while both
// add-ons were running correctly.
func TestSetHealthyReportsDegradedDistinctlyFromUnhealthy(t *testing.T) {
	cfg := testConfig(t)
	r := newRunner(Spec{ID: "sample"}, cfg)

	r.setHealthy(1, coreaddon.Health{
		Status:            coreaddon.HealthDegraded,
		DegradationReason: "no PowerDNS Recursor protobuf producer connected",
	})

	if got := r.status.State; got != StateDegraded {
		t.Fatalf("degraded health must report StateDegraded, got %q", got)
	}
	if r.status.DegradationReason == "" {
		t.Fatal("the reason must still be reported; suppressing the gate must not suppress the signal")
	}

	r.setHealthy(1, coreaddon.Health{
		Status:            coreaddon.HealthUnhealthy,
		DegradationReason: "systemd unit failed",
	})

	if got := r.status.State; got != StateUnhealthy {
		t.Fatalf("unhealthy health must still report StateUnhealthy, got %q", got)
	}

	r.setHealthy(1, coreaddon.Health{Status: coreaddon.HealthHealthy})
	if got := r.status.State; got != StateRunning {
		t.Fatalf("healthy must report StateRunning, got %q", got)
	}
	if r.status.DegradationReason != "" {
		t.Fatal("recovering must clear the degradation reason")
	}
}

func TestSetHealthyCapturesAndClearsDetailsDefensively(t *testing.T) {
	r := newRunner(Spec{ID: "nats-leaf"}, testConfig(t))
	src := map[string]string{
		"jetstream_ready":    testDetailTrue,
		"upstream_connected": testDetailFalse,
	}
	r.setHealthy(42, coreaddon.Health{
		Status:  coreaddon.HealthHealthy,
		Details: src,
	})
	src["jetstream_ready"] = "mutated"

	snap := r.snapshot()
	if snap.Details["jetstream_ready"] != testDetailTrue || snap.Details["upstream_connected"] != testDetailFalse {
		t.Fatalf("unexpected snapshot details: %v", snap.Details)
	}
	snap.Details["upstream_connected"] = "mutated"
	if r.snapshot().Details["upstream_connected"] != testDetailFalse {
		t.Fatal("mutating snapshot details affected runner state")
	}

	r.setUnhealthy(42, "probe timed out")
	if r.snapshot().Details != nil {
		t.Fatalf("expected details cleared on setUnhealthy, got %v", r.snapshot().Details)
	}

	r.setHealthy(42, coreaddon.Health{
		Status:  coreaddon.HealthDegraded,
		Details: map[string]string{"state": "degraded", "jetstream_ready": testDetailFalse},
	})
	if r.snapshot().Details["jetstream_ready"] != testDetailFalse {
		t.Fatalf("expected degraded details captured, got %v", r.snapshot().Details)
	}
	r.setExited("exited")
	if r.snapshot().Details != nil {
		t.Fatalf("expected details cleared on setExited, got %v", r.snapshot().Details)
	}
}

func TestRecordRestartOpensCircuitUntilRestartWindowExpires(t *testing.T) {
	cfg := testConfig(t)
	cfg.RestartLimitPerMinute = 1
	r := newRunner(Spec{ID: "sample"}, cfg)

	if !r.recordRestart(errFirstExit) {
		t.Fatal("first restart should be allowed")
	}
	if r.recordRestart(errSecondExit) {
		t.Fatal("second restart inside limit window should open circuit")
	}
	r.setCircuitOpen("second exit")

	if !r.circuitOpenCoolingDown(time.Now().UTC()) {
		t.Fatal("expected circuit cooldown after restart limit is exceeded")
	}
}

func TestManagerRestartsOnBinaryChange(t *testing.T) {
	requireSampleAddon(t)

	// A second copy of the reference binary at a different path.
	dir := t.TempDir()
	bin2 := filepath.Join(dir, "serviceradar-sample-addon-v2")
	data, err := os.ReadFile(sampleAddonBin())
	if err != nil {
		t.Fatalf("read sample addon: %v", err)
	}
	if err := os.WriteFile(bin2, data, 0o755); err != nil {
		t.Fatalf("write sample addon copy: %v", err)
	}

	mgr := NewManager(testConfig(t))
	t.Cleanup(func() { stopManager(t, mgr) })

	if err := mgr.Apply(context.Background(), []Spec{{
		ID:         "sample",
		BinaryPath: sampleAddonBin(),
		ConfigJSON: []byte("{}"),
	}}); err != nil {
		t.Fatalf("apply: %v", err)
	}
	s1 := waitForState(t, mgr, "sample", 15*time.Second)
	if s1.PID == 0 {
		t.Skip("go-plugin did not report a PID; cannot assert relaunch")
	}

	// Changing the binary path must relaunch the subprocess, not reconfigure the
	// old one (the regression: a binary upgrade silently kept the old process).
	if err := mgr.Apply(context.Background(), []Spec{{
		ID:         "sample",
		BinaryPath: bin2,
		ConfigJSON: []byte("{}"),
	}}); err != nil {
		t.Fatalf("apply v2: %v", err)
	}

	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		if s, ok := statusByID(mgr, "sample"); ok && s.State == StateRunning && s.PID != 0 && s.PID != s1.PID {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("expected relaunch with a new PID after binary change; old pid=%d, status=%+v", s1.PID, mgr.Status())
}

func TestManagerRestartsOnVersionChangeWithStableBinaryPath(t *testing.T) {
	requireSampleAddon(t)

	mgr := NewManager(testConfig(t))
	t.Cleanup(func() { stopManager(t, mgr) })

	spec := Spec{
		ID:         "sample",
		Version:    "0.1.0",
		BinaryPath: sampleAddonBin(),
		ConfigJSON: []byte("{}"),
	}
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply v1: %v", err)
	}
	s1 := waitForState(t, mgr, "sample", 15*time.Second)
	if s1.PID == 0 {
		t.Skip("go-plugin did not report a PID; cannot assert relaunch")
	}

	// Add-ons are launched through stable paths such as
	// /var/lib/serviceradar/agent/addons/netprobe/current/serviceradar-netprobe.
	// When current is retargeted to a new version directory, the path string stays
	// the same, so the assigned version must also be a restart boundary.
	spec.Version = "0.2.0"
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply v2: %v", err)
	}

	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		if s, ok := statusByID(mgr, "sample"); ok && s.State == StateRunning && s.PID != 0 && s.PID != s1.PID {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("expected relaunch with a new PID after version change; old pid=%d, status=%+v", s1.PID, mgr.Status())
}

// The version an add-on reports must be the one the control plane DELIVERED, not the
// string the add-on author compiled in.
//
// The rollout health gate asks version_at_least?(observed, candidate). An add-on whose
// self-reported version has gone stale can therefore never satisfy a rollout to a newer
// one: it ages out at candidate_health_timeout, fails the rollout for the whole fleet,
// and the source's package is never advanced -- track_latest_approved looks dead while
// the add-on is running perfectly well. The anomaly add-on shipped 0.3.4 while reporting
// 0.3.0 and blocked every one of its own upgrades this way.
func TestManagerReportsDeliveredVersionNotSelfReported(t *testing.T) {
	requireSampleAddon(t)

	mgr := NewManager(testConfig(t))
	t.Cleanup(func() { stopManager(t, mgr) })

	// The reference add-on compiles in "0.1.0"; deliver a different version.
	const delivered = "0.9.9"

	err := mgr.Apply(context.Background(), []Spec{{
		ID:           "sample",
		Version:      delivered,
		BinaryPath:   sampleAddonBin(),
		ConfigJSON:   []byte(`{"message":"hi"}`),
		Capabilities: []string{"sample"},
	}})
	if err != nil {
		t.Fatalf("apply: %v", err)
	}

	s := waitForState(t, mgr, "sample", 15*time.Second)
	if s.Version != delivered {
		t.Fatalf("status version = %q, want the delivered %q; the add-on's own %q must not win",
			s.Version, delivered, "0.1.0")
	}

	// Health reports must not walk it back either.
	time.Sleep(600 * time.Millisecond)

	after, ok := statusByID(mgr, "sample")
	if !ok {
		t.Fatal("sample add-on status disappeared")
	}
	if after.Version != delivered {
		t.Fatalf("status version after health cycles = %q, want %q", after.Version, delivered)
	}
}

// The record instance is a restart boundary only for an add-on that serves
// record-relay:v1, whose relay stamps it on every record. A running add-on
// that does not (here the reference add-on, which advertises only "sample")
// keeps running when core first supplies or changes its assignment ID.
func TestManagerKeepsAnAddonWithoutRecordRelayRunningOnAssignmentChange(t *testing.T) {
	requireSampleAddon(t)

	mgr := NewManager(testConfig(t))
	t.Cleanup(func() { stopManager(t, mgr) })

	spec := Spec{
		ID:         "sample",
		Version:    "0.1.0",
		BinaryPath: sampleAddonBin(),
		ConfigJSON: []byte("{}"),
	}
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply without assignment: %v", err)
	}
	s1 := waitForState(t, mgr, "sample", 15*time.Second)
	if s1.PID == 0 {
		t.Skip("go-plugin did not report a PID; cannot assert relaunch")
	}

	spec.RecordInstance = testReplacementRecordInstance
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply with assignment: %v", err)
	}
	if s, ok := statusByID(mgr, "sample"); !ok || s.State != StateRunning || s.PID != s1.PID {
		t.Fatalf("add-on without record relay was relaunched: old pid=%d, status=%+v", s1.PID, mgr.Status())
	}
}

// A running add-on that serves record-relay:v1 is relaunched when its record
// instance changes, so its relay never keeps stamping the old one; the same
// change leaves an add-on that serves only otlp-relay:v1, or whose assignment
// does not approve record-relay:v1, running.
func TestRecordInstanceIsARestartBoundaryOnlyForRecordRelays(t *testing.T) {
	cases := map[string]struct {
		approved     []string
		capabilities []string
		restart      bool
	}{
		"record relay": {approved: recordRelayApproval(), capabilities: []string{coreaddon.CapabilityRecordRelayV1}, restart: true},
		"otlp relay":   {approved: recordRelayApproval(), capabilities: []string{coreaddon.CapabilityOtlpRelayV1}, restart: false},
		"not approved": {capabilities: []string{coreaddon.CapabilityRecordRelayV1}, restart: false},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			spec := Spec{ID: "ref-addon", Version: "1.4.0", BinaryPath: "/opt/ref-addon/bin/ref-addon",
				RecordInstance: "0190f3b2-7c1e-7a5d-9b3e-000000000001", Capabilities: tc.approved}
			r := newRunner(spec, testConfig(t))
			r.setRunning(4242, spec.Version, tc.capabilities, tc.capabilities)

			spec.RecordInstance = testReplacementRecordInstance
			if got := r.update(spec); got != tc.restart {
				t.Fatalf("update restart = %v, want %v", got, tc.restart)
			}
		})
	}
}

// An add-on that serves record-relay:v1 is relaunched when its assignment
// gains or loses approval for it, so a withdrawn approval stops its relay and
// a new one starts it; approving or withdrawing a capability it does not
// serve leaves it running.
func TestRecordRelayApprovalIsARestartBoundary(t *testing.T) {
	cases := map[string]struct {
		before, after []string
		capabilities  []string
		restart       bool
	}{
		"approval withdrawn":        {before: recordRelayApproval(), capabilities: recordRelayApproval(), restart: true},
		"approval added":            {after: recordRelayApproval(), capabilities: recordRelayApproval(), restart: true},
		"approval kept":             {before: recordRelayApproval(), after: recordRelayApproval(), capabilities: recordRelayApproval()},
		"withdrawn, not advertised": {before: recordRelayApproval(), capabilities: []string{coreaddon.CapabilityOtlpRelayV1}},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			spec := Spec{ID: "ref-addon", Version: "1.4.0", BinaryPath: "/opt/ref-addon/bin/ref-addon", Capabilities: tc.before}
			r := newRunner(spec, testConfig(t))
			r.setRunning(4242, spec.Version, tc.capabilities, tc.capabilities)

			spec.Capabilities = tc.after
			if got := r.update(spec); got != tc.restart {
				t.Fatalf("update restart = %v, want %v", got, tc.restart)
			}
		})
	}
}

// A disconnected upstream must not require restarting the receiver to drain
// an accepted push, even when health probes observe the pending delivery.
type flakyResolver struct {
	mu    sync.Mutex
	calls int
}

func (f *flakyResolver) ResolveCredentialGrant(context.Context, coreaddon.CredentialBrokerGrant) (coreaddon.CredentialBrokerMaterial, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	if f.calls == 1 {
		return coreaddon.CredentialBrokerMaterial{}, errBrokerDown
	}
	return coreaddon.CredentialBrokerMaterial{Value: "synthetic-key", LeaseExpiresAt: time.Now().Add(time.Hour)}, nil
}

// A renewed grant that fails to resolve once must still be applied: the
// supervisor retries the pending configuration instead of waiting for a
// different spec that may never come.
func TestSupervisorRetriesReconfigureAfterResolverFailure(t *testing.T) {
	requireSampleAddon(t)

	resolver := &flakyResolver{}
	cfg := testConfig(t)
	cfg.CredentialResolver = resolver
	mgr := NewManager(cfg)
	t.Cleanup(func() { stopManager(t, mgr) })

	spec := Spec{ID: "sample", Version: "0.1.0", BinaryPath: sampleAddonBin(), ConfigJSON: []byte(`{"message":"hi"}`), Capabilities: []string{"sample"}}
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply: %v", err)
	}
	initial := waitForState(t, mgr, "sample", 15*time.Second)

	spec.ConfigJSON = []byte(`{"message":"renewed","credential_brokers":[{"grant_id":"grant-2"}]}`)
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply renewal: %v", err)
	}

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if s, ok := statusByID(mgr, "sample"); ok && s.ConfigHash != initial.ConfigHash && s.PID == initial.PID {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("renewed configuration never applied after a transient resolver failure: %+v", mgr.Status())
}

func TestWebhookSupervisorProbe(t *testing.T) {
	bin := resolveBinPath(os.Getenv("SERVICERADAR_WEBHOOK_ADDON_BIN"))
	if bin == "" {
		if os.Getenv("TEST_SRCDIR") != "" {
			t.Fatal("missing webhook add-on runfile")
		}
		t.Skip("set SERVICERADAR_WEBHOOK_ADDON_BIN to the compiled receiver")
	}
	listener, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	if err := listener.Close(); err != nil {
		t.Fatal(err)
	}

	const assignment = "00000000-0000-4000-8000-000000000001"
	const endpoint = "00000000-0000-4000-8000-000000000002"
	const delivery = "00000000-0000-4000-8000-000000000003"
	config := fmt.Sprintf(`{"port":%d,"assignment":%q,"revision":%q,
		"endpoints":[{"id":%q,"assignment":%q,"subscriptions":["push"],"limit":10,"maxbytes":2048,"grant":"sample"}],
		"_serviceradar":{"credentials":[{"grant_id":"sample","value":"synthetic-key","lease_expires_at_unix":%d}]}}`,
		port, assignment, strings.Repeat("a", 64), endpoint, assignment, time.Now().Add(time.Hour).Unix())

	restore := make(chan struct{})
	acknowledged := make(chan string, 2)
	cfg := testConfig(t)
	cfg.RecordRelayRunner = func(ctx context.Context, _ RecordRelayOrigin, client coreaddon.RecordRelayClient) {
		frames, acks, err := client.RelayRecords(ctx)
		if err != nil {
			t.Error(err)
			return
		}
		for frame := range frames {
			var record struct{ Schema, Delivery string }
			if err := json.Unmarshal(frame.Payload, &record); err != nil {
				t.Error(err)
				return
			}
			if record.Schema == "github.v1" {
				select {
				case <-ctx.Done():
					return
				case <-restore:
				}
			}
			select {
			case <-ctx.Done():
				return
			case acks <- frame.Seq:
				acknowledged <- record.Schema + record.Delivery
			}
		}
	}
	mgr := NewManager(cfg)
	t.Cleanup(func() { stopManager(t, mgr) })
	spec := Spec{ID: "webhook", Version: "0.1.0", BinaryPath: bin, StateDir: t.TempDir(), ConfigJSON: []byte(config),
		RecordInstance: assignment, Capabilities: recordRelayApproval()}
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatal(err)
	}
	expectAck := func(want string) {
		t.Helper()
		select {
		case got := <-acknowledged:
			if got != want {
				t.Fatalf("acknowledged %q, want %q", got, want)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("no acknowledgement for %s: %+v", want, mgr.Status())
		}
	}
	expectAck("applied.v1")
	initial := waitForState(t, mgr, spec.ID, 5*time.Second)

	const body = `{"repository":{"id":7,"full_name":"example/widget"},"ref":"refs/heads/main","after":"abcd"}`
	url := fmt.Sprintf("http://127.0.0.1:%d/api/webhooks/v1/%s", port, endpoint)
	req, err := http.NewRequestWithContext(t.Context(), http.MethodPost, url, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	mac := hmac.New(sha256.New, []byte("synthetic-key"))
	mac.Write([]byte(body))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Forwarded-Proto", "https")
	req.Header.Set("X-GitHub-Delivery", delivery)
	req.Header.Set("X-GitHub-Event", "push")
	req.Header.Set("X-Hub-Signature-256", fmt.Sprintf("sha256=%x", mac.Sum(nil)))
	resp, err := (&http.Client{Timeout: 3 * time.Second}).Do(req)
	if err != nil {
		t.Fatal(err)
	}
	if err := resp.Body.Close(); err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusAccepted {
		t.Fatal(resp.Status)
	}

	waitForReport := func(reason string) {
		t.Helper()
		after := time.Now()
		for time.Since(after) < 5*time.Second {
			s, ok := statusByID(mgr, spec.ID)
			if ok && s.LastHealthAt.After(after) && s.DegradationReason == reason && s.PID == initial.PID {
				return
			}
			time.Sleep(20 * time.Millisecond)
		}
		t.Fatalf("expected report %q from original receiver, got %+v", reason, mgr.Status())
	}
	waitForReport("queued records: 1")
	waitForReport("queued records: 1")
	close(restore)
	expectAck("github.v1" + delivery)
	waitForReport("")
}
