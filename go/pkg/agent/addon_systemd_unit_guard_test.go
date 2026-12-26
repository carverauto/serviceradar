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
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// writeRecordingTool writes an executable that appends its arguments and its
// environment to separate logs, and returns its path. body runs afterwards.
func writeRecordingTool(t *testing.T, argsLog, envLog, body string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "tool")
	script := "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '" + argsLog + "'\nenv >> '" + envLog + "'\n" + body + "\nexit 0\n"
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return path
}

func readTestFile(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// A teardown naming a running unit the updater did not install changes nothing,
// including for the add-on unit named beside it.
func TestUninstallRefusesAUnitTheUpdaterDidNotInstall(t *testing.T) {
	const addonUnit, hostUnit = "serviceradar-ref.service", "serviceradar-example.service"
	for name, hostUnitFile := range map[string]string{
		"unit file in the unit directory": "[Service]\nExecStart=/usr/local/bin/example\n",
		"unit file shipped by a package":  "",
	} {
		t.Run(name, func(t *testing.T) {
			unitDir, logs := t.TempDir(), t.TempDir()
			argsLog := filepath.Join(logs, "args")
			host := fixtureSystemHost(unitDir)
			host.systemctlPath = writeRecordingTool(t, argsLog, filepath.Join(logs, "env"),
				"[ \"$1\" = show ] && echo ActiveState=active")

			files := map[string]string{addonUnit: "[Service]\nExecStart=/bin/true\n"}
			if hostUnitFile != "" {
				files[hostUnit] = hostUnitFile
			}
			for unit, content := range files {
				if err := os.WriteFile(filepath.Join(unitDir, unit), []byte(content), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			if err := host.writeSystemdOwnerMarker(addonUnit, "ref"); err != nil {
				t.Fatal(err)
			}

			err := host.uninstallUnits(context.Background(), []string{addonUnit, hostUnit})
			if !errors.Is(err, ErrAddonSystemdUnitNotOwned) || !IsPermanentAddonInstallError(err) {
				t.Fatalf("uninstall = %v, want a permanent ownership refusal", err)
			}
			for unit, content := range files {
				if got := readTestFile(t, filepath.Join(unitDir, unit)); got != content {
					t.Fatalf("%s = %q after a refused teardown, want it unchanged", unit, got)
				}
			}
			for _, call := range strings.Split(strings.TrimSpace(readTestFile(t, argsLog)), "\n") {
				if !strings.HasPrefix(call, "show ") {
					t.Fatalf("a refused teardown ran systemctl %s", call)
				}
			}
		})
	}
}

// Units installed before the updater wrote ownership markers have none. Their
// service executes from an add-on tree, which keeps them and their timers removable.
func TestUninstallRemovesUnitsInstalledBeforeOwnershipMarkers(t *testing.T) {
	const service, timer = "serviceradar-ref.service", "serviceradar-ref.timer"
	for name, execStart := range map[string]string{
		"privileged tree": "/usr/lib/serviceradar/addons/ref/current/serviceradar-ref",
		"staging tree":    "/var/lib/serviceradar/agent/addons/ref/current/serviceradar-ref",
	} {
		t.Run(name, func(t *testing.T) {
			unitDir, state := t.TempDir(), t.TempDir()
			argsLog, timerStuck := filepath.Join(state, "args"), filepath.Join(state, "timer-stuck")
			host := fixtureSystemHost(unitDir)
			host.systemctlPath = writeRecordingTool(t, argsLog, filepath.Join(state, "env"),
				"[ \"$1\" = show ] && echo ActiveState=inactive\n"+
					"case \"$*\" in disable*.timer) [ ! -e '"+timerStuck+"' ] || exit 1 ;; esac")
			for unit, content := range map[string]string{
				service: "[Service]\nExecStart=" + execStart + " -config /etc/example.json\n",
				timer:   "[Timer]\nOnUnitActiveSec=6h\n",
			} {
				if err := os.WriteFile(filepath.Join(unitDir, unit), []byte(content), 0o644); err != nil {
					t.Fatal(err)
				}
			}

			// A teardown the timer interrupts leaves both units recognizable, so
			// the agent's retry completes it.
			if err := os.WriteFile(timerStuck, nil, 0o644); err != nil {
				t.Fatal(err)
			}
			if err := host.uninstallUnits(context.Background(), []string{service, timer}); err == nil {
				t.Fatal("uninstall succeeded although the timer did not stop")
			}
			if err := os.Remove(timerStuck); err != nil {
				t.Fatal(err)
			}
			if err := host.uninstallUnits(context.Background(), []string{service, timer}); err != nil {
				t.Fatalf("retried uninstall: %v", err)
			}
			for _, unit := range []string{service, timer} {
				if _, err := os.Lstat(filepath.Join(unitDir, unit)); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("%s remains after uninstall: %v", unit, err)
				}
				if !strings.Contains(readTestFile(t, argsLog), "disable --now -- "+unit) {
					t.Fatalf("%s was removed without being disabled", unit)
				}
			}
		})
	}
}

// Every tool an install and a teardown run gets the updater's own environment, not
// its caller's, and systemctl gets unit names only as operands.
func TestPrivilegedToolsGetAFixedEnvironmentAndUnitOperands(t *testing.T) {
	const callerPath = "/example/caller/bin"
	fixture := newDeviceInstallFixture(t)
	logs := t.TempDir()
	envLog := func(tool string) string { return filepath.Join(logs, tool+".env") }
	argsLog := func(tool string) string { return filepath.Join(logs, tool+".args") }
	record := func(tool, body string) string { return writeRecordingTool(t, argsLog(tool), envLog(tool), body) }
	fixture.host.systemctlPath = record("systemctl", "[ \"$1\" = show ] && echo ActiveState=inactive")
	fixture.host.setcapPath = record("setcap", "")
	fixture.host.chconPath = record("chcon", "")

	artifact, sha, sig, key := createTestSignedAddonTarball(t, "serviceradar-ref", map[string][]byte{
		testDeviceUnit: []byte("[Service]\nExecStart=/bin/true\n"),
	})
	t.Setenv("PATH", callerPath)
	t.Setenv("EXAMPLE_CALLER_SETTING", "example")
	if err := fixture.host.installUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:      fixture.root,
		PrivilegedRoot:   filepath.Join(fixture.root, "privileged"),
		AddonID:          "ref",
		Version:          "1.0.0",
		BinaryName:       "serviceradar-ref",
		ArtifactPath:     artifact,
		ArtifactSHA256:   sha,
		Signature:        sig,
		SigningPublicKey: key,
		Units:            []string{testDeviceUnit},
		Enable:           testDeviceUnit,
		Capabilities:     []string{"cap_net_raw"},
	}); err != nil {
		t.Fatalf("install: %v", err)
	}
	if err := fixture.host.uninstallUnits(context.Background(), []string{testDeviceUnit}); err != nil {
		t.Fatalf("uninstall: %v", err)
	}

	for _, tool := range []string{"systemctl", "setcap", "chcon"} {
		env := readTestFile(t, envLog(tool))
		if !strings.Contains(env, "PATH=/usr/") || strings.Contains(env, callerPath) || strings.Contains(env, "EXAMPLE_CALLER_SETTING") {
			t.Fatalf("%s environment = %q, want the updater's fixed one", tool, env)
		}
	}
	for _, call := range strings.Split(strings.TrimSpace(readTestFile(t, argsLog("systemctl"))), "\n") {
		if strings.Contains(call, testDeviceUnit) && !strings.HasSuffix(call, " -- "+testDeviceUnit) {
			t.Fatalf("systemctl %s: the unit name is not separated from the options", call)
		}
	}
}

// A bundle shipping a unit outside the add-on name form is refused, not installed
// without that unit.
func TestBundleWithAnUnacceptableUnitNameIsRefused(t *testing.T) {
	unit := []byte("[Service]\nExecStart=/bin/true\n")
	for name, extra := range map[string]map[string][]byte{
		"service": {"serviceradar-ref[0].service": unit},
		"timer":   {"serviceradar-ref[0].timer": []byte("[Timer]\nOnUnitActiveSec=6h\n")},
	} {
		t.Run(name, func(t *testing.T) {
			fixture := newDeviceInstallFixture(t)
			bundle := map[string][]byte{testDeviceUnit: unit}
			for unitName, content := range extra {
				bundle[unitName] = content
			}
			err := fixture.installRequestedUnits(t, "1.0.0", bundle, []string{testDeviceUnit}, testDeviceUnit, nil)
			if !errors.Is(err, ErrAddonUnitNameUnsafe) || !IsPermanentAddonInstallError(err) {
				t.Fatalf("install = %v, want a permanent unit name refusal", err)
			}
			if _, err := os.Lstat(filepath.Join(fixture.unitDir, testDeviceUnit)); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("a refused bundle installed a unit: %v", err)
			}
		})
	}
}

// A timer stops before the service it starts, whatever the service is named, so
// the service is never removed while the timer can still start it.
func TestUninstallStopsTimersBeforeTheirServices(t *testing.T) {
	const timer, service = "serviceradar-ref.timer", "serviceradar-ref_run.service"
	unitDir, logs := t.TempDir(), t.TempDir()
	argsLog := filepath.Join(logs, "args")
	host := fixtureSystemHost(unitDir)
	host.systemctlPath = writeRecordingTool(t, argsLog, filepath.Join(logs, "env"),
		"[ \"$1\" = show ] && echo ActiveState=inactive")
	for unit, content := range map[string]string{
		service: "[Service]\nExecStart=/bin/true\n",
		timer:   "[Timer]\nOnUnitActiveSec=6h\nUnit=" + service + "\n",
	} {
		if err := os.WriteFile(filepath.Join(unitDir, unit), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := host.writeSystemdOwnerMarker(unit, "ref"); err != nil {
			t.Fatal(err)
		}
	}

	if err := host.uninstallUnits(context.Background(), []string{service, timer}); err != nil {
		t.Fatalf("uninstall: %v", err)
	}
	calls := readTestFile(t, argsLog)
	timerAt := strings.Index(calls, "disable --now -- "+timer)
	serviceAt := strings.Index(calls, "disable --now -- "+service)
	if timerAt < 0 || serviceAt < 0 || timerAt > serviceAt {
		t.Fatalf("systemctl calls %q: want the timer disabled before its service", calls)
	}
}
