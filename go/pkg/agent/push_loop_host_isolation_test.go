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

package agent

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

var errTestHostUpdaterUnavailable = errors.New("the privileged updater is not available to tests")

// TestMain keeps every push loop in this package off the host: add-ons are
// staged, discovered and recorded under a temporary runtime root, and the
// privileged updater is never run. A test that starts this binary as an add-on
// process gets that add-on instead of the tests.
func TestMain(m *testing.M) {
	if serveRelayReferenceAddon() {
		return
	}
	os.Exit(runIsolatedFromHost(m))
}

func runIsolatedFromHost(m *testing.M) int {
	scratch, err := os.MkdirTemp("", "agent-push-loop-")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	defer func() { _ = os.RemoveAll(scratch) }()

	pushLoopAddonRuntimeRoot = filepath.Join(scratch, "runtime")
	systemdAddonInstaller = func(context.Context, AddonSystemdInstallRequest) error { return errTestHostUpdaterUnavailable }
	systemdAddonUninstaller = func(context.Context, []string) error { return errTestHostUpdaterUnavailable }
	pushLoopSystemdUnitDir = filepath.Join(scratch, "units")
	systemdUnitActiveState = func(string) (string, error) { return "", errTestHostUpdaterUnavailable }

	return m.Run()
}
