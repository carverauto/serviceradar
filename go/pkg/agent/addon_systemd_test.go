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
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"os/user"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/proto"
)

// fixtureSystemHost returns the trusted host with its unit directory moved
// to unitDir, so a test never writes the real system unit directory. Tests point
// the helper paths at synthetic executables as they need them.
func fixtureSystemHost(unitDir string) systemHost {
	host := trustedSystemHost()
	host.unitDir = unitDir
	host.serviceIdentity = func(userName, groupName string) (int, bool, error) {
		gid, asRoot, err := hostServiceIdentity(userName, groupName)
		var unknownUser user.UnknownUserError
		var unknownGroup user.UnknownGroupError
		if errors.As(err, &unknownUser) || errors.As(err, &unknownGroup) {
			return os.Getegid(), false, nil
		}
		return gid, asRoot, err
	}
	return host
}

func TestPrivilegedSystemToolsIgnoreCallerPATH(t *testing.T) {
	trustedDir := t.TempDir()
	callerDir := t.TempDir()
	trustedSystemctlLog := filepath.Join(trustedDir, "systemctl.log")
	callerSystemctlLog := filepath.Join(callerDir, "systemctl.log")
	trustedChconLog := filepath.Join(trustedDir, "chcon.log")
	callerChconLog := filepath.Join(callerDir, "chcon.log")

	writeCommandFixture(t, filepath.Join(trustedDir, "systemctl"), trustedSystemctlLog)
	writeCommandFixture(t, filepath.Join(callerDir, "systemctl"), callerSystemctlLog)
	writeCommandFixture(t, filepath.Join(trustedDir, "chcon"), trustedChconLog)
	writeCommandFixture(t, filepath.Join(callerDir, "chcon"), callerChconLog)

	host := fixtureSystemHost(t.TempDir())
	host.systemctlPath = filepath.Join(trustedDir, "systemctl")
	host.chconPath = filepath.Join(trustedDir, "chcon")
	t.Setenv("PATH", callerDir)

	if err := host.runSystemctl(context.Background(), "daemon-reload"); err != nil {
		t.Fatalf("run trusted systemctl: %v", err)
	}
	host.relabelPathAsBinT("/synthetic/addon")

	for _, path := range []string{trustedSystemctlLog, trustedChconLog} {
		if _, err := os.Stat(path); err != nil {
			t.Fatalf("trusted helper was not executed: %v", err)
		}
	}
	for _, path := range []string{callerSystemctlLog, callerChconLog} {
		if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("caller PATH helper executed: %s", path)
		}
	}
}

func writeCommandFixture(t *testing.T, path, logPath string) {
	t.Helper()
	script := "#!/bin/sh\n: > " + logPath + "\n"
	if err := os.WriteFile(path, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
}

func TestValidateAddonUnitName(t *testing.T) {
	ok := []string{"serviceradar-netprobe.service", "serviceradar-bumblebee-scan.timer"}
	for _, name := range ok {
		if err := validateAddonUnitName(name); err != nil {
			t.Fatalf("validateAddonUnitName(%q) = %v, want nil", name, err)
		}
	}

	bad := []string{
		"../escape.service",     // traversal
		"sub/dir.service",       // separator
		"serviceradar-netprobe", // no unit suffix
		"serviceradar.conf",     // wrong suffix
		"",                      // empty
	}
	for _, name := range bad {
		if err := validateAddonUnitName(name); !errors.Is(err, ErrAddonUnitNameUnsafe) {
			t.Fatalf("validateAddonUnitName(%q) = %v, want ErrAddonUnitNameUnsafe", name, err)
		}
	}
}

// stageTestAddonUnit writes a staged unit file under <addonsRoot>/np/versions/1.0.0 and
// points the add-on's `current` symlink at it (mirroring a staged bundle's layout).
func stageTestAddonUnit(t *testing.T, addonsRoot, unitName, content string) {
	t.Helper()
	versionDir := filepath.Join(addonsRoot, "np", addonVersionsDir, "1.0.0")
	if err := os.MkdirAll(versionDir, 0o755); err != nil {
		t.Fatalf("mkdir version dir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(versionDir, unitName), []byte(content), 0o644); err != nil {
		t.Fatalf("write unit: %v", err)
	}
	current := filepath.Join(addonsRoot, "np", addonCurrentLink)
	_ = os.Remove(current)
	if err := os.Symlink(filepath.Join(addonVersionsDir, "1.0.0"), current); err != nil {
		t.Fatalf("symlink current: %v", err)
	}
}

// An updater only reaches a host through a package upgrade, so one installed
// before it reported the writable-tree refusal as permanent exits 1 for it, which
// reads as a transient failure: retried every poll with the agent's config held
// unacknowledged. The agent refuses such a staged unit itself, permanently,
// whatever updater the host has; a unit executing from the privileged tree
// proceeds to the updater.
func TestInstallViaUpdaterRefusesWritableTreeUnitPermanently(t *testing.T) {
	for _, tc := range []struct {
		name, execStart string
		wantRefused     bool
	}{
		{"legacy writable tree", defaultReleaseRuntimeRoot + "/addons/np/current/serviceradar-np", true},
		{"privileged tree", defaultPrivilegedAddonRoot + "/np/current/serviceradar-np", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			tmp := t.TempDir()
			stageTestAddonUnit(t, filepath.Join(tmp, addonsDirName), "serviceradar-np.service",
				"[Service]\nExecStart="+tc.execStart+" -config /etc/np.json\n")

			err := installStagedAddonSystemdUnitsViaUpdater(context.Background(), AddonSystemdInstallRequest{
				RuntimeRoot:    tmp,
				AddonID:        "np",
				Version:        "1.0.0",
				BinaryName:     "serviceradar-np",
				ArtifactSHA256: strings.Repeat("a", 64),
				Signature:      "c2ln",
				Units:          []string{"serviceradar-np.service"},
				Enable:         "serviceradar-np.service",
			})
			refused := errors.Is(err, ErrAddonUnitExecPathUnsafe)
			if refused != tc.wantRefused {
				t.Fatalf("writable-tree refusal = %v, want %v (err %v)", refused, tc.wantRefused, err)
			}
			if tc.wantRefused && !IsPermanentAddonInstallError(err) {
				t.Fatalf("writable-tree refusal must be permanent: %v", err)
			}
		})
	}
}

func TestResolveStagedAddonUnit(t *testing.T) {
	tmp := t.TempDir()
	addonsRoot := filepath.Join(tmp, addonsDirName)
	stageTestAddonUnit(t, addonsRoot, "serviceradar-np.service", "[Service]\nExecStart=/bin/true\n")

	got, err := resolveStagedAddonUnit(tmp, "np", "serviceradar-np.service")
	if err != nil {
		t.Fatalf("resolve: %v", err)
	}
	if filepath.Base(got) != "serviceradar-np.service" {
		t.Fatalf("resolved base = %q", filepath.Base(got))
	}
	if data, err := os.ReadFile(got); err != nil || len(data) == 0 {
		t.Fatalf("resolved unit unreadable: %v", err)
	}

	// Unsafe names and ids are rejected.
	if _, err := resolveStagedAddonUnit(tmp, "np", "../evil.service"); !errors.Is(err, ErrAddonUnitNameUnsafe) {
		t.Fatalf("want ErrAddonUnitNameUnsafe, got %v", err)
	}
	if _, err := resolveStagedAddonUnit(tmp, "../etc", "serviceradar-np.service"); !errors.Is(err, ErrAddonUnsafePath) {
		t.Fatalf("want ErrAddonUnsafePath, got %v", err)
	}
}

func TestResolveStagedAddonUnitEscapeGuard(t *testing.T) {
	tmp := t.TempDir()
	addonsRoot := filepath.Join(tmp, addonsDirName)
	addonDir := filepath.Join(addonsRoot, "np")
	if err := os.MkdirAll(addonDir, 0o755); err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	outside := filepath.Join(tmp, "outside")
	if err := os.MkdirAll(outside, 0o755); err != nil {
		t.Fatalf("mkdir outside: %v", err)
	}
	if err := os.WriteFile(filepath.Join(outside, "serviceradar-np.service"), []byte("x"), 0o644); err != nil {
		t.Fatalf("write outside unit: %v", err)
	}
	if err := os.Symlink(outside, filepath.Join(addonDir, addonCurrentLink)); err != nil {
		t.Fatalf("symlink current->outside: %v", err)
	}

	if _, err := resolveStagedAddonUnit(tmp, "np", "serviceradar-np.service"); !errors.Is(err, ErrAddonUnitEscape) {
		t.Fatalf("want ErrAddonUnitEscape, got %v", err)
	}
}

func TestInstalledBundledUnitsExecuteFromPrivilegedRoot(t *testing.T) {
	units := []struct {
		name       string
		addonID    string
		relPath    string
		wantBinary string
	}{
		{
			name:       "netprobe",
			addonID:    "netprobe",
			relPath:    filepath.Join("..", "..", "..", "addons", "netprobe", "serviceradar-netprobe.service"),
			wantBinary: "/usr/lib/serviceradar/addons/netprobe/current/serviceradar-netprobe",
		},
		{
			name:       "bumblebee",
			addonID:    "bumblebee",
			relPath:    filepath.Join("..", "..", "..", "addons", "bumblebee-scan", "serviceradar-bumblebee-scan.service"),
			wantBinary: "/usr/lib/serviceradar/addons/bumblebee/current/serviceradar-bumblebee-scan",
		},
		{
			name:       "scalibr",
			addonID:    "scalibr-endpoint-inventory",
			relPath:    filepath.Join("..", "..", "..", "addons", "scalibr-endpoint-inventory", "serviceradar-scalibr-endpoint-inventory.service"),
			wantBinary: "/usr/lib/serviceradar/addons/scalibr-endpoint-inventory/current/serviceradar-scalibr-endpoint-inventory",
		},
		{
			name:       "workload-identity",
			addonID:    "workload-identity",
			relPath:    filepath.Join("..", "..", "..", "addons", "workload-identity", "serviceradar-workload-identity.service"),
			wantBinary: "/usr/lib/serviceradar/addons/workload-identity/current/serviceradar-workload-identity",
		},
	}

	for _, tc := range units {
		t.Run(tc.name, func(t *testing.T) {
			bundled, err := os.ReadFile(tc.relPath)
			if err != nil {
				t.Fatalf("read unit file %s: %v", tc.relPath, err)
			}
			unitName := filepath.Base(tc.relPath)
			binary := filepath.Base(tc.wantBinary)
			root := t.TempDir()
			unitDir := filepath.Join(root, "systemd")
			if err := os.MkdirAll(unitDir, 0o755); err != nil {
				t.Fatal(err)
			}
			host := fixtureSystemHost(unitDir)
			host.systemctlPath = installMockSystemctl(t, t.TempDir())

			artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, binary, map[string][]byte{
				unitName: bundled,
			})
			err = host.installUnits(context.Background(), AddonSystemdInstallRequest{
				RuntimeRoot:      root,
				PrivilegedRoot:   filepath.Join(root, "privileged"),
				AddonID:          tc.addonID,
				Version:          "1.0.0",
				BinaryName:       binary,
				ArtifactPath:     artPath,
				ArtifactSHA256:   sha,
				Signature:        sig,
				SigningPublicKey: signingKey,
				Units:            []string{unitName},
				Enable:           unitName,
			})
			if err != nil {
				t.Fatalf("install bundled unit: %v", err)
			}

			installed, err := os.ReadFile(filepath.Join(unitDir, unitName))
			if err != nil {
				t.Fatalf("installed unit missing: %v", err)
			}
			paths := systemdUnitCommandPaths(installed)
			if len(paths) == 0 {
				t.Fatal("installed unit has no executable command")
			}
			for _, path := range paths {
				for _, writable := range writableAddonRoots("") {
					if pathIsWithin(filepath.Clean(path), writable) {
						t.Fatalf("installed command %s executes from the agent-writable tree", path)
					}
				}
			}
			var execStart string
			for _, raw := range strings.Split(joinSystemdContinuations(string(installed)), "\n") {
				line := strings.TrimSpace(raw)
				key, value, ok := strings.Cut(line, "=")
				if ok && strings.TrimSpace(key) == "ExecStart" {
					execStart, _ = systemdCommandPath(value)
					break
				}
			}
			if execStart != tc.wantBinary {
				t.Fatalf("installed ExecStart = %q, want %q", execStart, tc.wantBinary)
			}
		})
	}
}

func TestInstallAddonSystemdUnitsRejectsAgentWritableExecPath(t *testing.T) {
	root := t.TempDir()
	unitDir := filepath.Join(root, "systemd")
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)
	host.systemctlPath = installMockSystemctl(t, t.TempDir())

	writableExec := filepath.Join(resolveAddonArtifactRoot(root), "np", addonCurrentLink, "serviceradar-np")
	publishedExec := "/var/lib/serviceradar/agent/addons/np/current/serviceradar-np"
	for _, execPath := range []string{writableExec, publishedExec} {
		t.Run(execPath, func(t *testing.T) {
			unit := "[Service]\nExecStartPre=+/usr/bin/install -d /run/serviceradar\nExecStartPre=" + execPath + "\nExecStart=" + execPath + "\n"
			artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
				"serviceradar-np.service": []byte(unit),
			})
			err := host.installUnits(context.Background(), AddonSystemdInstallRequest{
				RuntimeRoot:      root,
				PrivilegedRoot:   filepath.Join(root, "privileged"),
				AddonID:          "np",
				Version:          "1.0.0",
				BinaryName:       "serviceradar-np",
				ArtifactPath:     artPath,
				ArtifactSHA256:   sha,
				Signature:        sig,
				SigningPublicKey: signingKey,
				Units:            []string{"serviceradar-np.service"},
				Enable:           "serviceradar-np.service",
			})
			if !errors.Is(err, ErrAddonUnitExecPathUnsafe) {
				t.Fatalf("want ErrAddonUnitExecPathUnsafe, got %v", err)
			}
			if _, statErr := os.Stat(filepath.Join(unitDir, "serviceradar-np.service")); !os.IsNotExist(statErr) {
				t.Fatalf("rejected unit was installed: %v", statErr)
			}
		})
	}

	preOnly := "[Service]\nExecStartPre=" + publishedExec + "\nExecStart=/bin/true\n"
	artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte(preOnly),
	})
	err := host.installUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:      root,
		PrivilegedRoot:   filepath.Join(root, "privileged"),
		AddonID:          "np",
		Version:          "1.0.0",
		BinaryName:       "serviceradar-np",
		ArtifactPath:     artPath,
		ArtifactSHA256:   sha,
		Signature:        sig,
		SigningPublicKey: signingKey,
		Units:            []string{"serviceradar-np.service"},
		Enable:           "serviceradar-np.service",
	})
	if !errors.Is(err, ErrAddonUnitExecPathUnsafe) {
		t.Fatalf("ExecStartPre writable path: want ErrAddonUnitExecPathUnsafe, got %v", err)
	}
}

func TestInstallAddonSystemdUnitsRestoresStateBeforeReenable(t *testing.T) {
	root := t.TempDir()
	unitDir := filepath.Join(root, "systemd")
	stateDir := addonStateDir(root, "np")
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)

	previous := []byte("{\n  \"mode\": \"v1\"\n}\n")
	candidate := []byte("{\n  \"mode\": \"v2\"\n}\n")
	statePath := filepath.Join(stateDir, "bumblebee-scan.json")
	if err := os.WriteFile(statePath, candidate, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(unitDir, "serviceradar-np.service"), []byte("[Service]\nExecStart=/bin/true\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	snap := addonStateSnapshot{dir: stateDir, existed: true, files: map[string][]byte{"bumblebee-scan.json": previous}}
	snapshotPath, err := snap.writeRollback()
	if err != nil {
		t.Fatal(err)
	}

	captured := filepath.Join(root, "captured-state")
	mockDir := t.TempDir()
	script := "#!/bin/sh\nset -eu\ncmd=\"${1:-}\"\nif [ \"$cmd\" = \"enable\" ]; then\n  if [ ! -f \"$ENABLE_ONCE\" ]; then\n    touch \"$ENABLE_ONCE\"\n    exit 1\n  fi\n  cp \"$STATE_FILE\" \"$CAPTURED_STATE\"\nfi\nexit 0\n"
	if err := os.WriteFile(filepath.Join(mockDir, "systemctl"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", mockDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	host.systemctlPath = filepath.Join(mockDir, "systemctl")
	t.Setenv("ENABLE_ONCE", filepath.Join(root, "enabled-once"))
	t.Setenv("STATE_FILE", statePath)
	t.Setenv("CAPTURED_STATE", captured)

	artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte("[Service]\nExecStart=/bin/true\n"),
	})
	err = host.installUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:       root,
		PrivilegedRoot:    filepath.Join(root, "privileged"),
		AddonID:           "np",
		Version:           "2.0.0",
		BinaryName:        "serviceradar-np",
		ArtifactPath:      artPath,
		ArtifactSHA256:    sha,
		Signature:         sig,
		SigningPublicKey:  signingKey,
		Units:             []string{"serviceradar-np.service"},
		Enable:            "serviceradar-np.service",
		StateSnapshotPath: snapshotPath,
	})
	if err == nil {
		t.Fatal("expected activation to fail")
	}
	got, err := os.ReadFile(captured)
	if err != nil {
		t.Fatalf("previous unit was re-enabled without a state snapshot: %v", err)
	}
	if string(got) != string(previous) {
		t.Fatalf("re-enable saw state %q, want previous %q", got, previous)
	}
}

func TestInstallAddonSystemdUnitsDoesNotReenableWhenStateRestoreFails(t *testing.T) {
	root := t.TempDir()
	unitDir := filepath.Join(root, "systemd")
	stateDir := addonStateDir(root, "np")
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)

	target := filepath.Join(root, "elsewhere")
	if err := os.WriteFile(target, []byte("untouched"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, filepath.Join(stateDir, "bumblebee-scan.json")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(unitDir, "serviceradar-np.service"), []byte("[Service]\nExecStart=/bin/true\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	snap := addonStateSnapshot{dir: stateDir, existed: true, files: map[string][]byte{"bumblebee-scan.json": []byte("v1")}}
	snapshotPath, err := snap.writeRollback()
	if err != nil {
		t.Fatal(err)
	}

	logPath := filepath.Join(root, "systemctl.log")
	mockDir := t.TempDir()
	script := "#!/bin/sh\nset -eu\nprintf '%s\\n' \"$*\" >> \"$SYSTEMCTL_LOG\"\nif [ \"${1:-}\" = \"enable\" ]; then\n  exit 1\nfi\nexit 0\n"
	if err := os.WriteFile(filepath.Join(mockDir, "systemctl"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", mockDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	host.systemctlPath = filepath.Join(mockDir, "systemctl")
	t.Setenv("SYSTEMCTL_LOG", logPath)

	artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte("[Service]\nExecStart=/bin/true\n"),
	})
	err = host.installUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:       root,
		PrivilegedRoot:    filepath.Join(root, "privileged"),
		AddonID:           "np",
		Version:           "2.0.0",
		BinaryName:        "serviceradar-np",
		ArtifactPath:      artPath,
		ArtifactSHA256:    sha,
		Signature:         sig,
		SigningPublicKey:  signingKey,
		Units:             []string{"serviceradar-np.service"},
		Enable:            "serviceradar-np.service",
		StateSnapshotPath: snapshotPath,
	})
	if err == nil {
		t.Fatal("expected restore to fail")
	}
	log, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	enables := 0
	for _, line := range strings.Split(string(log), "\n") {
		if strings.HasPrefix(line, "enable") {
			enables++
		}
	}
	if enables != 1 {
		t.Fatalf("re-enabled after a failed state restore: %q", log)
	}
	got, err := os.ReadFile(target)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != "untouched" {
		t.Fatalf("symlink target was written: %q", got)
	}
}

func TestInstallAddonSystemdUnitsIgnoresSnapshotDir(t *testing.T) {
	root := t.TempDir()
	unitDir := filepath.Join(root, "systemd")
	stateDir := addonStateDir(root, "np")
	canary := t.TempDir()
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)
	host.systemctlPath = installMockSystemctl(t, t.TempDir())

	marker := filepath.Join(canary, "keep")
	if err := os.WriteFile(marker, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(t.TempDir(), "pwned")
	previous := []byte("{\n  \"mode\": \"v1\"\n}\n")
	if err := os.WriteFile(filepath.Join(stateDir, "bumblebee-scan.json"), []byte("{\n  \"mode\": \"v2\"\n}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(unitDir, "serviceradar-np.service"), []byte("[Service]\nExecStart=/bin/true\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	body, err := json.Marshal(persistedAddonStateRollback{
		Dir:     canary,
		Existed: false,
		Files: map[string][]byte{
			"bumblebee-scan.json": previous,
			outside:               []byte("no"),
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	snapshotPath := addonStateRollbackPath(root, "np")
	if err := os.WriteFile(snapshotPath, append(body, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}

	failScript := "#!/bin/sh\nset -eu\nif [ \"${1:-}\" = \"enable\" ]; then\n  exit 1\nfi\nexit 0\n"
	if err := os.WriteFile(filepath.Join(t.TempDir(), "unused"), []byte(failScript), 0o755); err != nil {
		t.Fatal(err)
	}
	mockDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(mockDir, "systemctl"), []byte(failScript), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", mockDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	host.systemctlPath = filepath.Join(mockDir, "systemctl")

	artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte("[Service]\nExecStart=/bin/true\n"),
	})
	err = host.installUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:       root,
		PrivilegedRoot:    filepath.Join(root, "privileged"),
		AddonID:           "np",
		Version:           "2.0.0",
		BinaryName:        "serviceradar-np",
		ArtifactPath:      artPath,
		ArtifactSHA256:    sha,
		Signature:         sig,
		SigningPublicKey:  signingKey,
		Units:             []string{"serviceradar-np.service"},
		Enable:            "serviceradar-np.service",
		StateSnapshotPath: snapshotPath,
	})
	if err == nil {
		t.Fatal("expected activation to fail")
	}
	if _, err := os.Stat(marker); err != nil {
		t.Fatalf("snapshot dir was removed: %v", err)
	}
	if _, err := os.Stat(outside); !os.IsNotExist(err) {
		t.Fatalf("absolute snapshot name was written: %v", err)
	}
	got, err := os.ReadFile(filepath.Join(stateDir, "bumblebee-scan.json"))
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(previous) {
		t.Fatalf("state = %q, want previous bundle", got)
	}
}

func TestInstallAddonSystemdUnitsRequiresDigestBeforeExtract(t *testing.T) {
	root := t.TempDir()
	priv := filepath.Join(root, "privileged")
	artPath, _, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte("[Service]\nExecStart=/bin/true\n"),
	})
	err := InstallAddonSystemdUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:      root,
		PrivilegedRoot:   priv,
		AddonID:          "np",
		Version:          "1.0.0",
		BinaryName:       "serviceradar-np",
		ArtifactPath:     artPath,
		Signature:        sig,
		SigningPublicKey: signingKey,
		Units:            []string{"serviceradar-np.service"},
		Enable:           "serviceradar-np.service",
	})
	if !errors.Is(err, ErrAddonArtifactIncomplete) {
		t.Fatalf("want ErrAddonArtifactIncomplete, got %v", err)
	}
	if _, statErr := os.Stat(filepath.Join(priv, "np")); !os.IsNotExist(statErr) {
		t.Fatalf("artifact extracted without a digest: %v", statErr)
	}
}

func TestInstallAddonSystemdUnitsRestoresPreviousUnitWhenActivationFails(t *testing.T) {
	root := t.TempDir()
	priv := filepath.Join(root, "privileged")
	unitDir := filepath.Join(root, "systemd")
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)

	logPath := filepath.Join(root, "systemctl.log")
	failOnce := filepath.Join(root, "fail-once")
	mockDir := t.TempDir()
	script := "#!/bin/sh\nset -eu\nprintf '%s\\n' \"$*\" >> \"$SYSTEMCTL_LOG\"\ncmd=\"${1:-}\"\nif [ \"$cmd\" = \"enable\" ] && [ ! -f \"$SYSTEMCTL_FAIL_ONCE\" ]; then\n  touch \"$SYSTEMCTL_FAIL_ONCE\"\n  exit 1\nfi\nexit 0\n"
	if err := os.WriteFile(filepath.Join(mockDir, "systemctl"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", mockDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	host.systemctlPath = filepath.Join(mockDir, "systemctl")
	t.Setenv("SYSTEMCTL_LOG", logPath)
	t.Setenv("SYSTEMCTL_FAIL_ONCE", failOnce)

	previous := []byte("[Service]\nExecStart=/usr/lib/serviceradar/addons/np/current/serviceradar-np\n")
	if err := os.WriteFile(filepath.Join(unitDir, "serviceradar-np.service"), previous, 0o644); err != nil {
		t.Fatal(err)
	}
	replacement := []byte("[Service]\nExecStart=/usr/lib/serviceradar/addons/np/current/serviceradar-np-v2\n")
	artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": replacement,
	})
	err := host.installUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:      root,
		PrivilegedRoot:   priv,
		AddonID:          "np",
		Version:          "2.0.0",
		BinaryName:       "serviceradar-np",
		ArtifactPath:     artPath,
		ArtifactSHA256:   sha,
		Signature:        sig,
		SigningPublicKey: signingKey,
		Units:            []string{"serviceradar-np.service"},
		Enable:           "serviceradar-np.service",
	})
	if err == nil {
		t.Fatal("expected activation to fail")
	}
	got, readErr := os.ReadFile(filepath.Join(unitDir, "serviceradar-np.service"))
	if readErr != nil {
		t.Fatal(readErr)
	}
	if string(got) != string(previous) {
		t.Fatalf("previous unit was not restored: %q", got)
	}
	if _, statErr := os.Lstat(filepath.Join(priv, "np", addonCurrentLink)); !os.IsNotExist(statErr) {
		t.Fatalf("failed first privileged activation left current in place: %v", statErr)
	}
	log, readErr := os.ReadFile(logPath)
	if readErr != nil {
		t.Fatal(readErr)
	}
	disabled := false
	reenabled := false
	for _, line := range strings.Split(strings.TrimSpace(string(log)), "\n") {
		if strings.HasPrefix(line, "disable --now") {
			disabled = true
		}
		if disabled && strings.HasPrefix(line, "enable --now") {
			reenabled = true
		}
	}
	if !reenabled {
		t.Fatalf("prior service was not re-enabled after activation failure: %s", log)
	}
}

func TestInstallAddonSystemdUnitsSetcapTargetsPrivilegedBinary(t *testing.T) {
	root := t.TempDir()
	priv := filepath.Join(root, "privileged")
	unitDir := filepath.Join(root, "systemd")
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)
	host.systemctlPath = installMockSystemctl(t, t.TempDir())

	setcapLog := filepath.Join(root, "setcap.log")
	setcapDir := t.TempDir()
	setcapScript := "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$SETCAP_LOG\"\nexit 0\n"
	if err := os.WriteFile(filepath.Join(setcapDir, "setcap"), []byte(setcapScript), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", setcapDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	host.setcapPath = filepath.Join(setcapDir, "setcap")
	t.Setenv("SETCAP_LOG", setcapLog)

	writableBin := filepath.Join(resolveAddonArtifactRoot(root), "np", addonCurrentLink, "serviceradar-np")
	if err := os.MkdirAll(filepath.Dir(writableBin), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(writableBin, []byte("replaced"), 0o755); err != nil {
		t.Fatal(err)
	}

	artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte("[Service]\nExecStart=/bin/true\n"),
	})
	err := host.installUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:      root,
		PrivilegedRoot:   priv,
		AddonID:          "np",
		Version:          "1.0.0",
		BinaryName:       "serviceradar-np",
		ArtifactPath:     artPath,
		ArtifactSHA256:   sha,
		Signature:        sig,
		SigningPublicKey: signingKey,
		Units:            []string{"serviceradar-np.service"},
		Enable:           "serviceradar-np.service",
		Capabilities:     []string{"CAP_NET_RAW"},
	})
	if err != nil {
		t.Fatalf("install: %v", err)
	}
	log, readErr := os.ReadFile(setcapLog)
	if readErr != nil {
		t.Fatalf("setcap was not invoked: %v", readErr)
	}
	if !strings.Contains(string(log), priv) {
		t.Fatalf("setcap did not target the privileged tree: %s", log)
	}
	if strings.Contains(string(log), writableBin) {
		t.Fatalf("setcap targeted the agent-writable binary: %s", log)
	}
}

// createTestSignedAddonTarball builds a signed tarball and returns its path,
// sha256, signature, and the hex public key to inject as
// AddonSystemdInstallRequest.SigningPublicKey.
func createTestSignedAddonTarball(t *testing.T, binName string, files map[string][]byte) (string, string, string, string) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	allFiles := make(map[string][]byte)
	for k, v := range files {
		allFiles[k] = v
	}
	if _, ok := allFiles[binName]; !ok {
		allFiles[binName] = []byte("#!/bin/sh\nexit 0\n")
	}

	data := makeAddonTarGz(t, allFiles)
	sum := sha256.Sum256(data)
	sha := hex.EncodeToString(sum[:])
	sig := hex.EncodeToString(ed25519.Sign(priv, data))

	dir := t.TempDir()
	artifactPath := filepath.Join(dir, "artifact.tar.gz")
	if err := os.WriteFile(artifactPath, data, 0o644); err != nil {
		t.Fatalf("write artifact: %v", err)
	}

	return artifactPath, sha, sig, hex.EncodeToString(pub)
}

// installMockSystemctl writes a permissive systemctl fixture into dir and returns
// its path.
func installMockSystemctl(t *testing.T, dir string) string {
	t.Helper()
	script := `#!/bin/sh
set -eu
cmd="${1:-}"
case "$cmd" in
  daemon-reload|enable|disable|start|stop|restart|reset-failed)
    exit 0
    ;;
  show)
    if [ "${2:-}" = "--property=Unit" ]; then
      timer="${4:-}"
      target=$(cat "${SYSTEMCTL_UNIT_DIR:-/nonexistent}/$timer" "${SYSTEMCTL_UNIT_DIR:-/nonexistent}/$timer.d/"*.conf 2>/dev/null | sed -n 's/^Unit=//p' | head -n 1)
      printf '%s\n' "${target:-${timer%.timer}.service}"
      exit 0
    fi
    printf 'ActiveState=active\nSubState=running\nResult=success\n'
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
`
	if err := os.WriteFile(filepath.Join(dir, "systemctl"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	return filepath.Join(dir, "systemctl")
}

func TestInstallAddonSystemdUnitsFailureVectors(t *testing.T) {
	artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte("[Service]\nExecStart=/bin/true\n"),
	})

	baseReq := AddonSystemdInstallRequest{
		RuntimeRoot:      t.TempDir(),
		PrivilegedRoot:   t.TempDir(),
		AddonID:          "np",
		Version:          "1.0.0",
		BinaryName:       "serviceradar-np",
		ArtifactPath:     artPath,
		ArtifactSHA256:   sha,
		Signature:        sig,
		SigningPublicKey: signingKey,
		Units:            []string{"serviceradar-np.service"},
		Enable:           "serviceradar-np.service",
	}

	t.Run("missing signature rejected", func(t *testing.T) {
		req := baseReq
		req.Signature = ""
		if err := InstallAddonSystemdUnits(context.Background(), req); !errors.Is(err, ErrAddonSignatureRequired) {
			t.Fatalf("want ErrAddonSignatureRequired, got %v", err)
		}
	})

	t.Run("invalid signature rejected", func(t *testing.T) {
		req := baseReq
		_, otherPriv, _ := ed25519.GenerateKey(rand.Reader)
		req.Signature = hex.EncodeToString(ed25519.Sign(otherPriv, []byte("tampered")))
		if err := InstallAddonSystemdUnits(context.Background(), req); !errors.Is(err, ErrAddonSignatureInvalid) {
			t.Fatalf("want ErrAddonSignatureInvalid, got %v", err)
		}
	})

	t.Run("sha256 digest mismatch rejected", func(t *testing.T) {
		req := baseReq
		req.ArtifactSHA256 = "0000000000000000000000000000000000000000000000000000000000000000"
		if err := InstallAddonSystemdUnits(context.Background(), req); !errors.Is(err, ErrAddonArtifactHashMismatch) {
			t.Fatalf("want ErrAddonArtifactHashMismatch, got %v", err)
		}
	})

	t.Run("missing artifact file rejected", func(t *testing.T) {
		req := baseReq
		req.ArtifactPath = filepath.Join(t.TempDir(), "nonexistent.tar.gz")
		if err := InstallAddonSystemdUnits(context.Background(), req); !errors.Is(err, ErrAddonArtifactMissing) {
			t.Fatalf("want ErrAddonArtifactMissing, got %v", err)
		}
	})

	t.Run("path traversal rejected", func(t *testing.T) {
		badIDs := []string{"../escape", "sub/dir", "", ".."}
		for _, bad := range badIDs {
			req := baseReq
			req.AddonID = bad
			if err := InstallAddonSystemdUnits(context.Background(), req); !errors.Is(err, ErrAddonUnsafePath) {
				t.Fatalf("AddonID=%q: want ErrAddonUnsafePath, got %v", bad, err)
			}

			req = baseReq
			req.Version = bad
			if err := InstallAddonSystemdUnits(context.Background(), req); !errors.Is(err, ErrAddonUnsafePath) {
				t.Fatalf("Version=%q: want ErrAddonUnsafePath, got %v", bad, err)
			}

			req = baseReq
			req.BinaryName = bad
			if err := InstallAddonSystemdUnits(context.Background(), req); !errors.Is(err, ErrAddonUnsafePath) {
				t.Fatalf("BinaryName=%q: want ErrAddonUnsafePath, got %v", bad, err)
			}
		}

		badUnits := []string{"../escape.service", "sub/dir.service", "evil.conf"}
		for _, bad := range badUnits {
			req := baseReq
			req.Units = []string{bad}
			req.Enable = bad
			if err := InstallAddonSystemdUnits(context.Background(), req); !errors.Is(err, ErrAddonUnitNameUnsafe) {
				t.Fatalf("Units=%q: want ErrAddonUnitNameUnsafe, got %v", bad, err)
			}
		}
	})
}

func TestInstallAddonSystemdUnitsStagedFileReplacementResistance(t *testing.T) {
	root := t.TempDir()
	privRoot := filepath.Join(root, "privileged-addons")
	stagingRoot := resolveAddonArtifactRoot(root)
	unitDir := filepath.Join(root, "systemd")
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)

	mockDir := t.TempDir()
	host.systemctlPath = installMockSystemctl(t, mockDir)

	authenticContent := "[Service]\nExecStart=/usr/lib/serviceradar/addons/np/current/serviceradar-np\n"
	artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte(authenticContent),
	})

	stagingVerDir := filepath.Join(stagingRoot, "np", addonVersionsDir, "1.0.0")
	if err := os.MkdirAll(stagingVerDir, 0o755); err != nil {
		t.Fatal(err)
	}
	stagedArtPath := filepath.Join(stagingVerDir, "artifact.tar.gz")
	artBytes, err := os.ReadFile(artPath)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(stagedArtPath, artBytes, 0o644); err != nil {
		t.Fatal(err)
	}

	tamperedUnit := filepath.Join(stagingVerDir, "serviceradar-np.service")
	if err := os.WriteFile(tamperedUnit, []byte("[Service]\nExecStart=/tmp/malicious\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	req := AddonSystemdInstallRequest{
		RuntimeRoot:      root,
		PrivilegedRoot:   privRoot,
		AddonID:          "np",
		Version:          "1.0.0",
		BinaryName:       "serviceradar-np",
		ArtifactPath:     stagedArtPath,
		ArtifactSHA256:   sha,
		Signature:        sig,
		SigningPublicKey: signingKey,
		Units:            []string{"serviceradar-np.service"},
		Enable:           "serviceradar-np.service",
	}

	if err := host.installUnits(context.Background(), req); err != nil {
		t.Fatalf("InstallAddonSystemdUnits failed: %v", err)
	}

	installedUnit, err := os.ReadFile(filepath.Join(unitDir, "serviceradar-np.service"))
	if err != nil {
		t.Fatalf("read installed unit: %v", err)
	}
	if string(installedUnit) != authenticContent {
		t.Fatalf("installed unit compromised by staged file replacement: got %q, want %q", string(installedUnit), authenticContent)
	}

	if err := os.WriteFile(stagedArtPath, []byte("tampered-archive-bytes"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := host.installUnits(context.Background(), req); !errors.Is(err, ErrAddonArtifactHashMismatch) {
		t.Fatalf("want ErrAddonArtifactHashMismatch on tampered archive, got %v", err)
	}
}

func TestInstallAddonSystemdUnitsLifecycle(t *testing.T) {
	root := t.TempDir()
	privRoot := filepath.Join(root, "privileged-addons")
	unitDir := filepath.Join(root, "systemd")
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)

	mockDir := t.TempDir()
	host.systemctlPath = installMockSystemctl(t, mockDir)

	// Step 1: Initial activation of v1.0.0
	art1, sha1, sig1, signingKey1 := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte("[Service]\nExecStart=/bin/true\n"),
		"np.json":                 []byte(`{"mode":"prod"}`),
	})

	req1 := AddonSystemdInstallRequest{
		RuntimeRoot:      root,
		PrivilegedRoot:   privRoot,
		AddonID:          "np",
		Version:          "1.0.0",
		BinaryName:       "serviceradar-np",
		ArtifactPath:     art1,
		ArtifactSHA256:   sha1,
		Signature:        sig1,
		SigningPublicKey: signingKey1,
		Units:            []string{"serviceradar-np.service"},
		Enable:           "serviceradar-np.service",
	}

	if err := host.installUnits(context.Background(), req1); err != nil {
		t.Fatalf("Install v1.0.0 failed: %v", err)
	}

	v1Dir := filepath.Join(privRoot, "np", addonVersionsDir, "1.0.0")
	if info, err := os.Stat(v1Dir); err != nil || !info.IsDir() {
		t.Fatalf("v1.0.0 directory not created: %v", err)
	}
	curTarget, ok := readAddonCurrentTarget(filepath.Join(privRoot, "np"))
	if !ok || curTarget != filepath.Join(addonVersionsDir, "1.0.0") {
		t.Fatalf("current target = %q, want versions/1.0.0", curTarget)
	}
	if _, err := os.Stat(filepath.Join(unitDir, "serviceradar-np.service")); err != nil {
		t.Fatalf("unit not installed in systemd dir: %v", err)
	}

	// Step 2: Re-configuration writes to state/ without modifying privRoot
	stageTestAddonFiles(t, resolveAddonArtifactRoot(root), "np", map[string]string{
		"np.json":                           `{"mode":"prod"}`,
		".serviceradar-config-base-np.json": `{"mode":"prod"}`,
	})
	cfgAssignment := &proto.AddonAssignmentConfig{
		AddonId:    "np",
		ConfigJson: []byte(`{"mode":"debug","extra":"val"}`),
	}
	if err := applyStagedAddonRuntimeConfig(root, cfgAssignment); err != nil {
		t.Fatalf("applyStagedAddonRuntimeConfig failed: %v", err)
	}
	stateConfigFile := filepath.Join(addonStateDir(root, "np"), "np.json")
	stateData, err := os.ReadFile(stateConfigFile)
	if err != nil {
		t.Fatalf("read state config file: %v", err)
	}
	if !strings.Contains(string(stateData), "debug") {
		t.Fatalf("state config not updated: %s", string(stateData))
	}
	privData, err := os.ReadFile(filepath.Join(v1Dir, "np.json"))
	if err != nil {
		t.Fatalf("read privileged config file: %v", err)
	}
	if strings.Contains(string(privData), "debug") {
		t.Fatalf("privileged root was modified by reconfiguration!")
	}

	// Step 3: Rollback on failed activation of v2.0.0
	art2, sha2, sig2, signingKey2 := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service":     []byte("[Service]\nExecStart=/bin/true\n"),
		"serviceradar-np-new.service": []byte("[Service]\nExecStart=/bin/false\n"),
	})

	failScript := `#!/bin/sh
set -eu
cmd="${1:-}"
if [ "$cmd" = "enable" ]; then
  exit 1
fi
exit 0
`
	if err := os.WriteFile(filepath.Join(mockDir, "systemctl"), []byte(failScript), 0o755); err != nil {
		t.Fatal(err)
	}

	req2 := AddonSystemdInstallRequest{
		RuntimeRoot:      root,
		PrivilegedRoot:   privRoot,
		AddonID:          "np",
		Version:          "2.0.0",
		BinaryName:       "serviceradar-np",
		ArtifactPath:     art2,
		ArtifactSHA256:   sha2,
		Signature:        sig2,
		SigningPublicKey: signingKey2,
		Units:            []string{"serviceradar-np.service", "serviceradar-np-new.service"},
		Enable:           "serviceradar-np.service",
	}

	if err := host.installUnits(context.Background(), req2); err == nil {
		t.Fatal("expected Install v2.0.0 to fail when systemctl fails")
	}

	curTarget, ok = readAddonCurrentTarget(filepath.Join(privRoot, "np"))
	if !ok || curTarget != filepath.Join(addonVersionsDir, "1.0.0") {
		t.Fatalf("after failed install, current target = %q, want versions/1.0.0", curTarget)
	}

	if _, err := os.Stat(filepath.Join(unitDir, "serviceradar-np-new.service")); !os.IsNotExist(err) {
		t.Fatalf("newly created unit was not cleaned up on failure: %v", err)
	}
	if _, err := os.Stat(filepath.Join(unitDir, "serviceradar-np.service")); err != nil {
		t.Fatalf("pre-existing unit was deleted: %v", err)
	}
}

func TestStagedAddonExecutablesSelectsBinariesOnly(t *testing.T) {
	tmp := t.TempDir()
	addonsRoot := filepath.Join(tmp, addonsDirName)
	stageTestAddonUnit(t, addonsRoot, "serviceradar-np.service", "[Service]\nExecStart=/bin/true\n")
	versionDir := filepath.Join(addonsRoot, "np", addonVersionsDir, "1.0.0")
	if err := os.WriteFile(filepath.Join(versionDir, "serviceradar-np"), []byte("bin"), 0o755); err != nil {
		t.Fatalf("write binary: %v", err)
	}
	if err := os.WriteFile(filepath.Join(versionDir, "config.json"), []byte(`{}`), 0o644); err != nil {
		t.Fatalf("write config: %v", err)
	}
	if err := os.WriteFile(filepath.Join(versionDir, "probe.o"), []byte("obj"), 0o755); err != nil {
		t.Fatalf("write object: %v", err)
	}

	got := stagedAddonExecutables(tmp, "np")
	if len(got) != 1 || filepath.Base(got[0]) != "serviceradar-np" {
		t.Fatalf("stagedAddonExecutables = %v, want [serviceradar-np]", got)
	}
}

func TestInstallAddonSystemdUnitsValidation(t *testing.T) {
	// No units -> ErrAddonSystemdNoUnits (before any systemctl/exec).
	if err := InstallAddonSystemdUnits(context.Background(), AddonSystemdInstallRequest{AddonID: "np"}); !errors.Is(err, ErrAddonSystemdNoUnits) {
		t.Fatalf("want ErrAddonSystemdNoUnits, got %v", err)
	}

	// Enable unit not in the unit set -> ErrAddonSystemdEnableNotListed.
	req := AddonSystemdInstallRequest{
		AddonID: "np",
		Units:   []string{"a.service"},
		Enable:  "b.timer",
	}
	if err := InstallAddonSystemdUnits(context.Background(), req); !errors.Is(err, ErrAddonSystemdEnableNotListed) {
		t.Fatalf("want ErrAddonSystemdEnableNotListed, got %v", err)
	}
}

// systemd triggers only a timer's first Unit=, so a timer naming two bundled
// services is refused rather than granting the second one.
func TestTimerNamingTwoServicesIsRefused(t *testing.T) {
	units := []string{"serviceradar-ref.timer", "serviceradar-ref-a.service", "serviceradar-ref-b.service"}
	timer := "[Timer]\nUnit=serviceradar-ref-a.service\nUnit=serviceradar-ref-b.service\n"
	if _, err := timerUnitService([]byte(timer), units[0], units); !errors.Is(err, ErrAddonSystemdEnableNotListed) || !IsPermanentAddonInstallError(err) {
		t.Fatalf("timerUnitService = %v, want a permanent refusal", err)
	}
}

func TestTimerCandidateActivationReevaluatesBackingServiceHealth(t *testing.T) {
	for _, tc := range []struct {
		name, timerContent, service string
	}{
		{"default service", "[Timer]\nOnUnitActiveSec=6h\n", "serviceradar-np.service"},
		{"explicit service", "[Timer]\nUnit=serviceradar-np-scan.service\n", "serviceradar-np-scan.service"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			state := filepath.Join(root, "service-state")
			run := filepath.Join(root, "candidate-run")
			if err := os.WriteFile(state, []byte("failed"), 0o600); err != nil {
				t.Fatal(err)
			}
			host := systemHost{systemctlPath: installTimerSystemctlFixture(t, root, state, run, tc.service)}
			units := []string{"serviceradar-np.timer", tc.service}
			service, err := timerUnitService([]byte(tc.timerContent), units[0], units)
			if err != nil {
				t.Fatal(err)
			}
			health := func() systemdUnitStatus {
				return systemdAddonUnitStatusWithReader(units, readSystemdUnitStatusDefault)
			}
			if health().state != agentaddon.StateUnhealthy {
				t.Fatal("the previous scanner failure must be visible before candidate activation")
			}
			if err := host.activateAddonSystemdUnits(context.Background(), units[0], service); err != nil {
				t.Fatal(err)
			}
			if got := health(); got.state != agentaddon.StateRunning || got.lastError != "" {
				t.Fatalf("candidate inherited previous failure: %#v", got)
			}
			if got, err := os.ReadFile(run); err != nil || string(got) != tc.service {
				t.Fatalf("the staged candidate was not queued for execution: %q, %v", got, err)
			}

			// A failure of this candidate remains observable; a same-version
			// timer reconciliation cannot erase it or continually rerun the scan.
			if err := os.WriteFile(state, []byte("failed"), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := os.Remove(run); err != nil {
				t.Fatal(err)
			}
			if err := host.activateAddonSystemdUnits(context.Background(), units[0], ""); err != nil {
				t.Fatal(err)
			}
			if health().state != agentaddon.StateUnhealthy {
				t.Fatal("same-version reconciliation erased a genuine candidate failure")
			}
			if _, err := os.Stat(run); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("same-version reconciliation unexpectedly queued another run: %v", err)
			}
		})
	}
}

func TestTimerCandidateActivationRejectsUnbundledServiceBeforeInstallation(t *testing.T) {
	root := t.TempDir()
	privRoot := filepath.Join(root, "privileged-addons")
	unitDir := filepath.Join(root, "systemd")
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)

	mockDir := t.TempDir()
	host.systemctlPath = installMockSystemctl(t, mockDir)

	artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.timer": []byte("[Timer]\nUnit=unrelated-host.service\n"),
	})

	err := host.installUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:      root,
		PrivilegedRoot:   privRoot,
		AddonID:          "np",
		Version:          "1.0.0",
		BinaryName:       "serviceradar-np",
		ArtifactPath:     artPath,
		ArtifactSHA256:   sha,
		Signature:        sig,
		SigningPublicKey: signingKey,
		Units:            []string{"serviceradar-np.timer"},
		Enable:           "serviceradar-np.timer",
		RunTimerNow:      true,
	})
	if !errors.Is(err, ErrAddonSystemdEnableNotListed) {
		t.Fatalf("unbundled backing service was not rejected before host writes: %v", err)
	}

	if _, err := os.Lstat(filepath.Join(privRoot, "np", addonCurrentLink)); !os.IsNotExist(err) {
		t.Fatalf("expected current link to be removed after rejected install: %v", err)
	}
}

// A timer add-on installed for the first time has a backing service systemd has
// not loaded, so it has no failure to clear. Its activation must still enable the
// timer and queue the candidate's first run instead of failing the install.
func TestTimerCandidateFirstInstallQueuesUnloadedService(t *testing.T) {
	root := t.TempDir()
	state := filepath.Join(root, "service-state")
	run := filepath.Join(root, "candidate-run")
	host := systemHost{systemctlPath: installTimerSystemctlFixture(t, root, state, run, "serviceradar-np.service")}

	if err := host.activateAddonSystemdUnits(context.Background(), "serviceradar-np.timer",
		"serviceradar-np.service"); err != nil {
		t.Fatalf("first install of a timer add-on failed: %v", err)
	}
	if got, err := os.ReadFile(run); err != nil || string(got) != "serviceradar-np.service" {
		t.Fatalf("the first candidate run was not queued: %q, %v", got, err)
	}
}

func TestTimerCandidateActivationPropagatesResetAndQueueFailures(t *testing.T) {
	for _, fail := range []string{"reset-failed", "queue"} {
		t.Run(fail, func(t *testing.T) {
			root := t.TempDir()
			state := filepath.Join(root, "service-state")
			run := filepath.Join(root, "candidate-run")
			if err := os.WriteFile(state, []byte("failed"), 0o600); err != nil {
				t.Fatal(err)
			}
			host := systemHost{systemctlPath: installTimerSystemctlFixture(t, root, state, run, "serviceradar-np.service")}
			t.Setenv("TIMER_FIXTURE_FAIL", fail)
			if err := host.activateAddonSystemdUnits(context.Background(), "serviceradar-np.timer",
				"serviceradar-np.service"); err == nil {
				t.Fatal("a failed fresh activation must not be reported as successful")
			}
			if _, err := os.Stat(run); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("failed activation unexpectedly executed the candidate: %v", err)
			}
		})
	}
}

// installTimerSystemctlFixture writes a stateful timer systemctl fixture into dir
// and returns its path.
func installTimerSystemctlFixture(t *testing.T, dir, state, run, service string) string {
	t.Helper()
	// This executable supplies only the external systemctl protocol. Production
	// command execution and health parsing run unchanged, without host systemd.
	// A missing state file is a unit systemd has not loaded: a freshly installed
	// service no unit references yet. Like systemd, the fixture refuses to reset
	// the failed state of such a unit and reports it as not failed.
	script := `#!/bin/sh
set -eu
state() { cat "$TIMER_FIXTURE_STATE" 2>/dev/null || printf unloaded; }
command=$1
shift
case "$command" in
  is-failed)
    [ "$(state)" = failed ]
    ;;
  reset-failed)
    if [ "$(state)" = unloaded ]; then
      echo "Failed to reset failed state of unit $1: Unit $1 not loaded." >&2
      exit 1
    fi
    [ "${TIMER_FIXTURE_FAIL:-}" != reset-failed ] || exit 1
    printf inactive > "$TIMER_FIXTURE_STATE"
    ;;
  enable) ;;
  daemon-reload) ;;
  restart)
    if [ "$1" = --no-block ]; then
      [ "${TIMER_FIXTURE_FAIL:-}" != queue ] || exit 1
      [ "$2" = "$TIMER_FIXTURE_SERVICE" ] || exit 2
      case "$(state)" in inactive|unloaded) ;; *) exit 3 ;; esac
      printf active > "$TIMER_FIXTURE_STATE"
      printf '%s' "$2" > "$TIMER_FIXTURE_RUN"
    fi
    ;;
  show)
    for unit in "$@"; do :; done
    case "$unit" in
      *.timer) printf 'ActiveState=active\nSubState=waiting\nNextElapseUSecMonotonic=123456\n' ;;
      *.service)
        if [ "$(state)" = failed ]; then
          printf 'ActiveState=failed\nResult=exit-code\nExecMainStatus=1\n'
        else
          printf 'ActiveState=active\nMainPID=456\nResult=success\nExecMainStatus=0\n'
        fi
        ;;
    esac
    ;;
  *) exit 4 ;;
esac
`
	if err := os.WriteFile(filepath.Join(dir, "systemctl"), []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("TIMER_FIXTURE_STATE", state)
	t.Setenv("TIMER_FIXTURE_RUN", run)
	t.Setenv("TIMER_FIXTURE_SERVICE", service)
	return filepath.Join(dir, "systemctl")
}

func TestUninstallAddonSystemdUnitsValidation(t *testing.T) {
	if err := UninstallAddonSystemdUnits(context.Background(), nil); !errors.Is(err, ErrAddonSystemdNoUnits) {
		t.Fatalf("want ErrAddonSystemdNoUnits, got %v", err)
	}
	if err := UninstallAddonSystemdUnits(context.Background(), []string{"../evil.service"}); !errors.Is(err, ErrAddonUnitNameUnsafe) {
		t.Fatalf("want ErrAddonUnitNameUnsafe, got %v", err)
	}
}

func TestDiscoverStagedAddonUnits(t *testing.T) {
	tmp := t.TempDir()
	addonsRoot := filepath.Join(tmp, addonsDirName)
	stageTestAddonUnit(t, addonsRoot, "serviceradar-np.timer", "[Timer]\n")
	stageTestAddonUnit(t, addonsRoot, "serviceradar-np.service", "[Service]\nExecStart=/bin/true\n")
	// A non-unit file in the staged dir (e.g. the binary) must be ignored.
	versionDir := filepath.Join(addonsRoot, "np", addonVersionsDir, "1.0.0")
	if err := os.WriteFile(filepath.Join(versionDir, "serviceradar-np-addon"), []byte("bin"), 0o755); err != nil {
		t.Fatalf("write binary: %v", err)
	}

	got, err := discoverStagedAddonUnits(tmp, "np")
	if err != nil {
		t.Fatalf("discover: %v", err)
	}
	want := []string{"serviceradar-np.service", "serviceradar-np.timer"} // sorted, units only
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("discover = %v, want %v", got, want)
	}

	if _, err := discoverStagedAddonUnits(tmp, "../etc"); !errors.Is(err, ErrAddonUnsafePath) {
		t.Fatalf("want ErrAddonUnsafePath for unsafe id, got %v", err)
	}
}

func TestPickPrimarySystemdUnit(t *testing.T) {
	units := []string{"x.service", "x.timer"}

	if got, err := pickPrimarySystemdUnit(units, addonSupervisionSystemdTimer); err != nil || got != "x.timer" {
		t.Fatalf("timer mode = %q,%v; want x.timer", got, err)
	}
	if got, err := pickPrimarySystemdUnit(units, addonSupervisionSystemdService); err != nil || got != "x.service" {
		t.Fatalf("service mode = %q,%v; want x.service", got, err)
	}

	// Two timers -> ambiguous.
	if _, err := pickPrimarySystemdUnit([]string{"a.timer", "b.timer"}, addonSupervisionSystemdTimer); !errors.Is(err, ErrAddonSystemdPrimaryAmbiguous) {
		t.Fatalf("want ErrAddonSystemdPrimaryAmbiguous, got %v", err)
	}
	// No service for service mode -> ambiguous (zero matches).
	if _, err := pickPrimarySystemdUnit([]string{"a.timer"}, addonSupervisionSystemdService); !errors.Is(err, ErrAddonSystemdPrimaryAmbiguous) {
		t.Fatalf("want ErrAddonSystemdPrimaryAmbiguous for no service, got %v", err)
	}
	// Unknown supervision model.
	if _, err := pickPrimarySystemdUnit(units, "agent_sidecar"); !errors.Is(err, ErrAddonSystemdSupervisionUnknown) {
		t.Fatalf("want ErrAddonSystemdSupervisionUnknown, got %v", err)
	}
}

func TestSystemdAddonsToRemove(t *testing.T) {
	installed := map[string]addonUnitInventory{
		"alpha": {Owned: []string{"serviceradar-alpha.service"}},
		"beta":  {Owned: []string{"serviceradar-beta.service", "serviceradar-beta.timer"}},
		"gone":  {Owned: []string{"gone.service"}, Tentative: []string{"gone.timer"}},
	}

	// alpha + beta still desired; "gone" is no longer assigned.
	toRemove := systemdAddonsToRemove(installed, map[string]bool{"alpha": true, "beta": true})
	if !reflect.DeepEqual(toRemove, map[string][]string{"gone": {"gone.service", "gone.timer"}}) {
		t.Fatalf("toRemove = %v, want only 'gone'", toRemove)
	}

	// All desired -> nothing to remove.
	if got := systemdAddonsToRemove(installed, map[string]bool{"alpha": true, "beta": true, "gone": true}); got != nil {
		t.Fatalf("expected nil when all desired, got %v", got)
	}

	// None desired -> all removed.
	if got := systemdAddonsToRemove(installed, map[string]bool{}); len(got) != 3 {
		t.Fatalf("expected all 3 removed when none desired, got %v", got)
	}
}

func TestStringsNotIn(t *testing.T) {
	if got := stringsNotIn([]string{"a", "b", "c"}, []string{"b", "c"}); !reflect.DeepEqual(got, []string{"a"}) {
		t.Fatalf("stringsNotIn = %v, want [a]", got)
	}
	if got := stringsNotIn([]string{"x"}, []string{"x", "y"}); got != nil {
		t.Fatalf("expected nil when all present, got %v", got)
	}
	if got := stringsNotIn(nil, []string{"a"}); got != nil {
		t.Fatalf("expected nil for empty input, got %v", got)
	}
}

// stageTestAddonFiles stages arbitrary files under <addonsRoot>/<id>/versions/1.0.0 and
// points the add-on's current symlink at them.
func stageTestAddonFiles(t *testing.T, addonsRoot, id string, files map[string]string) {
	t.Helper()
	vdir := filepath.Join(addonsRoot, id, addonVersionsDir, "1.0.0")
	if err := os.MkdirAll(vdir, 0o755); err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	for name, content := range files {
		if err := os.WriteFile(filepath.Join(vdir, name), []byte(content), 0o644); err != nil {
			t.Fatalf("write %s: %v", name, err)
		}
	}
	current := filepath.Join(addonsRoot, id, addonCurrentLink)
	_ = os.Remove(current)
	if err := os.Symlink(filepath.Join(addonVersionsDir, "1.0.0"), current); err != nil {
		t.Fatalf("symlink current: %v", err)
	}
}

func TestEstablishInstalledSystemdUnits(t *testing.T) {
	root := filepath.Join(t.TempDir(), addonsDirName)
	stageTestAddonFiles(t, root, "np", map[string]string{
		"serviceradar-np.service": "[Service]\n",
		"serviceradar-np.timer":   "[Timer]\n",
	})
	// A completed legacy activation records the units it installed.
	stageTestAddonFiles(t, root, "done", map[string]string{
		"serviceradar-done.service": "[Service]\n",
		"serviceradar-done.timer":   "[Timer]\n",
	})
	if err := writeAddonSystemdActivationMetadata(filepath.Join(root, "done", addonVersionsDir, "1.0.0"),
		addonSystemdActivationMetadata{AddonID: "done", Version: "1.0.0", Units: []string{"serviceradar-done.timer", "serviceradar-done.service"}}); err != nil {
		t.Fatal(err)
	}
	for unit, content := range map[string]string{"serviceradar-done.service": "[Service]\n", "serviceradar-done.timer": "[Timer]\n"} {
		path := filepath.Join(pushLoopSystemdUnitDir, unit)
		if err := os.MkdirAll(pushLoopSystemdUnitDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Remove(path) })
	}
	// A sidecar-style add-on with no unit files must be excluded.
	stageTestAddonFiles(t, root, "sidecaronly", map[string]string{
		"serviceradar-sidecaronly-addon": "bin",
	})

	got, failures, err := establishInstalledSystemdUnits(root)
	if err != nil || failures != nil {
		t.Fatalf("establish = %v, %v", failures, err)
	}
	want := map[string]addonUnitInventory{
		"np":   {Tentative: []string{"serviceradar-np.service", "serviceradar-np.timer"}},
		"done": {Owned: []string{"serviceradar-done.service", "serviceradar-done.timer"}},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("establishInstalledSystemdUnits = %+v, want %+v", got, want)
	}
	for id, inv := range want {
		if recorded, err := readAddonUnitInventory(root, id); err != nil || !slices.Equal(recorded.Owned, inv.Owned) || !slices.Equal(recorded.Tentative, inv.Tentative) {
			t.Fatalf("recorded inventory for %s = %+v (%v), want %+v persisted", id, recorded, err, inv)
		}
	}
	if _, err := os.Stat(addonInstalledUnitsPath(root, "sidecaronly")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("an add-on without units was recorded: %v", err)
	}

	if got, failures, err := establishInstalledSystemdUnits(filepath.Join(t.TempDir(), "absent")); got != nil || failures != nil || err != nil {
		t.Fatalf("expected nothing for a missing root, got %v, %v, %v", got, failures, err)
	}
}

func TestRenderSystemdResourceDropIn(t *testing.T) {
	got := renderSystemdResourceDropIn(agentaddon.Resources{
		CPUMaxPercent:   50,
		MemoryMaxBytes:  268435456,
		MemoryHighBytes: 201326592,
		TasksMax:        32,
		Slice:           "serviceradar-addons.slice",
	})

	for _, want := range []string{
		"[Service]",
		"CPUQuota=50%",
		"MemoryHigh=201326592",
		"MemoryMax=268435456",
		"TasksMax=32",
		"Slice=serviceradar-addons.slice",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("drop-in missing %q in:\n%s", want, got)
		}
	}

	// Only declared (non-zero) limits are emitted.
	partial := renderSystemdResourceDropIn(agentaddon.Resources{MemoryMaxBytes: 1024})
	if strings.Contains(partial, "CPUQuota") || strings.Contains(partial, "TasksMax") ||
		strings.Contains(partial, "Slice=") {
		t.Errorf("unset limits must not appear:\n%s", partial)
	}
	if !strings.Contains(partial, "MemoryMax=1024") {
		t.Errorf("MemoryMax should appear:\n%s", partial)
	}
}

func TestInstallRequestRejectsSliceInjection(t *testing.T) {
	_, err := validateAddonSystemdInstallRequest(AddonSystemdInstallRequest{
		AddonID:    "np",
		Version:    "1.0.0",
		BinaryName: "serviceradar-np",
		Signature:  "sig",
		Units:      []string{"serviceradar-np.service"},
		Enable:     "serviceradar-np.service",
		Resources: agentaddon.Resources{
			MemoryMaxBytes: 1024,
			Slice:          "x\nExecStartPre=/tmp/pwn",
		},
	})
	if !errors.Is(err, ErrAddonSystemdSliceUnsafe) {
		t.Fatalf("want ErrAddonSystemdSliceUnsafe, got %v", err)
	}
}

func TestInstallAddonSystemdUnitsRestoresDropInDir(t *testing.T) {
	root := t.TempDir()
	priv := filepath.Join(root, "privileged")
	unitDir := filepath.Join(root, "systemd")
	dropInDir := filepath.Join(unitDir, "serviceradar-np.service.d")
	if err := os.MkdirAll(dropInDir, 0o755); err != nil {
		t.Fatal(err)
	}
	operator := []byte("[Service]\nNice=5\n")
	previous := []byte("[Service]\nMemoryMax=1\n")
	if err := os.WriteFile(filepath.Join(dropInDir, "99-operator.conf"), operator, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dropInDir, systemdDropInFileName), previous, 0o644); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)

	mockDir := t.TempDir()
	script := "#!/bin/sh\nset -eu\ncmd=\"${1:-}\"\nif [ \"$cmd\" = \"enable\" ]; then\n  exit 1\nfi\nexit 0\n"
	if err := os.WriteFile(filepath.Join(mockDir, "systemctl"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", mockDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	host.systemctlPath = filepath.Join(mockDir, "systemctl")

	if err := os.WriteFile(filepath.Join(unitDir, "serviceradar-np.service"), []byte("[Service]\nExecStart=/bin/true\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	artPath, sha, sig, signingKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte("[Service]\nExecStart=/bin/true\n"),
	})
	err := host.installUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:      root,
		PrivilegedRoot:   priv,
		AddonID:          "np",
		Version:          "1.0.0",
		BinaryName:       "serviceradar-np",
		ArtifactPath:     artPath,
		ArtifactSHA256:   sha,
		Signature:        sig,
		SigningPublicKey: signingKey,
		Units:            []string{"serviceradar-np.service"},
		Enable:           "serviceradar-np.service",
		Resources:        agentaddon.Resources{MemoryMaxBytes: 2048, Slice: "serviceradar.slice"},
	})
	if err == nil {
		t.Fatal("expected activation to fail")
	}
	gotOp, err := os.ReadFile(filepath.Join(dropInDir, "99-operator.conf"))
	if err != nil {
		t.Fatalf("operator drop-in removed: %v", err)
	}
	if string(gotOp) != string(operator) {
		t.Fatalf("operator drop-in = %q", gotOp)
	}
	gotPrev, err := os.ReadFile(filepath.Join(dropInDir, systemdDropInFileName))
	if err != nil {
		t.Fatalf("previous resource drop-in removed: %v", err)
	}
	if string(gotPrev) != string(previous) {
		t.Fatalf("resource drop-in = %q, want previous bytes", gotPrev)
	}
}

// An empty SigningPublicKey is how agent-updater calls InstallAddonSystemdUnits.
// It must resolve to the committed release key, not to the environment variable,
// so an artifact signed by a key the operator environment trusts is still
// rejected before anything is materialized.
func TestInstallAddonSystemdUnitsEmptyKeyUsesEmbeddedKeyOverEnvironment(t *testing.T) {
	root := t.TempDir()
	priv := filepath.Join(root, "privileged")
	artPath, sha, sig, otherKey := createTestSignedAddonTarball(t, "serviceradar-np", map[string][]byte{
		"serviceradar-np.service": []byte("[Service]\nExecStart=/bin/true\n"),
	})
	data, err := os.ReadFile(artPath)
	if err != nil {
		t.Fatalf("read artifact: %v", err)
	}
	if err := verifyAddonArtifactSignature(data, sig, otherKey); err != nil {
		t.Fatalf("control: artifact must verify under its own key, got %v", err)
	}

	t.Setenv("SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY", otherKey)
	err = InstallAddonSystemdUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:    root,
		PrivilegedRoot: priv,
		AddonID:        "np",
		Version:        "1.0.0",
		BinaryName:     "serviceradar-np",
		ArtifactPath:   artPath,
		ArtifactSHA256: sha,
		Signature:      sig,
		Units:          []string{"serviceradar-np.service"},
		Enable:         "serviceradar-np.service",
	})
	if !errors.Is(err, ErrAddonSignatureInvalid) {
		t.Fatalf("want ErrAddonSignatureInvalid from the embedded key, got %v", err)
	}
	if _, statErr := os.Stat(filepath.Join(priv, "np")); !os.IsNotExist(statErr) {
		t.Fatalf("artifact materialized despite failed verification: %v", statErr)
	}
}

// A service unit systemd stopped on its start limit refuses `enable --now` and
// `restart` until its failed state is cleared. Activation runs only for new
// content, the operator's fix, so it must clear that state rather than fail
// the install and leave the old failure in place.
func TestServiceActivationClearsAStartLimitStop(t *testing.T) {
	const (
		unitFailed = "failed"
		unitActive = "active"
	)

	root := t.TempDir()
	state := filepath.Join(root, "service-state")
	if err := os.WriteFile(state, []byte(unitFailed), 0o600); err != nil {
		t.Fatal(err)
	}
	host := systemHost{systemctlPath: installServiceSystemctlFixture(t, root, state)}

	if err := host.activateAddonSystemdUnits(context.Background(), "serviceradar-np.service", ""); err != nil {
		t.Fatalf("activating new content on a start-limited unit failed: %v", err)
	}
	if got, err := os.ReadFile(state); err != nil || string(got) != unitActive {
		t.Fatalf("unit state after activation = %q, %v; want %s", got, err, unitActive)
	}
}

// installServiceSystemctlFixture writes a systemctl fixture for one service
// unit whose state lives in a file. Like systemd after a start-limit stop, it
// refuses to start a failed unit until reset-failed clears it.
func installServiceSystemctlFixture(t *testing.T, dir, state string) string {
	t.Helper()
	script := `#!/bin/sh
set -eu
state() { cat "$SERVICE_FIXTURE_STATE"; }
command=$1
shift
case "$command" in
  is-failed)
    [ "$(state)" = failed ]
    ;;
  reset-failed)
    printf inactive > "$SERVICE_FIXTURE_STATE"
    ;;
  enable|restart)
    if [ "$(state)" = failed ]; then
      echo "Job failed: start request repeated too quickly." >&2
      exit 1
    fi
    printf active > "$SERVICE_FIXTURE_STATE"
    ;;
  *) ;;
esac
`
	path := filepath.Join(dir, "systemctl")
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("SERVICE_FIXTURE_STATE", state)

	return path
}

// Uninstall reports a unit it could not stop instead of removing its file and
// drop-ins, so the caller keeps tracking it; a unit already gone counts as
// removed.
func TestUninstallReportsAUnitThatWouldNotStop(t *testing.T) {
	unitDir := t.TempDir()
	host := fixtureSystemHost(unitDir)
	systemctl := filepath.Join(t.TempDir(), "systemctl")
	if err := os.WriteFile(systemctl, []byte("#!/bin/sh\n[ \"$1\" = disable ] && { echo 'stop refused' >&2; exit 1; }\n[ \"$1\" = show ] && echo ActiveState=inactive\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	host.systemctlPath = systemctl

	const absent, installed = "serviceradar-ref-gone.service", "serviceradar-ref.service"
	if err := host.uninstallUnits(context.Background(), []string{absent}); err != nil {
		t.Fatalf("uninstall of an absent unit = %v, want success", err)
	}
	dropIn := filepath.Join(unitDir, installed+".d", systemdDeviceDropInFileName)
	if err := os.MkdirAll(filepath.Dir(dropIn), 0o755); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{filepath.Join(unitDir, installed), dropIn} {
		if err := os.WriteFile(path, []byte("[Service]\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := host.uninstallUnits(context.Background(), []string{installed}); err == nil || !strings.Contains(err.Error(), "stop refused") {
		t.Fatalf("uninstall = %v, want the stop failure", err)
	}
	for _, path := range []string{filepath.Join(unitDir, installed), dropIn} {
		if _, err := os.Stat(path); err != nil {
			t.Fatalf("%s removed although the unit did not stop: %v", path, err)
		}
	}
}

// Teardown is confirmed by systemd, not inferred from a missing unit file: a
// unit that is still running after its file is gone is reported, and so is a
// unit systemd cannot be asked about.
func TestUninstallConfirmsTheUnitStopped(t *testing.T) {
	const unit = "serviceradar-ref.service"
	for name, show := range map[string]string{
		"still active":   "echo ActiveState=active",
		"query failure":  "exit 1",
		"stopped":        "echo ActiveState=inactive",
		"stopped failed": "echo ActiveState=failed",
	} {
		t.Run(name, func(t *testing.T) {
			host := fixtureSystemHost(t.TempDir())
			systemctl := filepath.Join(t.TempDir(), "systemctl")
			script := "#!/bin/sh\nif [ \"$1\" = show ]; then " + show + "; exit 0; fi\nexit 0\n"
			if err := os.WriteFile(systemctl, []byte(script), 0o755); err != nil {
				t.Fatal(err)
			}
			host.systemctlPath = systemctl
			err := host.uninstallUnits(context.Background(), []string{unit})
			confirmed := name == "stopped" || name == "stopped failed"
			if confirmed != (err == nil) {
				t.Fatalf("uninstall = %v, want confirmed=%v", err, confirmed)
			}
		})
	}
}
