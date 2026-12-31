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
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	agentnetprobe "github.com/carverauto/serviceradar/go/pkg/agent/netprobe"
	"github.com/carverauto/serviceradar/go/pkg/agent/sidecar"
	"github.com/carverauto/serviceradar/go/pkg/agent/updaterflags"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

func newNetprobeStatusPushLoop(t *testing.T, installed bool) *PushLoop {
	t.Helper()

	pl := newTestPushLoop(
		t, &Server{config: &ServerConfig{AgentID: "agent-netprobe-status"}},
		nil,
		30*time.Second,
		logger.NewTestLogger(),
	)
	if installed {
		pl.installedSystemdAddons = map[string]addonUnitInventory{
			"netprobe": {Owned: []string{"serviceradar-netprobe.service"}},
		}
	}

	return pl
}

func stubSystemdUnitStatus(t *testing.T, pl *PushLoop, fn func(string) systemdUnitStatus) {
	t.Helper()

	original := pl.readSystemdUnitStatus
	pl.readSystemdUnitStatus = fn
	t.Cleanup(func() {
		pl.readSystemdUnitStatus = original
	})
}

// stageAddonCurrent builds an add-on's versions/<version> directory, with a
// `current` symlink pointing at it, in both the staging tree and the privileged
// install tree of a new runtime root, as a completed install leaves them.
func stageAddonCurrent(t *testing.T, addonID string, version string) string {
	t.Helper()

	runtimeRoot := t.TempDir()
	publishAddonVersion(t, filepath.Join(resolveAddonArtifactRoot(runtimeRoot), addonID), version)
	publishAddonVersion(t, filepath.Join(resolvePrivilegedAddonRoot("", runtimeRoot), addonID), version)

	return runtimeRoot
}

func publishAddonVersion(t *testing.T, addonDir, version string) {
	t.Helper()

	if err := os.MkdirAll(filepath.Join(addonDir, "versions", version), 0o755); err != nil {
		t.Fatalf("mkdir version dir: %v", err)
	}
	if err := os.Symlink(filepath.Join("versions", version), filepath.Join(addonDir, "current")); err != nil {
		t.Fatalf("symlink current: %v", err)
	}
}

func stageAddonCurrentWithFiles(t *testing.T, addonID string, version string, files map[string]string) string {
	t.Helper()

	runtimeRoot := stageAddonCurrent(t, addonID, version)
	current := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), addonID, "current")
	for name, contents := range files {
		if err := os.WriteFile(filepath.Join(current, name), []byte(contents), 0o644); err != nil {
			t.Fatalf("write staged addon file %s: %v", name, err)
		}
	}

	return runtimeRoot
}

func stageNetprobeCurrent(t *testing.T, version string) string {
	t.Helper()

	return stageAddonCurrent(t, "netprobe", version)
}

// When netprobe is not installed as a systemd add-on, no addon:netprobe status is
// synthesized (nothing for Edge Ops to track).
func TestNetprobeAddonStatusNotInstalled(t *testing.T) {
	pl := newNetprobeStatusPushLoop(t, false)

	if got := pl.netprobeAddonStatus(t.TempDir(), nil); got != nil {
		t.Fatalf("expected nil when netprobe not installed, got %#v", got)
	}
}

// Installed + a healthy netprobe sidecar entry => addon:netprobe is active with the
// installed version, host arch, and the sidecar's live pid/health folded in.
func TestNetprobeAddonStatusRunning(t *testing.T) {
	pl := newNetprobeStatusPushLoop(t, true)
	runtimeRoot := stageNetprobeCurrent(t, "1.2.3")
	sidecars := []*proto.SidecarStatus{
		{
			Name:         "netprobe",
			State:        string(sidecar.StateRunning),
			Pid:          4321,
			LastHealthAt: time.Unix(1_700_000_000, 0).UTC().UnixNano(),
		},
	}

	got := pl.netprobeAddonStatus(runtimeRoot, sidecars)
	if got == nil {
		t.Fatal("expected addon:netprobe status")
	}
	if got.GetName() != "addon:netprobe" {
		t.Fatalf("name = %q, want addon:netprobe", got.GetName())
	}
	if got.GetState() != string(sidecar.StateRunning) {
		t.Fatalf("state = %q, want %q", got.GetState(), sidecar.StateRunning)
	}
	if got.GetVersion() != "1.2.3" {
		t.Fatalf("version = %q, want 1.2.3", got.GetVersion())
	}
	if got.GetArch() != runtime.GOARCH {
		t.Fatalf("arch = %q, want %q", got.GetArch(), runtime.GOARCH)
	}
	if got.GetPid() != 4321 {
		t.Fatalf("pid = %d, want 4321", got.GetPid())
	}
	if got.GetLastHealthAt() == 0 {
		t.Fatalf("expected last_health_at to be carried from the sidecar")
	}
}

// Installed + a healthy netprobe sidecar entry without a PID still needs to
// report the systemd MainPID. In systemd attach mode the IPC health path may not
// own the process handle, but Edge Ops still needs process-level accounting.
func TestNetprobeAddonStatusRunningFillsMissingSidecarPIDFromSystemd(t *testing.T) {
	pl := newNetprobeStatusPushLoop(t, true)
	runtimeRoot := stageNetprobeCurrent(t, "1.2.4")
	sidecars := []*proto.SidecarStatus{
		{
			Name:         "netprobe",
			State:        string(sidecar.StateRunning),
			LastHealthAt: time.Unix(1_700_000_001, 0).UTC().UnixNano(),
		},
	}
	stubSystemdUnitStatus(t, pl, func(unit string) systemdUnitStatus {
		if unit != "serviceradar-netprobe.service" {
			t.Fatalf("unexpected systemd unit %q", unit)
		}

		return systemdUnitStatus{state: agentaddon.StateRunning, pid: 9876}
	})

	got := pl.netprobeAddonStatus(runtimeRoot, sidecars)
	if got == nil {
		t.Fatal("expected addon:netprobe status")
	}
	if got.GetState() != string(sidecar.StateRunning) {
		t.Fatalf("state = %q, want %q", got.GetState(), sidecar.StateRunning)
	}
	if got.GetPid() != 9876 {
		t.Fatalf("pid = %d, want systemd MainPID 9876", got.GetPid())
	}
	if got.GetLastHealthAt() == 0 {
		t.Fatalf("expected last_health_at to be carried from the sidecar")
	}
}

// Installed but with no running sidecar entry => addon:netprobe reports the installed
// version but a stopped state (installed, not active).
func TestNetprobeAddonStatusInstalledNotRunning(t *testing.T) {
	pl := newNetprobeStatusPushLoop(t, true)
	runtimeRoot := stageNetprobeCurrent(t, "0.9.0")
	stubSystemdUnitStatus(t, pl, func(string) systemdUnitStatus {
		return systemdUnitStatus{state: agentaddon.StateStopped}
	})

	got := pl.netprobeAddonStatus(runtimeRoot, nil)
	if got == nil {
		t.Fatal("expected addon:netprobe status when installed")
	}
	if got.GetState() != string(agentaddon.StateStopped) {
		t.Fatalf("state = %q, want %q", got.GetState(), agentaddon.StateStopped)
	}
	if got.GetVersion() != "0.9.0" {
		t.Fatalf("version = %q, want 0.9.0", got.GetVersion())
	}
}

func TestSystemdAddonStatusesIncludesWorkloadIdentity(t *testing.T) {
	pl := newTestPushLoop(
		t, &Server{config: &ServerConfig{AgentID: "agent-workload-identity-status"}},
		nil,
		30*time.Second,
		logger.NewTestLogger(),
	)
	pl.installedSystemdAddons = map[string]addonUnitInventory{
		"workload-identity": {Owned: []string{"serviceradar-workload-identity.service"}},
	}
	runtimeRoot := stageAddonCurrent(t, "workload-identity", "0.1.0")
	stubSystemdUnitStatus(t, pl, func(unit string) systemdUnitStatus {
		if unit != "serviceradar-workload-identity.service" {
			t.Fatalf("unexpected systemd unit %q", unit)
		}

		return systemdUnitStatus{state: agentaddon.StateRunning, pid: 2468}
	})

	statuses := pl.systemdAddonStatuses(runtimeRoot, nil)
	if len(statuses) != 1 {
		t.Fatalf("systemd addon statuses = %#v, want one workload-identity status", statuses)
	}

	got := statuses[0]
	if got.GetName() != "addon:workload-identity" {
		t.Fatalf("name = %q, want addon:workload-identity", got.GetName())
	}
	if got.GetState() != string(agentaddon.StateRunning) {
		t.Fatalf("state = %q, want %q", got.GetState(), agentaddon.StateRunning)
	}
	if got.GetVersion() != "0.1.0" {
		t.Fatalf("version = %q, want 0.1.0", got.GetVersion())
	}
	if got.GetPid() != 2468 {
		t.Fatalf("pid = %d, want 2468", got.GetPid())
	}
	if got.GetLastHealthAt() == 0 {
		t.Fatalf("expected running systemd add-on to carry last_health_at")
	}
}

// An add-on a completed earlier install left on the host, whose installed unit
// matches the staged one, is reported from disk after a restart.
func TestSystemdAddonStatusesRehydratesFromDisk(t *testing.T) {
	const unit = "serviceradar-sample-daemon.service"
	pl := newTestPushLoop(t, &Server{config: &ServerConfig{AgentID: "agent-rehydrate"}}, nil, 30*time.Second, logger.NewTestLogger())
	runtimeRoot := stageAddonCurrentWithFiles(t, "sample-daemon", "0.1.1", map[string]string{unit: "[Service]\n"})
	if err := writeAddonSystemdActivationMetadata(filepath.Join(resolveAddonArtifactRoot(runtimeRoot), "sample-daemon", "current"), addonSystemdActivationMetadata{
		AddonID: "sample-daemon", Version: "0.1.1", Units: []string{unit},
	}); err != nil {
		t.Fatal(err)
	}
	installHostUnit(t, pl.addonHost.unitDir, unit, "[Service]\n")
	stubSystemdUnitStatus(t, pl, func(got string) systemdUnitStatus {
		if got != unit {
			t.Fatalf("unexpected systemd unit %q", got)
		}

		return systemdUnitStatus{state: agentaddon.StateRunning, pid: 1357}
	})

	statuses := pl.systemdAddonStatuses(runtimeRoot, nil)
	if len(statuses) != 1 {
		t.Fatalf("systemd addon statuses = %#v, want the rehydrated status", statuses)
	}

	got := statuses[0]
	if got.GetName() != "addon:sample-daemon" {
		t.Fatalf("name = %q, want addon:sample-daemon", got.GetName())
	}
	if got.GetState() != string(agentaddon.StateRunning) {
		t.Fatalf("state = %q, want %q", got.GetState(), agentaddon.StateRunning)
	}
	if got.GetVersion() != "0.1.1" {
		t.Fatalf("version = %q, want 0.1.1", got.GetVersion())
	}
	if got.GetPid() != 1357 {
		t.Fatalf("pid = %d, want 1357", got.GetPid())
	}
}

// installHostUnit writes a unit file into the test's systemd unit directory.
func installHostUnit(t *testing.T, unitDir, unit, content string) {
	t.Helper()
	path := filepath.Join(unitDir, unit)
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Remove(path) })
}

// Units staged without a record of a completed install are tracked for
// teardown only: they are not reported as an installed add-on.
func TestTentativeSystemdUnitsAreNotReportedInstalled(t *testing.T) {
	pl := newTestPushLoop(t, &Server{config: &ServerConfig{AgentID: "agent-tentative"}}, nil, 30*time.Second, logger.NewTestLogger())
	runtimeRoot := stageAddonCurrentWithFiles(t, "example", "1.0.0", map[string]string{
		"serviceradar-example.service": "[Service]\n",
	})
	stubSystemdUnitStatus(t, pl, func(unit string) systemdUnitStatus {
		t.Fatalf("health read for tentative unit %q", unit)
		return systemdUnitStatus{}
	})

	if statuses := pl.systemdAddonStatuses(runtimeRoot, nil); len(statuses) != 0 {
		t.Fatalf("systemd addon statuses = %#v, want none", statuses)
	}
	if snapshot := pl.systemdAddonSnapshot(); len(snapshot) != 0 {
		t.Fatalf("installed systemd add-ons = %v, want none", snapshot)
	}
	if units := pl.systemdAddonTrackedUnits("example"); !slices.Equal(units, []string{"serviceradar-example.service"}) {
		t.Fatalf("units tracked for teardown = %v, want the staged unit", units)
	}
}

func TestParseSystemdUnitStatusOutputIgnoresPropertyOrder(t *testing.T) {
	got := parseSystemdUnitStatusOutput("MainPID=673112\nActiveState=active\n")
	if got.state != agentaddon.StateRunning {
		t.Fatalf("state = %q, want %q", got.state, agentaddon.StateRunning)
	}
	if got.pid != 673112 {
		t.Fatalf("pid = %d, want 673112", got.pid)
	}
}

func TestParseSystemdUnitStatusOutputIncludesExecFailure(t *testing.T) {
	got := parseSystemdUnitStatusOutput(
		"ActiveState=failed\nResult=exit-code\nExecMainStatus=203\n",
	)
	if got.state != agentaddon.StateUnhealthy {
		t.Fatalf("state = %q, want %q", got.state, agentaddon.StateUnhealthy)
	}
	if !strings.Contains(got.lastError, "result=exit-code") || !strings.Contains(got.lastError, "status=203") {
		t.Fatalf("lastError = %q, want result and status", got.lastError)
	}
}

func TestParseSystemdUnitStatusOutputReportsAutoRestartCrashLoopAsUnhealthy(t *testing.T) {
	got := parseSystemdUnitStatusOutputForUnit(
		"serviceradar-workload-identity.service",
		"ActiveState=activating\nSubState=auto-restart\nResult=exit-code\nExecMainStatus=1\nNRestarts=4\n",
	)
	if got.state != agentaddon.StateUnhealthy {
		t.Fatalf("state = %q, want %q for auto-restart crash loop", got.state, agentaddon.StateUnhealthy)
	}
	if !strings.Contains(got.lastError, "result=exit-code") || !strings.Contains(got.lastError, "status=1") {
		t.Fatalf("lastError = %q, want crash exit details", got.lastError)
	}
}

func TestAgentUpdaterOutputDoesNotTruncateAt4KiB(t *testing.T) {
	payload := strings.Repeat("a", 5000)
	got := truncateAgentUpdaterOutput(payload)
	if got != payload {
		t.Fatalf("len(truncateAgentUpdaterOutput) = %d, want %d without 4 KiB truncation", len(got), len(payload))
	}

	overflow := strings.Repeat("b", maxAgentUpdaterOutputBytes+10)
	marked := truncateAgentUpdaterOutput(overflow)
	if !strings.Contains(marked, "updater output overflowed") {
		t.Fatalf("truncateAgentUpdaterOutput(overflow) = %q, want overflow marker", marked)
	}
}

func TestCapabilityStatusBoundsAndCountsOverflowAndUnknownValues(t *testing.T) {
	sidecars := []*proto.SidecarStatus{
		{
			Name:             "addon:sample",
			State:            "bogus_state",
			Version:          "0.2.0",
			LastError:        strings.Repeat("x", maxSidecarErrorBytes+5),
			ApplyDisposition: "bogus_disposition",
		},
	}

	sanitized, overflowCount, unknownCount := sanitizeSidecarStatusesForCapabilityReport(sidecars)
	if len(sanitized) != 1 {
		t.Fatalf("len(sanitized) = %d, want 1", len(sanitized))
	}
	if overflowCount != 1 {
		t.Fatalf("overflowCount = %d, want 1", overflowCount)
	}
	if unknownCount != 2 {
		t.Fatalf("unknownCount = %d, want 2", unknownCount)
	}
	if sanitized[0].GetState() != cameraRelayStopStateUnknown {
		t.Fatalf("State = %q, want unknown", sanitized[0].GetState())
	}
	if sanitized[0].GetApplyDisposition() != cameraRelayStopStateUnknown {
		t.Fatalf("ApplyDisposition = %q, want unknown", sanitized[0].GetApplyDisposition())
	}
	if !strings.HasPrefix(sanitized[0].GetLastError(), "[overflow:") {
		t.Fatalf("LastError = %q, want overflow marker", sanitized[0].GetLastError())
	}
}

func TestCapabilityStatusForwardsAndBoundsSidecarDetails(t *testing.T) {
	details := map[string]string{
		"jetstream_ready":    "true",
		"upstream_connected": "false",
		"store_dir":          "/var/lib/serviceradar/addons/nats-leaf/jetstream",
		"file_store_bytes":   "4096",
		"memory_store_bytes": "2048",
		"":                   "empty-key-dropped",
		strings.Repeat("k", maxSidecarDetailKeyBytes+1): "oversized-key-dropped",
		"oversized_val": strings.Repeat("v", maxSidecarDetailValueBytes+1),
	}
	resp := buildAgentCapabilityStatusResponse(
		[]string{"nats-leaf:v1"},
		[]*proto.SidecarStatus{{
			Name:    "addon:nats-leaf",
			State:   string(agentaddon.StateRunning),
			Details: details,
		}},
		false,
		agentnetprobe.CorpusRevisions{},
		capabilityStatusPayload{Status: capabilityStatusUnavailable},
		0,
	)

	var decoded struct {
		OverflowedValueCount int              `json:"overflowed_value_count"`
		Sidecars             []map[string]any `json:"sidecars"`
	}
	if err := json.Unmarshal(resp.GetMessage(), &decoded); err != nil {
		t.Fatalf("unmarshal capability payload: %v", err)
	}
	if decoded.OverflowedValueCount != 3 {
		t.Fatalf("overflowed_value_count = %d, want 3", decoded.OverflowedValueCount)
	}
	if len(decoded.Sidecars) != 1 {
		t.Fatalf("len(sidecars) = %d, want 1", len(decoded.Sidecars))
	}
	gotDetails, ok := decoded.Sidecars[0]["details"].(map[string]any)
	if !ok {
		t.Fatalf("expected details object in sidecar JSON, got %#v", decoded.Sidecars[0]["details"])
	}
	if gotDetails["jetstream_ready"] != "true" || gotDetails["file_store_bytes"] != "4096" {
		t.Fatalf("unexpected details in sidecar JSON: %v", gotDetails)
	}
	if len(gotDetails) != 5 {
		t.Fatalf("len(gotDetails) = %d, want 5 (%v)", len(gotDetails), gotDetails)
	}
}

func TestSystemdAddonUpdaterCapabilityAdvertisement(t *testing.T) {
	pl := newTestPushLoop(
		t, &Server{config: &ServerConfig{AgentID: "agent-updater-cap"}},
		nil,
		30*time.Second,
		logger.NewTestLogger(),
	)
	pl.systemdUpdaterSupportedFunc = func() systemdUpdaterSupport {
		return systemdUpdaterSupport{probed: true}
	}

	caps := pl.getAgentCapabilities(pl.server.config)
	foundUnavailable := false
	for _, c := range caps {
		if c == capabilityAddonSystemdUpdaterUnavailable {
			foundUnavailable = true
		}
	}
	if !foundUnavailable {
		t.Fatalf("expected %q in capabilities %v", capabilityAddonSystemdUpdaterUnavailable, caps)
	}
}

// addon_devices is advertised only when the installed updater accepts
// --addon-devices; an updater that predates it still installs other add-ons.
func TestAddonDevicesCapabilityFollowsTheUpdater(t *testing.T) {
	for name, tc := range map[string]struct {
		support                  systemdUpdaterSupport
		wantUpdater, wantDevices bool
	}{
		"updater with device support":    {systemdUpdaterSupport{probed: true, supported: true, devices: true}, true, true},
		"updater without device support": {systemdUpdaterSupport{probed: true, supported: true}, true, false},
		"no systemd updater":             {systemdUpdaterSupport{probed: true, devices: true}, false, false},
	} {
		t.Run(name, func(t *testing.T) {
			pl := newTestPushLoop(t, &Server{config: &ServerConfig{AgentID: "agent-devices-cap"}}, nil, 30*time.Second, logger.NewTestLogger())
			pl.systemdUpdaterSupportedFunc = func() systemdUpdaterSupport { return tc.support }

			caps := pl.getAgentCapabilities(pl.server.config)
			if got := slices.Contains(caps, "addon.systemd.updater"); got != tc.wantUpdater {
				t.Fatalf("systemd updater advertised = %v, want %v: %v", got, tc.wantUpdater, caps)
			}
			if got := slices.Contains(caps, "addon_devices"); got != tc.wantDevices {
				t.Fatalf("addon_devices advertised = %v, want %v: %v", got, tc.wantDevices, caps)
			}
		})
	}
}

// fakeUpdaterFlags answers a flag probe like an updater whose --help lists
// flags; probeErr, when set, is what the probe of --addon-devices fails with.
type fakeUpdaterFlags struct {
	flags    []string
	probeErr error
	calls    int
}

func (f *fakeUpdaterFlags) check(flags ...string) error {
	f.calls++
	for _, flag := range flags {
		if flag == updaterflags.AddonDevices && f.probeErr != nil {
			return f.probeErr
		}
		if !slices.Contains(f.flags, flag) {
			return fmt.Errorf("%w: --%s", errReleaseUpdaterFlagUnsupported, flag)
		}
	}
	return nil
}

// A device probe that times out is not cached as "unsupported": the next
// cycle probes again and advertises device support once it answers.
func TestUpdaterDeviceProbeRetriesAfterATransientFailure(t *testing.T) {
	updater := &fakeUpdaterFlags{
		flags:    []string{updaterflags.AddonVersion, updaterflags.AddonBinary, updaterflags.AddonDevices},
		probeErr: context.DeadlineExceeded,
	}
	var cache systemdUpdaterProbeCache

	if got := cache.probe("updater-a", updater.check); !got.supported || got.devices {
		t.Fatalf("probe during the timeout = %+v, want systemd support without devices", got)
	}
	updater.probeErr = nil
	if got := cache.probe("updater-a", updater.check); !got.devices {
		t.Fatalf("probe after the timeout = %+v, want device support", got)
	}
}

// A conclusive answer is reused for the same updater binary and probed again
// when the binary is replaced.
func TestUpdaterDeviceProbeFollowsTheInstalledBinary(t *testing.T) {
	legacy := &fakeUpdaterFlags{flags: []string{updaterflags.AddonVersion, updaterflags.AddonBinary}}
	var cache systemdUpdaterProbeCache

	if got := cache.probe("updater-a", legacy.check); !got.supported || got.devices {
		t.Fatalf("legacy updater probe = %+v, want systemd support without devices", got)
	}
	calls := legacy.calls
	if got := cache.probe("updater-a", legacy.check); got.devices || legacy.calls != calls {
		t.Fatalf("unchanged updater was probed again or changed answer: %+v after %d calls", got, legacy.calls)
	}

	replaced := &fakeUpdaterFlags{flags: []string{updaterflags.AddonVersion, updaterflags.AddonBinary, updaterflags.AddonDevices}}
	if got := cache.probe("updater-b", replaced.check); !got.devices {
		t.Fatalf("replaced updater probe = %+v, want device support", got)
	}
}

func TestParseSystemdTimerStatusRequiresFiniteNextTrigger(t *testing.T) {
	running := parseSystemdUnitStatusOutputForUnit(
		"serviceradar-scalibr-endpoint-inventory.timer",
		"NextElapseUSecRealtime=Sun 2026-07-12 01:00:00 CDT\nSubState=waiting\nActiveState=active\n",
	)
	if running.state != agentaddon.StateRunning {
		t.Fatalf("waiting timer state = %q, want %q: %s", running.state, agentaddon.StateRunning, running.lastError)
	}
	inFlight := parseSystemdUnitStatusOutputForUnit(
		"serviceradar-scalibr-endpoint-inventory.timer",
		"NextElapseUSecRealtime=infinity\nNextElapseUSecMonotonic=n/a\nSubState=running\nActiveState=active\n",
	)
	if inFlight.state != agentaddon.StateRunning {
		t.Fatalf("in-flight timer with infinite next trigger state = %q, want %q: %s", inFlight.state, agentaddon.StateRunning, inFlight.lastError)
	}
	inFlightWithoutNext := parseSystemdUnitStatusOutputForUnit(
		"serviceradar-scalibr-endpoint-inventory.timer",
		"SubState=running\nActiveState=active\n",
	)
	if inFlightWithoutNext.state != agentaddon.StateRunning {
		t.Fatalf("in-flight timer without next trigger state = %q, want %q: %s", inFlightWithoutNext.state, agentaddon.StateRunning, inFlightWithoutNext.lastError)
	}

	elapsed := parseSystemdUnitStatusOutputForUnit(
		"serviceradar-scalibr-endpoint-inventory.timer",
		"ActiveState=active\nSubState=elapsed\nNextElapseUSecRealtime=infinity\nNextElapseUSecMonotonic=infinity\n",
	)
	if elapsed.state != agentaddon.StateUnhealthy || elapsed.lastError == "" {
		t.Fatalf("elapsed timer must be unhealthy: %#v", elapsed)
	}

	missingNext := parseSystemdUnitStatusOutputForUnit(
		"serviceradar-scalibr-endpoint-inventory.timer",
		"ActiveState=active\nSubState=waiting\nNextElapseUSecRealtime=infinity\nNextElapseUSecMonotonic=n/a\n",
	)
	if missingNext.state != agentaddon.StateUnhealthy || missingNext.lastError == "" {
		t.Fatalf("timer without finite next trigger must be unhealthy: %#v", missingNext)
	}
}

func TestSystemdAddonRuntimeReadyRequiresScheduledTimer(t *testing.T) {
	const (
		addonID = "scalibr-endpoint-inventory"
		timer   = "serviceradar-scalibr-endpoint-inventory.timer"
	)

	pl := newTestPushLoop(
		t, &Server{config: &ServerConfig{AgentID: "agent-timer-readiness"}},
		nil,
		30*time.Second,
		logger.NewTestLogger(),
	)
	pl.installedSystemdAddons = map[string]addonUnitInventory{
		addonID: {Owned: []string{"serviceradar-scalibr-endpoint-inventory.service", timer}},
	}
	assignment := &proto.AddonAssignmentConfig{AddonId: addonID}

	tests := []struct {
		name   string
		output string
		want   bool
	}{
		{
			name:   "waiting with finite trigger",
			output: "ActiveState=active\nSubState=waiting\nNextElapseUSecRealtime=Sun 2026-07-12 01:00:00 CDT\n",
			want:   true,
		},
		{
			name:   "running with infinite trigger",
			output: "ActiveState=active\nSubState=running\nNextElapseUSecRealtime=infinity\nNextElapseUSecMonotonic=n/a\n",
			want:   true,
		},
		{
			name:   "running without next trigger",
			output: "ActiveState=active\nSubState=running\n",
			want:   true,
		},
		{
			name:   "elapsed with infinite trigger",
			output: "ActiveState=active\nSubState=elapsed\nNextElapseUSecRealtime=infinity\nNextElapseUSecMonotonic=infinity\n",
			want:   false,
		},
		{
			name:   "waiting without finite trigger",
			output: "ActiveState=active\nSubState=waiting\nNextElapseUSecRealtime=infinity\nNextElapseUSecMonotonic=n/a\n",
			want:   false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			stubSystemdUnitStatus(t, pl, func(unit string) systemdUnitStatus {
				return parseSystemdUnitStatusOutputForUnit(unit, tt.output)
			})

			got := pl.systemdAddonRuntimeReady(context.Background(), assignment, addonSupervisionSystemdTimer)
			if got != tt.want {
				t.Fatalf("systemdAddonRuntimeReady() = %v, want %v", got, tt.want)
			}
		})
	}
}

func TestSystemdAddonRuntimeReadyRejectsFailedOneshot(t *testing.T) {
	const (
		addonID = "scalibr-endpoint-inventory"
		timer   = "serviceradar-scalibr-endpoint-inventory.timer"
		service = "serviceradar-scalibr-endpoint-inventory.service"
	)

	pl := newTestPushLoop(
		t, &Server{config: &ServerConfig{AgentID: "agent-timer-readiness"}},
		nil,
		30*time.Second,
		logger.NewTestLogger(),
	)
	pl.installedSystemdAddons = map[string]addonUnitInventory{
		addonID: {Owned: []string{service, timer}},
	}
	assignment := &proto.AddonAssignmentConfig{AddonId: addonID}

	stubSystemdUnitStatus(t, pl, func(unit string) systemdUnitStatus {
		if strings.HasSuffix(unit, ".timer") {
			return parseSystemdUnitStatusOutputForUnit(
				unit,
				"ActiveState=active\nSubState=waiting\nNextElapseUSecRealtime=Sun 2026-08-16 04:09:27 CDT\n",
			)
		}

		return parseSystemdUnitStatusOutput(
			"ActiveState=failed\nResult=exit-code\nExecMainStatus=203\n",
		)
	})

	if pl.systemdAddonRuntimeReady(context.Background(), assignment, addonSupervisionSystemdTimer) {
		t.Fatal("failed oneshot must make a waiting timer not-ready so reconcile relabels")
	}
}

func TestSystemdAddonUnitStatusPrefersTimerHealthOverServiceActivity(t *testing.T) {
	got := systemdAddonUnitStatusWithReader(
		[]string{
			"serviceradar-scalibr-endpoint-inventory.service",
			"serviceradar-scalibr-endpoint-inventory.timer",
		},
		func(unit string) systemdUnitStatus {
			if strings.HasSuffix(unit, ".service") {
				return systemdUnitStatus{state: agentaddon.StateRunning, pid: 1234}
			}

			return systemdUnitStatus{
				state:     agentaddon.StateUnhealthy,
				lastError: "systemd timer has no finite next trigger",
			}
		},
	)
	if got.state != agentaddon.StateUnhealthy {
		t.Fatalf("timer health was masked by backing service: %#v", got)
	}
}

func TestSystemdAddonUnitStatusPreservesBackingServiceFailure(t *testing.T) {
	units := []string{
		"serviceradar-scalibr-endpoint-inventory.service",
		"serviceradar-scalibr-endpoint-inventory.timer",
	}

	failed := systemdAddonUnitStatusWithReader(units, func(unit string) systemdUnitStatus {
		if strings.HasSuffix(unit, ".service") {
			return systemdUnitStatus{state: agentaddon.StateUnhealthy, lastError: "systemd unit failed"}
		}

		return systemdUnitStatus{state: agentaddon.StateRunning}
	})
	if failed.state != agentaddon.StateUnhealthy || failed.lastError == "" {
		t.Fatalf("healthy timer hid failed backing service: %#v", failed)
	}

	idle := systemdAddonUnitStatusWithReader(units, func(unit string) systemdUnitStatus {
		if strings.HasSuffix(unit, ".service") {
			return systemdUnitStatus{state: agentaddon.StateStopped}
		}

		return systemdUnitStatus{state: agentaddon.StateRunning}
	})
	if idle.state != agentaddon.StateRunning {
		t.Fatalf("inactive oneshot service made healthy timer unhealthy: %#v", idle)
	}
}

func TestParseSystemdUnitStatusOutputReportsStartLimitAsCircuitOpen(t *testing.T) {
	got := parseSystemdUnitStatusOutputForUnit(
		"serviceradar-netprobe.service",
		"ActiveState=failed\nResult=start-limit-hit\nExecMainStatus=1\nNRestarts=5\n",
	)
	if got.state != agentaddon.StateCircuitOpen {
		t.Fatalf("state = %q, want %q once systemd stopped restarting", got.state, agentaddon.StateCircuitOpen)
	}
	if !strings.Contains(got.lastError, "start limit") || !strings.Contains(got.lastError, "status=1") {
		t.Fatalf("lastError = %q, want the start-limit stop and the last exit status", got.lastError)
	}
	if got.restartCount != 5 {
		t.Fatalf("restartCount = %d, want 5", got.restartCount)
	}
}

// When netprobe's process is down, the agent's failed IPC dial is a symptom.
// The unit state says why, and is what the operator needs to see.
func TestNetprobeAddonStatusReportsTheUnitWhenTheProcessIsDown(t *testing.T) {
	pl := newNetprobeStatusPushLoop(t, true)
	runtimeRoot := stageNetprobeCurrent(t, "1.2.5")
	sidecars := []*proto.SidecarStatus{{
		Name:      "netprobe",
		State:     string(sidecar.StateUnhealthy),
		LastError: "dial netprobe socket: connect: no such file or directory",
	}}
	stubSystemdUnitStatus(t, pl, func(string) systemdUnitStatus {
		return systemdUnitStatus{
			state:        agentaddon.StateCircuitOpen,
			restartCount: 5,
			lastError:    "systemd stopped restarting the unit after hitting its start limit: status=1",
		}
	})

	got := pl.netprobeAddonStatus(runtimeRoot, sidecars)
	if got.GetState() != string(agentaddon.StateCircuitOpen) {
		t.Fatalf("state = %q, want %q", got.GetState(), agentaddon.StateCircuitOpen)
	}
	if !strings.Contains(got.GetLastError(), "start limit") {
		t.Fatalf("last_error = %q, want the unit's failure rather than the IPC dial error", got.GetLastError())
	}
}

// A degraded netprobe is running; the IPC state, with its reason, wins over a
// unit that is merely active.
func TestNetprobeAddonStatusCarriesDegradation(t *testing.T) {
	pl := newNetprobeStatusPushLoop(t, true)
	runtimeRoot := stageNetprobeCurrent(t, "1.2.6")
	const reason = "capture interface eth-test0 not present on this host (available: br-test0)"
	sidecars := []*proto.SidecarStatus{{
		Name:      "netprobe",
		State:     string(sidecar.StateDegraded),
		LastError: reason,
	}}
	stubSystemdUnitStatus(t, pl, func(string) systemdUnitStatus {
		return systemdUnitStatus{state: agentaddon.StateRunning, pid: 2468}
	})

	got := pl.netprobeAddonStatus(runtimeRoot, sidecars)
	if got.GetState() != string(agentaddon.StateDegraded) || got.GetLastError() != reason {
		t.Fatalf("status = %q / %q, want degraded with the netprobe reason", got.GetState(), got.GetLastError())
	}
	if !hasHealthyNetprobeSidecar(sidecars) {
		t.Fatal("a degraded netprobe is running and must keep its capabilities")
	}
}
