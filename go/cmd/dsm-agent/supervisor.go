// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//go:build !windows

package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent"
)

const (
	maxStarts    = 3
	stopTimeout  = 15 * time.Second
	stableUptime = time.Minute
)

type supervisor struct {
	restartDelay time.Duration
	now          func() time.Time
}

func newSupervisor() supervisor {
	return supervisor{restartDelay: time.Second, now: time.Now}
}

var errRestartLimit = errors.New("DSM agent repeatedly exited without an available rollback")

type release struct {
	version   string
	commandID string
	deadline  time.Time
}

func selected(root string) (release, error) {
	if err := checkRuntime(root); err != nil {
		return release{}, err
	}
	version, err := current(root)
	if err != nil {
		return release{}, err
	}
	pending, err := agent.LoadReleaseActivationState(root)
	if err != nil {
		return release{}, err
	}
	r := release{version: version}
	if pending != nil {
		r.commandID = pending.CommandID
		r.deadline = time.Unix(pending.RollbackAtUnix, 0)
		if pending.TargetVersion != version {
			// The activation record is persisted before current switches.
			// An interrupted switch must resume the last known good release.
			r.deadline = time.Unix(0, 0)
		}
	}
	return r, nil
}

func (r release) recover(root string, attempts int, now time.Time) (bool, error) {
	if r.commandID == "" {
		if attempts >= maxStarts {
			return false, fmt.Errorf("%w: %s", errRestartLimit, r.version)
		}
		return false, nil
	}

	switch {
	case !now.Before(r.deadline):
		return agent.RollbackReleaseActivation(root, "agent failed to confirm activation before deadline")
	case attempts >= maxStarts:
		return agent.RollbackReleaseActivation(root, "agent repeatedly exited before gateway enrollment")
	default:
		return false, nil
	}
}

func (r release) confirmed(root string) bool {
	if r.commandID == "" {
		return true
	}
	pending, err := agent.LoadReleaseActivationState(root)
	return err == nil && pending == nil
}

func (s supervisor) run(ctx context.Context, root, config string) error {
	var last string
	var starts int
	for ctx.Err() == nil {
		next, err := selected(root)
		if err != nil {
			return err
		}
		if next.version != last {
			// The old process exits on every release switch. That exit must
			// never count against the new executable's startup budget.
			last, starts = next.version, 0
		}
		recovered, err := next.recover(root, starts, s.now())
		if err != nil {
			return err
		}
		if recovered {
			log.Print("restored previous agent after failed activation")
			starts = 0
			continue
		}
		if starts > 0 {
			select {
			case <-ctx.Done():
				return nil
			case <-time.After(s.restartDelay):
			}
		}

		started := s.now()
		if next.commandID != "" && !started.Before(next.deadline) {
			// The retry delay crossed the deadline. Recover before launching again.
			continue
		}
		err = next.launch(ctx, root, config, s.now)
		if ctx.Err() != nil {
			return nil
		}
		if err != nil {
			log.Printf("agent %s exited: %v", next.version, err)
		}
		if s.now().Sub(started) >= stableUptime && next.confirmed(root) {
			starts = 0
		}
		starts++
	}
	return nil
}

func (r release) launch(ctx context.Context, root, config string, now func() time.Time) error {
	if err := checkRelease(root, r.version); err != nil {
		return err
	}

	child, stop := context.WithCancel(ctx)
	defer stop()
	if r.commandID != "" {
		// The stock agent confirms enrollment or performs its own rollback.
		// Allow it two poll intervals, then stop a stuck candidate before
		// the supervision loop re-reads the state and performs any rollback.
		guard := time.AfterFunc(r.deadline.Sub(now())+2*time.Second, func() {
			state, err := agent.LoadReleaseActivationState(root)
			if err != nil || (state != nil && state.CommandID == r.commandID) {
				stop()
			}
		})
		defer guard.Stop()
	}

	executable := filepath.Join(root, versions, r.version, agentBinary)
	cmd := exec.CommandContext(child, executable, "--config", config)
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = stopTimeout
	return cmd.Run()
}
