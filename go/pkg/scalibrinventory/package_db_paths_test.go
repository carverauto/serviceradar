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

package scalibrinventory

import (
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
	scalibrfs "github.com/google/osv-scalibr/fs"
)

// A host with millions of files outside its package database must cost no more to scan
// than one without them: the inode limit is far below what a walk of this root needs.
func TestScanDoesNotWalkFilesOutsideThePackageDatabases(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), dpkgStatus("synth-pkg"))
	for i := range 50 {
		writeTestFile(t, filepath.Join(root, "srv/cache", fmt.Sprintf("blob-%d", i)), "x")
	}

	payload := runTestScan(t, func(cfg *Config) {
		cfg.ScanRoots = []string{root}
		cfg.MaxInodes = 10
	})

	requireScannedPackages(t, payload, "synth-pkg")
}

func TestScanReadsAPackageDatabaseLargerThanTheFileLimit(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), dpkgStatus("synth-pkg"))

	payload := runTestScan(t, func(cfg *Config) {
		cfg.ScanRoots = []string{root}
		cfg.MaxFileSize = 16
	})

	requireScannedPackages(t, payload, "synth-pkg")
}

// Distributions that moved a database leave a link at the old location.
func TestScanReportsPackagesOnceWhenAnOldDatabaseLocationIsALink(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "usr/lib/apk/db/installed"), "P:synth-apk\nV:1.2.3-r0\nA:x86_64\n\n")
	if err := os.Symlink("usr/lib", filepath.Join(root, "lib")); err != nil {
		t.Fatal(err)
	}

	payload := runTestScan(t, func(cfg *Config) { cfg.ScanRoots = []string{root} })

	requireScannedPackages(t, payload, "synth-apk")
}

// An absolute link in a mounted root points into that root, not at the scanning host.
func TestScanFollowsAnAbsoluteDatabaseLinkInsideTheScanRoot(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "srv/synth-apk-db/installed"), "P:synth-apk\nV:1.2.3-r0\nA:x86_64\n\n")
	for _, dir := range []string{"lib/apk", "var/lib/dpkg/status.d"} {
		if err := os.MkdirAll(filepath.Join(root, dir), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink("/srv/synth-apk-db", filepath.Join(root, "lib/apk/db")); err != nil {
		t.Fatal(err)
	}

	payload := runTestScan(t, func(cfg *Config) { cfg.ScanRoots = []string{root} })

	requireScannedPackages(t, payload, "synth-apk")
}

// Alpine's security data names the source package, which apk calls the origin.
func TestScanReportsTheOriginAndReleaseOfAlpinePackages(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "etc/os-release"), "ID=alpine\nVERSION_ID=3.20.3\n")
	writeTestFile(t, filepath.Join(root, "lib/apk/db/installed"),
		"P:synth-apk-libs\nV:1.2.3-r0\nA:x86_64\no:synth-apk\n\n")

	payload := runTestScan(t, func(cfg *Config) { cfg.ScanRoots = []string{root} })

	requireScannedPackages(t, payload, "synth-apk-libs")
	purl, err := url.Parse(payload.SBOM.Components[0].PURL)
	if err != nil {
		t.Fatal(err)
	}
	if got := purl.Query(); got.Get("origin") != "synth-apk" || got.Get("distro") != "3.20.3" {
		t.Fatalf("PURL = %s, want the origin synth-apk and the release 3.20.3", purl)
	}
}

func TestScanReadsThePackageDatabaseOfEveryScanRoot(t *testing.T) {
	first, second := t.TempDir(), t.TempDir()
	writeTestFile(t, filepath.Join(first, "var/lib/dpkg/status"), dpkgStatus("first-pkg"))
	writeTestFile(t, filepath.Join(second, "var/lib/dpkg/status.d/second"), dpkgStatus("second-pkg"))

	payload := runTestScan(t, func(cfg *Config) { cfg.ScanRoots = []string{first, second} })

	requireScannedPackages(t, payload, "first-pkg", "second-pkg")
}

func dpkgStatus(name string) string {
	return "Package: " + name + "\nStatus: install ok installed\nArchitecture: amd64\nVersion: 1.2.3-1\n\n"
}

func writeTestFile(t *testing.T, path, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
}

func scanRoots(paths ...string) []*scalibrfs.ScanRoot {
	roots := make([]*scalibrfs.ScanRoot, 0, len(paths))
	for _, path := range paths {
		roots = append(roots, scalibrfs.RealFSScanRoots(path)...)
	}

	return roots
}

func testScanConfig(t *testing.T) Config {
	t.Helper()
	stateDir := t.TempDir()
	cfg := DefaultConfig()
	cfg.Enabled = true
	cfg.AgentID = scalibrTestAgentID
	cfg.SpoolDir = filepath.Join(stateDir, "spool")
	cfg.CacheDir = filepath.Join(stateDir, "cache")
	cfg.TmpDir = filepath.Join(stateDir, "tmp")
	cfg.ProfilePath = filepath.Join(stateDir, "absent-profile.json")
	cfg.UploadJitter = "0s"

	return cfg
}

func runTestScan(t *testing.T, configure func(*Config)) *endpointinventory.ScanPayload {
	t.Helper()
	cfg := testScanConfig(t)
	configure(&cfg)

	payload, err := NewRunner(cfg).Run(t.Context())
	if err != nil {
		t.Fatal(err)
	}

	return payload
}

func requireScannedPackages(t *testing.T, payload *endpointinventory.ScanPayload, want ...string) {
	t.Helper()
	if payload.State != scanStateScanned || payload.CoverageState != coverageComplete || payload.SBOM == nil {
		t.Fatalf("scan state = %s/%s, want scanned/complete (metadata=%v)", payload.State, payload.CoverageState, payload.Metadata)
	}
	got := make([]string, 0, len(payload.SBOM.Components))
	for _, component := range payload.SBOM.Components {
		got = append(got, component.Name)
	}
	slices.Sort(got)
	if !slices.Equal(got, want) {
		t.Fatalf("packages = %v, want %v", got, want)
	}
}
