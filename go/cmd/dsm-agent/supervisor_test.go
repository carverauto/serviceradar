// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//go:build !windows

package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent"
)

const (
	candidate           = "2.0.1"
	commandID           = "c7e88c1c-6874-4d97-93c2-2b1912eed6f4"
	healthyCase         = "enroll"
	crashCase           = "crash"
	stuckCase           = "stuck"
	pendingUptimeCase   = "pending-uptime"
	confirmedUptimeCase = "confirmed-uptime"
	confirmedCrashCase  = "confirmed-crash"
)

func activationArgs(deadline string) []string {
	return []string{
		"--runtime-root", "/var/lib/serviceradar/agent",
		"--command-id", commandID, "--command-type", "agent.update_release",
		"--version", candidate, "--rollback-deadline", deadline,
	}
}

// Re-exec this binary as each independently launched synthetic agent. Exercise
// the real updater and enrollment acknowledger against the same private tree.
func TestMain(m *testing.M) {
	if len(os.Args) == 3 && os.Args[1] == "--config" {
		if err := runFixture(os.Args[2]); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func runFixture(config string) error {
	dir := filepath.Dir(config)
	mode, err := os.ReadFile(config)
	if err != nil {
		return err
	}
	version := filepath.Base(filepath.Dir(os.Args[0]))
	f, err := os.OpenFile(filepath.Join(dir, "starts"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintln(f, version)
	if err := errors.Join(err, f.Close()); err != nil {
		return err
	}

	root := filepath.Join(dir, "agent")
	report, err := agent.LoadReleaseActivationReport(root)
	if err != nil {
		return err
	}
	if version == seedVersion && report == nil && string(mode) != confirmedCrashCase {
		deadline := "3m"
		if string(mode) == stuckCase {
			deadline = "3s"
		}
		return activate(dir, activationArgs(deadline))
	}

	if string(mode) == confirmedCrashCase {
		os.Exit(2)
	}

	if version == candidate {
		launches, err := os.ReadFile(filepath.Join(dir, "starts"))
		if err != nil {
			return err
		}
		attempt := 0
		for _, field := range strings.Fields(string(launches)) {
			if field == candidate {
				attempt++
			}
		}
		switch string(mode) {
		case crashCase:
			os.Exit(2)
		case pendingUptimeCase:
			if attempt == 2 {
				if err := os.WriteFile(filepath.Join(dir, "clock-advance"), []byte("61s"), 0o600); err != nil {
					return err
				}
			}
			os.Exit(2)
		case confirmedUptimeCase:
			if attempt <= 2 {
				os.Exit(2)
			}
			if attempt == 3 {
				if _, err := agent.CompleteReleaseActivation(root, version); err != nil {
					return err
				}
				if err := os.WriteFile(filepath.Join(dir, "clock-advance"), []byte("61s"), 0o600); err != nil {
					return err
				}
				os.Exit(2)
			}
		case stuckCase:
			time.Sleep(time.Minute)
			return nil
		case healthyCase:
			if _, err := agent.CompleteReleaseActivation(root, version); err != nil {
				return err
			}
		}
	}
	stop, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM)
	defer cancel()
	if err := os.WriteFile(filepath.Join(dir, "ready"), []byte(version), 0o600); err != nil {
		return err
	}
	<-stop.Done()
	return os.WriteFile(filepath.Join(dir, "stopped"), []byte(version), 0o600)
}

func setupFixture(t *testing.T, mode string) (string, string, string) {
	t.Helper()
	dir := t.TempDir()
	config := filepath.Join(dir, "agent.json")
	mustSucceed(t, os.WriteFile(config, []byte(mode), 0o600))
	root := filepath.Join(dir, "agent")
	exe, err := os.Executable()
	mustSucceed(t, err)
	mustSucceed(t, initialize(root, exe))
	staged := filepath.Join(root, versions, candidate)
	mustSucceed(t, os.Mkdir(staged, 0o700))
	mustSucceed(t, os.Link(filepath.Join(root, versions, seedVersion, agentBinary), filepath.Join(staged, agentBinary)))
	return dir, root, config
}

func deterministicSupervisor(dir string) supervisor {
	base := time.Now()
	marker := filepath.Join(dir, "clock-advance")
	now := func() time.Time {
		if _, err := os.Stat(marker); err == nil {
			return base.Add(61 * time.Second)
		}
		return base
	}
	return supervisor{restartDelay: 5 * time.Millisecond, now: now}
}

func TestPendingUptimeDoesNotResetFailedStartBudget(t *testing.T) {
	dir, root, config := setupFixture(t, pendingUptimeCase)
	superviseUntilReady(t, deterministicSupervisor(dir), root, config)
	launches, err := os.ReadFile(filepath.Join(dir, "starts"))
	mustSucceed(t, err)
	want := "seed-installed 2.0.1 2.0.1 2.0.1 seed-installed"
	if got := strings.Join(strings.Fields(string(launches)), " "); got != want {
		t.Fatalf("launch sequence = %q, want %q", got, want)
	}
	report, err := agent.LoadReleaseActivationReport(root)
	mustSucceed(t, err)
	if report == nil || report.Payload["status"] != "rolled_back" || report.Success {
		t.Fatalf("unexpected rollback report: %+v", report)
	}
}

func TestRollbackDeadlineDuringRetryDelay(t *testing.T) {
	dir, root, config := setupFixture(t, confirmedCrashCase)
	synctest.Test(t, func(t *testing.T) {
		// Both executables exit immediately. Only the retry delay advances
		// the virtual clock, reaching the deadline before the second start.
		mustSucceed(t, activate(dir, activationArgs("1s")))
		if err := newSupervisor().run(t.Context(), root, config); !errors.Is(err, errRestartLimit) {
			t.Fatalf("expected previous release to exhaust its restart budget, got %v", err)
		}
	})
	launches, err := os.ReadFile(filepath.Join(dir, "starts"))
	mustSucceed(t, err)
	starts := strings.Fields(string(launches))
	if len(starts) < 2 || starts[0] != candidate || starts[1] != seedVersion {
		t.Fatalf("expected immediate rollback after one candidate start, got %v", starts)
	}
}

func TestConfirmedReleaseResetsUptimeBudgetAndStopsOnCrashLoop(t *testing.T) {
	dir, root, config := setupFixture(t, confirmedUptimeCase)
	superviseUntilReady(t, deterministicSupervisor(dir), root, config)
	launches, err := os.ReadFile(filepath.Join(dir, "starts"))
	mustSucceed(t, err)
	want := "seed-installed 2.0.1 2.0.1 2.0.1 2.0.1"
	if got := strings.Join(strings.Fields(string(launches)), " "); got != want {
		t.Fatalf("launch sequence = %q, want %q", got, want)
	}

	crashDir, crashRoot, crashCfg := setupFixture(t, confirmedCrashCase)
	err = deterministicSupervisor(crashDir).run(t.Context(), crashRoot, crashCfg)
	if !errors.Is(err, errRestartLimit) {
		t.Fatalf("expected errRestartLimit, got %v", err)
	}
	launches, err = os.ReadFile(filepath.Join(crashDir, "starts"))
	mustSucceed(t, err)
	if got := strings.Join(strings.Fields(string(launches)), " "); got != "seed-installed seed-installed seed-installed" {
		t.Fatalf("crash loop launches = %q", got)
	}
}

func mustSucceed(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func TestReleaseLifecycle(t *testing.T) {
	for _, tc := range []struct {
		mode   string
		final  string
		status string
		starts string
	}{
		{healthyCase, candidate, "healthy", "seed-installed 2.0.1"},
		{crashCase, seedVersion, "rolled_back", "seed-installed 2.0.1 2.0.1 2.0.1 seed-installed"},
		{stuckCase, seedVersion, "rolled_back", "seed-installed 2.0.1 seed-installed"},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			dir := t.TempDir()
			config := filepath.Join(dir, "agent.json")
			mustSucceed(t, os.WriteFile(config, []byte(tc.mode), 0o600))
			root := filepath.Join(dir, "agent")
			exe, err := os.Executable()
			mustSucceed(t, err)
			mustSucceed(t, initialize(root, exe))
			staged := filepath.Join(root, versions, candidate)
			mustSucceed(t, os.Mkdir(staged, 0o700))
			mustSucceed(t, os.Link(filepath.Join(root, versions, seedVersion, agentBinary), filepath.Join(staged, agentBinary)))

			superviseUntilReady(t, newSupervisor(), root, config)
			stopped, err := os.ReadFile(filepath.Join(dir, "stopped"))
			mustSucceed(t, err)
			if string(stopped) != tc.final {
				t.Fatalf("wrong process stopped: %s", stopped)
			}
			launches, err := os.ReadFile(filepath.Join(dir, "starts"))
			mustSucceed(t, err)
			if got := strings.Join(strings.Fields(string(launches)), " "); got != tc.starts {
				t.Fatalf("launch sequence = %q, want %q", got, tc.starts)
			}

			// A restart, even without a seed, must preserve the selected
			// executable and the pending report for the gateway.
			mustSucceed(t, initialize(root, filepath.Join(dir, "absent")))
			active, err := current(root)
			mustSucceed(t, err)
			state, err := agent.LoadReleaseActivationState(root)
			mustSucceed(t, err)
			report, err := agent.LoadReleaseActivationReport(root)
			mustSucceed(t, err)
			if active != tc.final || state != nil || report == nil || report.CommandID != commandID ||
				report.Payload["status"] != tc.status || report.Success != (tc.status == "healthy") {
				t.Fatalf("active=%q state=%+v report=%+v", active, state, report)
			}
		})
	}
}

func superviseUntilReady(t *testing.T, s supervisor, root, config string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- s.run(ctx, root, config) }()
	ready := filepath.Join(filepath.Dir(config), "ready")
	for {
		select {
		case err := <-done:
			t.Fatalf("supervisor exited before readiness: %v", err)
		case <-time.After(20 * time.Millisecond):
			if _, err := os.Stat(ready); err == nil {
				cancel()
				mustSucceed(t, <-done)
				return
			}
		}
	}
}

func TestForeignOrIncompleteRuntimeIsPreserved(t *testing.T) {
	dir := t.TempDir()
	pkgDir := filepath.Join(dir, "private")
	alias := filepath.Join(dir, "alias")
	other := filepath.Join(dir, "unrelated")
	mustSucceed(t, os.Mkdir(pkgDir, 0o700))
	mustSucceed(t, os.Mkdir(other, 0o700))
	mustSucceed(t, os.Symlink(other, alias))
	if err := checkPrivate(pkgDir, alias); !errors.Is(err, errMapping) {
		t.Fatalf("foreign mapping: %v", err)
	}
	mustSucceed(t, os.Remove(alias))
	mustSucceed(t, os.Symlink(pkgDir, alias))
	mustSucceed(t, checkPrivate(pkgDir, alias))

	root := filepath.Join(pkgDir, "agent")
	source := filepath.Join(dir, "seed")
	mustSucceed(t, os.WriteFile(source, []byte("fixture"), 0o700))
	mustSucceed(t, os.Symlink(other, root))
	if err := initialize(root, source); !errors.Is(err, errDirectory) {
		t.Fatalf("symlink accepted: %v", err)
	}
	entries, err := os.ReadDir(other)
	mustSucceed(t, err)
	if len(entries) != 0 {
		t.Fatalf("foreign files created: %v", entries)
	}
	mustSucceed(t, os.Remove(root))
	mustSucceed(t, os.Mkdir(root, 0o700))
	if err := initialize(root, source); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("unexpected repair: %v", err)
	}
	entries, err = os.ReadDir(root)
	mustSucceed(t, err)
	if len(entries) != 0 {
		t.Fatalf("incomplete root overwritten: %v", entries)
	}
}

func TestReleaseOnlyHelper(t *testing.T) {
	dir := t.TempDir()
	root := filepath.Join(dir, "agent")
	fake := filepath.Join(dir, "fixture")
	mustSucceed(t, os.WriteFile(fake, []byte("fixture"), 0o700))
	mustSucceed(t, initialize(root, fake))
	staged := filepath.Join(root, versions, candidate)
	mustSucceed(t, os.Mkdir(staged, 0o700))
	binary := filepath.Join(staged, agentBinary)
	mustSucceed(t, os.Symlink(fake, binary))
	args := activationArgs("3m")
	if err := activate(dir, args); !errors.Is(err, errExecutable) {
		t.Fatalf("symlink accepted: %v", err)
	}
	mustSucceed(t, os.Remove(binary))
	mustSucceed(t, os.Link(fake, binary))
	for _, extra := range [][]string{
		{"--runtime-root", root},
		{"--addon-systemd-enable", "fixture.service"},
		{"--command-type", "agent.unsupported"},
	} {
		if err := activate(dir, append(args, extra...)); err == nil {
			t.Fatalf("unexpected activation for %v", extra)
		}
	}
	active, err := current(root)
	mustSucceed(t, err)
	if active != seedVersion {
		t.Fatalf("rejected request changed active release to %q", active)
	}
	mustSucceed(t, activate(dir, args))
	if err := activate(dir, args); !errors.Is(err, errPending) {
		t.Fatalf("pending activation overwritten: %v", err)
	}
}
