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

// systemd-service / systemd-timer supervision for native add-ons (delivery-models
// task 3.1). A non-root agent stages a signed add-on bundle (addon_activation.go),
// then asks the root-owned serviceradar-agent-updater to verify that artifact,
// materialize it under the root-owned privileged tree, and install + enable exactly
// the units the control plane names. The updater re-resolves those unit files from
// the tree it just verified, not from the agent-writable staging root. This is the
// supervision path for capability-granted long-running daemons (e.g. netprobe ->
// systemd-service) and periodic scanners (e.g. Bumblebee -> systemd-timer); the
// timer's spooled output is ingested by the consuming add-on's own spool service,
// not here.

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/go/pkg/agent/updaterflags"
	"github.com/carverauto/serviceradar/go/pkg/hashutil"
)

const (
	// defaultPrivilegedAddonRoot is the root-owned runtime tree where the privileged
	// updater materializes verified add-ons.
	defaultPrivilegedAddonRoot = "/usr/lib/serviceradar/addons"
	trustedSystemctlPath       = "/usr/bin/systemctl"
	trustedChconPath           = "/usr/bin/chcon"
)

// systemHost is the host surface the root-owned updater acts on: the
// privileged helper executables it runs and the systemd unit directory it
// installs unit files into. Helper paths are absolute and never resolved through the caller's PATH:
// the updater is installed setuid-root on package installations, so a PATH lookup
// would let its unprivileged caller select the executable run with elevated
// privileges.
type systemHost struct {
	systemctlPath string
	chconPath     string
	setcapPath    string
	unitDir       string
	// groupExists reports whether a group exists on the host; device grants
	// name supplementary groups that systemd refuses to start without.
	groupExists func(name string) (bool, error)
	// serviceIdentity resolves a service's non-empty User= and its Group= to
	// the group it runs under, or reports that the user is root.
	serviceIdentity func(userName, groupName string) (gid int, asRoot bool, err error)
}

// trustedSystemHost is the production host: the fixed system tool paths and
// the system unit directory.
func trustedSystemHost() systemHost {
	return systemHost{
		systemctlPath:   trustedSystemctlPath,
		chconPath:       trustedChconPath,
		setcapPath:      trustedSetcapPath,
		unitDir:         defaultSystemdUnitDir,
		groupExists:     hostGroupExists,
		serviceIdentity: hostServiceIdentity,
	}
}

// systemdUnitFileMode is the on-disk mode for an installed unit file (root:root 0644).
const systemdUnitFileMode = 0o644

var (
	errDecodeAddonActivationRecord = errors.New("decode activation record")
	// ErrSystemctlUnavailable is returned when systemctl is not available at its
	// trusted absolute path (no systemd).
	ErrSystemctlUnavailable = errors.New("systemctl not available")
	// ErrAddonSystemdNoUnits is returned when an install/uninstall is requested with no
	// unit names.
	ErrAddonSystemdNoUnits = errors.New("no systemd units specified")
	// ErrAddonSystemdUnitStillActive reports a unit teardown that systemd or the
	// unit directory does not confirm.
	ErrAddonSystemdUnitStillActive = errors.New("systemd unit not removed")
	// ErrAddonSystemdUnitOwnedElsewhere is returned for a candidate unit another
	// add-on owns, so no updater overwrites it. It is retried: the install
	// proceeds once that add-on releases the unit.
	ErrAddonSystemdUnitOwnedElsewhere = errors.New("systemd unit belongs to another add-on")
	// ErrAddonSystemdEnableNotListed is returned when the unit to enable is not part of
	// the installed unit set.
	ErrAddonSystemdEnableNotListed = errors.New("systemd enable unit is not in the installed unit set")
	// ErrAddonSystemdTimerTargetMismatch is returned when systemd would start a
	// different unit from a timer than the bundled service it is granted for.
	ErrAddonSystemdTimerTargetMismatch = errors.New("systemd timer starts a different unit than its bundled service")
	// ErrAddonUnitNameUnsafe is returned when a unit file name is not of the form
	// add-on bundles use, serviceradar-<name>.service or serviceradar-<name>.timer.
	ErrAddonUnitNameUnsafe = errors.New("addon systemd unit name is invalid")
	// ErrAddonUnitNotRegular is returned when a staged unit path is not a regular file.
	ErrAddonUnitNotRegular = errors.New("staged addon systemd unit is not a regular file")
	// ErrAddonUnitEscape is returned when a staged unit resolves outside its add-on dir.
	ErrAddonUnitEscape = errors.New("staged addon systemd unit resolves outside its staging directory")
	// ErrAddonSystemdNoUnitsDiscovered is returned when a systemd-supervised add-on's
	// staged bundle contains no .service/.timer unit files to install.
	ErrAddonSystemdNoUnitsDiscovered = errors.New("no systemd unit files in staged addon bundle")
	// ErrAddonSystemdPrimaryAmbiguous is returned when the unit to enable for a
	// supervision model cannot be chosen unambiguously (zero or multiple candidates).
	ErrAddonSystemdPrimaryAmbiguous = errors.New("cannot select a single systemd unit to enable")
	// ErrAddonSystemdSupervisionUnknown is returned when a primary unit is requested for
	// a supervision model that is not systemd-service or systemd-timer.
	ErrAddonSystemdSupervisionUnknown = errors.New("unsupported systemd supervision model")
	// ErrAddonSystemdTimerRequiresTimer is returned when timer activation is
	// requested without a timer primary unit.
	ErrAddonSystemdTimerRequiresTimer = errors.New("timer activation requires a timer primary unit")
	// ErrAddonSystemdServiceIdentitiesMixed is returned when a bundle's services
	// need incompatible access to the installed bundle: non-root services in
	// different groups, or a root-launched service beside a non-root one.
	ErrAddonSystemdServiceIdentitiesMixed = errors.New("addon services run under incompatible identities")
	// ErrAddonSignatureRequired is returned when an unsigned artifact is requested
	// for privileged systemd supervision.
	ErrAddonSignatureRequired = errors.New("artifact signature is required for privileged systemd add-ons")
	// ErrAddonArtifactMissing is returned when the staged artifact archive cannot be found.
	ErrAddonArtifactMissing = errors.New("staged addon artifact is missing")
	// ErrAddonUnitExecPathUnsafe is returned when a unit would execute a command from
	// the agent-writable add-on tree.
	ErrAddonUnitExecPathUnsafe = errors.New("addon systemd unit executes from the agent-writable tree")
	// ErrAddonPrivilegedRootUnsafe is returned when the setuid updater would
	// materialize outside the root-owned privileged add-on tree.
	ErrAddonPrivilegedRootUnsafe = errors.New("privileged addon root is not root-owned")
	// ErrAddonSystemdSliceUnsafe is returned when a resource drop-in Slice is not
	// a single systemd unit-name token.
	ErrAddonSystemdSliceUnsafe = errors.New("addon systemd slice is not a unit name")
)

// IsPermanentAddonInstallError reports whether an add-on install or activation error is a
// deterministic contract, verification, or privilege-boundary refusal that retrying the
// identical assignment against the identical updater binary cannot fix. Environmental and
// host runtime failures (missing staged files, systemctl / setcap invocation errors, I/O
// errors) return false so transient recovery continues to work.
func IsPermanentAddonInstallError(err error) bool {
	if err == nil {
		return false
	}

	var jsonSyntaxErr *json.SyntaxError
	var jsonTypeErr *json.UnmarshalTypeError
	if errors.As(err, &jsonSyntaxErr) || errors.As(err, &jsonTypeErr) {
		return true
	}

	switch {
	case errors.Is(err, ErrAgentUpdaterPermanentRefusal),
		errors.Is(err, errReleaseUpdaterFlagUnsupported),
		errors.Is(err, ErrAddonUnitExecPathUnsafe),
		errors.Is(err, ErrAddonSignatureRequired),
		errors.Is(err, ErrAddonSignatureInvalid),
		errors.Is(err, ErrAddonArtifactIncomplete),
		errors.Is(err, ErrAddonArtifactHashMismatch),
		errors.Is(err, ErrAddonUnsafePath),
		errors.Is(err, ErrAddonUnitNameUnsafe),
		errors.Is(err, ErrAddonSystemdUnitNotOwned),
		errors.Is(err, ErrAddonUnitNotRegular),
		errors.Is(err, ErrAddonUnitEscape),
		errors.Is(err, ErrAddonTarballUnsafe),
		errors.Is(err, ErrAddonTarballTooLarge),
		errors.Is(err, ErrAddonTarballBinaryMissing),
		errors.Is(err, ErrAddonSystemdNoUnits),
		errors.Is(err, ErrAddonSystemdNoUnitsDiscovered),
		errors.Is(err, ErrAddonSystemdEnableNotListed),
		errors.Is(err, ErrAddonSystemdTimerTargetMismatch),
		errors.Is(err, ErrAddonSystemdServiceIdentitiesMixed),
		errors.Is(err, ErrAddonSystemdPrimaryAmbiguous),
		errors.Is(err, ErrAddonSystemdSupervisionUnknown),
		errors.Is(err, ErrAddonSystemdTimerRequiresTimer),
		errors.Is(err, ErrAddonSystemdSliceUnsafe),
		errors.Is(err, ErrAddonPrivilegedRootUnsafe),
		errors.Is(err, ErrAddonCapabilityUnsafe),
		errors.Is(err, ErrAddonCapabilityNone),
		errors.Is(err, ErrAddonDeviceNotAllowed),
		errors.Is(err, ErrAddonDeviceGroupMissing),
		errors.Is(err, ErrAddonDevicesNeedSystemd),
		errors.Is(err, ErrAddonCapabilityBinaryEscape),
		errors.Is(err, ErrAddonBinaryNotRegular),
		errors.Is(err, ErrAddonRuntimeConfigAmbiguous):
		return true
	default:
		return false
	}
}

// AddonSystemdInstallRequest describes a privileged install + enable of an add-on's
// systemd units, materialized and verified by the root-owned updater.
type AddonSystemdInstallRequest struct {
	RuntimeRoot       string               // agent release runtime root ("" -> package default)
	PrivilegedRoot    string               // privileged add-on runtime root ("" -> /usr/lib/serviceradar/addons)
	AddonID           string               // add-on id (a single safe path segment)
	Version           string               // target version (a single safe path segment)
	BinaryName        string               // staged binary filename (a single safe path segment)
	ArtifactPath      string               // path to the staged artifact archive ("" -> default staging location)
	ArtifactSHA256    string               // expected artifact SHA256 digest
	Signature         string               // Ed25519 signature of the artifact
	SigningPublicKey  string               // verification trust root ("" -> embedded release key)
	Units             []string             // unit file names in the bundle (".service"/".timer")
	Enable            string               // the unit to `enable --now` (must be one of Units)
	Resources         agentaddon.Resources // manifest CPU/memory/task limits applied via a drop-in to Enable, or to the service an Enable timer starts
	Capabilities      []string             // file capabilities applied to the verified privileged binary
	Devices           []string             // allowlisted devices granted to Enable via a drop-in
	RunTimerNow       bool                 // clear prior scan failure and queue the newly installed timer service
	StateSnapshotPath string               // previous state config restored before re-enabling the prior unit

	beforeInvoke func() error // runs after preflight, immediately before the updater is invoked
}

// validateAddonUnitName reports whether name has the form add-on bundles name
// their units with: serviceradar-<name>.service or serviceradar-<name>.timer.
func validateAddonUnitName(name string) error {
	if !addonUnitNamePattern.MatchString(name) {
		return fmt.Errorf("%w: %q (must be serviceradar-<name>.service or .timer)", ErrAddonUnitNameUnsafe, name)
	}

	return nil
}

// resolveStagedAddonUnit resolves a unit file under the add-on's staged current/ dir,
// validating the name and confirming the resolved real path stays inside the add-on's
// own directory before the updater copies it into the system unit dir.
func resolveStagedAddonUnit(runtimeRoot, addonID, unitName string) (string, error) {
	if !safeAddonSegment(addonID) {
		return "", fmt.Errorf("%w: addon_id %q", ErrAddonUnsafePath, addonID)
	}
	if err := validateAddonUnitName(unitName); err != nil {
		return "", err
	}

	addonDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), addonID)
	staged := filepath.Join(addonDir, addonCurrentLink, unitName)

	real, err := filepath.EvalSymlinks(staged)
	if err != nil {
		return "", fmt.Errorf("resolve staged addon unit: %w", err)
	}

	addonDirReal, err := filepath.EvalSymlinks(addonDir)
	if err != nil {
		return "", fmt.Errorf("resolve addon dir: %w", err)
	}
	if real != addonDirReal && !strings.HasPrefix(real, addonDirReal+string(os.PathSeparator)) {
		return "", fmt.Errorf("%w: %s", ErrAddonUnitEscape, real)
	}

	info, err := os.Stat(real)
	if err != nil {
		return "", fmt.Errorf("stat staged addon unit: %w", err)
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("%w: %s", ErrAddonUnitNotRegular, real)
	}

	return real, nil
}

// runSystemctl runs `systemctl <args...>`, returning a wrapped error (with output) on
// failure and ErrSystemctlUnavailable when systemctl is not installed.
func (h systemHost) runSystemctl(ctx context.Context, args ...string) error {
	cmd := trustedToolCommand(ctx, h.systemctlPath, args...)
	if out, err := cmd.CombinedOutput(); err != nil {
		if errors.Is(err, exec.ErrNotFound) || errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("%w: %w", ErrSystemctlUnavailable, err)
		}
		return fmt.Errorf("systemctl %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
	}

	return nil
}

// resolvePrivilegedAddonRoot returns the root-owned directory where the privileged
// updater materializes verified add-ons.
func resolvePrivilegedAddonRoot(privilegedRoot, runtimeRoot string) string {
	if clean := strings.TrimSpace(privilegedRoot); clean != "" {
		return clean
	}
	if clean := strings.TrimSpace(runtimeRoot); clean != "" && clean != defaultReleaseRuntimeRoot {
		return filepath.Join(clean, "privileged-addons")
	}
	return defaultPrivilegedAddonRoot
}

// resolveCandidateAddonUnit resolves a unit file in the verified candidate
// directory, refusing a symlink that escapes it or anything but a regular file.
func resolveCandidateAddonUnit(candidateDir, unitName string) (string, error) {
	if err := validateAddonUnitName(unitName); err != nil {
		return "", err
	}

	real, err := filepath.EvalSymlinks(filepath.Join(candidateDir, unitName))
	if err != nil {
		return "", fmt.Errorf("resolve privileged addon unit: %w", err)
	}
	dirReal, err := filepath.EvalSymlinks(candidateDir)
	if err != nil {
		return "", fmt.Errorf("resolve privileged addon dir: %w", err)
	}
	if !strings.HasPrefix(real, dirReal+string(os.PathSeparator)) {
		return "", fmt.Errorf("%w: %s", ErrAddonUnitEscape, real)
	}

	info, err := os.Stat(real)
	if err != nil {
		return "", fmt.Errorf("stat privileged addon unit: %w", err)
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("%w: %s", ErrAddonUnitNotRegular, real)
	}

	return real, nil
}

// relabelPrivilegedAddonExecutables sets SELinux type bin_t on privileged add-on
// binaries so systemd (init_t) can exec them.
func (h systemHost) relabelPrivilegedAddonExecutables(privRoot, addonID string) {
	if !safeAddonSegment(addonID) {
		return
	}
	currentDir := filepath.Join(privRoot, addonID, addonCurrentLink)
	entries, err := os.ReadDir(currentDir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		info, err := entry.Info()
		if err != nil || !isStagedAddonExecutable(entry.Name(), info.Mode()) {
			continue
		}
		h.relabelPathAsBinT(filepath.Join(currentDir, entry.Name()))
	}
}

// InstallAddonSystemdUnits is the privileged operation invoked inside the root-owned
// agent-updater: it verifies the signed artifact, materializes an immutable root-owned
// runtime tree below /usr/lib/serviceradar/addons/<id>, switches the privileged current
// symlink, copies units from that tree into the system unit dir, reloads systemd, and
// enables (--now) the primary unit. On any failure it removes newly installed units,
// drop-ins, and rolls the privileged current symlink back to its previous target.
func InstallAddonSystemdUnits(ctx context.Context, req AddonSystemdInstallRequest) error {
	if strings.TrimSpace(req.SigningPublicKey) == "" {
		req.SigningPublicKey = embeddedReleaseSigningPublicKey()
	}

	return trustedSystemHost().installUnits(ctx, req)
}

func (h systemHost) installUnits(ctx context.Context, req AddonSystemdInstallRequest) error {
	devices, err := validateAddonSystemdInstallRequest(req)
	if err != nil {
		return err
	}
	deviceDropIn, err := renderSystemdDeviceDropIn(devices, h.groupExists)
	if err != nil {
		return err
	}
	data, wantSHA, err := readVerifiedAddonArtifact(req)
	if err != nil {
		return err
	}
	privRoot, candidateDir, err := extractPrivilegedCandidate(req, data, wantSHA)
	if err != nil {
		return err
	}
	defer func() { _ = os.RemoveAll(candidateDir) }()

	enable := strings.TrimSpace(req.Enable)
	staged, timerService, err := h.prepareCandidateUnits(ctx, req, privRoot, candidateDir, enable, len(devices) > 0 || !req.Resources.IsZero())
	if err != nil {
		return err
	}
	if err := h.restrictCandidateToServiceGroup(candidateDir); err != nil {
		return err
	}
	rollbackPrivCurrent, commitPrivVersion, err := h.publishPrivilegedCandidate(req, privRoot, candidateDir)
	if err != nil {
		return err
	}
	if err := h.commitPrivilegedUnitInstall(ctx, req, enable, staged, timerService, deviceDropIn, rollbackPrivCurrent); err != nil {
		return err
	}
	commitPrivVersion()
	return nil
}

// validateAddonSystemdInstallRequest validates the request and returns its
// declared devices, sorted, de-duplicated and checked against the allowlist.
func validateAddonSystemdInstallRequest(req AddonSystemdInstallRequest) ([]string, error) {
	if len(req.Units) == 0 {
		return nil, ErrAddonSystemdNoUnits
	}
	if !safeAddonSegment(req.AddonID) {
		return nil, fmt.Errorf("%w: addon_id %q", ErrAddonUnsafePath, req.AddonID)
	}
	enable := strings.TrimSpace(req.Enable)
	if enable != "" && !containsString(req.Units, enable) {
		return nil, fmt.Errorf("%w: %q", ErrAddonSystemdEnableNotListed, enable)
	}
	for _, name := range req.Units {
		if err := validateAddonUnitName(name); err != nil {
			return nil, err
		}
	}
	if !safeAddonSegment(req.Version) {
		return nil, fmt.Errorf("%w: version %q", ErrAddonUnsafePath, req.Version)
	}
	if !safeAddonSegment(req.BinaryName) {
		return nil, fmt.Errorf("%w: binary %q", ErrAddonUnsafePath, req.BinaryName)
	}
	if strings.TrimSpace(req.Signature) == "" {
		return nil, ErrAddonSignatureRequired
	}
	devices, err := normalizeAddonDevices(req.Devices)
	if err != nil {
		return nil, err
	}
	if len(devices) > 0 && enable == "" {
		return nil, fmt.Errorf("%w: no unit is enabled to receive them", ErrAddonDevicesNeedSystemd)
	}
	if enable != "" && !req.Resources.IsZero() {
		if err := validateAddonResourceSlice(req.Resources.Slice); err != nil {
			return nil, err
		}
	}
	if err := checkAddonStateRollbackPath(req.RuntimeRoot, req.AddonID, req.StateSnapshotPath); err != nil {
		return nil, err
	}
	return devices, nil
}

func readVerifiedAddonArtifact(req AddonSystemdInstallRequest) ([]byte, string, error) {
	artifactPath := req.ArtifactPath
	var data []byte
	var err error
	if artifactPath == "" {
		stagingVersionDir := filepath.Join(resolveAddonArtifactRoot(req.RuntimeRoot), req.AddonID, addonVersionsDir, req.Version)
		artifactPath = filepath.Join(stagingVersionDir, "artifact.tar.gz")
		data, err = readAddonArtifactForCaller(artifactPath)
		if errors.Is(err, os.ErrNotExist) {
			artifactPath = filepath.Join(stagingVersionDir, "artifact.bin")
			data, err = readAddonArtifactForCaller(artifactPath)
		}
	} else {
		data, err = readAddonArtifactForCaller(artifactPath)
	}
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, "", ErrAddonArtifactMissing
		}
		return nil, "", fmt.Errorf("read addon artifact %s: %w", artifactPath, err)
	}

	wantSHA := strings.ToLower(strings.TrimSpace(req.ArtifactSHA256))
	if wantSHA == "" {
		return nil, "", ErrAddonArtifactIncomplete
	}
	sum := sha256.Sum256(data)
	if !hashutil.EqualSHA256(wantSHA, sum) {
		return nil, "", ErrAddonArtifactHashMismatch
	}
	if err := verifyAddonArtifactSignature(data, req.Signature, req.SigningPublicKey); err != nil {
		return nil, "", err
	}
	return data, wantSHA, nil
}

// extractPrivilegedCandidate extracts the verified artifact into a temporary
// directory beside the privileged version directories. Nothing under the
// add-on's versions or current link refers to it until it is published.
func extractPrivilegedCandidate(req AddonSystemdInstallRequest, data []byte, wantSHA string) (string, string, error) {
	privRoot, err := effectivePrivilegedAddonRoot(req.PrivilegedRoot, req.RuntimeRoot)
	if err != nil {
		return "", "", err
	}
	privVersionsDir := filepath.Join(privRoot, req.AddonID, addonVersionsDir)
	if err := os.MkdirAll(privVersionsDir, 0o755); err != nil {
		return "", "", fmt.Errorf("create privileged addon versions dir: %w", err)
	}

	tmpDir, err := os.MkdirTemp(privVersionsDir, ".tmp-extract-*")
	if err != nil {
		return "", "", fmt.Errorf("create temporary extract dir: %w", err)
	}
	fail := func(err error) (string, string, error) {
		_ = os.RemoveAll(tmpDir)
		return "", "", err
	}

	if isGzipArtifact(data) {
		if err := extractAddonTarball(tmpDir, data, req.BinaryName); err != nil {
			return fail(err)
		}
	} else if err := writeAddonBinaryAtomic(filepath.Join(tmpDir, req.BinaryName), data); err != nil {
		return fail(err)
	}

	if err := writeAddonStageMetadata(tmpDir, addonStageMetadata{
		AddonID:        req.AddonID,
		Version:        req.Version,
		BinaryName:     req.BinaryName,
		ArtifactSHA256: wantSHA,
		Signature:      strings.TrimSpace(req.Signature),
	}); err != nil {
		return fail(err)
	}
	return privRoot, tmpDir, nil
}

// restrictCandidateToServiceGroup leaves the candidate root-owned and lets
// only the bundle's service identity traverse it. When the services run as a
// non-root User=, its group becomes the group they run under (Group=, else the
// primary group of User=) with mode 0750. A service launched as root grants
// no group access, whatever its Group=, so a root-launched binary is never
// executable by group members outside the unit; such a bundle stays 0700, and
// a bundle pairing one with a non-root service is refused. Every service in
// the verified archive counts, requested or not, because the group reaches
// all of its binaries.
func (h systemHost) restrictCandidateToServiceGroup(candidateDir string) error {
	units, err := readStagedSystemdUnits(candidateDir)
	if err != nil {
		return err
	}
	gid := -1
	rootService := ""
	for _, unit := range units {
		if err := validateAddonUnitName(unit); err != nil {
			return err
		}
		if !strings.HasSuffix(unit, ".service") {
			continue
		}
		serviceGID, asRoot, err := h.candidateServiceIdentity(candidateDir, unit)
		if err != nil {
			return err
		}
		switch {
		case asRoot:
			rootService = unit
		case serviceGID == gid:
		case gid == -1:
			gid = serviceGID
		default:
			return fmt.Errorf("%w: %s", ErrAddonSystemdServiceIdentitiesMixed, unit)
		}
	}
	if rootService != "" && gid >= 0 {
		return fmt.Errorf("%w: root service %s beside a non-root service", ErrAddonSystemdServiceIdentitiesMixed, rootService)
	}
	mode := os.FileMode(0o700)
	if gid >= 0 {
		if err := os.Chown(candidateDir, -1, gid); err != nil {
			return fmt.Errorf("set privileged version dir group: %w", err)
		}
		mode = 0o750
	}
	if err := os.Chmod(candidateDir, mode); err != nil {
		return fmt.Errorf("set privileged version dir mode: %w", err)
	}
	return nil
}

// candidateServiceIdentity resolves the identity a bundled service will run
// under: the one its unit file names, as overridden by the drop-ins the host
// keeps for that unit, which an install preserves.
func (h systemHost) candidateServiceIdentity(candidateDir, unit string) (gid int, asRoot bool, err error) {
	src, err := resolveCandidateAddonUnit(candidateDir, unit)
	if err != nil {
		return 0, false, err
	}
	dir := filepath.Join(h.unitDir, unit+".d")
	entries, err := os.ReadDir(dir)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return 0, false, fmt.Errorf("list drop-ins of %s: %w", unit, err)
	}
	paths := []string{src}
	for _, entry := range entries {
		if strings.HasSuffix(entry.Name(), ".conf") {
			paths = append(paths, filepath.Join(dir, entry.Name()))
		}
	}
	files := make([][]byte, 0, len(paths))
	for _, path := range paths {
		data, err := os.ReadFile(path)
		if err != nil {
			return 0, false, fmt.Errorf("read identity of %s: %w", unit, err)
		}
		files = append(files, data)
	}
	userName, groupName := systemdServiceIdentity(files...)
	if userName == "" {
		return 0, true, nil
	}
	if gid, asRoot, err = h.serviceIdentity(userName, groupName); err != nil {
		return 0, false, fmt.Errorf("resolve service group for %s: %w", unit, err)
	}
	return gid, asRoot, nil
}

// systemdServiceIdentity returns the User= and Group= of a service from its
// unit file and drop-ins in load order: the last assignment wins.
func systemdServiceIdentity(files ...[]byte) (userName, groupName string) {
	for _, file := range files {
		section := ""
		for _, raw := range strings.Split(joinSystemdContinuations(string(file)), "\n") {
			line := strings.TrimSpace(raw)
			if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
				section = line
				continue
			}
			if section != "[Service]" {
				continue
			}
			key, value, ok := strings.Cut(line, "=")
			if !ok {
				continue
			}
			switch strings.TrimSpace(key) {
			case "User":
				userName = strings.TrimSpace(value)
			case "Group":
				groupName = strings.TrimSpace(value)
			}
		}
	}
	return userName, groupName
}

// hostServiceIdentity resolves a service's User= and reports asRoot when it
// is root. Otherwise it returns the group the service runs under: its Group=,
// else the primary group of its User=.
func hostServiceIdentity(userName, groupName string) (gid int, asRoot bool, err error) {
	lookupUser := user.Lookup
	if isDecimalID(userName) {
		lookupUser = user.LookupId
	}
	u, err := lookupUser(userName)
	if err != nil {
		return 0, false, err
	}
	if u.Uid == "0" {
		return 0, true, nil
	}
	if groupName == "" {
		gid, err = strconv.Atoi(u.Gid)
		return gid, false, err
	}
	lookupGroup := user.LookupGroup
	if isDecimalID(groupName) {
		lookupGroup = user.LookupGroupId
	}
	g, err := lookupGroup(groupName)
	if err != nil {
		return 0, false, err
	}
	gid, err = strconv.Atoi(g.Gid)
	return gid, false, err
}

func isDecimalID(s string) bool {
	_, err := strconv.ParseUint(s, 10, 32)
	return err == nil
}

// publishPrivilegedCandidate moves the prepared candidate into place as the
// privileged version directory and points current at it. A directory already
// installed under the same version is kept aside: the returned rollback
// restores it and the previous current target, and commit discards it once
// the install holds.
func (h systemHost) publishPrivilegedCandidate(req AddonSystemdInstallRequest, privRoot, candidateDir string) (func(), func(), error) {
	privAddonDir := filepath.Join(privRoot, req.AddonID)
	privVersionsDir := filepath.Join(privAddonDir, addonVersionsDir)
	privVersionDir := filepath.Join(privVersionsDir, req.Version)

	setAside, restoreVersionDir, err := setAsideInstalledVersionDir(privVersionsDir, privVersionDir)
	if err != nil {
		return nil, nil, err
	}
	if err := os.Rename(candidateDir, privVersionDir); err != nil {
		restoreVersionDir()
		return nil, nil, fmt.Errorf("publish privileged version dir: %w", err)
	}

	prevPrivTarget, hasPrevPriv := readAddonCurrentTarget(privAddonDir)
	targetRel := filepath.Join(addonVersionsDir, req.Version)
	if err := switchAddonCurrentSymlink(privAddonDir, targetRel); err != nil {
		restoreVersionDir()
		return nil, nil, err
	}
	rollbackPrivCurrent := func() {
		restoreVersionDir()
		if hasPrevPriv {
			_ = switchAddonCurrentSymlink(privAddonDir, prevPrivTarget)
		} else {
			_ = os.Remove(filepath.Join(privAddonDir, addonCurrentLink))
		}
	}
	commitPrivVersion := func() {
		if setAside != "" {
			_ = os.RemoveAll(setAside)
		}
	}
	h.relabelPrivilegedAddonExecutables(privRoot, req.AddonID)
	return rollbackPrivCurrent, commitPrivVersion, nil
}

// setAsideInstalledVersionDir moves an installed version directory into a
// temporary directory beside it, so a same-version replacement can be undone.
// It returns that directory ("" when nothing was installed) and a restore
// function that puts the installed directory back in place of the new one, or
// removes the new one when nothing was installed.
func setAsideInstalledVersionDir(versionsDir, versionDir string) (string, func(), error) {
	if _, err := os.Lstat(versionDir); errors.Is(err, os.ErrNotExist) {
		return "", func() { _ = os.RemoveAll(versionDir) }, nil
	} else if err != nil {
		return "", nil, fmt.Errorf("inspect privileged version dir: %w", err)
	}
	aside, err := os.MkdirTemp(versionsDir, ".prev-*")
	if err != nil {
		return "", nil, fmt.Errorf("create privileged version backup dir: %w", err)
	}
	kept := filepath.Join(aside, filepath.Base(versionDir))
	if err := os.Rename(versionDir, kept); err != nil {
		_ = os.RemoveAll(aside)
		return "", nil, fmt.Errorf("set aside privileged version dir: %w", err)
	}
	restored := false
	restore := func() {
		if restored {
			return
		}
		restored = true
		_ = os.RemoveAll(versionDir)
		if err := os.Rename(kept, versionDir); err == nil {
			_ = os.RemoveAll(aside)
		}
	}
	return aside, restore, nil
}

type privilegedUnitPayload struct {
	name string
	data []byte
}

// prepareCandidateUnits runs every check that can refuse the candidate while it
// is still unpublished: it reads the bundle's verified unit files, rejects exec
// paths in agent-writable trees, applies file capabilities to the candidate's
// binary, and, for an enabled timer that is started now, granted devices or
// limited in resources, resolves the bundled service it starts. That one service
// is the timer's activation target and the unit that carries the devices and the
// limits.
func (h systemHost) prepareCandidateUnits(ctx context.Context, req AddonSystemdInstallRequest, privRoot, candidateDir, enable string, configuresService bool) ([]privilegedUnitPayload, string, error) {
	if req.RunTimerNow && !strings.HasSuffix(enable, ".timer") {
		return nil, "", ErrAddonSystemdTimerRequiresTimer
	}

	resolveTimer := strings.HasSuffix(enable, ".timer") && (req.RunTimerNow || configuresService)
	timerService := ""
	staged := make([]privilegedUnitPayload, 0, len(req.Units))
	for _, name := range req.Units {
		src, err := resolveCandidateAddonUnit(candidateDir, name)
		if err != nil {
			return nil, "", err
		}
		data, err := os.ReadFile(src)
		if err != nil {
			return nil, "", fmt.Errorf("read privileged unit %s: %w", name, err)
		}
		if err := rejectAgentWritableUnitExecPaths(data, req.RuntimeRoot); err != nil {
			return nil, "", err
		}
		if resolveTimer && name == enable {
			if timerService, err = timerUnitService(data, enable, req.Units); err != nil {
				return nil, "", err
			}
		}
		staged = append(staged, privilegedUnitPayload{name: name, data: data})
	}

	if len(req.Capabilities) > 0 {
		if err := h.applyAddonCapabilitiesIn(ctx, AddonCapabilityRequest{
			RuntimeRoot:    req.RuntimeRoot,
			PrivilegedRoot: privRoot,
			AddonID:        req.AddonID,
			BinaryName:     req.BinaryName,
			Capabilities:   req.Capabilities,
		}, filepath.Join(addonVersionsDir, filepath.Base(candidateDir))); err != nil {
			return nil, "", err
		}
	}
	return staged, timerService, nil
}

func (h systemHost) commitPrivilegedUnitInstall(ctx context.Context, req AddonSystemdInstallRequest, enable string, staged []privilegedUnitPayload, timerService, deviceDropIn string, rollbackPrivCurrent func()) error {
	type unitSnapshot struct {
		name    string
		existed bool
		data    []byte
	}
	snapshots := make([]unitSnapshot, 0, len(staged))
	for _, u := range staged {
		dest := filepath.Join(h.unitDir, u.name)
		snap := unitSnapshot{name: u.name}
		prev, err := os.ReadFile(dest)
		switch {
		case err == nil:
			snap.existed = true
			snap.data = prev
		case errors.Is(err, os.ErrNotExist):
		default:
			rollbackPrivCurrent()
			return fmt.Errorf("read existing unit %s: %w", u.name, err)
		}
		snapshots = append(snapshots, snap)
	}

	priorEnabled := false
	if enable != "" {
		for _, snap := range snapshots {
			if snap.name == enable && snap.existed {
				priorEnabled = h.runSystemctl(ctx, "is-enabled", "--quiet", "--", enable) == nil
				break
			}
		}
	}

	var dropIns []dropInSnapshot
	cleanup := func() {
		for _, snap := range dropIns {
			snap.restore()
		}
		for _, snap := range snapshots {
			dest := filepath.Join(h.unitDir, snap.name)
			if snap.existed {
				_ = os.WriteFile(dest, snap.data, systemdUnitFileMode)
			} else {
				_ = os.Remove(dest)
			}
		}
		_ = h.runSystemctl(ctx, "daemon-reload")
		rollbackPrivCurrent()
	}

	for _, u := range staged {
		dest := filepath.Join(h.unitDir, u.name)
		if err := os.WriteFile(dest, u.data, systemdUnitFileMode); err != nil {
			cleanup()
			return fmt.Errorf("install unit %s: %w", u.name, err)
		}
	}

	if timerService != "" && deviceDropIn != "" {
		if err := h.confirmTimerTarget(ctx, enable, timerService); err != nil {
			cleanup()
			return err
		}
	}

	for _, u := range staged {
		snap, err := snapshotDropIn(filepath.Join(h.unitDir, u.name+".d"))
		if err != nil {
			cleanup()
			return err
		}
		dropIns = append(dropIns, snap)
		if err := h.writeSystemdOwnerMarker(u.name, req.AddonID); err != nil {
			cleanup()
			return err
		}
	}

	serviceUnit := addonServiceUnit(enable, timerService)
	for _, dropIn := range []struct{ fileName, content string }{
		{systemdDropInFileName, renderSystemdResourceDropIn(req.Resources)},
		{systemdDeviceDropInFileName, deviceDropIn},
	} {
		if err := h.syncSystemdDropIn(dropIn.fileName, serviceUnit, staged, dropIn.content); err != nil {
			cleanup()
			return err
		}
	}

	if err := h.runSystemctl(ctx, "daemon-reload"); err != nil {
		cleanup()
		return err
	}

	if enable != "" {
		runService := ""
		if req.RunTimerNow {
			runService = timerService
		}
		if err := h.activateAddonSystemdUnits(ctx, enable, runService); err != nil {
			_ = h.runSystemctl(ctx, "disable", "--now", "--", enable)
			cleanup()
			if restoreErr := restoreAddonStateForCaller(req.RuntimeRoot, req.AddonID, req.StateSnapshotPath); restoreErr != nil {
				return restoreErr
			}
			if priorEnabled {
				_ = h.runSystemctl(ctx, "enable", "--now", "--", enable)
			}
			return err
		}
	}
	return nil
}

// confirmTimerTarget asks systemd, after loading the installed timer with every
// drop-in, which unit it starts, and refuses anything but the bundled service
// that receives the timer's device grant.
func (h systemHost) confirmTimerTarget(ctx context.Context, timer, service string) error {
	if err := h.runSystemctl(ctx, "daemon-reload"); err != nil {
		return err
	}
	out, err := trustedToolCommand(ctx, h.systemctlPath, "show", "--property=Unit", "--value", "--", timer).Output()
	if err != nil {
		return fmt.Errorf("query timer %s target: %w", timer, err)
	}
	if got := strings.TrimSpace(string(out)); got != service {
		return fmt.Errorf("%w: %s starts %q, not %q", ErrAddonSystemdTimerTargetMismatch, timer, got, service)
	}
	return nil
}

// timerUnitService resolves the bundled service a timer unit starts: its
// Timer.Unit, or the service named after the timer. It respects Timer.Unit while
// restricting the target to the validated service files in this signed bundle,
// so unrelated host units cannot be reset or restarted through a timer reference.
// A timer naming more than one Unit= is refused: systemd triggers only the
// first, so a later one must not receive the add-on's grants.
func timerUnitService(data []byte, timer string, units []string) (string, error) {
	service := strings.TrimSuffix(timer, ".timer") + ".service"
	section := ""
	targets := 0
	for _, raw := range strings.Split(string(data), "\n") {
		line := strings.TrimSpace(raw)
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			section = line
			continue
		}
		if section != "[Timer]" {
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if ok && strings.TrimSpace(key) == "Unit" {
			if targets++; targets > 1 {
				return "", fmt.Errorf("%w: timer %q names more than one Unit=", ErrAddonSystemdEnableNotListed, timer)
			}
			value = strings.TrimSpace(value)
			if value == "" {
				service = strings.TrimSuffix(timer, ".timer") + ".service"
			} else {
				service = value
			}
		}
	}
	if err := validateAddonUnitName(service); err != nil {
		return "", err
	}
	if !strings.HasSuffix(service, ".service") || !containsString(units, service) {
		return "", fmt.Errorf("%w: timer service %q", ErrAddonSystemdEnableNotListed, service)
	}
	return service, nil
}

func (h systemHost) activateAddonSystemdUnits(ctx context.Context, enable, timerService string) error {
	// The service whose last result health reports: a timer add-on's backing
	// service (timerService is set only for a fresh candidate, so a same-version
	// timer reconcile keeps a genuine failure visible), or a service add-on's own
	// unit. For a service add-on this also clears a start-limit stop, which
	// refuses every start until cleared; activation runs for new content, the
	// operator's fix, so it gets a fresh restart budget.
	failedUnit := timerService
	if failedUnit == "" && strings.HasSuffix(enable, ".service") {
		failedUnit = enable
	}
	if failedUnit != "" {
		if err := h.clearUnitFailure(ctx, failedUnit); err != nil {
			return err
		}
	}
	if err := h.runSystemctl(ctx, "enable", "--now", "--", enable); err != nil {
		return err
	}
	if err := h.runSystemctl(ctx, "restart", "--", enable); err != nil {
		return err
	}
	if timerService != "" {
		// Queue a fresh execution of the staged candidate without blocking the
		// updater for an entire scan. Its own outcome remains visible to health.
		return h.runSystemctl(ctx, "restart", "--no-block", "--", timerService)
	}
	return nil
}

// clearUnitFailure clears a unit's failed state: the previous scan of a timer
// add-on, so health reports the candidate's own result, or a start-limit stop,
// so new content can start at all. Only a loaded, failed unit has such a state.
// systemd loads units lazily, so the service of a timer add-on installed for the
// first time is not loaded yet, and `reset-failed` refuses it with "Unit ... not
// loaded" -- which failed every first install of a timer add-on.
func (h systemHost) clearUnitFailure(ctx context.Context, unit string) error {
	if h.runSystemctl(ctx, "is-failed", "--quiet", "--", unit) != nil {
		return nil
	}
	return h.runSystemctl(ctx, "reset-failed", "--", unit)
}

// UninstallAddonSystemdUnits is the privileged teardown: it disables (--now) each unit,
// removes the installed unit files, and reloads systemd. Missing/already-disabled units
// are tolerated so teardown is idempotent. A unit the updater did not install is
// refused before anything is changed. Used when an assignment is disabled/removed and
// as part of rollback.
func UninstallAddonSystemdUnits(ctx context.Context, units []string) error {
	return trustedSystemHost().uninstallUnits(ctx, units)
}

func (h systemHost) uninstallUnits(ctx context.Context, units []string) error {
	if len(units) == 0 {
		return ErrAddonSystemdNoUnits
	}

	for _, name := range units {
		if err := validateAddonUnitName(name); err != nil {
			return err
		}
	}
	installed, err := h.unitsInstalledByUpdater(ctx, units)
	if err != nil {
		return err
	}

	for _, name := range installed {
		// An installed unit must stop and disable before its file and drop-ins
		// are removed, so a failed teardown is reported and retried. A unit
		// whose file is gone may still be running, so it is stopped too.
		unitPath := filepath.Join(h.unitDir, name)
		if _, err := os.Lstat(unitPath); err == nil {
			if err := h.runSystemctl(ctx, "disable", "--now", "--", name); err != nil {
				return fmt.Errorf("stop unit %s: %w", name, err)
			}
		} else if errors.Is(err, os.ErrNotExist) {
			_ = h.runSystemctl(ctx, "stop", "--", name)
		} else {
			return fmt.Errorf("inspect unit %s: %w", name, err)
		}
		if err := os.Remove(unitPath); err != nil && !os.IsNotExist(err) {
			return fmt.Errorf("remove unit %s: %w", name, err)
		}
		if err := os.RemoveAll(filepath.Join(h.unitDir, name+".d")); err != nil {
			return fmt.Errorf("remove drop-ins of unit %s: %w", name, err)
		}
	}

	if err := h.runSystemctl(ctx, "daemon-reload"); err != nil {
		return err
	}

	return h.confirmUnitsRemoved(ctx, units)
}

// confirmUnitsRemoved asks systemd whether each unit is stopped and checks that
// its unit file and drop-ins are gone. Teardown is only confirmed when every
// unit passes; anything else, including an unanswered query, is an error.
func (h systemHost) confirmUnitsRemoved(ctx context.Context, units []string) error {
	activeState := func(unit string) (string, error) { return querySystemdUnitActiveState(ctx, h.systemctlPath, unit) }
	for _, name := range units {
		if err := confirmSystemdUnitRemoved(h.unitDir, name, activeState); err != nil {
			return err
		}
	}

	return nil
}

// confirmSystemdUnitRemoved checks that systemd reports a unit stopped and that
// neither its unit file nor its drop-in directory remains.
func confirmSystemdUnitRemoved(unitDir, unit string, activeState func(unit string) (string, error)) error {
	state, err := activeState(unit)
	if err != nil {
		return err
	}
	if state != "inactive" && state != "failed" {
		return fmt.Errorf("%w: %s is %q", ErrAddonSystemdUnitStillActive, unit, state)
	}
	for _, path := range []string{filepath.Join(unitDir, unit), filepath.Join(unitDir, unit+".d")} {
		if _, err := os.Lstat(path); err == nil {
			return fmt.Errorf("%w: %s remains", ErrAddonSystemdUnitStillActive, path)
		} else if !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("inspect %s: %w", path, err)
		}
	}
	return nil
}

// querySystemdUnitActiveState asks systemd for a unit's ActiveState.
func querySystemdUnitActiveState(ctx context.Context, systemctlPath, unit string) (string, error) {
	out, err := trustedToolCommand(ctx, systemctlPath, "show", "--property=ActiveState", "--", unit).Output()
	if err != nil {
		return "", fmt.Errorf("query unit %s: %w", unit, err)
	}
	return strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(string(out)), "ActiveState=")), nil
}

// systemdOwnerMarkerFileName is the file the updater writes in the drop-in
// directory of every unit it installs, holding the add-on ID that installed it.
// Without a .conf suffix systemd never reads it, and teardown removes it with
// the directory. Teardown of a unit the agent has not confirmed as installed
// requires it.
const systemdOwnerMarkerFileName = "serviceradar-addon-owner"

func (h systemHost) writeSystemdOwnerMarker(unit, addonID string) error {
	dir := filepath.Join(h.unitDir, unit+".d")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("create systemd drop-in dir for %s: %w", unit, err)
	}
	tmp := filepath.Join(dir, "."+systemdOwnerMarkerFileName+".tmp")
	if err := os.WriteFile(tmp, []byte(addonID+"\n"), systemdUnitFileMode); err != nil {
		return fmt.Errorf("write ownership marker for %s: %w", unit, err)
	}
	if err := os.Rename(tmp, filepath.Join(dir, systemdOwnerMarkerFileName)); err != nil {
		_ = os.Remove(tmp)
		return fmt.Errorf("publish ownership marker for %s: %w", unit, err)
	}
	return nil
}

// errSystemdOwnerMarkerIncomplete reports an ownership marker that does not
// name exactly one valid add-on ID, such as one an interrupted write left.
var errSystemdOwnerMarkerIncomplete = errors.New("incomplete ownership marker")

// readSystemdUnitOwner returns the add-on a unit's ownership marker names, or
// "" when the unit has no marker.
func readSystemdUnitOwner(unitDir, unit string) (string, error) {
	data, err := os.ReadFile(filepath.Join(unitDir, unit+".d", systemdOwnerMarkerFileName))
	if errors.Is(err, fs.ErrNotExist) {
		return "", nil
	}
	if err != nil {
		return "", fmt.Errorf("read ownership marker of %s: %w", unit, err)
	}
	owner, complete := strings.CutSuffix(string(data), "\n")
	if !complete || !safeAddonSegment(owner) {
		return "", fmt.Errorf("%w: %s", errSystemdOwnerMarkerIncomplete, unit)
	}
	return owner, nil
}

// systemdUnitOwnedElsewhere reports whether a complete ownership marker names
// an add-on other than id.
func systemdUnitOwnedElsewhere(unitDir, id, unit string) bool {
	owner, err := readSystemdUnitOwner(unitDir, unit)
	return err == nil && owner != "" && owner != id
}

// resolveSystemdUnitTeardown splits units into those teardown may remove and
// those it cannot resolve. A unit whose ownership marker on the host names
// another add-on is left in place and dropped from this add-on's record, and
// one whose marker is incomplete is unresolved. One whose marker names id, or
// that the inventory owns, is removable. Any other
// unit is unresolved until systemd confirms it removed: the add-on may have
// installed it before its outcome was recorded, or it may belong to someone
// else, so it is neither removed nor forgotten.
func resolveSystemdUnitTeardown(unitDir, id string, owned, units []string, activeState func(unit string) (string, error)) (remove, unresolved []string, err error) {
	for _, unit := range units {
		owner, markerErr := readSystemdUnitOwner(unitDir, unit)
		switch {
		case errors.Is(markerErr, errSystemdOwnerMarkerIncomplete):
			unresolved = append(unresolved, unit)
		case markerErr != nil:
			return nil, nil, markerErr
		case owner == id:
			remove = append(remove, unit)
		case owner != "":
		case slices.Contains(owned, unit):
			remove = append(remove, unit)
		case confirmSystemdUnitRemoved(unitDir, unit, activeState) != nil:
			unresolved = append(unresolved, unit)
		}
	}
	return remove, unresolved, nil
}

// readSystemdUnitActiveState asks the trusted systemctl for a unit's ActiveState.
func readSystemdUnitActiveState(unit string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	return querySystemdUnitActiveState(ctx, trustedSystemctlPath, unit)
}

// unresolvedSystemdUnitsReason is the status an add-on reports for units its
// teardown could not resolve.
func unresolvedSystemdUnitsReason(units []string) string {
	reasons := make([]string, 0, len(units))
	for _, unit := range units {
		reasons = append(reasons, "unresolved unit "+unit+": remove it on the host or reinstall")
	}
	return strings.Join(reasons, "; ")
}

// systemdDropInFileName is the drop-in the agent owns for an add-on's resource
// limits. The 50- prefix orders it after distro defaults while leaving room for a
// higher-numbered operator override.
const systemdDropInFileName = "50-serviceradar-resources.conf"

// renderSystemdResourceDropIn renders a [Service] drop-in mapping the add-on
// resource limits to systemd directives. Only declared (non-zero) limits are
// emitted; CPUMaxPercent is a percent of ONE core, which is exactly systemd's
// CPUQuota semantics (100% = one core). It renders nothing when no limit is
// declared.
func renderSystemdResourceDropIn(res agentaddon.Resources) string {
	if res.IsZero() {
		return ""
	}
	var b strings.Builder
	b.WriteString("# Generated by serviceradar-agent from the add-on manifest `resources`.\n")
	b.WriteString("[Service]\n")

	if res.CPUMaxPercent > 0 {
		fmt.Fprintf(&b, "CPUQuota=%g%%\n", res.CPUMaxPercent)
	}
	if res.MemoryHighBytes > 0 {
		fmt.Fprintf(&b, "MemoryHigh=%d\n", res.MemoryHighBytes)
	}
	if res.MemoryMaxBytes > 0 {
		fmt.Fprintf(&b, "MemoryMax=%d\n", res.MemoryMaxBytes)
	}
	if res.TasksMax > 0 {
		fmt.Fprintf(&b, "TasksMax=%d\n", res.TasksMax)
	}
	if res.Slice != "" {
		fmt.Fprintf(&b, "Slice=%s\n", res.Slice)
	}

	return b.String()
}

func stagedAddonExecutables(runtimeRoot, addonID string) []string {
	if !safeAddonSegment(addonID) {
		return nil
	}

	currentDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), addonID, addonCurrentLink)
	entries, err := os.ReadDir(currentDir)
	if err != nil {
		return nil
	}

	var out []string
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		info, err := entry.Info()
		if err != nil || !isStagedAddonExecutable(entry.Name(), info.Mode()) {
			continue
		}
		out = append(out, filepath.Join(currentDir, entry.Name()))
	}
	sort.Strings(out)

	return out
}

func isStagedAddonExecutable(name string, mode os.FileMode) bool {
	if !mode.IsRegular() || mode&0o111 == 0 {
		return false
	}
	switch {
	case strings.HasSuffix(name, ".service"),
		strings.HasSuffix(name, ".timer"),
		strings.HasSuffix(name, ".json"),
		strings.HasSuffix(name, ".o"):
		return false
	default:
		return true
	}
}

func (h systemHost) relabelPathAsBinT(path string) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = trustedToolCommand(ctx, h.chconPath, "-t", "bin_t", path).Run()
}

// containsString reports whether s is in list.
func containsString(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}

	return false
}

type dropInSnapshot struct {
	dir     string
	existed bool
	files   map[string][]byte
}

func snapshotDropIn(dir string) (dropInSnapshot, error) {
	snap := dropInSnapshot{dir: dir, files: map[string][]byte{}}
	entries, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return snap, nil
	}
	if err != nil {
		return snap, fmt.Errorf("read systemd drop-in dir: %w", err)
	}
	snap.existed = true
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if err != nil {
			return snap, fmt.Errorf("read systemd drop-in %s: %w", entry.Name(), err)
		}
		snap.files[entry.Name()] = data
	}
	return snap, nil
}

func (s dropInSnapshot) restore() {
	if !s.existed {
		_ = os.RemoveAll(s.dir)
		return
	}
	entries, err := os.ReadDir(s.dir)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return
	}
	for _, entry := range entries {
		if _, ok := s.files[entry.Name()]; ok || entry.IsDir() {
			continue
		}
		_ = os.Remove(filepath.Join(s.dir, entry.Name()))
	}
	for name, data := range s.files {
		_ = os.WriteFile(filepath.Join(s.dir, name), data, systemdUnitFileMode)
	}
}

func validateAddonResourceSlice(slice string) error {
	slice = strings.TrimSpace(slice)
	if slice == "" {
		return nil
	}
	if strings.Contains(slice, ".slice") && strings.HasSuffix(slice, ".slice") && systemdUnitToken(slice) {
		return nil
	}
	return fmt.Errorf("%w: %q", ErrAddonSystemdSliceUnsafe, slice)
}

func systemdUnitToken(name string) bool {
	if name == "" || strings.ContainsAny(name, "/\\ \t\r\n=\"'") {
		return false
	}
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == ':', r == '_', r == '.', r == '@', r == '-':
		default:
			return false
		}
	}
	return true
}

func pathIsWithin(path, root string) bool {
	path = filepath.Clean(path)
	root = filepath.Clean(root)
	if path == root {
		return true
	}
	return strings.HasPrefix(path, root+string(os.PathSeparator))
}

// rejectAgentWritableUnitExecPaths fails closed when a unit's ExecStart or
// ExecStartPre command path is under the agent-writable add-on tree. Helper
// commands such as /usr/bin/install are outside that tree and remain allowed.
func rejectAgentWritableUnitExecPaths(unit []byte, runtimeRoot string) error {
	for _, path := range systemdUnitCommandPaths(unit) {
		cleaned := filepath.Clean(path)
		if !filepath.IsAbs(cleaned) {
			continue
		}
		for _, root := range writableAddonRoots(runtimeRoot) {
			if pathIsWithin(cleaned, root) {
				return fmt.Errorf("%w: %s", ErrAddonUnitExecPathUnsafe, path)
			}
		}
	}
	return nil
}

func systemdUnitCommandPaths(unit []byte) []string {
	text := joinSystemdContinuations(string(unit))
	var paths []string
	for _, raw := range strings.Split(text, "\n") {
		line := strings.TrimSpace(raw)
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		if strings.HasPrefix(line, "[") {
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok || !systemdExecDirective(strings.TrimSpace(key)) {
			continue
		}
		path, ok := systemdCommandPath(value)
		if !ok {
			continue
		}
		paths = append(paths, path)
	}
	return paths
}

func systemdExecDirective(key string) bool {
	switch key {
	case "ExecStart", "ExecStartPre", "ExecStartPost", "ExecStop", "ExecStopPost", "ExecReload", "ExecCondition":
		return true
	default:
		return false
	}
}

func joinSystemdContinuations(text string) string {
	lines := strings.Split(text, "\n")
	out := make([]string, 0, len(lines))
	var b strings.Builder
	for _, line := range lines {
		if strings.HasSuffix(line, "\\") {
			b.WriteString(strings.TrimSuffix(line, "\\"))
			b.WriteByte(' ')
			continue
		}
		b.WriteString(line)
		out = append(out, b.String())
		b.Reset()
	}
	if b.Len() > 0 {
		out = append(out, b.String())
	}
	return strings.Join(out, "\n")
}

func systemdCommandPath(value string) (string, bool) {
	value = strings.TrimSpace(value)
	for len(value) > 0 {
		switch value[0] {
		case '-', '+', '@', '!':
			value = value[1:]
			continue
		}
		break
	}
	value = strings.TrimSpace(value)
	if value == "" {
		return "", false
	}
	if value[0] == '"' || value[0] == '\'' {
		quote := value[0]
		rest := value[1:]
		end := strings.IndexByte(rest, quote)
		if end < 0 {
			return "", false
		}
		return rest[:end], true
	}
	field, _, _ := strings.Cut(value, " ")
	field = strings.TrimSpace(field)
	if field == "" {
		return "", false
	}
	return field, true
}

// discoverStagedAddonUnits lists the systemd unit files (.service/.timer) shipped in an
// add-on's staged current/ dir. The unit files ride inside the signed bundle, so the
// agent enumerates them (reading its own staging area) to tell the root-owned updater
// exactly which units to install — avoiding any need to thread unit names through the
// proto/manifest. The returned names are sorted for determinism; the updater validates,
// re-resolves and escape-guards each one before installing.
func discoverStagedAddonUnits(runtimeRoot, addonID string) ([]string, error) {
	if !safeAddonSegment(addonID) {
		return nil, fmt.Errorf("%w: addon_id %q", ErrAddonUnsafePath, addonID)
	}

	currentDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), addonID, addonCurrentLink)
	entries, err := os.ReadDir(currentDir)
	if err != nil {
		return nil, fmt.Errorf("read staged addon dir: %w", err)
	}

	return filterSystemdUnitEntries(entries), nil
}

// filterSystemdUnitEntries returns every .service/.timer file name in a dir listing,
// sorted for determinism. Names an install would refuse are kept, so a bundle that
// ships one is refused instead of being installed without it.
func filterSystemdUnitEntries(entries []os.DirEntry) []string {
	var units []string
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		name := e.Name()
		if (strings.HasSuffix(name, ".service") || strings.HasSuffix(name, ".timer")) && safeAddonSegment(name) {
			units = append(units, name)
		}
	}

	sort.Strings(units)

	return units
}

// readStagedSystemdUnits lists the unit files in a resolved directory; a missing
// directory has none, an unreadable one is an error.
func readStagedSystemdUnits(dir string) ([]string, error) {
	entries, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read staged systemd units: %w", err)
	}

	return filterSystemdUnitEntries(entries), nil
}

// establishInstalledSystemdUnits scans the add-on staging root and returns, for
// each add-on, every systemd unit that may be installed. A present record, even
// an empty one, is authoritative. An add-on installed before the record existed
// gets one from its current bundle, whatever it is supervised as now, before any
// delivery can replace that bundle. An add-on whose units cannot be established
// is reported in failures rather than treated as having none.
func establishInstalledSystemdUnits(unitDir, addonsRoot string) (map[string]addonUnitInventory, map[string]string, error) {
	entries, err := os.ReadDir(addonsRoot)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil, nil
	}
	if err != nil {
		return nil, nil, fmt.Errorf("read add-on staging root: %w", err)
	}

	var out map[string]addonUnitInventory
	var failures map[string]string
	for _, e := range entries {
		if !e.IsDir() || !safeAddonSegment(e.Name()) {
			continue
		}
		inv, err := establishAddonSystemdUnits(unitDir, addonsRoot, e.Name())
		if err != nil {
			if failures == nil {
				failures = make(map[string]string)
			}
			failures[e.Name()] = err.Error()
			continue
		}
		if len(inv.all()) > 0 {
			if out == nil {
				out = make(map[string]addonUnitInventory)
			}
			out[e.Name()] = inv
		}
	}

	return out, failures, nil
}

func establishAddonSystemdUnits(unitDir, addonsRoot, id string) (addonUnitInventory, error) {
	if _, err := os.Lstat(addonInstalledUnitsPath(addonsRoot, id)); err == nil {
		return readAddonUnitInventory(addonsRoot, id)
	} else if !errors.Is(err, os.ErrNotExist) {
		return addonUnitInventory{}, fmt.Errorf("inspect installed systemd units: %w", err)
	}
	current := filepath.Join(addonsRoot, id, addonCurrentLink)
	staged, err := readStagedSystemdUnits(current)
	if err != nil || len(staged) == 0 {
		return addonUnitInventory{}, err
	}
	inv, err := legacySystemdUnitInventory(unitDir, current, staged)
	if err != nil {
		return addonUnitInventory{}, err
	}
	if err := writeAddonUnitInventory(addonsRoot, id, inv); err != nil {
		return addonUnitInventory{}, err
	}
	return inv, nil
}

// legacySystemdUnitInventory derives the record for an add-on staged before the
// record existed. A unit is owned only when the activation record an earlier
// agent wrote after a successful install names it and the unit file installed
// on the host is byte-identical to the staged one. Every other unit may be the
// remnant of an interrupted delivery, or another add-on's later install, so it
// is tentative. An activation record that cannot be read is an error, so the
// derivation is retried rather than recorded.
func legacySystemdUnitInventory(unitDir, currentDir string, staged []string) (addonUnitInventory, error) {
	data, err := os.ReadFile(filepath.Join(currentDir, addonSystemdActivationMetaFile))
	if errors.Is(err, os.ErrNotExist) {
		return addonUnitInventory{Tentative: staged}, nil
	}
	if err != nil {
		return addonUnitInventory{}, fmt.Errorf("read activation record: %w", err)
	}
	var meta addonSystemdActivationMetadata
	if err := json.Unmarshal(data, &meta); err != nil {
		return addonUnitInventory{}, fmt.Errorf("%w: %s", errDecodeAddonActivationRecord, err.Error())
	}
	var owned []string
	for _, unit := range meta.Units {
		if validateAddonUnitName(unit) != nil || !slices.Contains(staged, unit) || slices.Contains(owned, unit) {
			continue
		}
		installed, err := os.ReadFile(filepath.Join(unitDir, unit))
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return addonUnitInventory{}, fmt.Errorf("read installed unit %s: %w", unit, err)
		}
		bundled, err := os.ReadFile(filepath.Join(currentDir, unit))
		if err != nil {
			return addonUnitInventory{}, fmt.Errorf("read staged unit %s: %w", unit, err)
		}
		if bytes.Equal(installed, bundled) {
			owned = append(owned, unit)
		}
	}
	sort.Strings(owned)
	return addonUnitInventory{Owned: owned, Tentative: stringsNotIn(staged, owned)}, nil
}

// ensureAddonUnitInventory gives an add-on an installed-unit record before a
// systemd delivery stages anything, so a bundle staged afterwards is never
// taken for an install that predates the record.
func ensureAddonUnitInventory(unitDir, addonsRoot, id string) error {
	inv, err := establishAddonSystemdUnits(unitDir, addonsRoot, id)
	if err != nil || len(inv.all()) > 0 {
		return err
	}
	if _, err := os.Lstat(addonInstalledUnitsPath(addonsRoot, id)); !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err := os.MkdirAll(filepath.Join(addonsRoot, id), 0o755); err != nil {
		return fmt.Errorf("create add-on staging directory: %w", err)
	}
	return writeAddonUnitInventory(addonsRoot, id, addonUnitInventory{})
}

// pickPrimarySystemdUnit selects the unit to `enable --now` for a supervision model: the
// .timer for systemd-timer, the .service for systemd-service. Exactly one matching unit
// must exist; the other units (e.g. a timer's backing .service) are installed but pulled
// in transitively rather than enabled directly.
func pickPrimarySystemdUnit(units []string, supervision string) (string, error) {
	var suffix string
	switch supervision {
	case addonSupervisionSystemdTimer:
		suffix = ".timer"
	case addonSupervisionSystemdService:
		suffix = ".service"
	default:
		return "", fmt.Errorf("%w: %q", ErrAddonSystemdSupervisionUnknown, supervision)
	}

	var matches []string
	for _, u := range units {
		if strings.HasSuffix(u, suffix) {
			matches = append(matches, u)
		}
	}

	if len(matches) != 1 {
		return "", fmt.Errorf("%w: %q expects exactly one %s unit, found %d", ErrAddonSystemdPrimaryAmbiguous, supervision, suffix, len(matches))
	}

	return matches[0], nil
}

// installStagedAddonSystemdUnitsViaUpdater invokes the root-owned, package-owned
// agent-updater to install the discovered units and enable the primary. The non-root
// agent never installs units itself.
func installStagedAddonSystemdUnitsViaUpdater(ctx context.Context, req AddonSystemdInstallRequest) error {
	if len(req.Units) == 0 {
		return ErrAddonSystemdNoUnits
	}
	if err := rejectStagedUnitsExecutingFromWritableTree(req); err != nil {
		return err
	}

	updaterPath, err := ValidatedPrivilegedAgentUpdaterPath()
	if err != nil {
		return fmt.Errorf("locate agent updater for systemd install: %w", err)
	}
	return runSystemdInstallViaUpdater(ctx, req, defaultSystemdUnitDir, updaterPath)
}

// runSystemdInstallViaUpdater checks for a pending device withdrawal before
// the updater's general flag support, so a withdrawal an older updater cannot
// perform is retried rather than refused permanently for another flag.
func runSystemdInstallViaUpdater(ctx context.Context, req AddonSystemdInstallRequest, unitDir, updaterPath string) error {
	cmd, err := systemdInstallUpdaterArgs(req)
	if err != nil {
		return err
	}
	if err := requireDeviceWithdrawal(&cmd, req, unitDir, updaterPath); err != nil {
		return err
	}
	if err := validateAgentUpdaterSupportsFlags(updaterPath, cmd.flags...); err != nil {
		return fmt.Errorf("locate agent updater for systemd install: %w", err)
	}
	if req.beforeInvoke != nil {
		if err := req.beforeInvoke(); err != nil {
			return err
		}
	}

	if err := runAgentUpdaterCommand(ctx, updaterPath, cmd.args...); err != nil {
		return fmt.Errorf("agent-updater systemd install failed: %w", err)
	}

	return nil
}

// rejectStagedUnitsExecutingFromWritableTree applies the updater's writable-tree
// refusal to the staged copies of the units before the updater runs. It is not the
// security boundary -- the updater re-checks the units it materializes from the
// verified artifact -- but it is what makes the refusal permanent. The updater
// reaches a host only through a package upgrade, and one installed before it
// reported this refusal as permanent exits 1, which reads as transient: the
// install was retried on every config poll and held the config unacknowledged.
// The agent self-updates, so its classification is current on every host.
func rejectStagedUnitsExecutingFromWritableTree(req AddonSystemdInstallRequest) error {
	for _, name := range req.Units {
		path, err := resolveStagedAddonUnit(req.RuntimeRoot, req.AddonID, name)
		if err != nil {
			return err
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return fmt.Errorf("read staged addon unit %s: %w", name, err)
		}
		if err := rejectAgentWritableUnitExecPaths(data, req.RuntimeRoot); err != nil {
			return err
		}
	}
	return nil
}

// systemdInstallUpdaterArgs builds the agent-updater command line that verifies,
// materializes and enables a staged add-on's systemd units.
func systemdInstallUpdaterArgs(req AddonSystemdInstallRequest) (agentUpdaterArgs, error) {
	var cmd agentUpdaterArgs
	cmd.set(updaterflags.AddonID, req.AddonID)
	cmd.set(updaterflags.AddonVersion, req.Version)
	cmd.set(updaterflags.AddonBinary, req.BinaryName)
	cmd.set(updaterflags.AddonSHA256, req.ArtifactSHA256)
	cmd.set(updaterflags.AddonSignature, req.Signature)
	cmd.set(updaterflags.AddonArtifact, req.ArtifactPath)
	cmd.set(updaterflags.AddonSystemdInstall, strings.Join(req.Units, ","))
	cmd.set(updaterflags.AddonSystemdEnable, req.Enable)
	if req.RunTimerNow {
		cmd.enable(updaterflags.AddonSystemdRunTimerNow)
	}
	if len(req.Capabilities) > 0 {
		normalized, err := normalizeAddonCapabilities(req.Capabilities)
		if err != nil {
			return agentUpdaterArgs{}, err
		}
		cmd.set(updaterflags.AddonCapabilities, strings.Join(normalized, ","))
	}
	devices, err := normalizeAddonDevices(req.Devices)
	if err != nil {
		return agentUpdaterArgs{}, err
	}
	if len(devices) > 0 {
		cmd.set(updaterflags.AddonDevices, strings.Join(devices, ","))
	}
	if req.PrivilegedRoot != "" {
		cmd.set(updaterflags.PrivilegedRoot, req.PrivilegedRoot)
	}
	if req.StateSnapshotPath != "" {
		cmd.set(updaterflags.AddonStateSnapshot, req.StateSnapshotPath)
	}

	// Pass the manifest resource limits as JSON so the root-owned updater can write
	// a systemd drop-in (CPUQuota/MemoryMax/...) for the enabled unit. Omitted when
	// no limits are declared.
	if !req.Resources.IsZero() {
		encoded, err := json.Marshal(req.Resources)
		if err != nil {
			return agentUpdaterArgs{}, fmt.Errorf("encode add-on systemd resource limits: %w", err)
		}
		cmd.set(updaterflags.AddonSystemdResources, string(encoded))
	}

	return cmd, nil
}

// uninstallAddonSystemdUnitsViaUpdater invokes the root-owned agent-updater to disable +
// remove an add-on's previously-installed units (assignment disabled or unassigned).
func uninstallAddonSystemdUnitsViaUpdater(ctx context.Context, units []string) error {
	if len(units) == 0 {
		return nil
	}

	cmd := systemdUninstallUpdaterArgs(units)
	updaterPath, err := ValidatedPrivilegedAgentUpdaterPath(cmd.flags...)
	if err != nil {
		return fmt.Errorf("locate agent updater for systemd uninstall: %w", err)
	}

	if err := runAgentUpdaterCommand(ctx, updaterPath, cmd.args...); err != nil {
		return fmt.Errorf("agent-updater systemd uninstall failed: %w", err)
	}

	return trustedSystemHost().confirmUnitsRemoved(ctx, units)
}

// systemdUninstallUpdaterArgs builds the agent-updater command line that disables
// and removes installed add-on units.
func systemdUninstallUpdaterArgs(units []string) agentUpdaterArgs {
	var cmd agentUpdaterArgs
	cmd.set(updaterflags.AddonSystemdUninstall, strings.Join(units, ","))

	return cmd
}

// stringsNotIn returns the elements of a that are not present in b.
func stringsNotIn(a, b []string) []string {
	if len(a) == 0 {
		return nil
	}
	set := make(map[string]bool, len(b))
	for _, s := range b {
		set[s] = true
	}
	var out []string
	for _, s := range a {
		if !set[s] {
			out = append(out, s)
		}
	}

	return out
}

// systemdAddonsToRemove returns the installed systemd add-ons (id -> unit names) that are
// no longer desired (disabled or unassigned), so the caller can uninstall their units.
func systemdAddonsToRemove(installed map[string]addonUnitInventory, desired map[string]bool) map[string][]string {
	var toRemove map[string][]string
	for id, inv := range installed {
		if desired[id] {
			continue
		}
		if toRemove == nil {
			toRemove = make(map[string][]string)
		}
		toRemove[id] = inv.all()
	}

	return toRemove
}
