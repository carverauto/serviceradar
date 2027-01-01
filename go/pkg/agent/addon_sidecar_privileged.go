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

// Privileged materialization and file-capability application for pushed-artifact
// agent-sidecar add-ons that declare requires.os_capabilities (e.g.
// CAP_NET_BIND_SERVICE for log-collector UDP 514 and trapd UDP 162).
//
// Like systemd add-ons, the non-root agent stages the downloaded artifact and
// delegates verification, root-owned extraction, setcap, symlink publication,
// and SELinux relabeling to serviceradar-agent-updater. Unlike systemd bundles,
// the published version directory is mode 0755 (root-owned, non-writable) so the
// non-root agent can exec the verified binary directly.

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/agent/updaterflags"
)

const (
	addonSidecarActivationMetaFile = ".serviceradar-sidecar-activation.json"
	addonSidecarDirMode            = 0o755
)

// AddonSidecarInstallRequest describes a privileged materialization + setcap of
// one pushed-artifact agent-sidecar add-on binary.
type AddonSidecarInstallRequest struct {
	RuntimeRoot      string   // agent release runtime root ("" -> package default)
	PrivilegedRoot   string   // privileged add-on runtime root ("" -> /usr/lib/serviceradar/addons)
	AddonID          string   // add-on id (a single safe path segment)
	Version          string   // target version (a single safe path segment)
	BinaryName       string   // staged binary filename (a single safe path segment)
	ArtifactPath     string   // path to the staged artifact archive ("" -> default staging location)
	ArtifactSHA256   string   // expected artifact SHA256 digest
	Signature        string   // Ed25519 signature of the artifact
	SigningPublicKey string   // verification trust root ("" -> embedded release key)
	Capabilities     []string // Linux file capabilities applied to the verified privileged binary
}

type addonSidecarActivationMetadata struct {
	AddonID        string   `json:"addon_id"`
	Version        string   `json:"version"`
	BinaryName     string   `json:"binary_name"`
	ArtifactSHA256 string   `json:"artifact_sha256"`
	Signature      string   `json:"signature,omitempty"`
	Capabilities   []string `json:"capabilities"`
}

type installSidecarFn func(ctx context.Context, req AddonSidecarInstallRequest) (string, error)

// InstallAddonSidecar is the privileged operation invoked inside the root-owned
// agent-updater: it verifies the signed artifact, materializes a root-owned
// non-writable version directory under /usr/lib/serviceradar/addons/<id>,
// applies the allowlisted file capabilities with setcap, switches the current
// symlink, and relabels executables for SELinux.
func InstallAddonSidecar(ctx context.Context, req AddonSidecarInstallRequest) error {
	if strings.TrimSpace(req.SigningPublicKey) == "" {
		req.SigningPublicKey = embeddedReleaseSigningPublicKey()
	}

	_, err := trustedSystemHost().installSidecar(ctx, req)
	return err
}

func (h systemHost) installSidecar(ctx context.Context, req AddonSidecarInstallRequest) (string, error) {
	caps, err := validateAddonSidecarInstallRequest(req)
	if err != nil {
		return "", err
	}

	artifactReq := AddonSystemdInstallRequest{
		RuntimeRoot:      req.RuntimeRoot,
		PrivilegedRoot:   req.PrivilegedRoot,
		AddonID:          req.AddonID,
		Version:          req.Version,
		BinaryName:       req.BinaryName,
		ArtifactPath:     req.ArtifactPath,
		ArtifactSHA256:   req.ArtifactSHA256,
		Signature:        req.Signature,
		SigningPublicKey: req.SigningPublicKey,
		Capabilities:     caps,
	}

	data, wantSHA, err := readVerifiedAddonArtifact(artifactReq)
	if err != nil {
		return "", err
	}

	privRoot, candidateDir, err := extractPrivilegedCandidate(artifactReq, data, wantSHA)
	if err != nil {
		return "", err
	}
	defer func() { _ = os.RemoveAll(candidateDir) }()

	// os.MkdirTemp creates 0700; agent-sidecar binaries are exec'd by the
	// non-root serviceradar agent, so make the root-owned dir traversable
	// without granting write access.
	if err := os.Chmod(candidateDir, addonSidecarDirMode); err != nil {
		return "", fmt.Errorf("set privileged sidecar dir mode: %w", err)
	}

	if err := writeAddonSidecarActivationMetadata(candidateDir, addonSidecarActivationMetadata{
		AddonID:        req.AddonID,
		Version:        req.Version,
		BinaryName:     req.BinaryName,
		ArtifactSHA256: wantSHA,
		Signature:      strings.TrimSpace(req.Signature),
		Capabilities:   caps,
	}); err != nil {
		return "", err
	}

	if err := h.applyAddonCapabilitiesIn(ctx, AddonCapabilityRequest{
		RuntimeRoot:    req.RuntimeRoot,
		PrivilegedRoot: privRoot,
		AddonID:        req.AddonID,
		BinaryName:     req.BinaryName,
		Capabilities:   caps,
	}, filepath.Join(addonVersionsDir, filepath.Base(candidateDir))); err != nil {
		return "", err
	}

	_, commitPrivVersion, err := h.publishPrivilegedCandidate(artifactReq, privRoot, candidateDir)
	if err != nil {
		return "", err
	}
	commitPrivVersion()

	return filepath.Join(privRoot, req.AddonID, addonCurrentLink, req.BinaryName), nil
}

func validateAddonSidecarInstallRequest(req AddonSidecarInstallRequest) ([]string, error) {
	if !safeAddonSegment(req.AddonID) {
		return nil, fmt.Errorf("%w: addon_id %q", ErrAddonUnsafePath, req.AddonID)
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

	return normalizeAddonCapabilities(req.Capabilities)
}

func writeAddonSidecarActivationMetadata(versionDir string, meta addonSidecarActivationMetadata) error {
	meta.Capabilities = sortedStrings(meta.Capabilities)

	data, err := json.Marshal(meta)
	if err != nil {
		return fmt.Errorf("marshal addon sidecar activation metadata: %w", err)
	}

	data = append(data, '\n')
	if err := writeAddonFileAtomic(filepath.Join(versionDir, addonSidecarActivationMetaFile), data, addonManifestMode); err != nil {
		return fmt.Errorf("write addon sidecar activation metadata: %w", err)
	}

	return nil
}

// sidecarPrivilegedBinaryCurrent reports whether privRoot already holds the
// verified sidecar binary matching version, binary name, digest, signature, and
// normalized capability set, returning its current symlink path when current.
func sidecarPrivilegedBinaryCurrent(
	privRoot, addonID, version, binName, wantSHA, signature string,
	normalizedCaps []string,
) (string, bool) {
	if !safeAddonSegment(addonID) || !safeAddonSegment(version) || !safeAddonSegment(binName) {
		return "", false
	}

	addonDir := filepath.Join(privRoot, addonID)
	target, ok := readAddonCurrentTarget(addonDir)
	if !ok || target != filepath.Join(addonVersionsDir, version) {
		return "", false
	}

	versionDir := filepath.Join(addonDir, addonVersionsDir, version)
	data, err := os.ReadFile(filepath.Join(versionDir, addonSidecarActivationMetaFile))
	if err != nil {
		return "", false
	}

	var meta addonSidecarActivationMetadata
	if err := json.Unmarshal(data, &meta); err != nil {
		return "", false
	}

	if strings.TrimSpace(meta.AddonID) != addonID ||
		strings.TrimSpace(meta.Version) != version ||
		strings.TrimSpace(meta.BinaryName) != binName ||
		!strings.EqualFold(strings.TrimSpace(meta.ArtifactSHA256), strings.TrimSpace(wantSHA)) ||
		strings.TrimSpace(meta.Signature) != strings.TrimSpace(signature) ||
		!slices.Equal(sortedStrings(meta.Capabilities), sortedStrings(normalizedCaps)) {
		return "", false
	}

	resolved := filepath.Join(addonDir, addonCurrentLink, binName)
	info, err := os.Stat(resolved)
	if err != nil || !info.Mode().IsRegular() {
		return "", false
	}

	return resolved, true
}

func sidecarInstallUpdaterArgs(req AddonSidecarInstallRequest) (agentUpdaterArgs, error) {
	caps, err := normalizeAddonCapabilities(req.Capabilities)
	if err != nil {
		return agentUpdaterArgs{}, err
	}

	var cmd agentUpdaterArgs
	cmd.enable(updaterflags.AddonSidecarInstall)
	cmd.set(updaterflags.AddonID, req.AddonID)
	cmd.set(updaterflags.AddonVersion, req.Version)
	cmd.set(updaterflags.AddonBinary, req.BinaryName)
	cmd.set(updaterflags.AddonSHA256, req.ArtifactSHA256)
	cmd.set(updaterflags.AddonSignature, req.Signature)
	cmd.set(updaterflags.AddonArtifact, req.ArtifactPath)
	cmd.set(updaterflags.AddonCapabilities, strings.Join(caps, ","))
	if req.PrivilegedRoot != "" {
		cmd.set(updaterflags.PrivilegedRoot, req.PrivilegedRoot)
	}

	return cmd, nil
}

func installStagedAddonSidecarViaUpdater(ctx context.Context, req AddonSidecarInstallRequest) (string, error) {
	cmd, err := sidecarInstallUpdaterArgs(req)
	if err != nil {
		return "", err
	}

	updaterPath, err := ValidatedPrivilegedAgentUpdaterPath(cmd.flags...)
	if err != nil {
		return "", fmt.Errorf("locate agent updater for sidecar install: %w", err)
	}

	if err := runAgentUpdaterCommand(ctx, updaterPath, cmd.args...); err != nil {
		return "", fmt.Errorf("agent-updater sidecar install failed: %w", err)
	}

	privRoot := resolvePrivilegedAddonRoot(req.PrivilegedRoot, req.RuntimeRoot)
	return filepath.Join(privRoot, req.AddonID, addonCurrentLink, req.BinaryName), nil
}
