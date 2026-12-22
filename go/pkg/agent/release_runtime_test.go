package agent

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestActivateAndCompleteReleaseActivation(t *testing.T) {
	runtimeRoot := t.TempDir()
	versionsDir := filepath.Join(runtimeRoot, releaseVersionsDirName)

	// A long-lived host: the package seed, two releases that are no longer
	// needed, the running release, and the release being activated.
	for _, name := range []string{releaseSeedVersionDir, "1.2.1", "manual-20260101000000", "1.2.2", "1.2.3"} {
		dir := filepath.Join(versionsDir, name)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("MkdirAll(%q) error = %v", dir, err)
		}
		if err := os.WriteFile(filepath.Join(dir, "serviceradar-agent"), []byte("synthetic"), 0o755); err != nil {
			t.Fatalf("WriteFile(%q) error = %v", dir, err)
		}
	}
	// Files and symlinks in versions/ are operator notes or hand-made aliases.
	// They are not release directories and must survive a healthy activation.
	if err := os.WriteFile(filepath.Join(versionsDir, "release-notes.txt"), []byte("keep"), 0o644); err != nil {
		t.Fatalf("WriteFile(release-notes.txt) error = %v", err)
	}
	if err := os.Symlink("1.2.2", filepath.Join(versionsDir, "kept-link")); err != nil {
		t.Fatalf("Symlink(kept-link) error = %v", err)
	}
	addonBinary := filepath.Join(runtimeRoot, addonsDirName, "netprobe", addonVersionsDir, "0.1.0", "serviceradar-netprobe")
	if err := os.MkdirAll(filepath.Dir(addonBinary), 0o755); err != nil {
		t.Fatalf("MkdirAll(addon) error = %v", err)
	}
	if err := os.WriteFile(addonBinary, []byte("addon"), 0o755); err != nil {
		t.Fatalf("WriteFile(addon) error = %v", err)
	}
	if err := os.Symlink(filepath.Join(releaseVersionsDirName, "1.2.2"), filepath.Join(runtimeRoot, releaseCurrentLinkName)); err != nil {
		t.Fatalf("Symlink() error = %v", err)
	}
	beforeActivation := releaseVersionNames(t, versionsDir)

	if err := ActivateStagedRelease(ReleaseActivationConfig{
		RuntimeRoot:      runtimeRoot,
		Version:          "1.2.3",
		CommandID:        "41f97057-7385-4ed0-b64c-a03f61c93876",
		CommandType:      commandTypeAgentUpdate,
		RollbackDeadline: time.Minute,
	}); err != nil {
		t.Fatalf("ActivateStagedRelease() error = %v", err)
	}

	currentTarget, err := os.Readlink(filepath.Join(runtimeRoot, releaseCurrentLinkName))
	if err != nil {
		t.Fatalf("Readlink() error = %v", err)
	}
	if got, want := currentTarget, filepath.Join(releaseVersionsDirName, "1.2.3"); got != want {
		t.Fatalf("current target = %q, want %q", got, want)
	}
	// Prune waits until the activation is confirmed healthy. The rollback
	// deadline still has every previously staged release on disk.
	if got := releaseVersionNames(t, versionsDir); !reflect.DeepEqual(got, beforeActivation) {
		t.Fatalf("versions after activate = %v, want %v", got, beforeActivation)
	}

	completed, err := CompleteReleaseActivation(runtimeRoot, "9.9.9")
	if err != nil || completed {
		t.Fatalf("CompleteReleaseActivation(mismatched version) = %v, %v; want false, nil", completed, err)
	}
	if got := releaseVersionNames(t, versionsDir); !reflect.DeepEqual(got, beforeActivation) {
		t.Fatalf("versions after declined completion = %v, want %v", got, beforeActivation)
	}

	completed, err = CompleteReleaseActivation(runtimeRoot, "1.2.3")
	if err != nil {
		t.Fatalf("CompleteReleaseActivation() error = %v", err)
	}
	if !completed {
		t.Fatal("expected CompleteReleaseActivation() to report completion")
	}

	report, err := LoadReleaseActivationReport(runtimeRoot)
	if err != nil {
		t.Fatalf("LoadReleaseActivationReport() error = %v", err)
	}
	if !report.Success {
		t.Fatalf("expected success report, got %#v", report)
	}
	if report.Payload["status"] != "healthy" {
		t.Fatalf("expected healthy status, got %#v", report.Payload)
	}

	// Only the seed, the release it replaced (the rollback target), the running
	// release, and non-directories stay on disk.
	want := []string{"1.2.2", "1.2.3", "kept-link", "release-notes.txt", releaseSeedVersionDir}
	got := releaseVersionNames(t, versionsDir)
	t.Logf("versions after healthy completion: %v", got)
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("versions after completion = %v, want %v", got, want)
	}
	linkInfo, err := os.Lstat(filepath.Join(versionsDir, "kept-link"))
	if err != nil {
		t.Fatalf("Lstat(kept-link) error = %v", err)
	}
	if linkInfo.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("kept-link mode = %v, want a symlink", linkInfo.Mode())
	}
	notes, err := os.ReadFile(filepath.Join(versionsDir, "release-notes.txt"))
	if err != nil {
		t.Fatalf("ReadFile(release-notes.txt) error = %v", err)
	}
	if string(notes) != "keep" {
		t.Fatalf("release-notes.txt = %q, want keep", notes)
	}
	if _, err := os.Stat(addonBinary); err != nil {
		t.Fatalf("add-on version was removed with the agent releases: %v", err)
	}
}

func releaseVersionNames(t *testing.T, versionsDir string) []string {
	t.Helper()

	entries, err := os.ReadDir(versionsDir)
	if err != nil {
		t.Fatalf("ReadDir(%q) error = %v", versionsDir, err)
	}
	names := make([]string, 0, len(entries))
	for _, entry := range entries {
		names = append(names, entry.Name())
	}
	slices.Sort(names)
	return names
}

// The release an activation replaced may be reached through an alias in
// versions/. Pruning keeps the alias and the release it resolves to, so the
// rollback target never dangles; an unrelated release is still removed.
func TestCompleteReleaseActivationKeepsTheReleaseBehindARollbackAlias(t *testing.T) {
	runtimeRoot := t.TempDir()
	versionsDir := filepath.Join(runtimeRoot, releaseVersionsDirName)
	for _, name := range []string{releaseSeedVersionDir, "1.2.1", "1.2.2", "1.2.3"} {
		if err := os.MkdirAll(filepath.Join(versionsDir, name), 0o755); err != nil {
			t.Fatalf("MkdirAll(%q) error = %v", name, err)
		}
	}
	if err := os.Symlink("1.2.2", filepath.Join(versionsDir, "rollback-alias")); err != nil {
		t.Fatalf("Symlink(rollback-alias) error = %v", err)
	}
	if err := os.Symlink(filepath.Join(releaseVersionsDirName, "rollback-alias"), filepath.Join(runtimeRoot, releaseCurrentLinkName)); err != nil {
		t.Fatalf("Symlink(current) error = %v", err)
	}

	if err := activateStagedRelease(ReleaseActivationConfig{
		RuntimeRoot:      runtimeRoot,
		Version:          "1.2.3",
		CommandID:        "7c1b9a0e-4f2d-4d8a-9b6e-2a1f0c3d5e7b",
		CommandType:      commandTypeAgentUpdate,
		RollbackDeadline: time.Minute,
	}, nil); err != nil {
		t.Fatalf("activateStagedRelease() error = %v", err)
	}
	completed, err := CompleteReleaseActivation(runtimeRoot, "1.2.3")
	if err != nil || !completed {
		t.Fatalf("CompleteReleaseActivation() = %v, %v; want true, nil", completed, err)
	}

	want := []string{"1.2.2", "1.2.3", "rollback-alias", releaseSeedVersionDir}
	if got := releaseVersionNames(t, versionsDir); !reflect.DeepEqual(got, want) {
		t.Fatalf("versions after completion = %v, want %v", got, want)
	}
	if _, err := os.Stat(filepath.Join(versionsDir, "rollback-alias")); err != nil {
		t.Fatalf("rollback alias no longer resolves: %v", err)
	}
}

// A hand-made alias that is retained but does not resolve must stop pruning.
// Guessing would delete the releases still needed to repair the alias.
func TestCompleteReleaseActivationStopsPruningWhenRollbackAliasDangles(t *testing.T) {
	runtimeRoot := t.TempDir()
	versionsDir := filepath.Join(runtimeRoot, releaseVersionsDirName)
	for _, name := range []string{releaseSeedVersionDir, "1.2.1", "1.2.3"} {
		if err := os.MkdirAll(filepath.Join(versionsDir, name), 0o755); err != nil {
			t.Fatalf("MkdirAll(%q) error = %v", name, err)
		}
	}
	if err := os.Symlink("1.2.2", filepath.Join(versionsDir, "rollback-alias")); err != nil {
		t.Fatalf("Symlink(rollback-alias) error = %v", err)
	}
	if err := os.Symlink(filepath.Join(releaseVersionsDirName, "rollback-alias"), filepath.Join(runtimeRoot, releaseCurrentLinkName)); err != nil {
		t.Fatalf("Symlink(current) error = %v", err)
	}
	beforeCompletion := releaseVersionNames(t, versionsDir)

	if err := activateStagedRelease(ReleaseActivationConfig{
		RuntimeRoot:      runtimeRoot,
		Version:          "1.2.3",
		CommandID:        "a4e8c1d2-6b70-4f19-8c35-9d0e2f7a1b64",
		CommandType:      commandTypeAgentUpdate,
		RollbackDeadline: time.Minute,
	}, nil); err != nil {
		t.Fatalf("activateStagedRelease() error = %v", err)
	}
	completed, err := CompleteReleaseActivation(runtimeRoot, "1.2.3")
	if !completed {
		t.Fatal("CompleteReleaseActivation() completed = false, want true while reporting the prune failure")
	}
	if !errors.Is(err, errReleaseVersionPruneIncomplete) {
		t.Fatalf("CompleteReleaseActivation() error = %v, want prune incomplete", err)
	}
	if !strings.Contains(err.Error(), "rollback-alias") {
		t.Fatalf("CompleteReleaseActivation() error = %v, want the dangling alias name", err)
	}

	if got := releaseVersionNames(t, versionsDir); !reflect.DeepEqual(got, beforeCompletion) {
		t.Fatalf("versions after refused prune = %v, want %v", got, beforeCompletion)
	}
	if _, err := os.Lstat(filepath.Join(versionsDir, "rollback-alias")); err != nil {
		t.Fatalf("dangling rollback alias was removed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(runtimeRoot, releaseActivationState)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("activation state still present after completed activation: %v", err)
	}
	report, err := LoadReleaseActivationReport(runtimeRoot)
	if err != nil {
		t.Fatalf("LoadReleaseActivationReport() error = %v", err)
	}
	if report == nil || !report.Success || report.Payload["status"] != "healthy" {
		t.Fatalf("activation report = %#v, want a healthy success", report)
	}
}

func TestActivateStagedReleaseRunsHostMigrationBeforeSwitch(t *testing.T) {
	runtimeRoot := t.TempDir()
	seedTarget := filepath.Join(releaseVersionsDirName, releaseSeedVersionDir)
	for _, dir := range []string{
		filepath.Join(runtimeRoot, seedTarget),
		filepath.Join(runtimeRoot, releaseVersionsDirName, "1.2.3"),
	} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("MkdirAll(%q) error = %v", dir, err)
		}
	}
	currentPath := filepath.Join(runtimeRoot, releaseCurrentLinkName)
	if err := os.Symlink(seedTarget, currentPath); err != nil {
		t.Fatalf("Symlink() error = %v", err)
	}

	migrationErr := fmt.Errorf("daemon-reload failed: %w", os.ErrInvalid)
	err := activateStagedRelease(ReleaseActivationConfig{
		RuntimeRoot:      runtimeRoot,
		Version:          "1.2.3",
		CommandID:        "cb128844-d63b-4720-a22d-647e784e5ff8",
		CommandType:      commandTypeAgentUpdate,
		RollbackDeadline: time.Minute,
	}, func(gotRuntimeRoot string) error {
		if gotRuntimeRoot != runtimeRoot {
			t.Fatalf("migration runtime root = %q, want %q", gotRuntimeRoot, runtimeRoot)
		}
		currentTarget, readErr := os.Readlink(currentPath)
		if readErr != nil {
			t.Fatalf("Readlink() during migration error = %v", readErr)
		}
		if currentTarget != seedTarget {
			t.Fatalf("current target during migration = %q, want %q", currentTarget, seedTarget)
		}
		return migrationErr
	})
	if !errors.Is(err, migrationErr) {
		t.Fatalf("activateStagedRelease() error = %v, want migration error", err)
	}

	currentTarget, err := os.Readlink(currentPath)
	if err != nil {
		t.Fatalf("Readlink() after failed migration error = %v", err)
	}
	if currentTarget != seedTarget {
		t.Fatalf("current target after failed migration = %q, want %q", currentTarget, seedTarget)
	}
	if _, err := os.Stat(filepath.Join(runtimeRoot, releaseActivationState)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("activation state exists after failed migration: %v", err)
	}
}

func TestInstallAgentSharedRuntimeDropIn(t *testing.T) {
	unitDir := t.TempDir()
	var systemctlCalls [][]string

	err := installAgentSharedRuntimeDropIn(
		context.Background(),
		unitDir,
		func(_ context.Context, args ...string) error {
			systemctlCalls = append(systemctlCalls, append([]string(nil), args...))
			return nil
		},
	)
	if err != nil {
		t.Fatalf("installAgentSharedRuntimeDropIn() error = %v", err)
	}

	dropInPath := filepath.Join(unitDir, agentServiceUnitName+".d", agentSharedRuntimeDropInName)
	data, err := os.ReadFile(dropInPath)
	if err != nil {
		t.Fatalf("ReadFile(%q) error = %v", dropInPath, err)
	}
	assertAgentRuntimeDirectives(t, data)

	info, err := os.Stat(dropInPath)
	if err != nil {
		t.Fatalf("Stat(%q) error = %v", dropInPath, err)
	}
	if got, want := info.Mode().Perm(), os.FileMode(systemdUnitFileMode); got != want {
		t.Fatalf("drop-in mode = %o, want %o", got, want)
	}
	if want := [][]string{{"daemon-reload"}}; !reflect.DeepEqual(systemctlCalls, want) {
		t.Fatalf("systemctl calls = %#v, want %#v", systemctlCalls, want)
	}
}

func TestPackagedAgentSharedRuntimeDropInContract(t *testing.T) {
	path := filepath.Join(
		"..", "..", "..", "build", "packaging", "agent", "systemd", agentSharedRuntimeDropInName,
	)
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read packaged agent runtime drop-in: %v", err)
	}
	assertAgentRuntimeDirectives(t, data)
}

func TestRollbackReleaseActivationRestoresPreviousTarget(t *testing.T) {
	runtimeRoot := t.TempDir()
	seedDir := filepath.Join(runtimeRoot, releaseVersionsDirName, releaseSeedVersionDir)
	nextDir := filepath.Join(runtimeRoot, releaseVersionsDirName, "1.2.3")
	oldDir := filepath.Join(runtimeRoot, releaseVersionsDirName, "1.2.1")
	manualDir := filepath.Join(runtimeRoot, releaseVersionsDirName, "manual-20260101000000")
	notePath := filepath.Join(runtimeRoot, releaseVersionsDirName, "release-notes.txt")

	for _, dir := range []string{seedDir, nextDir, oldDir, manualDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("MkdirAll(%q) error = %v", dir, err)
		}
	}
	if err := os.WriteFile(notePath, []byte("keep"), 0o644); err != nil {
		t.Fatalf("WriteFile(release-notes.txt) error = %v", err)
	}
	if err := os.Symlink(filepath.Join(releaseVersionsDirName, releaseSeedVersionDir), filepath.Join(runtimeRoot, releaseCurrentLinkName)); err != nil {
		t.Fatalf("Symlink() error = %v", err)
	}

	if err := ActivateStagedRelease(ReleaseActivationConfig{
		RuntimeRoot:      runtimeRoot,
		Version:          "1.2.3",
		CommandID:        "cc5a27d3-2d7b-42e1-b2da-014f4b8684f4",
		CommandType:      commandTypeAgentUpdate,
		RollbackDeadline: time.Minute,
	}); err != nil {
		t.Fatalf("ActivateStagedRelease() error = %v", err)
	}

	rolledBack, err := RollbackReleaseActivation(runtimeRoot, "deadline exceeded")
	if err != nil {
		t.Fatalf("RollbackReleaseActivation() error = %v", err)
	}
	if !rolledBack {
		t.Fatal("expected rollback to occur")
	}

	currentTarget, err := os.Readlink(filepath.Join(runtimeRoot, releaseCurrentLinkName))
	if err != nil {
		t.Fatalf("Readlink() error = %v", err)
	}
	if got, want := currentTarget, filepath.Join(releaseVersionsDirName, releaseSeedVersionDir); got != want {
		t.Fatalf("current target = %q, want %q", got, want)
	}

	report, err := LoadReleaseActivationReport(runtimeRoot)
	if err != nil {
		t.Fatalf("LoadReleaseActivationReport() error = %v", err)
	}
	if report.Success {
		t.Fatalf("expected rollback report to be unsuccessful, got %#v", report)
	}
	if report.Payload["status"] != "rolled_back" {
		t.Fatalf("expected rolled_back status, got %#v", report.Payload)
	}

	// Rollback restores the symlink and leaves the version tree alone, including
	// releases that a later healthy activation would delete.
	remaining := releaseVersionNames(t, filepath.Join(runtimeRoot, releaseVersionsDirName))
	t.Logf("versions after rollback: %v", remaining)
	for _, path := range []string{seedDir, nextDir, oldDir, manualDir, notePath} {
		if _, err := os.Stat(path); err != nil {
			t.Fatalf("rollback removed %s: %v", path, err)
		}
	}
}

func TestActivateStagedReleaseRejectsUnsafeCurrentTarget(t *testing.T) {
	runtimeRoot := t.TempDir()
	nextDir := filepath.Join(runtimeRoot, releaseVersionsDirName, "1.2.3")

	if err := os.MkdirAll(nextDir, 0o755); err != nil {
		t.Fatalf("MkdirAll(%q) error = %v", nextDir, err)
	}
	if err := os.Symlink("/tmp/serviceradar-outside", filepath.Join(runtimeRoot, releaseCurrentLinkName)); err != nil {
		t.Fatalf("Symlink() error = %v", err)
	}

	err := ActivateStagedRelease(ReleaseActivationConfig{
		RuntimeRoot:      runtimeRoot,
		Version:          "1.2.3",
		CommandID:        "cbe886a2-a3be-4f02-b8f9-46f8627cff3f",
		CommandType:      commandTypeAgentUpdate,
		RollbackDeadline: time.Minute,
	})
	if !errors.Is(err, errReleaseSymlinkTargetInvalid) {
		t.Fatalf("expected errReleaseSymlinkTargetInvalid, got %v", err)
	}
}

func TestActivateStagedReleaseAcceptsAbsoluteCurrentTargetUnderRuntimeRoot(t *testing.T) {
	runtimeRoot := t.TempDir()
	seedDir := filepath.Join(runtimeRoot, releaseVersionsDirName, releaseSeedVersionDir)
	nextDir := filepath.Join(runtimeRoot, releaseVersionsDirName, "1.2.3")

	for _, dir := range []string{seedDir, nextDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("MkdirAll(%q) error = %v", dir, err)
		}
	}
	if err := os.Symlink(seedDir, filepath.Join(runtimeRoot, releaseCurrentLinkName)); err != nil {
		t.Fatalf("Symlink() error = %v", err)
	}

	if err := ActivateStagedRelease(ReleaseActivationConfig{
		RuntimeRoot:      runtimeRoot,
		Version:          "1.2.3",
		CommandID:        "cbe886a2-a3be-4f02-b8f9-46f8627cff3f",
		CommandType:      commandTypeAgentUpdate,
		RollbackDeadline: time.Minute,
	}); err != nil {
		t.Fatalf("ActivateStagedRelease() error = %v", err)
	}

	state, err := loadReleaseActivationState(runtimeRoot)
	if err != nil {
		t.Fatalf("loadReleaseActivationState() error = %v", err)
	}
	if state == nil {
		t.Fatal("expected activation state")
		return
	}
	if got, want := state.PreviousTarget, filepath.Join(releaseVersionsDirName, releaseSeedVersionDir); got != want {
		t.Fatalf("previous target = %q, want %q", got, want)
	}
}

func TestRollbackReleaseActivationRejectsUnsafePreviousTarget(t *testing.T) {
	runtimeRoot := t.TempDir()
	reportPath := filepath.Join(runtimeRoot, releaseActivationState)
	nextDir := filepath.Join(runtimeRoot, releaseVersionsDirName, "1.2.3")

	if err := os.MkdirAll(nextDir, 0o755); err != nil {
		t.Fatalf("MkdirAll(%q) error = %v", nextDir, err)
	}

	state := releaseActivationStateFile{
		CommandID:      "80c9fcd2-265f-4c6b-9329-eac340c67914",
		CommandType:    commandTypeAgentUpdate,
		TargetVersion:  "1.2.3",
		PreviousTarget: "../outside",
	}
	if err := writeJSONAtomically(reportPath, state); err != nil {
		t.Fatalf("writeJSONAtomically() error = %v", err)
	}

	rolledBack, err := RollbackReleaseActivation(runtimeRoot, "unsafe target")
	if rolledBack {
		t.Fatal("expected rollback to be rejected")
	}
	if !errors.Is(err, errReleaseSymlinkTargetInvalid) {
		t.Fatalf("expected errReleaseSymlinkTargetInvalid, got %v", err)
	}
}

func TestAgentUpdaterPathIgnoresEnvironmentOverride(t *testing.T) {
	t.Setenv("SERVICERADAR_AGENT_UPDATER", "/tmp/evil-updater")

	if got, want := AgentUpdaterPath(), defaultAgentUpdaterPath; got != want {
		t.Fatalf("AgentUpdaterPath() = %q, want %q", got, want)
	}
}

func TestAgentSeedBinaryPathIgnoresEnvironmentOverride(t *testing.T) {
	t.Setenv("SERVICERADAR_AGENT_SEED_BINARY", "/tmp/evil-seed")

	if got, want := AgentSeedBinaryPath(), defaultAgentSeedPath; got != want {
		t.Fatalf("AgentSeedBinaryPath() = %q, want %q", got, want)
	}
}

func TestResolveReleaseRuntimeRootIgnoresEnvironmentOverride(t *testing.T) {
	t.Setenv("SERVICERADAR_AGENT_RUNTIME_ROOT", "/tmp/evil-root")

	if got, want := resolveReleaseRuntimeRoot(""), defaultReleaseRuntimeRoot; got != want {
		t.Fatalf("resolveReleaseRuntimeRoot(\"\") = %q, want %q", got, want)
	}
}

func TestDefaultReleaseRuntimeRootMatchesPackagedAgentLayout(t *testing.T) {
	if got, want := defaultReleaseRuntimeRoot, "/var/lib/serviceradar/agent"; got != want {
		t.Fatalf("defaultReleaseRuntimeRoot = %q, want %q", got, want)
	}
}

func TestValidateReleaseActivationExecArgsAcceptsCanonicalValues(t *testing.T) {
	args, err := validateReleaseActivationExecArgs(
		"v1.2.16",
		"CB128844-D63B-4720-A22D-647E784E5FF8",
		commandTypeAgentUpdate,
	)
	if err != nil {
		t.Fatalf("validateReleaseActivationExecArgs() error = %v", err)
	}
	if got, want := args.Version, "v1.2.16"; got != want {
		t.Fatalf("version = %q, want %q", got, want)
	}
	if got, want := args.CommandID, "cb128844-d63b-4720-a22d-647e784e5ff8"; got != want {
		t.Fatalf("command id = %q, want %q", got, want)
	}
	if got, want := args.CommandType, commandTypeAgentUpdate; got != want {
		t.Fatalf("command type = %q, want %q", got, want)
	}
}

func TestValidateReleaseActivationExecArgsRejectsInvalidValues(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name        string
		version     string
		commandID   string
		commandType string
		targetErr   error
	}{
		{
			name:        "invalid version token",
			version:     "v1.2.16+meta",
			commandID:   "cb128844-d63b-4720-a22d-647e784e5ff8",
			commandType: commandTypeAgentUpdate,
			targetErr:   errReleaseActivationVersionInvalid,
		},
		{
			name:        "invalid command id",
			version:     "v1.2.16",
			commandID:   "not-a-uuid",
			commandType: commandTypeAgentUpdate,
			targetErr:   errReleaseActivationCommandIDInvalid,
		},
		{
			name:        "invalid command type",
			version:     "v1.2.16",
			commandID:   "cb128844-d63b-4720-a22d-647e784e5ff8",
			commandType: "mapper.run_job",
			targetErr:   errReleaseActivationCommandTypeInvalid,
		},
		{
			name:        "control characters",
			version:     "v1.2.16",
			commandID:   "cb128844-d63b-4720-a22d-647e784e5ff8\n",
			commandType: commandTypeAgentUpdate,
			targetErr:   errReleaseActivationArgumentControlChars,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := validateReleaseActivationExecArgs(tt.version, tt.commandID, tt.commandType)
			if !errors.Is(err, tt.targetErr) {
				t.Fatalf("expected %v, got %v", tt.targetErr, err)
			}
		})
	}
}

func TestValidateReleaseActivationExecArgsRejectsOversizeVersion(t *testing.T) {
	version := fmt.Sprintf("v%s", strings.Repeat("1", 128))

	_, err := validateReleaseActivationExecArgs(
		version,
		"cb128844-d63b-4720-a22d-647e784e5ff8",
		commandTypeAgentUpdate,
	)
	if !errors.Is(err, errReleaseActivationVersionInvalid) {
		t.Fatalf("expected errReleaseActivationVersionInvalid, got %v", err)
	}
}

func TestActivateStagedReleaseRejectsInvalidCommandMetadata(t *testing.T) {
	runtimeRoot := t.TempDir()
	seedDir := filepath.Join(runtimeRoot, releaseVersionsDirName, releaseSeedVersionDir)
	nextDir := filepath.Join(runtimeRoot, releaseVersionsDirName, "1.2.3")

	for _, dir := range []string{seedDir, nextDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("MkdirAll(%q) error = %v", dir, err)
		}
	}
	if err := os.Symlink(filepath.Join(releaseVersionsDirName, releaseSeedVersionDir), filepath.Join(runtimeRoot, releaseCurrentLinkName)); err != nil {
		t.Fatalf("Symlink() error = %v", err)
	}

	err := ActivateStagedRelease(ReleaseActivationConfig{
		RuntimeRoot:      runtimeRoot,
		Version:          "1.2.3",
		CommandID:        "not-a-uuid",
		CommandType:      commandTypeAgentUpdate,
		RollbackDeadline: time.Minute,
	})
	if !errors.Is(err, errReleaseActivationCommandIDInvalid) {
		t.Fatalf("expected errReleaseActivationCommandIDInvalid, got %v", err)
	}
}

func TestActivateStagedReleaseDoesNotFollowSymlinks(t *testing.T) {
	outside := t.TempDir()
	protectedContent := "protected-root-content\n"
	protectedTmpTarget := filepath.Join(outside, "protected-tmp-target")
	protectedStateTarget := filepath.Join(outside, "protected-state-target")
	protectedLinkTarget := filepath.Join(outside, "protected-link-target")
	for _, target := range []string{protectedTmpTarget, protectedStateTarget, protectedLinkTarget} {
		if err := os.WriteFile(target, []byte(protectedContent), 0o600); err != nil {
			t.Fatalf("WriteFile(%q) error = %v", target, err)
		}
	}

	runtimeRoot := t.TempDir()
	seedDir := filepath.Join(runtimeRoot, releaseVersionsDirName, releaseSeedVersionDir)
	nextDir := filepath.Join(runtimeRoot, releaseVersionsDirName, "1.2.3")
	for _, dir := range []string{seedDir, nextDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("MkdirAll(%q) error = %v", dir, err)
		}
	}
	seedTarget := filepath.Join(releaseVersionsDirName, releaseSeedVersionDir)
	if err := os.Symlink(seedTarget, filepath.Join(runtimeRoot, releaseCurrentLinkName)); err != nil {
		t.Fatalf("Symlink(current) error = %v", err)
	}
	if err := os.Symlink(protectedTmpTarget, filepath.Join(runtimeRoot, releaseActivationState+".tmp")); err != nil {
		t.Fatalf("Symlink(activation.json.tmp) error = %v", err)
	}
	if err := os.Symlink(protectedStateTarget, filepath.Join(runtimeRoot, releaseActivationState)); err != nil {
		t.Fatalf("Symlink(activation.json) error = %v", err)
	}
	if err := os.Symlink(protectedLinkTarget, filepath.Join(runtimeRoot, releaseCurrentLinkName+".new")); err != nil {
		t.Fatalf("Symlink(current.new) error = %v", err)
	}

	if err := ActivateStagedRelease(ReleaseActivationConfig{
		RuntimeRoot:      runtimeRoot,
		Version:          "1.2.3",
		CommandID:        "00000000-0000-4000-8000-000000000001",
		CommandType:      commandTypeAgentUpdate,
		RollbackDeadline: time.Minute,
	}); err != nil {
		t.Fatalf("ActivateStagedRelease() error = %v", err)
	}

	for _, target := range []string{protectedTmpTarget, protectedStateTarget, protectedLinkTarget} {
		got, err := os.ReadFile(target)
		if err != nil {
			t.Fatalf("ReadFile(%q) error = %v", target, err)
		}
		if string(got) != protectedContent {
			t.Fatalf("symlink target %q was modified: got %q, want %q", target, string(got), protectedContent)
		}
	}

	stateInfo, err := os.Lstat(filepath.Join(runtimeRoot, releaseActivationState))
	if err != nil {
		t.Fatalf("Lstat(activation.json) error = %v", err)
	}
	if stateInfo.Mode()&os.ModeSymlink != 0 {
		t.Fatalf("activation.json remained a symlink after atomic replacement")
	}

	state, err := LoadReleaseActivationState(runtimeRoot)
	if err != nil || state == nil {
		t.Fatalf("LoadReleaseActivationState() = %v, %v; want populated state", state, err)
	}
	if state.TargetVersion != "1.2.3" || state.CommandID != "00000000-0000-4000-8000-000000000001" {
		t.Fatalf("unexpected activation state: %#v", state)
	}
	currentTarget, err := os.Readlink(filepath.Join(runtimeRoot, releaseCurrentLinkName))
	if err != nil {
		t.Fatalf("Readlink(current) error = %v", err)
	}
	if want := filepath.Join(releaseVersionsDirName, "1.2.3"); currentTarget != want {
		t.Fatalf("current symlink = %q, want %q", currentTarget, want)
	}
}

func TestActivateStagedReleaseRejectsSymlinkedRuntimePaths(t *testing.T) {
	t.Run("symlinked runtime root", func(t *testing.T) {
		outside := t.TempDir()
		seedDir := filepath.Join(outside, releaseVersionsDirName, releaseSeedVersionDir)
		nextDir := filepath.Join(outside, releaseVersionsDirName, "1.2.3")
		for _, dir := range []string{seedDir, nextDir} {
			if err := os.MkdirAll(dir, 0o755); err != nil {
				t.Fatalf("MkdirAll(%q) error = %v", dir, err)
			}
		}
		seedTarget := filepath.Join(releaseVersionsDirName, releaseSeedVersionDir)
		if err := os.Symlink(seedTarget, filepath.Join(outside, releaseCurrentLinkName)); err != nil {
			t.Fatalf("Symlink(current) error = %v", err)
		}

		rootLink := filepath.Join(t.TempDir(), "agent-link")
		if err := os.Symlink(outside, rootLink); err != nil {
			t.Fatalf("Symlink(rootLink) error = %v", err)
		}

		err := ActivateStagedRelease(ReleaseActivationConfig{
			RuntimeRoot:      rootLink,
			Version:          "1.2.3",
			CommandID:        "00000000-0000-4000-8000-000000000001",
			CommandType:      commandTypeAgentUpdate,
			RollbackDeadline: time.Minute,
		})
		if !errors.Is(err, errReleaseRuntimeRootUnsafe) {
			t.Fatalf("ActivateStagedRelease(symlinked root) error = %v, want errReleaseRuntimeRootUnsafe", err)
		}
		if _, statErr := os.Stat(filepath.Join(outside, releaseActivationState)); !errors.Is(statErr, os.ErrNotExist) {
			t.Fatalf("activation.json was written through symlinked runtime root: %v", statErr)
		}
	})

	t.Run("symlinked versions dir", func(t *testing.T) {
		outsideVersions := t.TempDir()
		if err := os.MkdirAll(filepath.Join(outsideVersions, "1.2.3"), 0o755); err != nil {
			t.Fatalf("MkdirAll() error = %v", err)
		}

		runtimeRoot := t.TempDir()
		if err := os.Symlink(outsideVersions, filepath.Join(runtimeRoot, releaseVersionsDirName)); err != nil {
			t.Fatalf("Symlink(versions) error = %v", err)
		}
		seedTarget := filepath.Join(releaseVersionsDirName, releaseSeedVersionDir)
		if err := os.Symlink(seedTarget, filepath.Join(runtimeRoot, releaseCurrentLinkName)); err != nil {
			t.Fatalf("Symlink(current) error = %v", err)
		}

		err := ActivateStagedRelease(ReleaseActivationConfig{
			RuntimeRoot:      runtimeRoot,
			Version:          "1.2.3",
			CommandID:        "00000000-0000-4000-8000-000000000001",
			CommandType:      commandTypeAgentUpdate,
			RollbackDeadline: time.Minute,
		})
		if err == nil {
			t.Fatal("ActivateStagedRelease(symlinked versions dir) succeeded, want error")
		}
		if _, statErr := os.Stat(filepath.Join(runtimeRoot, releaseActivationState)); !errors.Is(statErr, os.ErrNotExist) {
			t.Fatalf("activation.json was written despite symlinked versions dir: %v", statErr)
		}
	})

	t.Run("symlinked target version dir", func(t *testing.T) {
		outsideVersion := t.TempDir()
		runtimeRoot := t.TempDir()
		versionsDir := filepath.Join(runtimeRoot, releaseVersionsDirName)
		if err := os.MkdirAll(filepath.Join(versionsDir, releaseSeedVersionDir), 0o755); err != nil {
			t.Fatalf("MkdirAll() error = %v", err)
		}
		if err := os.Symlink(outsideVersion, filepath.Join(versionsDir, "1.2.3")); err != nil {
			t.Fatalf("Symlink(version) error = %v", err)
		}
		seedTarget := filepath.Join(releaseVersionsDirName, releaseSeedVersionDir)
		if err := os.Symlink(seedTarget, filepath.Join(runtimeRoot, releaseCurrentLinkName)); err != nil {
			t.Fatalf("Symlink(current) error = %v", err)
		}

		err := ActivateStagedRelease(ReleaseActivationConfig{
			RuntimeRoot:      runtimeRoot,
			Version:          "1.2.3",
			CommandID:        "00000000-0000-4000-8000-000000000001",
			CommandType:      commandTypeAgentUpdate,
			RollbackDeadline: time.Minute,
		})
		if err == nil {
			t.Fatal("ActivateStagedRelease(symlinked version dir) succeeded, want error")
		}
		if _, statErr := os.Stat(filepath.Join(runtimeRoot, releaseActivationState)); !errors.Is(statErr, os.ErrNotExist) {
			t.Fatalf("activation.json was written despite symlinked version dir: %v", statErr)
		}
	})
}

func TestWriteJSONAtomicallyRejectsSymlinkedDirectory(t *testing.T) {
	outside := t.TempDir()
	parent := t.TempDir()

	existingLink := filepath.Join(parent, "existing-link")
	if err := os.Symlink(outside, existingLink); err != nil {
		t.Fatalf("Symlink(existing) error = %v", err)
	}
	existingState := filepath.Join(existingLink, releaseActivationState)
	if err := writeJSONAtomically(existingState, map[string]string{"k": "v"}); err == nil {
		t.Fatal("writeJSONAtomically followed symlinked directory")
	}
	if _, err := os.Stat(filepath.Join(outside, releaseActivationState)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("writeJSONAtomically created file inside symlink target: %v", err)
	}

	danglingLink := filepath.Join(parent, "dangling-link")
	danglingTarget := filepath.Join(outside, "nonexistent")
	if err := os.Symlink(danglingTarget, danglingLink); err != nil {
		t.Fatalf("Symlink(dangling) error = %v", err)
	}
	danglingState := filepath.Join(danglingLink, releaseActivationState)
	if err := writeJSONAtomically(danglingState, map[string]string{"k": "v"}); err == nil {
		t.Fatal("writeJSONAtomically followed dangling symlinked directory")
	}
	if _, err := os.Stat(danglingTarget); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("writeJSONAtomically created dangling symlink target: %v", err)
	}
}
