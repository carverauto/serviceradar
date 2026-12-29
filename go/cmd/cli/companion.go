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
)

var errCompanionIsSrctl = errors.New("serviceradar-cli resolves to srctl. Please install @carverauto/serviceradar-cli and put its bin directory first on PATH")

// Limit delegation to the companion operations supported by srctl. Both
// binaries use the same device-code login and credential store.
func usesCompanion(args []string) bool {
	return (len(args) > 0 && args[0] == "ansible") ||
		(len(args) > 1 && args[0] == "sysmon" && args[1] == "profile") ||
		(len(args) > 1 && args[0] == "devices" && args[1] == "snmp")
}

func runCompanion(args []string) error {
	path, err := companionPath()
	if err != nil {
		return err
	}

	cmd := exec.CommandContext(context.Background(), path, args...)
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

func companionPath() (string, error) {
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
