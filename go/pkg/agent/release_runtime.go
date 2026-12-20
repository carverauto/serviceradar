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

package agent

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
	"unicode"

	"github.com/google/uuid"

	"github.com/carverauto/serviceradar/go/pkg/agent/updaterflags"
)

const (
	defaultAgentUpdaterPath = "/usr/local/bin/serviceradar-agent-updater"
	defaultAgentSeedPath    = "/usr/local/lib/serviceradar/agent/serviceradar-agent-seed"

	releaseCurrentLinkName         = "current"
	releaseActivationState         = "activation.json"
	releaseActivationReport        = "activation-report.json"
	releaseSeedVersionDir          = "seed-installed"
	releaseUpdaterHelpProbeTimeout = 5 * time.Second

	agentServiceUnitName             = "serviceradar-agent.service"
	agentSharedRuntimeDropInName     = "50-serviceradar-shared-runtime.conf"
	defaultSystemdUnitDir            = "/etc/systemd/system"
	agentSharedRuntimeDropInContents = `# Managed by ServiceRadar. Keep the shared runtime tree outside the agent unit lifecycle.
[Service]
RuntimeDirectory=
RuntimeDirectoryMode=0750
StateDirectory=serviceradar/agent serviceradar/agent/tmp serviceradar/agent/versions serviceradar/agent/versions/seed-installed
StateDirectoryMode=0755
ExecStartPre=+/usr/bin/install -d -o serviceradar -g serviceradar -m 0750 /run/serviceradar
RestartPreventExitStatus=77 78
`
)

var errReleaseCurrentLinkMissing = errors.New("release current symlink is missing")
var errReleaseVersionPruneIncomplete = errors.New("release activation completed but old versions were not all removed")
var errReleaseActivationPreviousTargetMissing = errors.New("release activation state missing previous target")
var errReleaseSymlinkTargetInvalid = errors.New("release symlink target is invalid")
var errReleaseUpdaterOwnershipUnknown = errors.New("release updater ownership could not be determined")
var errReleaseUpdaterModeInvalid = errors.New("release updater must not be group or world writable")
var errReleaseUpdaterNotRegular = errors.New("release updater must be a regular file")
var errReleaseUpdaterPrivilegedModeInvalid = errors.New("release updater must be setuid root for privileged add-on operations")
var errReleaseUpdaterFlagUnsupported = errors.New("release updater does not support required flag")
var errReleaseActivationVersionInvalid = errors.New("release activation version is invalid")
var errReleaseActivationCommandIDInvalid = errors.New("release activation command id is invalid")
var errReleaseActivationCommandTypeInvalid = errors.New("release activation command type is invalid")
var errReleaseActivationArgumentControlChars = errors.New("release activation arguments must not contain control characters")
var errReleaseRuntimeRootUnsafe = errors.New("release runtime root is unsafe")
var errReleasePathSegmentInvalid = errors.New("release path segment is invalid")
var errReleaseTempNameExhausted = errors.New("could not allocate unique release temporary name")
var errSystemctlRunnerRequired = errors.New("systemctl runner is required")

type ReleaseActivationConfig struct {
	RuntimeRoot      string
	Version          string
	CommandID        string
	CommandType      string
	RollbackDeadline time.Duration
}

type releaseActivationStateFile struct {
	CommandID       string `json:"command_id"`
	CommandType     string `json:"command_type"`
	TargetVersion   string `json:"target_version"`
	PreviousTarget  string `json:"previous_target"`
	ActivatedAtUnix int64  `json:"activated_at_unix"`
	RollbackAtUnix  int64  `json:"rollback_at_unix"`
}

type releaseActivationReportFile struct {
	CommandID   string                 `json:"command_id"`
	CommandType string                 `json:"command_type"`
	Success     bool                   `json:"success"`
	Message     string                 `json:"message"`
	Payload     map[string]interface{} `json:"payload,omitempty"`
}

type releaseActivationExecArgs struct {
	Version     string
	CommandID   string
	CommandType string
}

func ActivateStagedRelease(cfg ReleaseActivationConfig) error {
	return activateStagedRelease(cfg, migrateAgentServiceSharedRuntime)
}

func activateStagedRelease(cfg ReleaseActivationConfig, migrateHost func(string) error) error {
	runtimeRoot, err := resolveActivationRuntimeRoot(cfg.RuntimeRoot)
	if err != nil {
		return err
	}
	execArgs, err := validateReleaseActivationExecArgs(cfg.Version, cfg.CommandID, cfg.CommandType)
	if err != nil {
		return err
	}

	if _, err := releaseVersionDir(runtimeRoot, execArgs.Version); err != nil {
		return err
	}

	rootDir, err := openReleaseRuntimeDir(runtimeRoot, isSetuidRoot())
	if err != nil {
		return err
	}
	defer func() { _ = rootDir.Close() }()

	if err := rootDir.verifyVersionDir(execArgs.Version); err != nil {
		return fmt.Errorf("stat staged release version dir: %w", err)
	}

	previousTarget, err := rootDir.readCurrentLink()
	if err != nil {
		if errors.Is(err, errReleaseCurrentLinkMissing) {
			return errReleaseCurrentLinkMissing
		}
		return fmt.Errorf("read current release symlink: %w", err)
	}
	previousTarget, err = normalizeExistingReleaseSymlinkTarget(runtimeRoot, previousTarget)
	if err != nil {
		return err
	}
	if migrateHost != nil {
		if err := migrateHost(runtimeRoot); err != nil {
			return fmt.Errorf("prepare agent service runtime migration: %w", err)
		}
	}

	deadline := cfg.RollbackDeadline
	if deadline <= 0 {
		deadline = 3 * time.Minute
	}

	state := releaseActivationStateFile{
		CommandID:       execArgs.CommandID,
		CommandType:     execArgs.CommandType,
		TargetVersion:   execArgs.Version,
		PreviousTarget:  previousTarget,
		ActivatedAtUnix: time.Now().UTC().Unix(),
		RollbackAtUnix:  time.Now().UTC().Add(deadline).Unix(),
	}

	if err := rootDir.writeJSONAtomically(releaseActivationState, state); err != nil {
		return fmt.Errorf("write release activation state: %w", err)
	}
	if err := rootDir.removeFileIfExists(releaseActivationReport); err != nil {
		return fmt.Errorf("remove stale activation report: %w", err)
	}
	if err := rootDir.switchCurrentSymlink(filepath.Join(releaseVersionsDirName, execArgs.Version)); err != nil {
		return err
	}

	return nil
}

func resolveActivationRuntimeRoot(configured string) (string, error) {
	if isSetuidRoot() {
		return validateSetuidReleaseRuntimeRoot(configured)
	}
	return resolveReleaseRuntimeRoot(configured), nil
}

func validateSetuidReleaseRuntimeRoot(configured string) (string, error) {
	if containsControlChars(configured) {
		return "", fmt.Errorf("%w: %q", errReleaseRuntimeRootUnsafe, configured)
	}
	trimmed := strings.TrimSpace(configured)
	if trimmed == "" {
		return defaultReleaseRuntimeRoot, nil
	}
	if filepath.Clean(trimmed) != defaultReleaseRuntimeRoot {
		return "", fmt.Errorf("%w: %q", errReleaseRuntimeRootUnsafe, trimmed)
	}
	if strings.TrimRight(trimmed, string(filepath.Separator)) != defaultReleaseRuntimeRoot {
		return "", fmt.Errorf("%w: %q", errReleaseRuntimeRootUnsafe, trimmed)
	}
	return defaultReleaseRuntimeRoot, nil
}

// migrateAgentServiceSharedRuntime installs a systemd drop-in before a managed release
// restart. Older package units declared RuntimeDirectory=serviceradar, which lets an
// agent restart remove netprobe's live IPC socket below the shared parent. A package
// upgrade is required to permanently migrate hosts whose installed updater predates
// this hook; once the new agent starts, its add-on reconcile loop heals netprobe after
// each legacy-unit restart by refusing to skip an active unit with no IPC socket.
// Host mutation is restricted to the fixed package-managed runtime layout on Linux;
// explicit test/runtime roots do not alter the host service manager.
func migrateAgentServiceSharedRuntime(runtimeRoot string) error {
	if runtime.GOOS != linuxOS || resolveReleaseRuntimeRoot(runtimeRoot) != defaultReleaseRuntimeRoot {
		return nil
	}

	return installAgentSharedRuntimeDropIn(context.Background(), defaultSystemdUnitDir, trustedSystemHost().runSystemctl)
}

type systemctlRunner func(context.Context, ...string) error

func installAgentSharedRuntimeDropIn(ctx context.Context, unitDir string, systemctl systemctlRunner) error {
	if systemctl == nil {
		return errSystemctlRunnerRequired
	}

	dropInDir := filepath.Join(unitDir, agentServiceUnitName+".d")
	if err := os.MkdirAll(dropInDir, 0o755); err != nil {
		return fmt.Errorf("create agent systemd drop-in directory: %w", err)
	}

	dropInPath := filepath.Join(dropInDir, agentSharedRuntimeDropInName)
	temp, err := os.CreateTemp(dropInDir, "."+agentSharedRuntimeDropInName+"-*")
	if err != nil {
		return fmt.Errorf("create agent systemd drop-in: %w", err)
	}
	tempPath := temp.Name()
	defer func() { _ = os.Remove(tempPath) }()

	if err := temp.Chmod(systemdUnitFileMode); err != nil {
		_ = temp.Close()
		return fmt.Errorf("set agent systemd drop-in mode: %w", err)
	}
	if _, err := temp.WriteString(agentSharedRuntimeDropInContents); err != nil {
		_ = temp.Close()
		return fmt.Errorf("write agent systemd drop-in: %w", err)
	}
	if err := temp.Sync(); err != nil {
		_ = temp.Close()
		return fmt.Errorf("sync agent systemd drop-in: %w", err)
	}
	if err := temp.Close(); err != nil {
		return fmt.Errorf("close agent systemd drop-in: %w", err)
	}
	if err := os.Rename(tempPath, dropInPath); err != nil {
		return fmt.Errorf("publish agent systemd drop-in: %w", err)
	}

	if err := systemctl(ctx, "daemon-reload"); err != nil {
		return fmt.Errorf("reload systemd after agent runtime migration: %w", err)
	}

	return nil
}

func CompleteReleaseActivation(runtimeRoot, currentVersion string) (bool, error) {
	state, err := loadReleaseActivationState(runtimeRoot)
	if err != nil || state == nil {
		return false, err
	}
	if strings.TrimSpace(state.TargetVersion) != strings.TrimSpace(currentVersion) {
		return false, nil
	}

	report := releaseActivationReportFile{
		CommandID:   state.CommandID,
		CommandType: state.CommandType,
		Success:     true,
		Message:     "release activated",
		Payload: map[string]interface{}{
			"status":          "healthy",
			"current_version": currentVersion,
		},
	}

	root := resolveReleaseRuntimeRoot(runtimeRoot)
	if err := writeJSONAtomically(filepath.Join(root, releaseActivationReport), report); err != nil {
		return false, fmt.Errorf("write activation report: %w", err)
	}
	if err := os.Remove(filepath.Join(root, releaseActivationState)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return false, fmt.Errorf("remove activation state: %w", err)
	}

	if err := pruneReleaseVersions(root, state.PreviousTarget); err != nil {
		return true, fmt.Errorf("%w: %w", errReleaseVersionPruneIncomplete, err)
	}

	return true, nil
}

// pruneReleaseVersions keeps the release the current symlink points at, the
// release it replaced, and the package seed, and removes every other staged
// version directory. It runs only after an activation is confirmed healthy, so
// rollback always has the previous release on disk. A directory that cannot be
// removed is reported and the rest are still pruned.
func pruneReleaseVersions(root, previousTarget string) error {
	currentTarget, err := os.Readlink(filepath.Join(root, releaseCurrentLinkName))
	if err != nil {
		return fmt.Errorf("read current release symlink: %w", err)
	}
	currentTarget, err = normalizeExistingReleaseSymlinkTarget(root, currentTarget)
	if err != nil {
		return err
	}

	versionsDir := filepath.Join(root, releaseVersionsDirName)
	keep := map[string]bool{releaseSeedVersionDir: true}
	targets := []string{currentTarget}
	if previous, err := normalizeExistingReleaseSymlinkTarget(root, previousTarget); err == nil {
		targets = append(targets, previous)
	}
	for _, target := range targets {
		if err := keepReleaseTarget(keep, versionsDir, filepath.Base(target)); err != nil {
			return err
		}
	}

	entries, err := os.ReadDir(versionsDir)
	if err != nil {
		return fmt.Errorf("read release versions dir: %w", err)
	}

	var errs []error
	for _, entry := range entries {
		if !entry.IsDir() || keep[entry.Name()] {
			continue
		}
		if err := os.RemoveAll(filepath.Join(versionsDir, entry.Name())); err != nil {
			errs = append(errs, fmt.Errorf("remove release version %q: %w", entry.Name(), err))
		}
	}

	return errors.Join(errs...)
}

// keepReleaseTarget keeps the version entry name and, when that entry is an
// alias, the version directory it finally resolves to, so a retained alias never
// outlives its release. An entry that cannot be resolved stops pruning: without
// knowing what it needs, nothing is safe to remove.
func keepReleaseTarget(keep map[string]bool, versionsDir, name string) error {
	keep[name] = true

	realVersions, err := filepath.EvalSymlinks(versionsDir)
	if err != nil {
		return fmt.Errorf("resolve release versions dir: %w", err)
	}
	resolved, err := filepath.EvalSymlinks(filepath.Join(versionsDir, name))
	if err != nil {
		return fmt.Errorf("resolve retained release %q: %w", name, err)
	}
	rel, err := filepath.Rel(realVersions, resolved)
	if err != nil {
		return fmt.Errorf("resolve retained release %q: %w", name, err)
	}
	if rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		keep[strings.SplitN(rel, string(filepath.Separator), 2)[0]] = true
	}
	return nil
}

func RollbackReleaseActivation(runtimeRoot, reason string) (bool, error) {
	state, err := loadReleaseActivationState(runtimeRoot)
	if err != nil || state == nil {
		return false, err
	}
	if strings.TrimSpace(state.PreviousTarget) == "" {
		return false, errReleaseActivationPreviousTargetMissing
	}
	previousTarget, err := normalizeExistingReleaseSymlinkTarget(runtimeRoot, state.PreviousTarget)
	if err != nil {
		return false, err
	}

	root := resolveReleaseRuntimeRoot(runtimeRoot)
	previousPath := filepath.Join(root, previousTarget)
	if _, err := os.Stat(previousPath); err != nil {
		return false, fmt.Errorf("stat previous release target: %w", err)
	}
	if err := switchReleaseCurrentSymlink(root, previousTarget); err != nil {
		return false, err
	}

	report := releaseActivationReportFile{
		CommandID:   state.CommandID,
		CommandType: state.CommandType,
		Success:     false,
		Message:     "release rolled back",
		Payload: map[string]interface{}{
			"status": "rolled_back",
			"reason": strings.TrimSpace(reason),
		},
	}
	if err := writeJSONAtomically(filepath.Join(root, releaseActivationReport), report); err != nil {
		return false, fmt.Errorf("write rollback report: %w", err)
	}
	if err := os.Remove(filepath.Join(root, releaseActivationState)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return false, fmt.Errorf("remove activation state: %w", err)
	}

	return true, nil
}

func LoadReleaseActivationState(runtimeRoot string) (*releaseActivationStateFile, error) {
	return loadReleaseActivationState(runtimeRoot)
}

func LoadReleaseActivationReport(runtimeRoot string) (*releaseActivationReportFile, error) {
	root := resolveReleaseRuntimeRoot(runtimeRoot)
	data, err := os.ReadFile(filepath.Join(root, releaseActivationReport))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, fmt.Errorf("read activation report: %w", err)
	}

	var report releaseActivationReportFile
	if err := json.Unmarshal(data, &report); err != nil {
		return nil, fmt.Errorf("decode activation report: %w", err)
	}
	return &report, nil
}

func ClearReleaseActivationReport(runtimeRoot string) error {
	root := resolveReleaseRuntimeRoot(runtimeRoot)
	if err := os.Remove(filepath.Join(root, releaseActivationReport)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("remove activation report: %w", err)
	}
	return nil
}

func AgentUpdaterPath() string {
	return defaultAgentUpdaterPath
}

func AgentSeedBinaryPath() string {
	return defaultAgentSeedPath
}

func ValidatedAgentUpdaterPath() (string, error) {
	return validatePackageOwnedExecutable(AgentUpdaterPath())
}

func ValidatedPrivilegedAgentUpdaterPath(requiredFlags ...string) (string, error) {
	return validatePrivilegedPackageOwnedExecutable(AgentUpdaterPath(), requiredFlags...)
}

func validatePackageOwnedExecutable(path string) (string, error) {
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		return "", fmt.Errorf("resolve release updater path: %w", err)
	}

	info, err := os.Stat(resolved)
	if err != nil {
		return "", fmt.Errorf("stat release updater path: %w", err)
	}
	if !info.Mode().IsRegular() {
		return "", errReleaseUpdaterNotRegular
	}
	if err := validateRootOwnedFile(info); err != nil {
		return "", err
	}
	if info.Mode().Perm()&0o022 != 0 {
		return "", errReleaseUpdaterModeInvalid
	}

	return resolved, nil
}

func validatePrivilegedPackageOwnedExecutable(path string, requiredFlags ...string) (string, error) {
	resolved, err := validatePackageOwnedExecutable(path)
	if err != nil {
		return "", err
	}

	info, err := os.Stat(resolved)
	if err != nil {
		return "", fmt.Errorf("stat release updater path: %w", err)
	}
	if os.Geteuid() != 0 && info.Mode()&os.ModeSetuid == 0 {
		return "", errReleaseUpdaterPrivilegedModeInvalid
	}
	if err := validateAgentUpdaterSupportsFlags(resolved, requiredFlags...); err != nil {
		return "", err
	}

	return resolved, nil
}

func validateAgentUpdaterSupportsFlags(path string, requiredFlags ...string) error {
	if len(requiredFlags) == 0 {
		return nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), releaseUpdaterHelpProbeTimeout)
	defer cancel()

	out, err := exec.CommandContext(ctx, path, "--help").CombinedOutput()
	if err != nil {
		return fmt.Errorf("inspect release updater flags: %w", err)
	}
	defined := updaterHelpFlagNames(string(out))
	for _, flag := range requiredFlags {
		name := strings.TrimLeft(strings.TrimSpace(flag), "-")
		if name == "" {
			continue
		}
		if !defined[name] {
			return fmt.Errorf("%w: --%s", errReleaseUpdaterFlagUnsupported, name)
		}
	}

	return nil
}

// updaterHelpFlagNames returns the flag names a Go flag-package usage text
// defines. Each definition line starts with "-name"; matching whole names keeps a
// required flag from being satisfied by a longer flag it prefixes, which Go's flag
// parser would still reject.
func updaterHelpFlagNames(usage string) map[string]bool {
	names := make(map[string]bool)
	for _, line := range strings.Split(usage, "\n") {
		fields := strings.Fields(line)
		if len(fields) == 0 || !strings.HasPrefix(fields[0], "-") {
			continue
		}
		if name := strings.TrimLeft(fields[0], "-"); name != "" {
			names[name] = true
		}
	}

	return names
}

// releaseActivationUpdaterArgs builds the agent-updater command line that
// activates a staged agent release.
func releaseActivationUpdaterArgs(runtimeRoot string, execArgs releaseActivationExecArgs) agentUpdaterArgs {
	var cmd agentUpdaterArgs
	cmd.set(updaterflags.RuntimeRoot, runtimeRoot)
	cmd.set(updaterflags.Version, execArgs.Version)
	cmd.set(updaterflags.CommandID, execArgs.CommandID)
	cmd.set(updaterflags.CommandType, execArgs.CommandType)
	cmd.set(updaterflags.RollbackDeadline, updaterflags.DefaultRollbackDeadline.String())

	return cmd
}

func validateReleaseActivationExecArgs(version, commandID, commandType string) (releaseActivationExecArgs, error) {
	cleanVersion, err := normalizeManagedReleaseVersion(version)
	if err != nil {
		return releaseActivationExecArgs{}, err
	}

	cleanCommandID, err := normalizeReleaseActivationCommandID(commandID)
	if err != nil {
		return releaseActivationExecArgs{}, err
	}

	cleanCommandType, err := normalizeReleaseActivationCommandType(commandType)
	if err != nil {
		return releaseActivationExecArgs{}, err
	}

	return releaseActivationExecArgs{
		Version:     cleanVersion,
		CommandID:   cleanCommandID,
		CommandType: cleanCommandType,
	}, nil
}

func normalizeManagedReleaseVersion(value string) (string, error) {
	if containsControlChars(value) {
		return "", fmt.Errorf("%w: version", errReleaseActivationArgumentControlChars)
	}

	clean := strings.TrimSpace(value)
	if !isManagedReleaseVersionToken(clean) {
		return "", errReleaseActivationVersionInvalid
	}

	return clean, nil
}

func normalizeReleaseActivationCommandID(value string) (string, error) {
	if containsControlChars(value) {
		return "", fmt.Errorf("%w: command_id", errReleaseActivationArgumentControlChars)
	}

	clean := strings.TrimSpace(value)
	parsed, err := uuid.Parse(clean)
	if err != nil || !strings.EqualFold(parsed.String(), clean) {
		return "", errReleaseActivationCommandIDInvalid
	}

	return parsed.String(), nil
}

func normalizeReleaseActivationCommandType(value string) (string, error) {
	if containsControlChars(value) {
		return "", fmt.Errorf("%w: command_type", errReleaseActivationArgumentControlChars)
	}

	clean := strings.TrimSpace(value)
	if clean != commandTypeAgentUpdate {
		return "", errReleaseActivationCommandTypeInvalid
	}

	return commandTypeAgentUpdate, nil
}

func isManagedReleaseVersionToken(value string) bool {
	if value == "" || len(value) > 128 {
		return false
	}

	for idx, r := range value {
		switch {
		case isASCIIAlphaNum(r):
		case idx > 0 && (r == '.' || r == '_' || r == '-'):
		default:
			return false
		}
	}

	return true
}

func isASCIIAlphaNum(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9')
}

func containsControlChars(value string) bool {
	return strings.IndexFunc(value, unicode.IsControl) >= 0
}

func loadReleaseActivationState(runtimeRoot string) (*releaseActivationStateFile, error) {
	root := resolveReleaseRuntimeRoot(runtimeRoot)
	data, err := os.ReadFile(filepath.Join(root, releaseActivationState))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, fmt.Errorf("read activation state: %w", err)
	}

	var state releaseActivationStateFile
	if err := json.Unmarshal(data, &state); err != nil {
		return nil, fmt.Errorf("decode activation state: %w", err)
	}
	return &state, nil
}

func switchReleaseCurrentSymlink(runtimeRoot, target string) error {
	root, err := resolveActivationRuntimeRoot(runtimeRoot)
	if err != nil {
		return err
	}
	rootDir, err := openReleaseRuntimeDir(root, isSetuidRoot())
	if err != nil {
		return err
	}
	defer func() { _ = rootDir.Close() }()

	return rootDir.switchCurrentSymlink(target)
}

func isSafeReleasePathSegment(name string) bool {
	return name != "" &&
		name != "." &&
		name != ".." &&
		!strings.ContainsRune(name, '/') &&
		!strings.ContainsRune(name, '\\') &&
		!strings.ContainsRune(name, 0)
}

func randomReleaseTempName(prefix, suffix string) (string, error) {
	var buf [8]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", fmt.Errorf("generate release temp name: %w", err)
	}
	return fmt.Sprintf(".%s.%s%s", prefix, hex.EncodeToString(buf[:]), suffix), nil
}

func normalizeReleaseSymlinkTarget(target string) (string, error) {
	clean, err := safeJoin(".", target)
	if err != nil {
		return "", errReleaseSymlinkTargetInvalid
	}
	clean = filepath.Clean(clean)
	prefix := releaseVersionsDirName + string(filepath.Separator)
	if !strings.HasPrefix(clean, prefix) {
		return "", errReleaseSymlinkTargetInvalid
	}
	return clean, nil
}

func normalizeExistingReleaseSymlinkTarget(runtimeRoot, target string) (string, error) {
	if filepath.IsAbs(target) {
		root, err := filepath.Abs(resolveReleaseRuntimeRoot(runtimeRoot))
		if err != nil {
			return "", errReleaseSymlinkTargetInvalid
		}
		targetAbs, err := filepath.Abs(target)
		if err != nil {
			return "", errReleaseSymlinkTargetInvalid
		}
		rel, err := filepath.Rel(root, targetAbs)
		if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
			return "", errReleaseSymlinkTargetInvalid
		}
		target = rel
	}

	return normalizeReleaseSymlinkTarget(target)
}
