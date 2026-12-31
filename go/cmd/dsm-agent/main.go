// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//go:build !windows

// Command dsm-agent supervises one DSM package agent and handles the release
// activation command issued by signed Linux agents. Neither mode runs as root.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	"github.com/carverauto/serviceradar/go/pkg/agent"
	"github.com/carverauto/serviceradar/go/pkg/agent/updaterflags"
)

const (
	pkg       = "/var/packages/ServiceRadarAgent"
	private   = pkg + "/var/private"
	seed      = pkg + "/target/bin/serviceradar-agent-seed"
	stockRoot = "/var/lib/serviceradar/agent"
)

var (
	errPrivilege = errors.New("must run as the unprivileged DSM package user")
	errHelper    = errors.New("expected the regular non-setuid DSM release helper")
	errArguments = errors.New("expected a stock agent release activation")
	errPending   = errors.New("another release activation is pending")
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		log.Fatal(err)
	}
}

func run(args []string) error {
	if os.Getuid() == 0 || os.Getuid() != os.Geteuid() || os.Getgid() != os.Getegid() {
		return errPrivilege
	}
	if err := checkPrivate(private, filepath.Dir(stockRoot)); err != nil {
		return err
	}
	if len(args) > 0 && args[0] == "configure" {
		return configure(args[1:])
	}
	helper, err := agent.ValidatedAgentUpdaterPath()
	if err != nil {
		return err
	}
	if helper != agent.AgentUpdaterPath() {
		return errHelper
	}
	if err := checkExecutable(helper); err != nil {
		return err
	}

	if len(args) != 1 || args[0] != "supervise" {
		return activate(private, args)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	lock, err := os.Open(private)
	if err != nil {
		return err
	}
	defer func() { _ = lock.Close() }()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return fmt.Errorf("lock DSM agent runtime: %w", err)
	}

	config := filepath.Join(private, "config", "agent.json")
	if _, err := os.Stat(config); err != nil {
		return fmt.Errorf("agent enrollment required: %w", err)
	}
	root := filepath.Join(private, "agent")
	if err := initialize(root, seed); err != nil {
		return err
	}
	return newSupervisor().run(ctx, root, config)
}

func activate(dir string, args []string) error {
	// Accept only the release subset of the stock updater protocol. The
	// signed agent already checked the manifest and hash before staging.
	var cfg agent.ReleaseActivationConfig
	fs := flag.NewFlagSet("serviceradar-agent-updater", flag.ContinueOnError)
	fs.StringVar(&cfg.RuntimeRoot, updaterflags.RuntimeRoot, "", "stock agent runtime")
	fs.StringVar(&cfg.Version, updaterflags.Version, "", "staged version")
	fs.StringVar(&cfg.CommandID, updaterflags.CommandID, "", "rollout command ID")
	fs.StringVar(&cfg.CommandType, updaterflags.CommandType, "", "rollout command type")
	fs.DurationVar(&cfg.RollbackDeadline, updaterflags.RollbackDeadline, updaterflags.DefaultRollbackDeadline, "activation deadline")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 || cfg.RuntimeRoot != stockRoot || cfg.RollbackDeadline <= 0 {
		return errArguments
	}

	// The fixed parent mapping was checked at entry. Use the actual DSM
	// package path so the Linux updater never tries to migrate a system unit.
	cfg.RuntimeRoot = filepath.Join(dir, "agent")
	if err := checkRuntime(cfg.RuntimeRoot); err != nil {
		return err
	}
	pending, err := agent.LoadReleaseActivationState(cfg.RuntimeRoot)
	if err != nil {
		return err
	}
	if pending != nil {
		return errPending
	}
	active, err := current(cfg.RuntimeRoot)
	if err != nil {
		return err
	}
	if err := checkRelease(cfg.RuntimeRoot, active); err != nil {
		return err
	}
	if err := checkRelease(cfg.RuntimeRoot, cfg.Version); err != nil {
		return err
	}
	return agent.ActivateStagedRelease(cfg)
}
