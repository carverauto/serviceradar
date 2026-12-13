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
	"net"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
	gproto "google.golang.org/protobuf/proto"
)

const (
	netprobeTestAddonID = "netprobe"
	netprobeTestUnit    = "serviceradar-netprobe.service"
)

var errAgentUpdaterUnavailable = errors.New("agent-updater unavailable")

var (
	errTestAgentStoppedAfterStaging = errors.New("agent stopped after staging")
	errTestUnknownUnit              = errors.New("unknown unit")
)

const refAddonInitialVersion = "1.0.0"
const testSystemdInactive = "inactive"

// stageSystemdAddonFixture builds a temp runtime root with
// <root>/addons/netprobe/versions/<v>/ dirs (each holding the named unit files) and points
// `current` -> versions/1.1.0, mirroring the post-stageAndCapability staging layout.
// Returns the runtime root to pass to reconcileStagedSystemdUnits.
func stageSystemdAddonFixture(t *testing.T, versions map[string][]string) string {
	t.Helper()

	runtimeRoot := t.TempDir()
	addonDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), netprobeTestAddonID)
	for version, units := range versions {
		versionDir := filepath.Join(addonDir, addonVersionsDir, version)
		if err := os.MkdirAll(versionDir, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", versionDir, err)
		}
		for _, unit := range units {
			if err := os.WriteFile(filepath.Join(versionDir, unit), []byte("[Unit]\n"), 0o644); err != nil {
				t.Fatalf("write unit %s: %v", unit, err)
			}
		}
	}
	if err := switchAddonCurrentSymlink(addonDir, filepath.Join(addonVersionsDir, "1.1.0")); err != nil {
		t.Fatalf("switch current symlink: %v", err)
	}

	return runtimeRoot
}

func newSystemdAddonPushLoop(t *testing.T) *PushLoop {
	t.Helper()

	return newTestPushLoop(t, &Server{config: &ServerConfig{}}, nil, 30*time.Second, logger.NewTestLogger())
}

func TestPreInstallFailureRestoresPreviousStateConfig(t *testing.T) {
	runtimeRoot := t.TempDir()
	root := resolveAddonArtifactRoot(runtimeRoot)
	tgz := makeAddonTarGz(t, map[string][]byte{
		"serviceradar-bumblebee-scan":       []byte("#!/bin/sh\nexit 0\n"),
		"bumblebee-scan.json":               []byte("{\n  \"mode\": \"v1\"\n}\n"),
		"serviceradar-bumblebee-scan.timer": []byte("[Timer]\nOnUnitActiveSec=6h\n"),
	})
	key := "addons/bumblebee/0.1.0"
	store := &fakeObjectStore{data: map[string][]byte{key: tgz}}
	if _, err := stageAddonArtifact(context.Background(), store, root, &proto.AddonAssignmentConfig{
		AddonId:           "bumblebee",
		Version:           "0.1.0",
		BinaryPath:        "/usr/local/lib/serviceradar/bin/serviceradar-bumblebee-scan",
		ArtifactObjectKey: key,
		ArtifactSha256:    sha256Hex(tgz),
	}, ""); err != nil {
		t.Fatal(err)
	}
	if err := applyStagedAddonRuntimeConfig(runtimeRoot, &proto.AddonAssignmentConfig{
		AddonId: "bumblebee",
		Version: "0.1.0",
	}); err != nil {
		t.Fatal(err)
	}

	v2 := makeAddonTarGz(t, map[string][]byte{
		"serviceradar-bumblebee-scan":       []byte("#!/bin/sh\nexit 0\n"),
		"bumblebee-scan.json":               []byte("{\n  \"mode\": \"v2\"\n}\n"),
		"serviceradar-bumblebee-scan.timer": []byte("[Timer]\nOnUnitActiveSec=6h\n"),
	})
	v2key := "addons/bumblebee/0.2.0"
	v2store := &fakeObjectStore{data: map[string][]byte{v2key: v2}}
	pl := newSystemdAddonPushLoop(t)
	installed := false
	disposition := pl.applySystemdAddonAtRoot(
		context.Background(),
		&proto.AddonAssignmentConfig{
			AddonId:           "bumblebee",
			Version:           "0.2.0",
			ArtifactSignature: "sig",
			ArtifactObjectKey: v2key,
			ArtifactSha256:    sha256Hex(v2),
			BinaryPath:        "/usr/local/lib/serviceradar/bin/serviceradar-bumblebee-scan",
		},
		addonDeliveryPushedArtifact,
		addonSupervisionSystemdService,
		time.Now(),
		runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		func(context.Context, *proto.AddonAssignmentConfig, string, time.Time) (string, addonDeliveryDisposition, error) {
			if _, err := stageAddonArtifact(context.Background(), v2store, root, &proto.AddonAssignmentConfig{
				AddonId:           "bumblebee",
				Version:           "0.2.0",
				BinaryPath:        "/usr/local/lib/serviceradar/bin/serviceradar-bumblebee-scan",
				ArtifactObjectKey: v2key,
				ArtifactSha256:    sha256Hex(v2),
			}, ""); err != nil {
				return "", addonDeliveryPermanentFailure, err
			}
			return "", addonDeliverySucceeded, nil
		},
		func(context.Context, AddonSystemdInstallRequest) error {
			installed = true
			return nil
		},
	)
	if disposition != addonDeliveryPermanentFailure {
		t.Fatalf("disposition = %v, want permanent failure for supervision unit contract mismatch", disposition)
	}
	if installed {
		t.Fatal("supervision mismatch reached install")
	}
	state := readJSONMap(t, filepath.Join(addonStateDir(runtimeRoot, "bumblebee"), "bumblebee-scan.json"))
	if state["mode"] != "v1" {
		t.Fatalf("pre-install failure left candidate state in place: %#v", state)
	}
}

func TestSystemdPermanentRefusalViaUpdaterExitCodeSuppressesRetriesUntilInputOrUpdaterChanges(t *testing.T) {
	runtimeRoot := t.TempDir()
	root := resolveAddonArtifactRoot(runtimeRoot)
	hitsFile := filepath.Join(t.TempDir(), "updater-hits")
	updaterPath := filepath.Join(t.TempDir(), "fake-agent-updater")
	// Opaque stderr proves classification uses subprocess exit code 78, never error-text matching.
	scriptV1 := "#!/bin/sh\nprintf 'x\\n' >> '" + hitsFile + "'\nprintf 'opaque refusal\\n' >&2\nexit 78\n"
	if err := os.WriteFile(updaterPath, []byte(scriptV1), 0o755); err != nil {
		t.Fatalf("write fake updater: %v", err)
	}

	stageVersion := func(version string) (string, string) {
		t.Helper()
		tgz := makeAddonTarGz(t, map[string][]byte{
			"serviceradar-bumblebee-scan": []byte("#!/bin/sh\nexit 0\n"),
			"bumblebee-scan.json":         []byte("{\n  \"mode\": \"v1\"\n}\n"),
			"serviceradar-bumblebee-scan.service": []byte(
				"[Service]\nExecStart=/var/lib/serviceradar/agent/addons/bumblebee/current/serviceradar-bumblebee-scan\n",
			),
		})
		key := "addons/bumblebee/" + version
		store := &fakeObjectStore{data: map[string][]byte{key: tgz}}
		sha := sha256Hex(tgz)
		if _, err := stageAddonArtifact(context.Background(), store, root, &proto.AddonAssignmentConfig{
			AddonId:           "bumblebee",
			Version:           version,
			BinaryPath:        "/var/lib/serviceradar/agent/addons/bumblebee/current/serviceradar-bumblebee-scan",
			ArtifactObjectKey: key,
			ArtifactSha256:    sha,
		}, ""); err != nil {
			t.Fatalf("stage %s: %v", version, err)
		}
		return key, sha
	}

	keyV1, shaV1 := stageVersion("0.1.6")
	pl := newSystemdAddonPushLoop(t)
	pl.systemdUpdaterPathOverride = updaterPath
	now := time.Now()
	assignment := &proto.AddonAssignmentConfig{
		AddonId:           "bumblebee",
		Enabled:           true,
		Version:           "0.1.6",
		Delivery:          addonDeliveryPushedArtifact,
		Supervision:       addonSupervisionSystemdService,
		ArtifactObjectKey: keyV1,
		ArtifactSha256:    shaV1,
		ArtifactSignature: "sig-v1",
		BinaryPath:        "/var/lib/serviceradar/agent/addons/bumblebee/current/serviceradar-bumblebee-scan",
		DownloadToken:     "ephemeral-token-1",
	}

	deliver := func(_ context.Context, a *proto.AddonAssignmentConfig, _ string, at time.Time) (string, addonDeliveryDisposition, error) {
		if pl.addonDeliveryInBackoff(a, at) {
			return "", addonDeliveryPermanentFailure, errAddonDeliveryBackoff
		}
		return filepath.Join(root, a.GetAddonId(), addonVersionsDir, a.GetVersion(), "serviceradar-bumblebee-scan"), addonDeliverySucceeded, nil
	}
	installViaSubprocess := func(ctx context.Context, req AddonSystemdInstallRequest) error {
		cmd, err := systemdInstallUpdaterArgs(req)
		if err != nil {
			return err
		}
		if err := runAgentUpdaterCommand(ctx, updaterPath, cmd.args...); err != nil {
			return fmt.Errorf("agent-updater systemd install failed: %w", err)
		}
		return nil
	}
	hitCount := func() int {
		data, err := os.ReadFile(hitsFile)
		if os.IsNotExist(err) {
			return 0
		}
		if err != nil {
			t.Fatalf("read hits: %v", err)
		}
		return len(data) / 2
	}

	// First attempt: exits 78 -> permanent failure, recorded for per-addon status.
	disp := pl.applySystemdAddonAtRoot(
		context.Background(),
		assignment,
		addonDeliveryPushedArtifact,
		addonSupervisionSystemdService,
		now,
		runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		deliver,
		installViaSubprocess,
	)
	if disp != addonDeliveryPermanentFailure {
		t.Fatalf("first disposition = %v, want permanent failure", disp)
	}
	if got := hitCount(); got != 1 {
		t.Fatalf("updater hits after first attempt = %d, want 1", got)
	}
	statuses := pl.addonDeliveryFailureStatuses(nil)
	if len(statuses) != 1 || statuses[0].GetName() != "addon:bumblebee" || statuses[0].GetApplyDisposition() != configSectionDispositionPermanent {
		t.Fatalf("per-addon failure status = %+v, want addon:bumblebee with permanent_failure", statuses)
	}

	// Second attempt 10 minutes later (past the 5-minute artifact backoff) with a rotated
	// DownloadToken: must STILL be suppressed without spawning the setuid updater again.
	assignmentRotatedToken := &proto.AddonAssignmentConfig{
		AddonId:           assignment.GetAddonId(),
		Enabled:           true,
		Version:           assignment.GetVersion(),
		Delivery:          assignment.GetDelivery(),
		Supervision:       assignment.GetSupervision(),
		ArtifactObjectKey: assignment.GetArtifactObjectKey(),
		ArtifactSha256:    assignment.GetArtifactSha256(),
		ArtifactSignature: assignment.GetArtifactSignature(),
		BinaryPath:        assignment.GetBinaryPath(),
		DownloadToken:     "ephemeral-token-2",
	}
	disp2 := pl.applySystemdAddonAtRoot(
		context.Background(),
		assignmentRotatedToken,
		addonDeliveryPushedArtifact,
		addonSupervisionSystemdService,
		now.Add(10*time.Minute),
		runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		deliver,
		installViaSubprocess,
	)
	if disp2 != addonDeliveryPermanentFailure {
		t.Fatalf("suppressed disposition = %v, want permanent failure", disp2)
	}
	if got := hitCount(); got != 1 {
		t.Fatalf("updater hits past 5m with unchanged assignment and updater = %d, want 1 (suppressed)", got)
	}

	// Replacing the package-owned updater binary on disk changes its stat identity and
	// must immediately retry even with the same assignment.
	scriptV2 := "#!/bin/sh\n# upgraded updater build\nprintf 'x\\n' >> '" + hitsFile + "'\nprintf 'still refused\\n' >&2\nexit 78\n"
	if err := os.WriteFile(updaterPath, []byte(scriptV2), 0o755); err != nil {
		t.Fatalf("rewrite fake updater: %v", err)
	}
	dispUpdaterChanged := pl.applySystemdAddonAtRoot(
		context.Background(),
		assignmentRotatedToken,
		addonDeliveryPushedArtifact,
		addonSupervisionSystemdService,
		now.Add(10*time.Minute+time.Second),
		runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		deliver,
		installViaSubprocess,
	)
	if dispUpdaterChanged != addonDeliveryPermanentFailure {
		t.Fatalf("disposition after updater replacement = %v, want permanent failure", dispUpdaterChanged)
	}
	if got := hitCount(); got != 2 {
		t.Fatalf("updater hits after updater binary changed on disk = %d, want 2", got)
	}

	// A replacement with identical bytes, size, and mtime is still a different executable
	// (new inode), and it must retry on the very next poll, inside the artifact backoff
	// window opened by the refusal one second earlier.
	priorInfo, err := os.Stat(updaterPath)
	if err != nil {
		t.Fatalf("stat fake updater: %v", err)
	}
	replacement := updaterPath + ".new"
	if err := os.WriteFile(replacement, []byte(scriptV2), 0o755); err != nil {
		t.Fatalf("write replacement updater: %v", err)
	}
	if err := os.Chtimes(replacement, priorInfo.ModTime(), priorInfo.ModTime()); err != nil {
		t.Fatalf("preserve replacement mtime: %v", err)
	}
	if err := os.Rename(replacement, updaterPath); err != nil {
		t.Fatalf("install replacement updater: %v", err)
	}
	_ = pl.applySystemdAddonAtRoot(
		context.Background(),
		assignmentRotatedToken,
		addonDeliveryPushedArtifact,
		addonSupervisionSystemdService,
		now.Add(10*time.Minute+2*time.Second),
		runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		deliver,
		installViaSubprocess,
	)
	if got := hitCount(); got != 3 {
		t.Fatalf("updater hits after same-size, same-mtime updater replacement = %d, want 3", got)
	}

	// Changing the assigned package version must immediately retry the updater.
	keyV2, shaV2 := stageVersion("0.1.8")
	assignmentUpgraded := &proto.AddonAssignmentConfig{
		AddonId:           "bumblebee",
		Enabled:           true,
		Version:           "0.1.8",
		Delivery:          addonDeliveryPushedArtifact,
		Supervision:       addonSupervisionSystemdService,
		ArtifactObjectKey: keyV2,
		ArtifactSha256:    shaV2,
		ArtifactSignature: "sig-v2",
		BinaryPath:        "/usr/lib/serviceradar/addons/bumblebee/current/serviceradar-bumblebee-scan",
	}
	_ = pl.applySystemdAddonAtRoot(
		context.Background(),
		assignmentUpgraded,
		addonDeliveryPushedArtifact,
		addonSupervisionSystemdService,
		now.Add(11*time.Minute),
		runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		deliver,
		installViaSubprocess,
	)
	if got := hitCount(); got != 4 {
		t.Fatalf("updater hits after version change = %d, want 4", got)
	}
}

func TestFailedSystemdActivationRestoresPreviousStateConfig(t *testing.T) {
	for _, tc := range []struct {
		name            string
		installErr      error
		wantDisposition addonDeliveryDisposition
		wantReported    string
	}{
		{
			name:            "updater unavailable is retried",
			installErr:      errAgentUpdaterUnavailable,
			wantDisposition: addonDeliveryTransientFailure,
		},
		{
			// The package-owned updater only changes with a host package upgrade, so
			// retrying cannot succeed. Deferring would hold every config version back.
			name: "updater missing a required flag is reported, not retried",
			installErr: fmt.Errorf("locate agent updater for systemd install: %w",
				fmt.Errorf("%w: --addon-version", errReleaseUpdaterFlagUnsupported)),
			wantDisposition: addonDeliveryPermanentFailure,
			wantReported:    "bumblebee: locate agent updater for systemd install: release updater does not support required flag: --addon-version",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			pl, disposition, runtimeRoot := applyBumblebeeUpgradeWithInstallError(t, tc.installErr)

			if disposition != tc.wantDisposition {
				t.Fatalf("disposition = %v, want %v", disposition, tc.wantDisposition)
			}
			got := ""
			var addonPermErr *addonAssignmentsPermanentError
			if permErr := pl.assignedAddonPermanentFailureError(); errors.As(permErr, &addonPermErr) {
				got = addonPermErr.summary
			}
			if got != tc.wantReported {
				t.Fatalf("reported failure = %q, want %q", got, tc.wantReported)
			}
			state := readJSONMap(t, filepath.Join(addonStateDir(runtimeRoot, "bumblebee"), "bumblebee-scan.json"))
			if state["mode"] != "v1" {
				t.Fatalf("failed activation left the new state config in place: %#v", state)
			}
		})
	}
}

// A first delivery interrupted after staging leaves an empty installed-unit
// record, so a restarted agent does not take the staged bundle for a legacy
// install and later tear down host units of the same names.
func TestInterruptedFirstStagingTracksNoUnits(t *testing.T) {
	runtimeRoot := t.TempDir()
	root := resolveAddonArtifactRoot(runtimeRoot)
	tgz := makeAddonTarGz(t, map[string][]byte{
		"serviceradar-ref": refAddonBinary(),
		refServiceUnit:     []byte("[Service]\nExecStart=/bin/true\n"),
	})
	a := &proto.AddonAssignmentConfig{
		AddonId:           "ref",
		Version:           "1.0.0",
		BinaryPath:        "/usr/local/lib/serviceradar/bin/serviceradar-ref",
		ArtifactObjectKey: "addons/ref/1.0.0",
		ArtifactSha256:    sha256Hex(tgz),
		ArtifactSignature: "sig",
		Supervision:       addonSupervisionSystemdService,
	}
	interrupted := errTestAgentStoppedAfterStaging
	pl := newSystemdAddonPushLoop(t)
	disposition := pl.applySystemdAddonAtRoot(context.Background(), a, addonDeliveryPushedArtifact, addonSupervisionSystemdService, time.Now(), runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		func(context.Context, *proto.AddonAssignmentConfig, string, time.Time) (string, addonDeliveryDisposition, error) {
			store := &fakeObjectStore{data: map[string][]byte{a.GetArtifactObjectKey(): tgz}}
			unsigned := &proto.AddonAssignmentConfig{
				AddonId:           a.GetAddonId(),
				Version:           a.GetVersion(),
				BinaryPath:        a.GetBinaryPath(),
				ArtifactObjectKey: a.GetArtifactObjectKey(),
				ArtifactSha256:    a.GetArtifactSha256(),
				Supervision:       a.GetSupervision(),
			}
			if _, err := stageAddonArtifact(context.Background(), store, root, unsigned, ""); err != nil {
				t.Fatalf("stage: %v", err)
			}
			return "", addonDeliveryTransientFailure, interrupted
		},
		func(context.Context, AddonSystemdInstallRequest) error {
			t.Fatal("install must not run after a failed delivery")
			return nil
		},
	)
	if disposition != addonDeliveryTransientFailure {
		t.Fatalf("interrupted activation = %v, want a transient failure", disposition)
	}
	if _, err := os.Stat(filepath.Join(root, "ref", addonCurrentLink, refServiceUnit)); err != nil {
		t.Fatalf("candidate unit not staged before the interruption: %v", err)
	}

	restarted := newSystemdAddonPushLoop(t)
	if failures, err := restarted.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("rehydration after restart = %v, %v", failures, err)
	}
	if units := restarted.systemdAddonTrackedUnits("ref"); len(units) != 0 {
		t.Fatalf("units tracked after an interrupted first staging = %v, want none", units)
	}
}

// applyBumblebeeUpgradeWithInstallError stages bumblebee 0.1.0 as the applied version,
// then applies 0.2.0 through a privileged install that fails with installErr.
func applyBumblebeeUpgradeWithInstallError(t *testing.T, installErr error) (*PushLoop, addonDeliveryDisposition, string) {
	t.Helper()

	runtimeRoot := t.TempDir()
	root := resolveAddonArtifactRoot(runtimeRoot)
	stage := func(version string, config []byte) {
		t.Helper()
		tgz := makeAddonTarGz(t, map[string][]byte{
			"serviceradar-bumblebee-scan":         []byte("#!/bin/sh\nexit 0\n"),
			"bumblebee-scan.json":                 config,
			"serviceradar-bumblebee-scan.service": []byte("[Service]\nExecStart=/bin/true\n"),
		})
		key := "addons/bumblebee/" + version
		store := &fakeObjectStore{data: map[string][]byte{key: tgz}}
		a := &proto.AddonAssignmentConfig{
			AddonId:           "bumblebee",
			Version:           version,
			BinaryPath:        "/usr/local/lib/serviceradar/bin/serviceradar-bumblebee-scan",
			ArtifactObjectKey: key,
			ArtifactSha256:    sha256Hex(tgz),
		}
		if _, err := stageAddonArtifact(context.Background(), store, root, a, ""); err != nil {
			t.Fatalf("stage %s: %v", version, err)
		}
	}
	stage("0.1.0", []byte("{\n  \"mode\": \"v1\"\n}\n"))
	if err := applyStagedAddonRuntimeConfig(runtimeRoot, &proto.AddonAssignmentConfig{
		AddonId: "bumblebee",
		Version: "0.1.0",
	}); err != nil {
		t.Fatal(err)
	}

	pl := newSystemdAddonPushLoop(t)
	a := &proto.AddonAssignmentConfig{
		AddonId:           "bumblebee",
		Version:           "0.2.0",
		ArtifactSignature: "sig",
		ConfigJson:        []byte(`{"mode":"v2"}`),
	}
	disposition := pl.applySystemdAddonAtRoot(
		context.Background(),
		a,
		addonDeliveryPushedArtifact,
		addonSupervisionSystemdService,
		time.Now(),
		runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		func(context.Context, *proto.AddonAssignmentConfig, string, time.Time) (string, addonDeliveryDisposition, error) {
			stage("0.2.0", []byte("{\n  \"mode\": \"v2\"\n}\n"))
			return "", addonDeliverySucceeded, nil
		},
		func(context.Context, AddonSystemdInstallRequest) error {
			return installErr
		},
	)

	return pl, disposition, runtimeRoot
}

func TestTimerActivationIsRequestedOnlyForANewVersion(t *testing.T) {
	timer := "serviceradar-netprobe.timer"
	for _, tc := range []struct {
		name, prior, supervision string
		wantFresh                bool
	}{
		{"upgrade", "versions/1.0.0", addonSupervisionSystemdTimer, true},
		{"first install", "", addonSupervisionSystemdTimer, true},
		{"same version failure", "versions/1.1.0", addonSupervisionSystemdTimer, false},
		{"service upgrade", "versions/1.0.0", addonSupervisionSystemdService, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			units := []string{netprobeTestUnit}
			if tc.supervision == addonSupervisionSystemdTimer {
				units = append(units, timer)
			}
			root := stageSystemdAddonFixture(t, map[string][]string{
				"1.0.0": units, "1.1.0": units,
			})
			assignment := &proto.AddonAssignmentConfig{
				AddonId: netprobeTestAddonID, Version: "1.1.0",
			}
			pl := newSystemdAddonPushLoop(t)
			called := false
			install := func(_ context.Context, req AddonSystemdInstallRequest) error {
				called = true
				if req.RunTimerNow != tc.wantFresh {
					t.Fatalf("fresh timer execution = %v, want %v", req.RunTimerNow, tc.wantFresh)
				}
				return nil
			}
			if err := pl.reconcileStagedSystemdUnits(context.Background(), assignment,
				tc.supervision, root, tc.prior, install); err != nil {
				t.Fatalf("candidate systemd activation failed: %v", err)
			}
			if !called {
				t.Fatal("candidate never reached the privileged install boundary")
			}
		})
	}
}

func currentAddonTarget(t *testing.T, runtimeRoot, addonID string) string {
	t.Helper()

	addonDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), addonID)
	target, ok := readAddonCurrentTarget(addonDir)
	if !ok {
		t.Fatalf("current symlink missing for %s", addonID)
	}

	return target
}

// §2.4: a failed unit install rolls `current` back to the prior version (no
// half-installed/running-but-incapable add-on left behind).
func TestReconcileStagedSystemdUnitsRollsBackOnInstallFailure(t *testing.T) {
	const id = "netprobe"

	prior := filepath.Join(addonVersionsDir, "1.0.0")
	runtimeRoot := stageSystemdAddonFixture(t, map[string][]string{
		"1.0.0": {netprobeTestUnit},
		"1.1.0": {netprobeTestUnit},
	})

	pl := newSystemdAddonPushLoop(t)
	installAttempted := false
	failingInstall := func(_ context.Context, req AddonSystemdInstallRequest) error {
		installAttempted = true
		if err := req.beforeInvoke(); err != nil {
			return err
		}
		return errAgentUpdaterUnavailable
	}

	err := pl.reconcileStagedSystemdUnits(
		context.Background(),
		&proto.AddonAssignmentConfig{AddonId: id},
		addonSupervisionSystemdService,
		runtimeRoot,
		prior,
		failingInstall,
	)
	if !errors.Is(err, errAgentUpdaterUnavailable) {
		t.Fatalf("reconcile error = %v, want errAgentUpdaterUnavailable", err)
	}

	if !installAttempted {
		t.Fatal("expected an install attempt before the failure")
	}
	if got := currentAddonTarget(t, runtimeRoot, id); got != prior {
		t.Fatalf("current = %q, want rollback to %q", got, prior)
	}
	if units := pl.systemdAddonTrackedUnits(id); len(units) == 0 {
		t.Fatal("an install of unknown outcome dropped the units it may have installed")
	}
}

// stageRefInstallation lays out version 1.0.0 of the "ref" add-on with the
// given unit files as current, as an agent without an installed-unit record
// left it, and returns the runtime root.
func stageRefInstallation(t *testing.T, units ...string) string {
	t.Helper()
	runtimeRoot := t.TempDir()
	addonDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), "ref")
	installedDir := filepath.Join(addonDir, addonVersionsDir, "1.0.0")
	if err := os.MkdirAll(installedDir, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, unit := range units {
		if err := os.WriteFile(filepath.Join(installedDir, unit), []byte("[Unit]\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := switchAddonCurrentSymlink(addonDir, filepath.Join(addonVersionsDir, "1.0.0")); err != nil {
		t.Fatal(err)
	}
	return runtimeRoot
}

// stageCompletedRefInstallation stages the reference add-on as an agent that
// predates the installed-unit record leaves a completed activation: the
// staged units, the activation record naming them, and the same units
// installed on the host.
func stageCompletedRefInstallation(t *testing.T, unitDir string, units ...string) string {
	t.Helper()
	runtimeRoot := stageRefInstallation(t, units...)
	versionDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), "ref", addonVersionsDir, "1.0.0")
	if err := writeAddonSystemdActivationMetadata(versionDir, addonSystemdActivationMetadata{
		AddonID: "ref", Version: "1.0.0", Units: units,
	}); err != nil {
		t.Fatal(err)
	}
	for _, unit := range units {
		installHostUnit(t, unitDir, unit, "[Unit]\n")
	}
	return runtimeRoot
}

// A legacy activation record proves ownership only of a unit the host still
// runs from the staged bundle: a unit since replaced on the host by a
// different install stays tentative, and an unreadable record is retried
// without recording anything.
func TestLegacyActivationRecordNeedsMatchingHostUnit(t *testing.T) {
	pl := newSystemdAddonPushLoop(t)
	runtimeRoot := stageCompletedRefInstallation(t, pl.addonHost.unitDir, refServiceUnit, refTimerUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	installHostUnit(t, pl.addonHost.unitDir, refTimerUnit, "[Timer]\nOnCalendar=hourly\n")

	inv, err := establishAddonSystemdUnits(pl.addonHost.unitDir, root, "ref")
	if err != nil {
		t.Fatalf("establish = %v", err)
	}
	if !slices.Equal(inv.Owned, []string{refServiceUnit}) || !slices.Equal(inv.Tentative, []string{refTimerUnit}) {
		t.Fatalf("inventory = %+v, want %s owned and %s tentative", inv, refServiceUnit, refTimerUnit)
	}

	unreadable := stageRefInstallation(t, refServiceUnit)
	unreadableRoot := resolveAddonArtifactRoot(unreadable)
	versionDir := filepath.Join(unreadableRoot, "ref", addonVersionsDir, "1.0.0")
	if err := os.WriteFile(filepath.Join(versionDir, addonSystemdActivationMetaFile), []byte("{"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := establishAddonSystemdUnits(pl.addonHost.unitDir, unreadableRoot, "ref"); err == nil {
		t.Fatal("establish with a malformed activation record succeeded, want a retryable error")
	}
	if _, err := os.Stat(addonInstalledUnitsPath(unreadableRoot, "ref")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("inventory recorded from a malformed activation record: %v", err)
	}
}

// A unit whose ownership marker names another add-on is left in place even
// when this add-on's record owns it, and drops out of this add-on's record.
func TestTeardownLeavesUnitMarkedByAnotherAddon(t *testing.T) {
	pl := newSystemdAddonPushLoop(t)
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	if err := writeAddonUnitInventory(root, "ref", addonUnitInventory{Owned: []string{refServiceUnit, refTimerUnit}}); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(pl.addonHost.unitDir, refServiceUnit+".d")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	if err := os.WriteFile(filepath.Join(dir, "serviceradar-addon-owner"), []byte("another-addon\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	installHostUnit(t, pl.addonHost.unitDir, refServiceUnit, "[Service]\n")

	if failures, err := pl.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("rehydration = %v, %v", failures, err)
	}
	if units := pl.systemdAddonUnits("ref"); !slices.Equal(units, []string{refTimerUnit}) {
		t.Fatalf("units reported installed = %v, want only %s", units, refTimerUnit)
	}
	if snapshot := pl.systemdAddonSnapshot(); !slices.Equal(snapshot["ref"], []string{refTimerUnit}) {
		t.Fatalf("installed snapshot = %v, want only %s for ref", snapshot, refTimerUnit)
	}
	if got, want := disableAndRecordTeardown(pl, runtimeRoot), []string{refTimerUnit}; !slices.Equal(got, want) {
		t.Fatalf("units uninstalled = %v, want %v", got, want)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); len(units) != 0 {
		t.Fatalf("units tracked after teardown = %v, want none", units)
	}
}

// A unit whose ownership marker is incomplete, as an interrupted write leaves
// it, names no owner: teardown neither removes it nor forgets it.
func TestTeardownKeepsUnitWithIncompleteMarkerUnresolved(t *testing.T) {
	pl := newSystemdAddonPushLoop(t)
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	if err := writeAddonUnitInventory(root, "ref", addonUnitInventory{Owned: []string{refServiceUnit}}); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(pl.addonHost.unitDir, refServiceUnit+".d")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	if err := os.WriteFile(filepath.Join(dir, "serviceradar-addon-owner"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	installHostUnit(t, pl.addonHost.unitDir, refServiceUnit, "[Service]\n")

	if failures, err := pl.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("rehydration = %v, %v", failures, err)
	}
	var uninstalled []string
	pl.addonHost.uninstall = func(_ context.Context, units []string) error {
		uninstalled = append(uninstalled, units...)
		return nil
	}
	failures := pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot)
	if len(uninstalled) != 0 {
		t.Fatalf("units uninstalled = %v, want none", uninstalled)
	}
	if !strings.Contains(failures["ref"], "unresolved unit "+refServiceUnit+":") {
		t.Fatalf("disable status = %q, want %s reported unresolved", failures["ref"], refServiceUnit)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); !slices.Equal(units, []string{refServiceUnit}) {
		t.Fatalf("units tracked = %v, want %s kept", units, refServiceUnit)
	}
}

// An install of a unit another add-on owns, by its ownership marker or, for an
// unmarked unit, by its installed-unit record, is refused before the updater
// runs. The refusal is retried, and the install proceeds once the other
// add-on releases the unit.
func TestInstallRefusesUnitOwnedByAnotherAddon(t *testing.T) {
	for _, owned := range []string{"marker", "record"} {
		t.Run(owned, func(t *testing.T) {
			pl := newSystemdAddonPushLoop(t)
			runtimeRoot := stageRefInstallation(t, refServiceUnit)
			root := resolveAddonArtifactRoot(runtimeRoot)
			var release func()
			if owned == "marker" {
				dir := writeTestOwnerMarker(t, pl.addonHost.unitDir, refServiceUnit, "another-addon")
				release = func() { _ = os.RemoveAll(dir) }
			} else {
				writeTestUnitInventory(t, root, "another-addon", addonUnitInventory{Tentative: []string{refServiceUnit}})
				release = func() { writeTestUnitInventory(t, root, "another-addon", addonUnitInventory{}) }
			}
			installs := 0
			install := func(context.Context, AddonSystemdInstallRequest) error {
				installs++
				return nil
			}
			err := pl.reconcileStagedSystemdUnits(context.Background(), &proto.AddonAssignmentConfig{AddonId: "ref", Version: "1.0.0"},
				addonSupervisionSystemdService, runtimeRoot, "", install)
			if !errors.Is(err, ErrAddonSystemdUnitOwnedElsewhere) || IsPermanentAddonInstallError(err) {
				t.Fatalf("reconcile = %v, want a retryable ownership refusal", err)
			}
			if installs != 0 {
				t.Fatal("the updater ran for a unit another add-on owns")
			}
			if units := pl.systemdAddonTrackedUnits("ref"); len(units) != 0 {
				t.Fatalf("units tracked after the refusal = %v, want none", units)
			}

			release()
			if err := switchAddonCurrentSymlink(filepath.Join(root, "ref"), filepath.Join(addonVersionsDir, "1.0.0")); err != nil {
				t.Fatalf("restage: %v", err)
			}
			if err := pl.reconcileStagedSystemdUnits(context.Background(), &proto.AddonAssignmentConfig{AddonId: "ref", Version: "1.0.0"},
				addonSupervisionSystemdService, runtimeRoot, "", install); err != nil {
				t.Fatalf("reconcile once the unit is released = %v, want success", err)
			}
			if installs != 1 {
				t.Fatalf("updater runs once the unit is released = %d, want 1", installs)
			}
		})
	}
}

// Another add-on's record that cannot be read leaves an unmarked unit's owner
// unknown: the install is refused, and retried, until the record is readable.
func TestUnreadableOwnershipRecordIsRetried(t *testing.T) {
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	recordPath := addonInstalledUnitsPath(root, "another-addon")
	if err := os.MkdirAll(filepath.Dir(recordPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(recordPath, []byte("{"), 0o644); err != nil {
		t.Fatal(err)
	}
	pl := newSystemdAddonPushLoop(t)
	installs := 0
	install := func(context.Context, AddonSystemdInstallRequest) error {
		installs++
		return nil
	}
	err := pl.reconcileStagedSystemdUnits(context.Background(), &proto.AddonAssignmentConfig{AddonId: "ref", Version: "1.0.0"},
		addonSupervisionSystemdService, runtimeRoot, "", install)
	if err == nil || IsPermanentAddonInstallError(err) || installs != 0 {
		t.Fatalf("reconcile = %v after %d updater runs, want a retryable refusal", err, installs)
	}

	writeTestUnitInventory(t, root, "another-addon", addonUnitInventory{})
	if err := switchAddonCurrentSymlink(filepath.Join(root, "ref"), filepath.Join(addonVersionsDir, "1.0.0")); err != nil {
		t.Fatalf("restage: %v", err)
	}
	if err := pl.reconcileStagedSystemdUnits(context.Background(), &proto.AddonAssignmentConfig{AddonId: "ref", Version: "1.0.0"},
		addonSupervisionSystemdService, runtimeRoot, "", install); err != nil || installs != 1 {
		t.Fatalf("reconcile once the record is readable = %v after %d updater runs, want one install", err, installs)
	}
}

// A complete ownership marker naming the installing add-on decides the owner:
// another add-on's record of the same unit, such as one left by interrupted
// staging, does not veto the install.
func TestOwnerMarkerOverridesAnotherAddonsRecord(t *testing.T) {
	pl := newSystemdAddonPushLoop(t)
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	writeTestOwnerMarker(t, pl.addonHost.unitDir, refServiceUnit, "ref")
	writeTestUnitInventory(t, root, "another-addon", addonUnitInventory{Tentative: []string{refServiceUnit}})
	installs := 0
	install := func(context.Context, AddonSystemdInstallRequest) error {
		installs++
		return nil
	}
	if err := pl.reconcileStagedSystemdUnits(context.Background(), &proto.AddonAssignmentConfig{AddonId: "ref", Version: "1.0.0"},
		addonSupervisionSystemdService, runtimeRoot, "", install); err != nil || installs != 1 {
		t.Fatalf("reconcile = %v after %d updater runs, want one successful install", err, installs)
	}
}

func writeTestOwnerMarker(t *testing.T, unitDir, unit, owner string) string {
	t.Helper()
	dir := filepath.Join(unitDir, unit+".d")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	if err := os.WriteFile(filepath.Join(dir, "serviceradar-addon-owner"), []byte(owner+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

func writeTestUnitInventory(t *testing.T, root, id string, inv addonUnitInventory) {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(root, id), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := writeAddonUnitInventory(root, id, inv); err != nil {
		t.Fatal(err)
	}
}

// Units staged by an agent that predates the installed-unit record, with no
// activation record showing the install completed, may never have reached
// the host: disable removes none of them and reports each unresolved until
// systemd confirms it gone.
func TestInterruptedLegacyStagingIsNotOwned(t *testing.T) {
	runtimeRoot := stageRefInstallation(t, refTimerUnit, refServiceUnit)
	pl := newSystemdAddonPushLoop(t)
	if failures, err := pl.rehydrateSystemdAddonsFromRoot(resolveAddonArtifactRoot(runtimeRoot)); failures != nil || err != nil {
		t.Fatalf("startup rehydration = %v, %v", failures, err)
	}
	if units := pl.systemdAddonUnits("ref"); len(units) != 0 {
		t.Fatalf("installed units = %v, want none confirmed", units)
	}
	var uninstalled []string
	pl.addonHost.uninstall = func(_ context.Context, units []string) error {
		uninstalled = append(uninstalled, units...)
		return nil
	}
	failures := pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot)
	if len(uninstalled) != 0 {
		t.Fatalf("units uninstalled = %v, want none", uninstalled)
	}
	for _, unit := range []string{refServiceUnit, refTimerUnit} {
		if !strings.Contains(failures["ref"], "unresolved unit "+unit+":") {
			t.Fatalf("disable status = %q, want %s reported unresolved", failures["ref"], unit)
		}
	}
}

// An install the updater refuses permanently changes nothing on the host, so
// the add-on's units are not tracked as installed.
func TestRefusedFirstInstallTracksNoUnits(t *testing.T) {
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	pl := newSystemdAddonPushLoop(t)
	refuse := func(context.Context, AddonSystemdInstallRequest) error { return ErrAgentUpdaterPermanentRefusal }
	if err := pl.reconcileStagedSystemdUnits(context.Background(), &proto.AddonAssignmentConfig{AddonId: "ref", Version: "1.0.0"},
		addonSupervisionSystemdService, runtimeRoot, "", refuse); !errors.Is(err, ErrAgentUpdaterPermanentRefusal) {
		t.Fatalf("reconcile = %v, want the refusal", err)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); len(units) != 0 {
		t.Fatalf("units tracked after a refused install = %v, want none", units)
	}
	restarted := newSystemdAddonPushLoop(t)
	if failures, err := restarted.rehydrateSystemdAddonsFromRoot(resolveAddonArtifactRoot(runtimeRoot)); failures != nil || err != nil {
		t.Fatalf("rehydration after restart = %v, %v", failures, err)
	}
	if units := restarted.systemdAddonTrackedUnits("ref"); len(units) != 0 {
		t.Fatalf("units tracked after a refused install and a restart = %v, want none", units)
	}
}

// A refused install whose record cannot be restored is not reported as a
// permanent refusal: the candidate's units stay tracked and the transition is
// retried until the refusal can be reported. The retry then leaves no claim on
// a unit the host confirms absent, so another add-on can take it.
func TestRefusedInstallRetriesUnwrittenInventory(t *testing.T) {
	pl := newSystemdAddonPushLoop(t)
	if os.Geteuid() == 0 {
		t.Skip("directory permissions do not bind root")
	}
	pl.addonHost.activeState = func(string) (string, error) { return testSystemdInactive, nil }
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	addonDir := filepath.Join(root, "ref")
	readOnly := true
	refuse := func(_ context.Context, req AddonSystemdInstallRequest) error {
		if err := req.beforeInvoke(); err != nil {
			return err
		}
		if readOnly {
			if err := os.Chmod(addonDir, 0o555); err != nil {
				t.Fatal(err)
			}
		}
		return ErrAgentUpdaterPermanentRefusal
	}
	t.Cleanup(func() { _ = os.Chmod(addonDir, 0o755) })
	assignment := &proto.AddonAssignmentConfig{AddonId: "ref", Version: "1.0.0"}
	err := pl.reconcileStagedSystemdUnits(context.Background(), assignment, addonSupervisionSystemdService, runtimeRoot, "", refuse)
	if err == nil || IsPermanentAddonInstallError(err) {
		t.Fatalf("reconcile = %v, want a retryable error", err)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); !slices.Equal(units, []string{refServiceUnit}) {
		t.Fatalf("units tracked = %v, want the candidate's kept until the record is restored", units)
	}

	if err := os.Chmod(addonDir, 0o755); err != nil {
		t.Fatal(err)
	}
	readOnly = false
	if err := pl.reconcileStagedSystemdUnits(context.Background(), assignment, addonSupervisionSystemdService, runtimeRoot, "", refuse); !errors.Is(err, ErrAgentUpdaterPermanentRefusal) {
		t.Fatalf("retried reconcile = %v, want the refusal", err)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); len(units) != 0 {
		t.Fatalf("units tracked after the reported refusal = %v, want none", units)
	}
	if recorded, err := readRefAddonInstalledUnits(root); err != nil || len(recorded) != 0 {
		t.Fatalf("recorded units after the reported refusal = %v (%v), want none", recorded, err)
	}
}

// A tentative unit in another add-on's record blocks an install only while the
// host cannot confirm the unit absent.
func TestTentativeClaimYieldsOnceUnitIsConfirmedAbsent(t *testing.T) {
	pl := newSystemdAddonPushLoop(t)
	root := resolveAddonArtifactRoot(stageRefInstallation(t))
	if err := writeAddonUnitInventory(root, "ref", addonUnitInventory{Tentative: []string{refServiceUnit}}); err != nil {
		t.Fatal(err)
	}
	if err := pl.refuseUnitsOwnedElsewhere(root, "other-addon", []string{refServiceUnit}); !errors.Is(err, ErrAddonSystemdUnitOwnedElsewhere) {
		t.Fatalf("claim with an unknown unit state = %v, want a refusal", err)
	}
	pl.addonHost.activeState = func(string) (string, error) { return testSystemdInactive, nil }
	if err := pl.refuseUnitsOwnedElsewhere(root, "other-addon", []string{refServiceUnit}); err != nil {
		t.Fatalf("claim on an absent unit = %v, want none", err)
	}
	installHostUnit(t, pl.addonHost.unitDir, refServiceUnit, "[Unit]\n")
	if err := pl.refuseUnitsOwnedElsewhere(root, "other-addon", []string{refServiceUnit}); !errors.Is(err, ErrAddonSystemdUnitOwnedElsewhere) {
		t.Fatalf("claim on an installed unit = %v, want a refusal", err)
	}
}

// Checking a unit against another add-on's record asks systemd only about that
// unit, not about the record's unrelated tentative units.
func TestOwnershipCheckProbesOnlyRequestedUnits(t *testing.T) {
	pl := newSystemdAddonPushLoop(t)
	root := resolveAddonArtifactRoot(stageRefInstallation(t))
	writeTestUnitInventory(t, root, "ref", addonUnitInventory{Tentative: []string{refServiceUnit, refWorkerUnit}})
	var probed []string
	pl.addonHost.activeState = func(unit string) (string, error) {
		probed = append(probed, unit)
		return testSystemdInactive, nil
	}
	if err := pl.refuseUnitsOwnedElsewhere(root, "other-addon", []string{refServiceUnit, refTimerUnit}); err != nil {
		t.Fatalf("claim on absent units = %v, want none", err)
	}
	if !slices.Equal(probed, []string{refServiceUnit}) {
		t.Fatalf("units probed = %v, want only %s", probed, refServiceUnit)
	}
}

// Teardown removes an owned unit, and a unit of unknown install outcome only
// when the updater's ownership marker names this add-on. A unit marked by
// another add-on is left to it. Any other such unit still on the host is
// neither removed nor forgotten: the disable reports it unresolved until its
// file and drop-ins are gone and systemd reports it stopped, and a unit
// already gone that way is simply dropped.
func TestTeardownLeavesUnresolvedUnitsRecorded(t *testing.T) {
	pl := newSystemdAddonPushLoop(t)
	const (
		otherUnit    = "serviceradar-ref-other.service"
		unmarkedUnit = "serviceradar-ref-unmarked.service"
		goneUnit     = "serviceradar-ref-gone.service"
	)
	states := map[string]string{goneUnit: testSystemdInactive, otherUnit: "active", unmarkedUnit: "active"}
	pl.addonHost.activeState = func(unit string) (string, error) {
		if state, ok := states[unit]; ok {
			return state, nil
		}
		return "", errTestUnknownUnit
	}
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	if err := writeAddonUnitInventory(root, "ref", addonUnitInventory{
		Owned:     []string{refTimerUnit},
		Tentative: []string{goneUnit, otherUnit, refWorkerUnit, unmarkedUnit},
	}); err != nil {
		t.Fatal(err)
	}
	for unit, owner := range map[string]string{refWorkerUnit: "ref", otherUnit: "another-addon", unmarkedUnit: ""} {
		installHostUnit(t, pl.addonHost.unitDir, unit, "[Service]\n")
		if owner != "" {
			writeTestOwnerMarker(t, pl.addonHost.unitDir, unit, owner)
		} else if err := os.MkdirAll(filepath.Join(pl.addonHost.unitDir, unit+".d"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if failures, err := pl.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("rehydration = %v, %v", failures, err)
	}
	var uninstalled []string
	pl.addonHost.uninstall = func(_ context.Context, units []string) error {
		uninstalled = append(uninstalled, units...)
		return nil
	}
	failures := pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot)
	slices.Sort(uninstalled)
	if want := []string{refWorkerUnit, refTimerUnit}; !slices.Equal(uninstalled, want) {
		t.Fatalf("units uninstalled = %v, want %v", uninstalled, want)
	}
	if _, err := os.Stat(filepath.Join(pl.addonHost.unitDir, otherUnit)); err != nil {
		t.Fatalf("unit marked by another add-on was touched: %v", err)
	}
	unresolved := []string{unmarkedUnit}
	for _, unit := range unresolved {
		if !strings.Contains(failures["ref"], "unresolved unit "+unit+": remove it on the host or reinstall") {
			t.Fatalf("disable status = %q, want %s reported unresolved", failures["ref"], unit)
		}
	}
	if recorded, err := readAddonUnitInventory(root, "ref"); err != nil || len(recorded.Owned) != 0 || !slices.Equal(recorded.Tentative, unresolved) {
		t.Fatalf("record after teardown = %+v (%v), want %v tentative", recorded, err, unresolved)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); !slices.Equal(units, unresolved) {
		t.Fatalf("units tracked after teardown = %v, want %v", units, unresolved)
	}

	disableReports := func(want ...string) {
		t.Helper()
		failures := pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot)
		for _, unit := range unresolved {
			reported := strings.Contains(failures["ref"], "unresolved unit "+unit+":")
			if reported != slices.Contains(want, unit) {
				t.Fatalf("disable status = %q, want unresolved %v", failures["ref"], want)
			}
		}
		if strings.Contains(failures["ref"], otherUnit) {
			t.Fatalf("disable status = %q, want %s left to its owner", failures["ref"], otherUnit)
		}
		if units := pl.systemdAddonTrackedUnits("ref"); !slices.Equal(units, want) {
			t.Fatalf("units tracked = %v, want %v", units, want)
		}
	}
	for _, unit := range unresolved {
		if err := os.Remove(filepath.Join(pl.addonHost.unitDir, unit)); err != nil {
			t.Fatal(err)
		}
	}
	disableReports(unresolved...)
	for _, unit := range unresolved {
		if err := os.RemoveAll(filepath.Join(pl.addonHost.unitDir, unit+".d")); err != nil {
			t.Fatal(err)
		}
	}
	disableReports(unresolved...)
	states[unmarkedUnit] = testSystemdInactive
	uninstalled = nil
	if failures := pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot); failures["ref"] != "" {
		t.Fatalf("disable status once the units are gone = %q, want none", failures["ref"])
	}
	if len(uninstalled) != 0 {
		t.Fatalf("units uninstalled once resolved = %v, want none", uninstalled)
	}
	if recorded, err := readRefAddonInstalledUnits(root); err != nil || len(recorded) != 0 {
		t.Fatalf("recorded units once resolved = %v (%v), want none", recorded, err)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); len(units) != 0 {
		t.Fatalf("units tracked once resolved = %v, want none", units)
	}
}

// An add-on ID that is not a single safe path segment is refused permanently
// before anything is created for it, so no inventory lands outside the root.
func TestUnsafeAddonIDIsRefusedBeforeAnyWrite(t *testing.T) {
	runtimeRoot := t.TempDir()
	root := resolveAddonArtifactRoot(runtimeRoot)
	pl := newSystemdAddonPushLoop(t)
	disposition := pl.applySystemdAddonAtRoot(context.Background(),
		&proto.AddonAssignmentConfig{AddonId: "../escaped", Version: "1.0.0", ArtifactSignature: "sig"},
		addonDeliveryPushedArtifact, addonSupervisionSystemdService, time.Now(), runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		func(context.Context, *proto.AddonAssignmentConfig, string, time.Time) (string, addonDeliveryDisposition, error) {
			t.Fatal("an unsafe add-on ID must not be delivered")
			return "", addonDeliverySucceeded, nil
		},
		func(context.Context, AddonSystemdInstallRequest) error {
			t.Fatal("an unsafe add-on ID must not be installed")
			return nil
		},
	)
	if disposition != addonDeliveryPermanentFailure {
		t.Fatalf("disposition = %v, want a permanent refusal", disposition)
	}
	if _, err := os.Lstat(filepath.Join(filepath.Dir(root), "escaped")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("a directory was created outside the staging root: %v", err)
	}
}

// The updater refuses an add-on ID carrying a line break or other control
// character before it writes anything for it.
func TestInstallRefusesControlCharactersInAddonID(t *testing.T) {
	for _, id := range []string{"ref\nExecStart=/bin/sh", "ref\x00", "ref\r"} {
		if _, err := validateAddonSystemdInstallRequest(AddonSystemdInstallRequest{AddonID: id, Units: []string{refServiceUnit}}); !errors.Is(err, ErrAddonUnsafePath) {
			t.Fatalf("validate(%q) = %v, want ErrAddonUnsafePath", id, err)
		}
	}
}

// A refusal drops only the refused candidate's own units: a unit the updater
// installed earlier and one from an earlier attempt of unknown outcome stay
// recorded across a restart, and the candidate's unit is not adopted.
func TestRefusalKeepsEarlierUnits(t *testing.T) {
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	if err := writeAddonUnitInventory(root, "ref", addonUnitInventory{
		Owned: []string{refTimerUnit}, Tentative: []string{refWorkerUnit},
	}); err != nil {
		t.Fatal(err)
	}
	pl := newSystemdAddonPushLoop(t)
	refuse := func(_ context.Context, req AddonSystemdInstallRequest) error {
		if err := req.beforeInvoke(); err != nil {
			return err
		}
		return ErrAgentUpdaterPermanentRefusal
	}
	if err := pl.reconcileStagedSystemdUnits(context.Background(), &proto.AddonAssignmentConfig{AddonId: "ref", Version: "1.0.0"},
		addonSupervisionSystemdService, runtimeRoot, "", refuse); !errors.Is(err, ErrAgentUpdaterPermanentRefusal) {
		t.Fatalf("reconcile = %v, want the refusal", err)
	}
	want := []string{refWorkerUnit, refTimerUnit}
	if units := pl.systemdAddonTrackedUnits("ref"); !slices.Equal(units, want) {
		t.Fatalf("tracked units = %v, want %v", units, want)
	}
	restarted := newSystemdAddonPushLoop(t)
	if failures, err := restarted.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("rehydration after restart = %v, %v", failures, err)
	}
	if units := restarted.systemdAddonTrackedUnits("ref"); !slices.Equal(units, want) {
		t.Fatalf("units tracked after a restart = %v, want %v", units, want)
	}
}

// An install that fails before the updater is invoked changed nothing on the
// host, so the candidate's units are neither recorded nor tracked and a later
// disable cannot tear down a same-named unit the add-on never installed.
func TestPreflightFailureRecordsNoUnits(t *testing.T) {
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	unitDir := t.TempDir()
	missingUpdater := filepath.Join(t.TempDir(), "agent-updater")
	install := func(ctx context.Context, req AddonSystemdInstallRequest) error {
		return runSystemdInstallViaUpdater(ctx, req, unitDir, missingUpdater)
	}
	pl := newSystemdAddonPushLoop(t)
	if err := pl.reconcileStagedSystemdUnits(context.Background(), &proto.AddonAssignmentConfig{AddonId: "ref", Version: "1.0.0"},
		addonSupervisionSystemdService, runtimeRoot, "", install); err == nil {
		t.Fatal("reconcile succeeded without an updater")
	}
	if units := pl.systemdAddonTrackedUnits("ref"); len(units) != 0 {
		t.Fatalf("units tracked after a preflight failure = %v, want none", units)
	}
	if recorded, err := readRefAddonInstalledUnits(root); err != nil || len(recorded) != 0 {
		t.Fatalf("recorded units after a preflight failure = %v (%v), want none", recorded, err)
	}
}

// A confirmed teardown whose empty record cannot be written keeps the add-on
// tracked and reports it, so the disable is not acknowledged.
func TestDisableRetriesUnwrittenRemovalRecord(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("directory permissions do not bind root")
	}
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	if err := writeAddonUnitInventory(root, "ref", addonUnitInventory{Owned: []string{refServiceUnit}}); err != nil {
		t.Fatal(err)
	}
	pl := newSystemdAddonPushLoop(t)
	if failures, err := pl.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("startup rehydration = %v, %v", failures, err)
	}
	addonDir := filepath.Join(root, "ref")
	if err := os.Chmod(addonDir, 0o555); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(addonDir, 0o755) })
	var removed []string
	pl.addonHost.uninstall = func(_ context.Context, units []string) error {
		removed = append(removed, units...)
		return nil
	}
	if failures := pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot); failures["ref"] == "" {
		t.Fatalf("failures = %v, want the add-on reported", failures)
	}
	if !slices.Equal(removed, []string{refServiceUnit}) {
		t.Fatalf("units torn down = %v, want the installed unit before its record is written", removed)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); !slices.Equal(units, []string{refServiceUnit}) {
		t.Fatalf("units tracked = %v, want them kept until the removal is recorded", units)
	}

	if err := os.Chmod(addonDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if failures := pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot); len(failures) != 0 {
		t.Fatalf("failures once the record is writable = %v, want none", failures)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); len(units) != 0 {
		t.Fatalf("units tracked after the recorded removal = %v, want none", units)
	}
	if recorded, err := readRefAddonInstalledUnits(root); err != nil || len(recorded) != 0 {
		t.Fatalf("recorded units after the removal = %v (%v), want none", recorded, err)
	}
}

// A present record identifies the installed units even when the staged bundle
// cannot be read, so a disable after a restart still tears them down.
func TestRecordedUnitsDoNotDependOnStaging(t *testing.T) {
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	if err := writeAddonUnitInventory(root, "ref", addonUnitInventory{Owned: []string{refServiceUnit, refTimerUnit}}); err != nil {
		t.Fatal(err)
	}
	current := filepath.Join(root, "ref", addonCurrentLink)
	if err := os.Remove(current); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(current, []byte("not a directory"), 0o644); err != nil {
		t.Fatal(err)
	}
	restarted := newSystemdAddonPushLoop(t)
	if failures, err := restarted.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("rehydration = %v, %v", failures, err)
	}
	if got, want := disableAndRecordTeardown(restarted, runtimeRoot), []string{refServiceUnit, refTimerUnit}; !slices.Equal(got, want) {
		t.Fatalf("units uninstalled = %v, want %v", got, want)
	}
}

// A confirmed teardown stays recorded: neither a restarted agent nor a later
// status read in the same process tracks the removed units again from the
// bundle still staged.
func TestConfirmedDisableIsNotRediscoveredFromStaging(t *testing.T) {
	pl := newSystemdAddonPushLoop(t)
	runtimeRoot := stageCompletedRefInstallation(t, pl.addonHost.unitDir, refTimerUnit, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	if failures, err := pl.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("startup rehydration = %v, %v", failures, err)
	}
	if got, want := disableAndRecordTeardown(pl, runtimeRoot), []string{refServiceUnit, refTimerUnit}; !slices.Equal(got, want) {
		t.Fatalf("units uninstalled on disable = %v, want %v", got, want)
	}
	if statuses := pl.systemdAddonStatuses(runtimeRoot, nil); len(statuses) != 0 {
		t.Fatalf("status after a confirmed disable = %v, want none", statuses)
	}

	restarted := newSystemdAddonPushLoop(t)
	restarted.addonHost.unitDir = pl.addonHost.unitDir
	if failures, err := restarted.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("rehydration after restart = %v, %v", failures, err)
	}
	if got := disableAndRecordTeardown(restarted, runtimeRoot); len(got) != 0 {
		t.Fatalf("restarted agent tore down %v again after a confirmed disable", got)
	}
}

// §2.4: a freshly-staged bundle with no systemd units rolls back without attempting an
// install.
func TestReconcileStagedSystemdUnitsRollsBackWhenNoUnits(t *testing.T) {
	const id = "netprobe"

	prior := filepath.Join(addonVersionsDir, "1.0.0")
	runtimeRoot := stageSystemdAddonFixture(t, map[string][]string{
		"1.0.0": {netprobeTestUnit},
		"1.1.0": {}, // staged version ships no units
	})

	pl := newSystemdAddonPushLoop(t)
	install := func(_ context.Context, _ AddonSystemdInstallRequest) error {
		t.Error("install must not run when the staged bundle has no units")
		return nil
	}

	err := pl.reconcileStagedSystemdUnits(
		context.Background(),
		&proto.AddonAssignmentConfig{AddonId: id},
		addonSupervisionSystemdService,
		runtimeRoot,
		prior,
		install,
	)
	if !errors.Is(err, ErrAddonSystemdNoUnitsDiscovered) {
		t.Fatalf("reconcile error = %v, want ErrAddonSystemdNoUnitsDiscovered", err)
	}

	if got := currentAddonTarget(t, runtimeRoot, id); got != prior {
		t.Fatalf("current = %q, want rollback to %q", got, prior)
	}
}

// A successful install keeps `current` on the new version and records the installed
// units (no rollback).
func TestReconcileStagedSystemdUnitsSuccess(t *testing.T) {
	const id = "netprobe"

	newTarget := filepath.Join(addonVersionsDir, "1.1.0")
	runtimeRoot := stageSystemdAddonFixture(t, map[string][]string{
		"1.0.0": {netprobeTestUnit},
		"1.1.0": {netprobeTestUnit},
	})

	pl := newSystemdAddonPushLoop(t)
	var gotUnits []string
	var gotEnable string
	okInstall := func(_ context.Context, req AddonSystemdInstallRequest) error {
		gotUnits = req.Units
		gotEnable = req.Enable
		return nil
	}

	err := pl.reconcileStagedSystemdUnits(
		context.Background(),
		&proto.AddonAssignmentConfig{
			AddonId:        id,
			Version:        "1.1.0",
			BinaryPath:     "/var/lib/serviceradar/agent/addons/netprobe/current/serviceradar-netprobe",
			ArtifactSha256: sha256Hex([]byte("netprobe-1.1.0")),
		},
		addonSupervisionSystemdService,
		runtimeRoot,
		filepath.Join(addonVersionsDir, "1.0.0"),
		okInstall,
	)
	if err != nil {
		t.Fatalf("reconcile failed: %v", err)
	}

	if len(gotUnits) != 1 || gotUnits[0] != netprobeTestUnit {
		t.Fatalf("install units = %v, want [%s]", gotUnits, netprobeTestUnit)
	}
	if gotEnable != netprobeTestUnit {
		t.Fatalf("enable = %q, want %s", gotEnable, netprobeTestUnit)
	}
	if cur := currentAddonTarget(t, runtimeRoot, id); cur != newTarget {
		t.Fatalf("current = %q, want it to stay on %q (no rollback)", cur, newTarget)
	}
	if units := pl.systemdAddonTrackedUnits(id); len(units) != 1 || units[0] != netprobeTestUnit {
		t.Fatalf("remembered units = %v, want [%s]", units, netprobeTestUnit)
	}
	if !systemdAddonActivationCurrent(
		filepath.Join(resolveAddonArtifactRoot(runtimeRoot), id, addonVersionsDir, "1.1.0"),
		"1.1.0",
		"serviceradar-netprobe",
		sha256Hex([]byte("netprobe-1.1.0")),
		"",
		"",
		[]string{netprobeTestUnit},
		nil,
	) {
		t.Fatal("expected successful systemd install to record durable activation metadata")
	}
}

func TestSystemdAddonAssignmentCurrentRequiresMatchingStageMetadataAndTrackedUnits(t *testing.T) {
	const id = "netprobe"

	payload := []byte("netprobe-binary")
	sha := sha256Hex(payload)
	runtimeRoot := stageSystemdAddonFixture(t, map[string][]string{
		"1.1.0": {netprobeTestUnit},
	})
	versionDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), id, addonVersionsDir, "1.1.0")
	if err := os.WriteFile(filepath.Join(versionDir, "serviceradar-netprobe"), payload, addonBinaryMode); err != nil {
		t.Fatalf("write binary: %v", err)
	}
	if err := os.WriteFile(StagedAddonArtifactPath(versionDir), payload, 0o644); err != nil {
		t.Fatalf("retain artifact: %v", err)
	}
	if err := writeAddonStageMetadata(versionDir, addonStageMetadata{
		AddonID:        id,
		Version:        "1.1.0",
		BinaryName:     "serviceradar-netprobe",
		ArtifactObject: "native-addons/netprobe/1.1.0/linux/amd64/netprobe.tar.gz",
		ArtifactSHA256: sha,
		Format:         addonStageWholeDirFormat,
	}); err != nil {
		t.Fatalf("write stage metadata: %v", err)
	}

	assignment := &proto.AddonAssignmentConfig{
		AddonId:           id,
		Version:           "1.1.0",
		BinaryPath:        "/var/lib/serviceradar/agent/addons/netprobe/current/serviceradar-netprobe",
		ArtifactObjectKey: "native-addons/netprobe/1.1.0/linux/amd64/netprobe.tar.gz",
		ArtifactSha256:    sha,
	}

	pl := newSystemdAddonPushLoop(t)
	if pl.systemdAddonAssignmentCurrent(assignment, runtimeRoot) {
		t.Fatal("assignment should not be current until systemd units are tracked")
	}

	pl.rememberSystemdAddon(id, addonUnitInventory{Owned: []string{netprobeTestUnit}})
	if pl.systemdAddonAssignmentCurrent(assignment, runtimeRoot) {
		t.Fatal("assignment should not be current until systemd activation metadata is recorded")
	}
	if err := writeAddonSystemdActivationMetadata(versionDir, addonSystemdActivationMetadata{
		AddonID:        id,
		Version:        "1.1.0",
		BinaryName:     "serviceradar-netprobe",
		ArtifactSHA256: sha,
		Units:          []string{netprobeTestUnit},
		Enable:         netprobeTestUnit,
	}); err != nil {
		t.Fatalf("write systemd activation metadata: %v", err)
	}
	if !pl.systemdAddonAssignmentCurrent(assignment, runtimeRoot) {
		t.Fatal("assignment should be current with matching stage metadata, activation metadata, and tracked units")
	}

	assignment.ConfigJson = []byte(`{"context_name":"default-cp3"}`)
	if pl.systemdAddonAssignmentCurrent(assignment, runtimeRoot) {
		t.Fatal("assignment with changed config must not be treated as current")
	}
	if err := writeAddonSystemdActivationMetadata(versionDir, addonSystemdActivationMetadata{
		AddonID:        id,
		Version:        "1.1.0",
		BinaryName:     "serviceradar-netprobe",
		ArtifactSHA256: sha,
		ConfigSHA256:   addonAssignmentConfigSHA256(assignment.GetConfigJson()),
		Units:          []string{netprobeTestUnit},
		Enable:         netprobeTestUnit,
	}); err != nil {
		t.Fatalf("write systemd activation metadata with config hash: %v", err)
	}
	if !pl.systemdAddonAssignmentCurrent(assignment, runtimeRoot) {
		t.Fatal("assignment should be current after matching config hash is recorded")
	}

	assignment.ArtifactSha256 = sha256Hex([]byte("different"))
	if pl.systemdAddonAssignmentCurrent(assignment, runtimeRoot) {
		t.Fatal("assignment with a different artifact sha must not be treated as current")
	}
}

func TestSystemdAddonRuntimeEndpointReadyRequiresNetprobeSocket(t *testing.T) {
	socketDir, err := os.MkdirTemp("/tmp", "sr-netprobe-")
	if err != nil {
		t.Fatalf("create short test socket directory: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(socketDir) })
	socketPath := filepath.Join(socketDir, "ipc.sock")
	if systemdAddonRuntimeEndpointReady(
		true,
		netprobeTestAddonID,
		addonSupervisionSystemdService,
		socketPath,
	) {
		t.Fatal("active netprobe with a missing IPC socket must be reconciled")
	}

	var listenConfig net.ListenConfig
	listener, err := listenConfig.Listen(context.Background(), "unix", socketPath)
	if err != nil {
		t.Fatalf("listen on test Unix socket: %v", err)
	}
	t.Cleanup(func() { _ = listener.Close() })

	if !systemdAddonRuntimeEndpointReady(
		true,
		netprobeTestAddonID,
		addonSupervisionSystemdService,
		socketPath,
	) {
		t.Fatal("active netprobe with its IPC socket should skip unchanged activation")
	}
}

// stageCurrentNetprobeAssignment stages netprobe 1.1.0 with its activation
// metadata, so the returned assignment is already current: an unchanged
// reconcile must decide from runtime state alone.
func stageCurrentNetprobeAssignment(t *testing.T) (string, string, *proto.AddonAssignmentConfig) {
	t.Helper()

	payload := []byte("netprobe-binary")
	sha := sha256Hex(payload)
	runtimeRoot := stageSystemdAddonFixture(t, map[string][]string{
		"1.1.0": {netprobeTestUnit},
	})
	versionDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), netprobeTestAddonID, addonVersionsDir, "1.1.0")
	if err := os.WriteFile(filepath.Join(versionDir, "serviceradar-netprobe"), payload, addonBinaryMode); err != nil {
		t.Fatalf("write binary: %v", err)
	}
	if err := os.WriteFile(StagedAddonArtifactPath(versionDir), payload, 0o644); err != nil {
		t.Fatalf("retain artifact: %v", err)
	}
	if err := writeAddonStageMetadata(versionDir, addonStageMetadata{
		AddonID:        netprobeTestAddonID,
		Version:        "1.1.0",
		BinaryName:     "serviceradar-netprobe",
		ArtifactObject: "native-addons/netprobe/1.1.0/linux/amd64/netprobe.tar.gz",
		ArtifactSHA256: sha,
		Format:         addonStageWholeDirFormat,
		Signature:      "test-signature",
	}); err != nil {
		t.Fatalf("write stage metadata: %v", err)
	}
	if err := writeAddonSystemdActivationMetadata(versionDir, addonSystemdActivationMetadata{
		AddonID:        netprobeTestAddonID,
		Version:        "1.1.0",
		BinaryName:     "serviceradar-netprobe",
		ArtifactSHA256: sha,
		Signature:      "test-signature",
		Units:          []string{netprobeTestUnit},
		Enable:         netprobeTestUnit,
	}); err != nil {
		t.Fatalf("write activation metadata: %v", err)
	}

	assignment := &proto.AddonAssignmentConfig{
		AddonId:           netprobeTestAddonID,
		Version:           "1.1.0",
		BinaryPath:        "/var/lib/serviceradar/agent/addons/netprobe/current/serviceradar-netprobe",
		ArtifactObjectKey: "native-addons/netprobe/1.1.0/linux/amd64/netprobe.tar.gz",
		ArtifactSha256:    sha,
		ArtifactSignature: "test-signature",
	}

	return runtimeRoot, versionDir, assignment
}

func TestApplySystemdAddonReconcilesCurrentNetprobeWhenIPCSocketMissing(t *testing.T) {
	runtimeRoot, versionDir, assignment := stageCurrentNetprobeAssignment(t)
	pl := newSystemdAddonPushLoop(t)
	pl.rememberSystemdAddon(netprobeTestAddonID, addonUnitInventory{Owned: []string{netprobeTestUnit}})
	if !pl.systemdAddonAssignmentCurrent(assignment, runtimeRoot) {
		t.Fatal("test fixture must be a current systemd assignment")
	}

	missingSocket := filepath.Join(t.TempDir(), "ipc.sock")
	deliveries := 0
	installs := 0
	disposition := pl.applySystemdAddonAtRoot(
		context.Background(),
		assignment,
		addonDeliveryPushedArtifact,
		addonSupervisionSystemdService,
		time.Now(),
		runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool {
			return systemdAddonRuntimeEndpointReady(
				true,
				netprobeTestAddonID,
				addonSupervisionSystemdService,
				missingSocket,
			)
		},
		func(context.Context, *proto.AddonAssignmentConfig, string, time.Time) (string, addonDeliveryDisposition, error) {
			deliveries++
			return filepath.Join(versionDir, "serviceradar-netprobe"), addonDeliverySucceeded, nil
		},
		func(context.Context, AddonSystemdInstallRequest) error {
			installs++
			return nil
		},
	)

	if disposition != addonDeliverySucceeded {
		t.Fatalf("apply disposition = %v, want success", disposition)
	}
	if deliveries != 1 || installs != 1 {
		t.Fatalf("deliveries = %d, installs = %d; missing IPC socket must reach reinstall", deliveries, installs)
	}
}

// Privileged artifact metadata (version, binary, digest, signature, artifact path)
// is passed to the root-owned updater so it can verify and materialize the runtime.
func TestReconcileStagedSystemdUnitsPassesArtifactMetadataToUpdater(t *testing.T) {
	const id = "netprobe"

	runtimeRoot := stageSystemdAddonFixture(t, map[string][]string{
		"1.1.0": {netprobeTestUnit},
	})

	pl := newSystemdAddonPushLoop(t)
	var gotReq AddonSystemdInstallRequest
	install := func(_ context.Context, req AddonSystemdInstallRequest) error {
		gotReq = req
		return nil
	}

	wantSHA := sha256Hex([]byte("netprobe-1.1.0"))
	wantSig := "test-sig"
	err := pl.reconcileStagedSystemdUnits(
		context.Background(),
		&proto.AddonAssignmentConfig{
			AddonId:           id,
			Version:           "1.1.0",
			ArtifactSha256:    wantSHA,
			ArtifactSignature: wantSig,
		},
		addonSupervisionSystemdService,
		runtimeRoot,
		"",
		install,
	)
	if err != nil {
		t.Fatalf("reconcile failed: %v", err)
	}

	if gotReq.AddonID != id {
		t.Fatalf("got AddonID = %q, want %q", gotReq.AddonID, id)
	}
	if gotReq.Version != "1.1.0" {
		t.Fatalf("got Version = %q, want 1.1.0", gotReq.Version)
	}
	if gotReq.ArtifactSHA256 != wantSHA {
		t.Fatalf("got ArtifactSHA256 = %q, want %q", gotReq.ArtifactSHA256, wantSHA)
	}
	if gotReq.Signature != wantSig {
		t.Fatalf("got Signature = %q, want %q", gotReq.Signature, wantSig)
	}
}

// A unit systemd stopped on its start limit stays stopped while the assignment
// is unchanged: reinstalling it every config cycle is what turned a
// deterministic startup failure into an endless restart loop. A changed
// assignment is the operator's fix and must reach the unit.
func TestApplySystemdAddonHoldsACircuitOpenUnitUntilTheAssignmentChanges(t *testing.T) {
	runtimeRoot, versionDir, assignment := stageCurrentNetprobeAssignment(t)
	pl := newSystemdAddonPushLoop(t)
	pl.rememberSystemdAddon(netprobeTestAddonID, addonUnitInventory{Owned: []string{netprobeTestUnit}})
	stubSystemdUnitStatus(t, pl, func(string) systemdUnitStatus {
		return systemdUnitStatus{state: agentaddon.StateCircuitOpen, lastError: "systemd start limit hit"}
	})

	readinessChecks := 0
	deliveries := 0
	installs := 0
	apply := func(a *proto.AddonAssignmentConfig) addonDeliveryDisposition {
		return pl.applySystemdAddonAtRoot(
			context.Background(),
			a,
			addonDeliveryPushedArtifact,
			addonSupervisionSystemdService,
			time.Now(),
			runtimeRoot,
			func(context.Context, *proto.AddonAssignmentConfig, string) bool {
				readinessChecks++
				return false
			},
			func(context.Context, *proto.AddonAssignmentConfig, string, time.Time) (string, addonDeliveryDisposition, error) {
				deliveries++
				return filepath.Join(versionDir, "serviceradar-netprobe"), addonDeliverySucceeded, nil
			},
			func(context.Context, AddonSystemdInstallRequest) error {
				installs++
				return nil
			},
		)
	}

	if got := apply(assignment); got != addonDeliverySucceeded {
		t.Fatalf("unchanged circuit-open apply disposition = %v, want success", got)
	}
	if deliveries != 0 || installs != 0 {
		t.Fatalf("deliveries = %d, installs = %d; an unchanged circuit-open unit must not be reinstalled", deliveries, installs)
	}
	if readinessChecks != 0 {
		t.Fatalf("readiness checks = %d; an unchanged circuit-open unit is held, not reconciled", readinessChecks)
	}

	changed, ok := gproto.Clone(assignment).(*proto.AddonAssignmentConfig)
	if !ok {
		t.Fatal("clone assignment")
	}
	changed.ConfigJson = []byte(`{"enabled":true,"capture_interfaces":["eth-test1"]}`)
	if got := apply(changed); got != addonDeliverySucceeded {
		t.Fatalf("changed assignment apply disposition = %v, want success", got)
	}
	if deliveries != 1 || installs != 1 {
		t.Fatalf("deliveries = %d, installs = %d; a changed assignment must reinstall the unit", deliveries, installs)
	}
}

const (
	refTimerUnit   = "serviceradar-ref.timer"
	refServiceUnit = "serviceradar-ref.service"
	refWorkerUnit  = "serviceradar-ref-worker.service"
)

func refAddonBinary() []byte { return []byte("#!/bin/sh\nexit 0\n") }

// activateRefSystemdAddon delivers a bundle as version 1.0.0 of the "ref"
// systemd-timer add-on and activates it with install.
func activateRefSystemdAddon(
	t *testing.T,
	pl *PushLoop,
	runtimeRoot string,
	files map[string][]byte,
	devices []string,
	install installUnitsFn,
) (*proto.AddonAssignmentConfig, addonDeliveryDisposition) {
	t.Helper()
	bundle := makeAddonTarGz(t, files)
	a := &proto.AddonAssignmentConfig{
		AddonId:           "ref",
		Version:           "1.0.0",
		ArtifactSignature: "sig",
		ArtifactObjectKey: "addons/ref/1.0.0",
		ArtifactSha256:    sha256Hex(bundle),
		BinaryPath:        "/usr/local/lib/serviceradar/bin/serviceradar-ref",
		Supervision:       addonSupervisionSystemdTimer,
		Devices:           devices,
	}
	store := &fakeObjectStore{data: map[string][]byte{a.GetArtifactObjectKey(): bundle}}
	return a, pl.applySystemdAddonAtRoot(
		context.Background(), a, addonDeliveryPushedArtifact, addonSupervisionSystemdTimer, time.Now(), runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		func(context.Context, *proto.AddonAssignmentConfig, string, time.Time) (string, addonDeliveryDisposition, error) {
			unsigned := gproto.Clone(a).(*proto.AddonAssignmentConfig)
			unsigned.ArtifactSignature = ""
			if _, err := stageAddonArtifact(context.Background(), store, resolveAddonArtifactRoot(runtimeRoot), unsigned, ""); err != nil {
				return "", addonDeliveryPermanentFailure, err
			}
			return "", addonDeliverySucceeded, nil
		},
		install,
	)
}

func installSucceeds(context.Context, AddonSystemdInstallRequest) error { return nil }

// disableAndRecordTeardown disables every add-on on pl and returns the units
// it asked the updater to remove, sorted.
// recordOwnedUnitsInRuntime records units as owned by id in the package's
// isolated runtime root, as a confirmed install leaves them.
func recordOwnedUnitsInRuntime(t *testing.T, runtimeRoot, id string, units ...string) {
	t.Helper()
	root := resolveAddonArtifactRoot(runtimeRoot)
	if err := os.MkdirAll(filepath.Join(root, id), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(filepath.Join(root, id)) })
	if err := writeAddonUnitInventory(root, id, addonUnitInventory{Owned: units}); err != nil {
		t.Fatal(err)
	}
}

func disableAndRecordTeardown(pl *PushLoop, runtimeRoot string) []string {
	var uninstalled []string
	pl.addonHost.uninstall = func(_ context.Context, units []string) error {
		uninstalled = append(uninstalled, units...)
		return nil
	}
	pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot)
	slices.Sort(uninstalled)
	return uninstalled
}

// A failed same-version replacement leaves no activation record behind, so
// reapplying the original assignment reinstalls it rather than trusting a
// grant the replacement may have changed, and a restarted agent still tears
// down every unit that may be installed.
func TestFailedSameVersionReplacementKeepsInstalledUnitsForTeardown(t *testing.T) {
	runtimeRoot := t.TempDir()
	root := resolveAddonArtifactRoot(runtimeRoot)

	first := newSystemdAddonPushLoop(t)
	original, got := activateRefSystemdAddon(t, first, runtimeRoot, map[string][]byte{
		"serviceradar-ref": refAddonBinary(),
		refTimerUnit:       []byte("[Timer]\nOnCalendar=hourly\n"),
		refServiceUnit:     []byte("[Service]\nExecStart=/bin/true\n"),
	}, nil, installSucceeds)
	if got != addonDeliverySucceeded {
		t.Fatalf("first activation = %v, want success", got)
	}
	versionDir := filepath.Join(root, "ref", addonVersionsDir, "1.0.0")
	recorded := func() bool {
		return systemdAddonActivationCurrent(versionDir, "1.0.0", "serviceradar-ref", original.GetArtifactSha256(),
			original.GetArtifactSignature(), addonAssignmentConfigSHA256(nil), []string{refServiceUnit, refTimerUnit}, nil)
	}
	if !recorded() {
		t.Fatal("the first activation was not recorded")
	}
	if _, got := activateRefSystemdAddon(t, first, runtimeRoot, map[string][]byte{
		"serviceradar-ref": refAddonBinary(),
		refTimerUnit:       []byte("[Timer]\nOnCalendar=daily\n"),
	}, []string{"/dev/tpmrm0"}, func(context.Context, AddonSystemdInstallRequest) error { return errTestUpdaterFailed }); got == addonDeliverySucceeded {
		t.Fatal("replacement activation succeeded despite the failed install")
	}
	if recorded() {
		t.Fatal("an activation record survived a failed replacement that may have changed the grant")
	}

	restarted := newSystemdAddonPushLoop(t)
	if failures, err := restarted.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("rehydration = %v, %v", failures, err)
	}
	if got, want := disableAndRecordTeardown(restarted, runtimeRoot), []string{refServiceUnit, refTimerUnit}; !slices.Equal(got, want) {
		t.Fatalf("units uninstalled after restart = %v, want %v", got, want)
	}
}

// An agent restarted after a same-version candidate is staged but before the
// updater installs it still tears down the installed bundle's units when the
// add-on is disabled, including a service the candidate renamed, however many
// candidates were staged meanwhile.
func TestRestartBeforeSameVersionInstallKeepsInstalledUnitsForTeardown(t *testing.T) {
	runtimeRoot := t.TempDir()
	root := resolveAddonArtifactRoot(runtimeRoot)
	if _, got := activateRefSystemdAddon(t, newSystemdAddonPushLoop(t), runtimeRoot, map[string][]byte{
		"serviceradar-ref": refAddonBinary(),
		refTimerUnit:       []byte("[Timer]\nOnCalendar=hourly\n"),
		refServiceUnit:     []byte("[Service]\nExecStart=/bin/true\n"),
	}, nil, installSucceeds); got != addonDeliverySucceeded {
		t.Fatalf("activation = %v, want success", got)
	}

	for _, calendar := range []string{"daily", "weekly"} {
		bundle := makeAddonTarGz(t, map[string][]byte{
			"serviceradar-ref": refAddonBinary(),
			refTimerUnit:       []byte("[Timer]\nOnCalendar=" + calendar + "\n"),
			refWorkerUnit:      []byte("[Service]\nExecStart=/bin/true\n"),
		})
		store := &fakeObjectStore{data: map[string][]byte{"addons/ref/1.0.0": bundle}}
		if _, err := stageAddonArtifact(context.Background(), store, root, &proto.AddonAssignmentConfig{
			AddonId:           "ref",
			Version:           "1.0.0",
			ArtifactObjectKey: "addons/ref/1.0.0",
			ArtifactSha256:    sha256Hex(bundle),
			BinaryPath:        "/usr/local/lib/serviceradar/bin/serviceradar-ref",
			Supervision:       addonSupervisionSystemdTimer,
		}, ""); err != nil {
			t.Fatalf("stage: %v", err)
		}
	}

	restarted := newSystemdAddonPushLoop(t)
	if failures, err := restarted.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("rehydration = %v, %v", failures, err)
	}
	if got, want := disableAndRecordTeardown(restarted, runtimeRoot), []string{refServiceUnit, refTimerUnit}; !slices.Equal(got, want) {
		t.Fatalf("units uninstalled after restart = %v, want %v", got, want)
	}
}

// When the updater cannot remove a unit a replacement dropped, the activation
// is not acknowledged and the unit stays tracked: an immediate disable still
// removes it, and the next activation retries the cleanup.
func TestFailedStaleUnitCleanupKeepsTheUnitTracked(t *testing.T) {
	for _, restart := range []bool{false, true} {
		t.Run(fmt.Sprintf("restart=%v", restart), func(t *testing.T) {
			runtimeRoot := t.TempDir()
			pl := newSystemdAddonPushLoop(t)
			if _, got := activateRefSystemdAddon(t, pl, runtimeRoot, map[string][]byte{
				"serviceradar-ref": refAddonBinary(),
				refTimerUnit:       []byte("[Timer]\nOnCalendar=hourly\n"),
				refServiceUnit:     []byte("[Service]\nExecStart=/bin/true\n"),
			}, nil, installSucceeds); got != addonDeliverySucceeded {
				t.Fatalf("activation = %v, want success", got)
			}

			replacement := map[string][]byte{
				"serviceradar-ref": refAddonBinary(),
				refTimerUnit:       []byte("[Timer]\nOnCalendar=daily\n"),
				refWorkerUnit:      []byte("[Service]\nExecStart=/bin/true\n"),
			}
			var cleanups [][]string
			pl.addonHost.uninstall = func(_ context.Context, units []string) error {
				cleanups = append(cleanups, units)
				return errTestUpdaterFailed
			}
			if _, got := activateRefSystemdAddon(t, pl, runtimeRoot, replacement, nil, installSucceeds); got == addonDeliverySucceeded {
				t.Fatal("replacement acknowledged although its stale unit was not removed")
			}
			if _, got := activateRefSystemdAddon(t, pl, runtimeRoot, replacement, nil, installSucceeds); got == addonDeliverySucceeded {
				t.Fatal("retried replacement acknowledged although its stale unit was not removed")
			}
			if want := [][]string{{refServiceUnit}, {refServiceUnit}}; !reflect.DeepEqual(cleanups, want) {
				t.Fatalf("stale-unit cleanups = %v, want %v", cleanups, want)
			}
			if got, want := pl.systemdAddonUnits("ref"), []string{refWorkerUnit, refServiceUnit, refTimerUnit}; !slices.Equal(got, want) {
				t.Fatalf("units reported installed = %v, want %v", got, want)
			}

			if restart {
				pl = newSystemdAddonPushLoop(t)
				if failures, err := pl.rehydrateSystemdAddonsFromRoot(resolveAddonArtifactRoot(runtimeRoot)); failures != nil || err != nil {
					t.Fatalf("rehydration = %v, %v", failures, err)
				}
			}
			if got, want := disableAndRecordTeardown(pl, runtimeRoot), []string{refWorkerUnit, refServiceUnit, refTimerUnit}; !slices.Equal(got, want) {
				t.Fatalf("units uninstalled on disable = %v, want %v", got, want)
			}
		})
	}
}

// An add-on installed by an agent that predates the installed-unit record
// keeps its units tracked across an upgrade: a restart after the first
// replacement is staged, but before it is installed, still tears down the
// service the replacement renamed and reports the version still installed.
func TestUpgradeFromAgentWithoutUnitRecordKeepsInstalledUnits(t *testing.T) {
	upgraded := newSystemdAddonPushLoop(t)
	runtimeRoot := stageCompletedRefInstallation(t, upgraded.addonHost.unitDir, refTimerUnit, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	installedDir := filepath.Join(resolvePrivilegedAddonRoot("", runtimeRoot), "ref")
	publishAddonVersion(t, installedDir, "1.0.0")
	if failures, err := upgraded.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("startup rehydration = %v, %v", failures, err)
	}

	bundle := makeAddonTarGz(t, map[string][]byte{
		"serviceradar-ref": refAddonBinary(),
		refTimerUnit:       []byte("[Timer]\nOnCalendar=daily\n"),
		refWorkerUnit:      []byte("[Service]\nExecStart=/bin/true\n"),
	})
	a := &proto.AddonAssignmentConfig{
		AddonId:           "ref",
		Version:           "2.0.0",
		ArtifactSignature: "sig",
		ArtifactObjectKey: "addons/ref/2.0.0",
		ArtifactSha256:    sha256Hex(bundle),
		BinaryPath:        "/usr/local/lib/serviceradar/bin/serviceradar-ref",
		Supervision:       addonSupervisionSystemdTimer,
	}
	store := &fakeObjectStore{data: map[string][]byte{a.GetArtifactObjectKey(): bundle}}
	interrupted := upgraded.applySystemdAddonAtRoot(
		context.Background(), a, addonDeliveryPushedArtifact, addonSupervisionSystemdTimer, time.Now(), runtimeRoot,
		func(context.Context, *proto.AddonAssignmentConfig, string) bool { return false },
		func(context.Context, *proto.AddonAssignmentConfig, string, time.Time) (string, addonDeliveryDisposition, error) {
			unsigned := gproto.Clone(a).(*proto.AddonAssignmentConfig)
			unsigned.ArtifactSignature = ""
			if _, err := stageAddonArtifact(context.Background(), store, root, unsigned, ""); err != nil {
				return "", addonDeliveryPermanentFailure, err
			}
			return "", addonDeliveryTransientFailure, errTestUpdaterFailed
		},
		func(context.Context, AddonSystemdInstallRequest) error {
			t.Fatal("the interrupted activation reached the updater")
			return nil
		},
	)
	if interrupted != addonDeliveryTransientFailure {
		t.Fatalf("interrupted activation = %v, want a transient failure", interrupted)
	}
	if _, err := os.Stat(filepath.Join(root, "ref", addonCurrentLink, refWorkerUnit)); err != nil {
		t.Fatalf("candidate unit not staged before the interruption: %v", err)
	}

	restarted := newSystemdAddonPushLoop(t)
	restarted.addonHost.unitDir = upgraded.addonHost.unitDir
	stubSystemdUnitStatus(t, restarted, func(string) systemdUnitStatus {
		return systemdUnitStatus{state: agentaddon.StateRunning, pid: 1357}
	})
	statuses := restarted.systemdAddonStatuses(runtimeRoot, nil)
	if len(statuses) != 1 || statuses[0].GetState() != string(agentaddon.StateRunning) || statuses[0].GetVersion() != refAddonInitialVersion {
		t.Fatalf("status after restart = %v, want the installed 1.0.0 running", statuses)
	}

	installs := 0
	err := restarted.reconcileStagedSystemdUnits(context.Background(), a, addonSupervisionSystemdTimer, runtimeRoot,
		filepath.Join(addonVersionsDir, "1.0.0"), func(context.Context, AddonSystemdInstallRequest) error {
			installs++
			if err := switchAddonCurrentSymlink(installedDir, filepath.Join(addonVersionsDir, "2.0.0")); err != nil {
				t.Fatal(err)
			}
			statuses := restarted.systemdAddonStatuses(runtimeRoot, nil)
			if len(statuses) != 1 || statuses[0].GetState() != string(agentaddon.StateRunning) || statuses[0].GetVersion() != "" {
				t.Errorf("status during an install = %v, want running with no version", statuses)
			}
			if err := switchAddonCurrentSymlink(installedDir, filepath.Join(addonVersionsDir, "1.0.0")); err != nil {
				t.Fatal(err)
			}
			return errTestUpdaterFailed
		})
	if !errors.Is(err, errTestUpdaterFailed) || installs != 1 {
		t.Fatalf("failing install = %v after %d updater runs, want one failed run", err, installs)
	}
	if statuses := restarted.systemdAddonStatuses(runtimeRoot, nil); len(statuses) != 1 || statuses[0].GetVersion() != refAddonInitialVersion {
		t.Fatalf("status after a rolled back install = %v, want 1.0.0", statuses)
	}

	if err := os.Remove(filepath.Join(installedDir, addonCurrentLink)); err != nil {
		t.Fatal(err)
	}
	if statuses := restarted.systemdAddonStatuses(runtimeRoot, nil); len(statuses) != 1 || statuses[0].GetVersion() != "" {
		t.Fatalf("status without an installed version link = %v, want no version", statuses)
	}
	if got, want := disableAndRecordTeardown(restarted, runtimeRoot), []string{refServiceUnit, refTimerUnit}; !slices.Equal(got, want) {
		t.Fatalf("units uninstalled after restart = %v, want %v", got, want)
	}
}

// When the installed-unit record cannot be read, the complete unit set is
// unknown, so disable removes nothing and keeps the record for a retry.
func TestUnreadableUnitRecordBlocksDisable(t *testing.T) {
	runtimeRoot := t.TempDir()
	recordPath := addonInstalledUnitsPath(resolveAddonArtifactRoot(runtimeRoot), "ref")
	if err := os.MkdirAll(filepath.Dir(recordPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(recordPath, []byte("not json"), 0o644); err != nil {
		t.Fatal(err)
	}
	pl := newSystemdAddonPushLoop(t)
	pl.rememberSystemdAddon("ref", addonUnitInventory{Owned: []string{refWorkerUnit}})
	if got := disableAndRecordTeardown(pl, runtimeRoot); len(got) != 0 {
		t.Fatalf("disable removed %v without the complete unit set", got)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); !slices.Equal(units, []string{refWorkerUnit}) {
		t.Fatalf("tracked units after a blocked disable = %v, want them kept", units)
	}
	if got, err := os.ReadFile(recordPath); err != nil || string(got) != "not json" {
		t.Fatalf("record after a blocked disable = %q (%v), want it kept", got, err)
	}
}

// A systemd add-on reassigned as a sidecar keeps the units its earlier,
// unrecorded installation left: once the sidecar bundle replaces current, a
// restarted agent still tears those units down.
func TestSupervisionChangeKeepsLegacySystemdUnits(t *testing.T) {
	pl := newSystemdAddonPushLoop(t)
	runtimeRoot := stageCompletedRefInstallation(t, pl.addonHost.unitDir, refTimerUnit, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	if failures, err := pl.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("startup rehydration = %v, %v", failures, err)
	}

	bundle := makeAddonTarGz(t, map[string][]byte{"serviceradar-ref": refAddonBinary()})
	store := &fakeObjectStore{data: map[string][]byte{"addons/ref/2.0.0": bundle}}
	if _, err := stageAddonArtifact(context.Background(), store, root, &proto.AddonAssignmentConfig{
		AddonId:           "ref",
		Version:           "2.0.0",
		ArtifactObjectKey: "addons/ref/2.0.0",
		ArtifactSha256:    sha256Hex(bundle),
		BinaryPath:        "/usr/local/lib/serviceradar/bin/serviceradar-ref",
		Supervision:       addonSupervisionAgentSidecar,
	}, ""); err != nil {
		t.Fatalf("stage sidecar: %v", err)
	}

	restarted := newSystemdAddonPushLoop(t)
	restarted.addonHost.unitDir = pl.addonHost.unitDir
	if failures, err := restarted.rehydrateSystemdAddonsFromRoot(root); failures != nil || err != nil {
		t.Fatalf("rehydration after restart = %v, %v", failures, err)
	}
	if got, want := disableAndRecordTeardown(restarted, runtimeRoot), []string{refServiceUnit, refTimerUnit}; !slices.Equal(got, want) {
		t.Fatalf("units uninstalled after restart = %v, want %v", got, want)
	}
}

// A disable that removed the service but failed on its timer leaves a waiting
// timer and an inactive service, which looks healthy between runs. Re-enabling
// the same assignment must reinstall the bundle.
func TestReenableAfterPartialDisableReinstalls(t *testing.T) {
	runtimeRoot := t.TempDir()
	pl := newSystemdAddonPushLoop(t)
	stubSystemdUnitStatus(t, pl, func(unit string) systemdUnitStatus {
		if unit == refTimerUnit {
			return systemdUnitStatus{state: agentaddon.StateRunning}
		}
		return systemdUnitStatus{state: agentaddon.StateStopped}
	})
	a, disposition := activateRefSystemdAddon(t, pl, runtimeRoot, map[string][]byte{
		"serviceradar-ref": refAddonBinary(),
		refTimerUnit:       []byte("[Timer]\nOnCalendar=daily\n"),
		refServiceUnit:     []byte("[Service]\nExecStart=/bin/true\n"),
	}, []string{"/dev/tpmrm0"}, installSucceeds)
	if disposition != addonDeliverySucceeded {
		t.Fatalf("activation = %v, want success", disposition)
	}
	versionDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), "ref", addonVersionsDir, "1.0.0")
	if err := writeAddonStageMetadata(versionDir, addonStageMetadata{
		AddonID:        "ref",
		Version:        "1.0.0",
		BinaryName:     "serviceradar-ref",
		ArtifactObject: a.GetArtifactObjectKey(),
		ArtifactSHA256: a.GetArtifactSha256(),
		Signature:      a.GetArtifactSignature(),
		Format:         addonStageWholeDirFormat,
	}); err != nil {
		t.Fatal(err)
	}

	installs := 0
	apply := func() addonDeliveryDisposition {
		return pl.applySystemdAddonAtRoot(
			context.Background(), a, addonDeliveryPushedArtifact, addonSupervisionSystemdTimer, time.Now(), runtimeRoot,
			pl.systemdAddonRuntimeReady,
			func(context.Context, *proto.AddonAssignmentConfig, string, time.Time) (string, addonDeliveryDisposition, error) {
				return "", addonDeliverySucceeded, nil
			},
			func(context.Context, AddonSystemdInstallRequest) error {
				installs++
				return nil
			},
		)
	}
	if got := apply(); got != addonDeliverySucceeded || installs != 0 {
		t.Fatalf("unchanged assignment = %v after %d installs, want no reinstall", got, installs)
	}

	pl.addonHost.uninstall = func(context.Context, []string) error { return errTestUpdaterFailed }
	if failures := pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot); failures["ref"] == "" {
		t.Fatalf("failures = %v, want the failed disable reported", failures)
	}
	if got := apply(); got != addonDeliverySucceeded || installs != 1 {
		t.Fatalf("re-enabled assignment = %v after %d installs, want one reinstall", got, installs)
	}
}

// A disable that cannot drop the activation record removes nothing and keeps
// the add-on for retry.
func TestDisableRetriesUnclearedActivationRecord(t *testing.T) {
	runtimeRoot := stageRefInstallation(t, refServiceUnit)
	root := resolveAddonArtifactRoot(runtimeRoot)
	if err := writeAddonUnitInventory(root, "ref", addonUnitInventory{Owned: []string{refServiceUnit}}); err != nil {
		t.Fatal(err)
	}
	recordPath := filepath.Join(root, "ref", addonCurrentLink, addonSystemdActivationMetaFile)
	if err := os.MkdirAll(filepath.Join(recordPath, "blocked"), 0o755); err != nil {
		t.Fatal(err)
	}
	pl := newSystemdAddonPushLoop(t)
	pl.rememberSystemdAddon("ref", addonUnitInventory{Owned: []string{refServiceUnit}})
	uninstalls := 0
	pl.addonHost.uninstall = func(context.Context, []string) error {
		uninstalls++
		return nil
	}
	if failures := pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot); failures["ref"] == "" || uninstalls != 0 {
		t.Fatalf("disable = %v after %d uninstalls, want it reported with nothing removed", failures, uninstalls)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); !slices.Equal(units, []string{refServiceUnit}) {
		t.Fatalf("tracked units = %v, want them kept", units)
	}
	if err := os.RemoveAll(recordPath); err != nil {
		t.Fatal(err)
	}
	if failures := pl.reconcileSystemdAddons(context.Background(), map[string]bool{}, runtimeRoot); len(failures) != 0 || uninstalls != 1 {
		t.Fatalf("retried disable = %v after %d uninstalls, want one successful removal", failures, uninstalls)
	}
}

// A disable whose teardown fails is not acknowledged: the configuration stays
// unapplied, naming the add-on and why, so the teardown is retried.
func TestFailedDisableIsNotAcknowledged(t *testing.T) {
	pl := newTestPushLoop(t, &Server{configDir: t.TempDir(), addonManager: &recordingAddonManager{}}, nil, 30*time.Second, logger.NewTestLogger())
	pl.systemdUnitsEstablished = true
	recordOwnedUnitsInRuntime(t, pl.addonHost.runtimeRoot, "ref", refServiceUnit)
	pl.rememberSystemdAddon("ref", addonUnitInventory{Owned: []string{refServiceUnit}})
	pl.addonHost.uninstall = func(context.Context, []string) error { return errTestUpdaterFailed }

	disposition, err := pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{{
		AddonId:     "ref",
		Version:     "1.0.0",
		Enabled:     false,
		Delivery:    addonDeliveryPushedArtifact,
		Supervision: addonSupervisionSystemdService,
	}})
	if disposition != addonDeliveryTransientFailure {
		t.Fatalf("disposition = %v (%v), want a transient failure that defers the acknowledgement", disposition, err)
	}
	var deferred *addonAssignmentsDeferredError
	if !errors.As(err, &deferred) || !slices.Contains(deferred.addonIDs, "ref") || !strings.Contains(deferred.reasons["ref"], errTestUpdaterFailed.Error()) {
		t.Fatalf("error = %#v, want the add-on named with its teardown failure", err)
	}
	if units := pl.systemdAddonTrackedUnits("ref"); !slices.Equal(units, []string{refServiceUnit}) {
		t.Fatalf("tracked units after a failed disable = %v, want them kept", units)
	}
}

// systemdAddonTrackedUnits returns every unit the push loop tracks for an
// add-on's teardown, owned or tentative.
func (p *PushLoop) systemdAddonTrackedUnits(id string) []string {
	p.systemdAddonsMu.Lock()
	defer p.systemdAddonsMu.Unlock()

	return p.installedSystemdAddons[id].all()
}

// readRefAddonInstalledUnits returns every unit the reference add-on's record
// names, owned or tentative.
func readRefAddonInstalledUnits(root string) ([]string, error) {
	inv, err := readAddonUnitInventory(root, "ref")
	if err != nil {
		return nil, err
	}
	return inv.all(), nil
}
