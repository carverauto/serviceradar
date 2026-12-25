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
	"errors"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"syscall"
	"testing"
	"time"

	goplugin "github.com/hashicorp/go-plugin"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
)

// stopAddonDirEnv turns the test binary into an add-on that notes in this
// directory how it was started and stopped.
const stopAddonDirEnv = "SERVICERADAR_TEST_STOP_ADDON_DIR"

// stopAddonStuckEnv makes that add-on ignore every request to stop.
const stopAddonStuckEnv = "SERVICERADAR_TEST_STOP_ADDON_STUCK"

type stopAddon struct{}

func (stopAddon) Info(context.Context) (coreaddon.Info, error) {
	return coreaddon.Info{ID: "stop-addon", Version: "1.0.0"}, nil
}

func (stopAddon) Configure(context.Context, []byte) (coreaddon.ConfigureResult, error) {
	return coreaddon.ConfigureResult{Accepted: true}, nil
}

func (stopAddon) Health(context.Context) (coreaddon.Health, error) {
	return coreaddon.Health{Status: coreaddon.HealthHealthy}, nil
}

func serveStopAddon(dir string) {
	stuck := os.Getenv(stopAddonStuckEnv) != ""
	if stuck {
		signal.Ignore(syscall.SIGTERM)
	}
	pidFile := filepath.Join(dir, "pid")
	if previous, err := os.ReadFile(pidFile); err == nil && processAlive(string(previous)) {
		_ = os.WriteFile(filepath.Join(dir, "overlap"), nil, 0o600)
	}
	_ = os.WriteFile(pidFile, []byte(strconv.Itoa(os.Getpid())), 0o600)

	goplugin.Serve(&goplugin.ServeConfig{
		HandshakeConfig: coreaddon.Handshake,
		Plugins:         coreaddon.ServerPluginSet(stopAddon{}),
		GRPCServer:      goplugin.DefaultGRPCServer,
	})
	if stuck {
		select {}
	}
	_ = os.WriteFile(filepath.Join(dir, "stopped"), nil, 0o600)
}

func processAlive(pid string) bool {
	id, err := strconv.Atoi(pid)
	if err != nil {
		return false
	}
	process, err := os.FindProcess(id)
	if err != nil {
		return false
	}
	return process.Signal(syscall.Signal(0)) == nil
}

func startStopAddon(t *testing.T, cfg Config, dir string) (*Manager, Spec) {
	t.Helper()
	bin, err := os.Executable()
	if err != nil {
		t.Fatalf("test binary: %v", err)
	}
	t.Setenv(stopAddonDirEnv, dir)

	mgr := NewManager(cfg)
	t.Cleanup(func() { stopManager(t, mgr) })
	spec := Spec{ID: "stop-addon", Version: "1.0.0", BinaryPath: bin}
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply: %v", err)
	}
	waitForState(t, mgr, spec.ID, 15*time.Second)
	return mgr, spec
}

func requireStoppedByItself(t *testing.T, dir string) {
	t.Helper()
	if _, err := os.Stat(filepath.Join(dir, "stopped")); err != nil {
		t.Fatalf("the add-on was killed before it could finish its work: %v", err)
	}
}

// An add-on may hold data that it only saves when it stops.
func TestStopLetsAGoAddonFinishItsWork(t *testing.T) {
	dir := t.TempDir()
	mgr, _ := startStopAddon(t, testConfig(t), dir)

	stopManager(t, mgr)

	requireStoppedByItself(t, dir)
}

// Rust add-ons do not serve go-plugin's Shutdown call and stop on a signal.
func TestStopLetsARustAddonFinishItsWork(t *testing.T) {
	bin := requireRustAddon(t)
	dir := t.TempDir()
	mgr := NewManager(testConfig(t))
	t.Cleanup(func() { stopManager(t, mgr) })
	spec := Spec{ID: "rust-sample", Version: "0.1.0", BinaryPath: bin, StateDir: dir}
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply: %v", err)
	}
	waitForState(t, mgr, spec.ID, 20*time.Second)

	stopManager(t, mgr)

	requireStoppedByItself(t, dir)
}

func TestRemovingAnAddonLetsItFinishItsWork(t *testing.T) {
	dir := t.TempDir()
	mgr, _ := startStopAddon(t, testConfig(t), dir)

	if err := mgr.Apply(context.Background(), nil); err != nil {
		t.Fatalf("apply: %v", err)
	}

	requireStoppedByItself(t, dir)
}

// Two processes of one add-on would share its state directory. The old one here
// never stops by itself, so this also covers the kill after StopTimeout.
func TestAReplacementStartsOnlyAfterTheOldProcessEnded(t *testing.T) {
	t.Setenv(stopAddonStuckEnv, "1")
	dir := t.TempDir()
	cfg := testConfig(t)
	cfg.StopTimeout = time.Second
	mgr, spec := startStopAddon(t, cfg, dir)
	old, err := os.ReadFile(filepath.Join(dir, "pid"))
	if err != nil {
		t.Fatalf("pid of the add-on: %v", err)
	}

	spec.Version = "1.1.0"
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply the new version: %v", err)
	}
	if processAlive(string(old)) {
		t.Fatal("the old process outlived its replacement's rollout")
	}
	waitForState(t, mgr, spec.ID, 15*time.Second)

	if _, err := os.Stat(filepath.Join(dir, "overlap")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the new process started while the old one was running: %v", err)
	}
}

// startRemoval removes every add-on on its own goroutine and returns once the
// manager no longer lists the add-on, while the removal still waits for the
// process of an add-on that ignores requests to stop.
func startRemoval(t *testing.T, mgr *Manager, id string) <-chan error {
	t.Helper()
	removed := make(chan error, 1)
	go func() { removed <- mgr.Apply(context.Background(), nil) }()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, listed := statusByID(mgr, id); !listed {
			return removed
		}
		if time.Now().After(deadline) {
			t.Fatalf("the manager still lists %s after its removal", id)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestStopWaitsForAnAddonThatIsBeingRemoved(t *testing.T) {
	t.Setenv(stopAddonStuckEnv, "1")
	dir := t.TempDir()
	cfg := testConfig(t)
	cfg.StopTimeout = 2 * time.Second
	mgr, spec := startStopAddon(t, cfg, dir)
	pid, err := os.ReadFile(filepath.Join(dir, "pid"))
	if err != nil {
		t.Fatalf("pid of the add-on: %v", err)
	}

	removed := startRemoval(t, mgr, spec.ID)
	stopManager(t, mgr)

	if processAlive(string(pid)) {
		t.Fatal("Stop returned while the removed add-on was still running")
	}
	if err := <-removed; err != nil {
		t.Fatalf("remove: %v", err)
	}
}

func TestAnAddonAddedAgainStartsOnlyAfterItsRemovalEnded(t *testing.T) {
	t.Setenv(stopAddonStuckEnv, "1")
	dir := t.TempDir()
	cfg := testConfig(t)
	cfg.StopTimeout = 2 * time.Second
	mgr, spec := startStopAddon(t, cfg, dir)

	removed := startRemoval(t, mgr, spec.ID)
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("add again: %v", err)
	}
	if err := <-removed; err != nil {
		t.Fatalf("remove: %v", err)
	}
	waitForState(t, mgr, spec.ID, 15*time.Second)

	if _, err := os.Stat(filepath.Join(dir, "overlap")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the add-on started again while its removed process was running: %v", err)
	}
}
