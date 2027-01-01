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
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent/updaterflags"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

func buildSignedSidecarTarball(t *testing.T, priv ed25519.PrivateKey, binName string, binBytes []byte) ([]byte, string, string) {
	t.Helper()

	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for _, entry := range []struct {
		name string
		mode int64
		body []byte
	}{
		{name: binName, mode: 0o755, body: binBytes},
		{name: "addon.yaml", mode: 0o644, body: []byte("id: trapd\nversion: 0.1.1\n")},
	} {
		hdr := &tar.Header{
			Name:     entry.name,
			Mode:     entry.mode,
			Size:     int64(len(entry.body)),
			Typeflag: tar.TypeReg,
		}
		if err := tw.WriteHeader(hdr); err != nil {
			t.Fatalf("write tar header %s: %v", entry.name, err)
		}
		if _, err := tw.Write(entry.body); err != nil {
			t.Fatalf("write tar body %s: %v", entry.name, err)
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatalf("close tar: %v", err)
	}
	if err := gz.Close(); err != nil {
		t.Fatalf("close gzip: %v", err)
	}

	data := buf.Bytes()
	sum := sha256.Sum256(data)
	sig := ed25519.Sign(priv, data)
	return data, hex.EncodeToString(sum[:]), base64.StdEncoding.EncodeToString(sig)
}

func TestInstallAddonSidecarMaterializesSetsCapsAndPublishes(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	pubKey := base64.StdEncoding.EncodeToString(pub)

	tmp := t.TempDir()
	runtimeRoot := filepath.Join(tmp, "runtime")
	privRoot := filepath.Join(tmp, "priv")
	writableVersionDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), "trapd", addonVersionsDir, "0.1.1")
	if err := os.MkdirAll(writableVersionDir, 0o755); err != nil {
		t.Fatalf("mkdir staging dir: %v", err)
	}

	data, shaHex, sig := buildSignedSidecarTarball(t, priv, "serviceradar-trapd-addon", []byte("trapd-bin"))
	artPath := filepath.Join(writableVersionDir, "artifact.tar.gz")
	if err := os.WriteFile(artPath, data, 0o644); err != nil {
		t.Fatalf("write artifact: %v", err)
	}

	setcapLog := filepath.Join(tmp, "setcap.log")
	setcapPath := filepath.Join(tmp, "setcap")
	setcapScript := "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '" + setcapLog + "'\nexit 0\n"
	if err := os.WriteFile(setcapPath, []byte(setcapScript), 0o755); err != nil {
		t.Fatalf("write fake setcap: %v", err)
	}

	host := trustedSystemHost()
	host.setcapPath = setcapPath
	host.chconPath = filepath.Join(tmp, "missing-chcon")

	req := AddonSidecarInstallRequest{
		RuntimeRoot:      runtimeRoot,
		PrivilegedRoot:   privRoot,
		AddonID:          "trapd",
		Version:          "0.1.1",
		BinaryName:       "serviceradar-trapd-addon",
		ArtifactPath:     artPath,
		ArtifactSHA256:   shaHex,
		Signature:        sig,
		SigningPublicKey: pubKey,
		Capabilities:     []string{"CAP_NET_BIND_SERVICE"},
	}

	got, err := host.installSidecar(t.Context(), req)
	if err != nil {
		t.Fatalf("installSidecar: %v", err)
	}
	wantBin := filepath.Join(privRoot, "trapd", addonCurrentLink, "serviceradar-trapd-addon")
	if got != wantBin {
		t.Fatalf("installSidecar path = %q, want %q", got, wantBin)
	}

	versionDir := filepath.Join(privRoot, "trapd", addonVersionsDir, "0.1.1")
	dirInfo, err := os.Stat(versionDir)
	if err != nil {
		t.Fatalf("stat privileged version dir: %v", err)
	}
	if dirInfo.Mode().Perm() != 0o755 {
		t.Fatalf("privileged version dir mode = %o, want 0755", dirInfo.Mode().Perm())
	}

	logData, err := os.ReadFile(setcapLog)
	if err != nil {
		t.Fatalf("read setcap log: %v", err)
	}
	logLine := strings.TrimSpace(string(logData))
	if !strings.HasPrefix(logLine, "cap_net_bind_service=+ep ") {
		t.Fatalf("setcap args = %q, want cap_net_bind_service=+ep prefix", logLine)
	}
	if !strings.Contains(logLine, privRoot) || strings.Contains(logLine, runtimeRoot) {
		t.Fatalf("setcap targeted wrong tree: %q", logLine)
	}

	if currentBin, ok := sidecarPrivilegedBinaryCurrent(
		privRoot, "trapd", "0.1.1", "serviceradar-trapd-addon", shaHex, sig, []string{"cap_net_bind_service"},
	); !ok || currentBin != wantBin {
		t.Fatalf("sidecarPrivilegedBinaryCurrent = (%q, %v), want (%q, true)", currentBin, ok, wantBin)
	}
	if _, ok := sidecarPrivilegedBinaryCurrent(
		privRoot, "trapd", "0.1.1", "serviceradar-trapd-addon", shaHex, sig, []string{"cap_net_raw"},
	); ok {
		t.Fatal("sidecarPrivilegedBinaryCurrent accepted mismatched capabilities")
	}

	// Deterministic contract failures must fail closed.
	badCases := []struct {
		name string
		edit func(*AddonSidecarInstallRequest)
		want error
	}{
		{
			name: "unsigned",
			edit: func(r *AddonSidecarInstallRequest) { r.Signature = "" },
			want: ErrAddonSignatureRequired,
		},
		{
			name: "empty capabilities",
			edit: func(r *AddonSidecarInstallRequest) { r.Capabilities = nil },
			want: ErrAddonCapabilityNone,
		},
		{
			name: "disallowed capability",
			edit: func(r *AddonSidecarInstallRequest) { r.Capabilities = []string{"CAP_SYS_ADMIN"} },
			want: ErrAddonCapabilityUnsafe,
		},
		{
			name: "forged signature",
			edit: func(r *AddonSidecarInstallRequest) { r.Signature = base64.StdEncoding.EncodeToString([]byte("forged")) },
			want: ErrAddonSignatureInvalid,
		},
	}
	for _, tc := range badCases {
		t.Run(tc.name, func(t *testing.T) {
			r := req
			tc.edit(&r)
			if _, err := host.installSidecar(t.Context(), r); !errors.Is(err, tc.want) {
				t.Fatalf("installSidecar(%s) err = %v, want %v", tc.name, err, tc.want)
			}
		})
	}
}

func TestSidecarInstallUpdaterArgs(t *testing.T) {
	cmd, err := sidecarInstallUpdaterArgs(AddonSidecarInstallRequest{
		PrivilegedRoot: "/usr/lib/serviceradar/addons",
		AddonID:        "log-collector",
		Version:        "0.1.1",
		BinaryName:     "serviceradar-log-collector-addon",
		ArtifactPath:   "/var/lib/serviceradar/agent/addons/log-collector/versions/0.1.1/artifact.tar.gz",
		ArtifactSHA256: "abc",
		Signature:      "sig",
		Capabilities:   []string{"CAP_NET_BIND_SERVICE", " cap_net_raw ", "cap_net_bind_service"},
	})
	if err != nil {
		t.Fatalf("sidecarInstallUpdaterArgs: %v", err)
	}
	wantArgs := []string{
		"--" + updaterflags.AddonSidecarInstall,
		"--" + updaterflags.AddonID, "log-collector",
		"--" + updaterflags.AddonVersion, "0.1.1",
		"--" + updaterflags.AddonBinary, "serviceradar-log-collector-addon",
		"--" + updaterflags.AddonSHA256, "abc",
		"--" + updaterflags.AddonSignature, "sig",
		"--" + updaterflags.AddonArtifact, "/var/lib/serviceradar/agent/addons/log-collector/versions/0.1.1/artifact.tar.gz",
		"--" + updaterflags.AddonCapabilities, "cap_net_bind_service,cap_net_raw",
		"--" + updaterflags.PrivilegedRoot, "/usr/lib/serviceradar/addons",
	}
	if !reflect.DeepEqual(cmd.args, wantArgs) {
		t.Fatalf("args = %v, want %v", cmd.args, wantArgs)
	}
}

func stageTestSidecarFixture(t *testing.T, runtimeRoot, addonID, version, binName, shaHex, signature string, data []byte) {
	t.Helper()

	vDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), addonID, addonVersionsDir, version)
	if err := os.MkdirAll(vDir, 0o755); err != nil {
		t.Fatalf("mkdir staging dir for %s: %v", addonID, err)
	}
	if err := os.WriteFile(filepath.Join(vDir, "artifact.bin"), data, 0o644); err != nil {
		t.Fatalf("write artifact for %s: %v", addonID, err)
	}
	if err := os.WriteFile(filepath.Join(vDir, binName), data, 0o755); err != nil {
		t.Fatalf("write binary for %s: %v", addonID, err)
	}
	if err := writeAddonStageMetadata(vDir, addonStageMetadata{
		AddonID:        addonID,
		Version:        version,
		BinaryName:     binName,
		ArtifactObject: "addons/" + addonID + "/" + version + "/" + addonID + ".bin",
		ArtifactSHA256: shaHex,
		Signature:      signature,
	}); err != nil {
		t.Fatalf("write stage meta for %s: %v", addonID, err)
	}
	if err := switchAddonCurrentSymlink(filepath.Join(resolveAddonArtifactRoot(runtimeRoot), addonID), filepath.Join(addonVersionsDir, version)); err != nil {
		t.Fatalf("switch current for %s: %v", addonID, err)
	}
}

func TestBuildSidecarAddonSpecPrivilegedCapabilities(t *testing.T) {
	tmp := t.TempDir()
	runtimeRoot := filepath.Join(tmp, "runtime")
	privRoot := filepath.Join(tmp, "priv")
	data := []byte("fake-elf-binary")
	sum := sha256.Sum256(data)
	shaHex := hex.EncodeToString(sum[:])

	stageTestSidecarFixture(t, runtimeRoot, "trapd", "0.1.1", "serviceradar-trapd-addon", shaHex, "sig", data)
	stageTestSidecarFixture(t, runtimeRoot, "plain", "0.1.0", "serviceradar-plain-addon", shaHex, "", data)

	now := time.Now()
	newLoop := func(install installSidecarFn) *PushLoop {
		return &PushLoop{
			logger: logger.NewTestLogger(),
			server: &Server{},
			addonHost: systemdAddonHost{
				runtimeRoot:    runtimeRoot,
				privilegedRoot: privRoot,
				installSidecar: install,
			},
		}
	}

	t.Run("unsigned with capabilities fails closed", func(t *testing.T) {
		called := false
		pl := newLoop(func(context.Context, AddonSidecarInstallRequest) (string, error) {
			called = true
			return "", nil
		})
		a := &proto.AddonAssignmentConfig{
			AddonId:           "trapd",
			Version:           "0.1.1",
			Delivery:          addonDeliveryPushedArtifact,
			BinaryPath:        "serviceradar-trapd-addon",
			ArtifactObjectKey: "addons/trapd/0.1.1/trapd.bin",
			ArtifactSha256:    shaHex,
			OsCapabilities:    []string{"CAP_NET_BIND_SERVICE"},
		}
		_, ok, disp := pl.buildSidecarAddonSpec(t.Context(), a, a.GetDelivery(), now)
		if ok || disp != addonDeliveryPermanentFailure || called {
			t.Fatalf("got (ok=%v, disp=%v, called=%v), want (false, permanent, false)", ok, disp, called)
		}
	})

	t.Run("disallowed capability fails closed", func(t *testing.T) {
		called := false
		pl := newLoop(func(context.Context, AddonSidecarInstallRequest) (string, error) {
			called = true
			return "", nil
		})
		a := &proto.AddonAssignmentConfig{
			AddonId:           "trapd",
			Version:           "0.1.1",
			Delivery:          addonDeliveryPushedArtifact,
			BinaryPath:        "serviceradar-trapd-addon",
			ArtifactObjectKey: "addons/trapd/0.1.1/trapd.bin",
			ArtifactSha256:    shaHex,
			ArtifactSignature: "sig",
			OsCapabilities:    []string{"CAP_SYS_ADMIN"},
		}
		_, ok, disp := pl.buildSidecarAddonSpec(t.Context(), a, a.GetDelivery(), now)
		if ok || disp != addonDeliveryPermanentFailure || called {
			t.Fatalf("got (ok=%v, disp=%v, called=%v), want (false, permanent, false)", ok, disp, called)
		}
	})

	t.Run("signed with capabilities installs once and uses privileged binary", func(t *testing.T) {
		calls := 0
		wantPrivBin := filepath.Join(privRoot, "trapd", addonCurrentLink, "serviceradar-trapd-addon")
		pl := newLoop(func(_ context.Context, req AddonSidecarInstallRequest) (string, error) {
			calls++
			if !reflect.DeepEqual(req.Capabilities, []string{"cap_net_bind_service"}) {
				t.Fatalf("caps = %v, want [cap_net_bind_service]", req.Capabilities)
			}
			vDir := filepath.Join(privRoot, req.AddonID, addonVersionsDir, req.Version)
			if err := os.MkdirAll(vDir, 0o755); err != nil {
				return "", err
			}
			if err := os.WriteFile(filepath.Join(vDir, req.BinaryName), data, 0o755); err != nil {
				return "", err
			}
			if err := writeAddonSidecarActivationMetadata(vDir, addonSidecarActivationMetadata{
				AddonID:        req.AddonID,
				Version:        req.Version,
				BinaryName:     req.BinaryName,
				ArtifactSHA256: req.ArtifactSHA256,
				Signature:      req.Signature,
				Capabilities:   req.Capabilities,
			}); err != nil {
				return "", err
			}
			if err := switchAddonCurrentSymlink(filepath.Join(privRoot, req.AddonID), filepath.Join(addonVersionsDir, req.Version)); err != nil {
				return "", err
			}
			return wantPrivBin, nil
		})
		a := &proto.AddonAssignmentConfig{
			AddonId:           "trapd",
			Version:           "0.1.1",
			Delivery:          addonDeliveryPushedArtifact,
			BinaryPath:        "serviceradar-trapd-addon",
			ArtifactObjectKey: "addons/trapd/0.1.1/trapd.bin",
			ArtifactSha256:    shaHex,
			ArtifactSignature: "sig",
			OsCapabilities:    []string{"CAP_NET_BIND_SERVICE"},
		}
		spec, ok, disp := pl.buildSidecarAddonSpec(t.Context(), a, a.GetDelivery(), now)
		if !ok || disp != addonDeliverySucceeded || spec.BinaryPath != wantPrivBin || calls != 1 {
			t.Fatalf("first call got (ok=%v, disp=%v, bin=%q, calls=%d)", ok, disp, spec.BinaryPath, calls)
		}
		// Second poll should observe matching activation metadata and skip agent-updater.
		spec2, ok2, disp2 := pl.buildSidecarAddonSpec(t.Context(), a, a.GetDelivery(), now)
		if !ok2 || disp2 != addonDeliverySucceeded || spec2.BinaryPath != wantPrivBin || calls != 1 {
			t.Fatalf("second call got (ok=%v, disp=%v, bin=%q, calls=%d), want calls=1", ok2, disp2, spec2.BinaryPath, calls)
		}
	})

	t.Run("without capabilities does not invoke privileged staging", func(t *testing.T) {
		called := false
		pl := newLoop(func(context.Context, AddonSidecarInstallRequest) (string, error) {
			called = true
			return "", nil
		})
		a := &proto.AddonAssignmentConfig{
			AddonId:           "plain",
			Version:           "0.1.0",
			Delivery:          addonDeliveryPushedArtifact,
			BinaryPath:        "serviceradar-plain-addon",
			ArtifactObjectKey: "addons/plain/0.1.0/plain.bin",
			ArtifactSha256:    shaHex,
		}
		spec, ok, disp := pl.buildSidecarAddonSpec(t.Context(), a, a.GetDelivery(), now)
		wantWritable := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), "plain", addonCurrentLink, "serviceradar-plain-addon")
		if !ok || disp != addonDeliverySucceeded || spec.BinaryPath != wantWritable || called {
			t.Fatalf("got (ok=%v, disp=%v, bin=%q, called=%v)", ok, disp, spec.BinaryPath, called)
		}
	})
}
