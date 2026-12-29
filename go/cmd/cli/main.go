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
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"

	"github.com/carverauto/serviceradar/go/pkg/cli"
)

var errCompanionIsSrctl = errors.New("serviceradar-cli resolves to srctl. Please install @carverauto/serviceradar-cli and put its bin directory first on PATH")

// main is the entry point for the ServiceRadar CLI.
func main() {
	if err := run(); err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}
}

// run handles the core logic of the CLI, parsing flags and dispatching subcommands.
func run() error {
	// Keep one implementation of the target review and confirmation protocol.
	if len(os.Args) > 1 && os.Args[1] == "ansible" {
		path, err := ansibleCompanion()
		if err != nil {
			return err
		}

		cmd := exec.CommandContext(context.Background(), path, os.Args[1:]...)
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
		if err := cmd.Start(); err != nil {
			return fmt.Errorf("cannot start the companion serviceradar-cli on PATH: %w", err)
		}

		err = cmd.Wait()
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() > 0 {
			os.Exit(exit.ExitCode())
		}

		return err
	}
	// Parse command-line flags
	cfg, err := cli.ParseFlags()
	if err != nil {
		return fmt.Errorf("parsing flags: %w", err)
	}

	// Handle help request
	if cfg.Help {
		cli.ShowHelp()

		return nil
	}

	// Dispatch to appropriate subcommand or mode
	return dispatchCommand(cfg)
}

func ansibleCompanion() (string, error) {
	path, err := exec.LookPath("serviceradar-cli")
	if err != nil {
		return "", fmt.Errorf("install the companion serviceradar-cli on PATH: %w", err)
	}

	executable, err := os.Executable()
	if err != nil {
		return "", fmt.Errorf("locate srctl: %w", err)
	}

	self, err := os.Stat(executable)
	if err != nil {
		return "", fmt.Errorf("inspect srctl: %w", err)
	}

	companion, err := os.Stat(path)
	if err != nil {
		return "", fmt.Errorf("inspect serviceradar-cli on PATH: %w", err)
	}

	if os.SameFile(self, companion) {
		return "", errCompanionIsSrctl
	}

	return path, nil
}

// dispatchCommand routes the CLI to the appropriate subcommand or mode.
func dispatchCommand(cfg *cli.CmdConfig) error {
	switch cfg.SubCmd {
	case "compose-update-config":
		return cli.RunComposeUpdateConfig()
	case "update-config":
		return cli.RunUpdateConfig(cfg.ConfigFile, cfg.AdminHash, cfg.DBPasswordFile)
	case "update-gateway":
		return cli.RunUpdateGateway(cfg)
	case "generate-tls":
		return cli.RunGenerateTLS(cfg)
	case "generate-jwt-keys":
		return cli.RunGenerateJWTKeysCmd(cfg)
	case "enroll":
		return cli.RunEnroll(cfg)
	case "collector":
		return cli.RunCollectorCommand(cfg)
	case "edge-package-download":
		return cli.RunEdgePackageDownload(cfg)
	case "edge-package-revoke":
		return cli.RunEdgePackageRevoke(cfg)
	case "edge-package-token":
		return cli.RunEdgePackageToken(cfg)
	case "edge":
		return cli.RunEdgeCommand(cfg)
	case "nats-bootstrap":
		return cli.RunNatsBootstrap(cfg)
	case "nats-account-limits":
		return cli.RunNatsAccountLimits(cfg)
	case "nats-collector-creds":
		return cli.RunNatsCollectorCreds(cfg)
	case "admin":
		return dispatchAdminCommand(cfg)
	case "auth":
		return cli.RunAuthCommand(cfg)
	default:
		return runBcryptMode(cfg)
	}
}

// dispatchAdminCommand routes admin subcommands.
func dispatchAdminCommand(cfg *cli.CmdConfig) error {
	switch cfg.AdminCommand {
	case "nats":
		return cli.RunAdminNatsCommand(cfg)
	default:
		return cli.ErrUnknownAdminResource(cfg.AdminCommand)
	}
}

// runBcryptMode handles bcrypt generation in non-interactive or interactive mode.
func runBcryptMode(cfg *cli.CmdConfig) error {
	if len(cfg.Args) > 0 || !cli.IsInputFromTerminal() {
		return cli.RunBcryptNonInteractive(cfg.Args)
	}

	return cli.RunInteractive()
}
