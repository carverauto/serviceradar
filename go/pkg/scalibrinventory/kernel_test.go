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
	"bytes"
	"compress/gzip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/google/osv-scalibr/purl"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
)

func TestScanMarksThePackageThatContainsAKernel(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"),
		dpkgStatus("linux-image-9.1.0-2-synth")+dpkgStatus("linux-modules-9.1.0-2-synth")+dpkgStatus("linux-image-synth"))
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/info/linux-image-9.1.0-2-synth.list"),
		"/.\n/boot\n/boot/vmlinuz-9.1.0-2-synth\n")
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/info/linux-modules-9.1.0-2-synth:amd64.list"),
		"/.\n/lib/modules/9.1.0-2-synth/kernel/synth.ko\n/boot/System.map-9.1.0-2-synth\n")
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/info/linux-image-synth.list"),
		"/.\n/usr/share/doc/linux-image-synth/copyright\n")
	writeTestFile(t, filepath.Join(root, "boot/vmlinuz-9.1.0-2-synth"), "x")

	got := scannedQualifiers(t, root, qualifierKernel)

	requireQualifiers(t, got, map[string]string{
		"linux-image-9.1.0-2-synth":   "9.1.0-2-synth",
		"linux-modules-9.1.0-2-synth": "",
		"linux-image-synth":           "",
	})
}

// Alpine names the image after the flavor, so the release is only in the modules folder.
func TestScanReadsTheKernelReleaseOfAnAlpinePackage(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "lib/apk/db/installed"), strings.Join([]string{
		"P:linux-synth", "V:9.1.4-r2", "A:x86_64", "o:linux-synth",
		"F:boot", "R:vmlinuz-synth", "F:lib/modules/9.1.4-2-synth/kernel", "R:synth.ko.gz", "",
		"P:synth-tools", "V:1.0-r0", "A:x86_64", "F:usr/bin", "R:synth", "", "",
	}, "\n"))
	writeTestFile(t, filepath.Join(root, "boot/vmlinuz-synth"), "x")

	got := scannedQualifiers(t, root, qualifierKernel)

	requireQualifiers(t, got, map[string]string{"linux-synth": "9.1.4-2-synth", "synth-tools": ""})
}

func TestScanReportsAKernelThatNoPackageInstalled(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), dpkgStatus("linux-image-9.1.0-2-synth"))
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/info/linux-image-9.1.0-2-synth.list"), "/boot/vmlinuz-9.1.0-2-synth\n")
	for _, name := range []string{
		"vmlinuz-9.1.0-2-synth", "vmlinuz-9.3.7-handmade", "vmlinuz-0-rescue-0123456789abcdef", "vmlinuz",
	} {
		writeTestFile(t, filepath.Join(root, "boot", name), "x")
	}

	payload := runTestScan(t, func(cfg *Config) { cfg.ScanRoots = []string{root} })

	requireScannedPackages(t, payload, "Kernel", "linux-image-9.1.0-2-synth")
	for _, component := range payload.SBOM.Components {
		if component.Name == "Kernel" && component.PURL != "pkg:linux/Kernel@9.3.7-handmade?kernel=9.3.7-handmade" {
			t.Fatalf("kernel PURL = %q", component.PURL)
		}
	}
}

// Architectures and distributions name the image in different ways, and one kernel
// can have both a compressed and an uncompressed one.
func TestScanReportsEveryKindOfBootImageOnce(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), dpkgStatus("synth-pkg"))
	for _, name := range []string{
		"Image-9.3.7-arm", "vmlinux-9.3.8-plain", "vmlinuz-9.3.9-both", "vmlinux-9.3.9-both", "vmlinux-9.3.9-both.gz",
	} {
		writeTestFile(t, filepath.Join(root, "boot", name), "x")
	}

	kernels, err := readHostKernels(t.Context(), hostScanRoots(Config{ScanRoots: []string{root}}, nil))
	if err != nil {
		t.Fatal(err)
	}
	slices.Sort(kernels.unpackaged)
	if want := []string{"9.3.7-arm", "9.3.8-plain", "9.3.9-both"}; !slices.Equal(kernels.unpackaged, want) {
		t.Fatalf("kernels = %q, want %q", kernels.unpackaged, want)
	}
}

func TestScanDoesNotReportKernelsWhenTheRPMDatabaseCannotBeOpened(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "boot/vmlinuz-9.1.0-2-synth"), "x")
	if err := os.MkdirAll(filepath.Join(root, "var/lib"), 0o755); err != nil {
		t.Fatal(err)
	}
	// A link to itself cannot be followed, also not by root.
	if err := os.Symlink("rpm", filepath.Join(root, "var/lib/rpm")); err != nil {
		t.Fatal(err)
	}

	kernels, err := readHostKernels(t.Context(), hostScanRoots(Config{ScanRoots: []string{root}}, nil))

	if err == nil || len(kernels.unpackaged) != 0 {
		t.Fatalf("kernels = %+v, error = %v", kernels, err)
	}
}

// A package list that cannot be read must not turn a distribution's kernel into one that
// no package installed.
func TestScanDoesNotReportKernelsWhenAPackageListIsUnreadable(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), dpkgStatus("linux-image-9.1.0-2-synth"))
	writeTestFile(t, filepath.Join(root, "boot/vmlinuz-9.1.0-2-synth"), "x")
	writeTestFile(t, filepath.Join(root, "var/lib/rpm/rpmdb.sqlite"), "not a database")

	kernels, err := readHostKernels(t.Context(), hostScanRoots(Config{ScanRoots: []string{root}}, nil))

	if err == nil || len(kernels.unpackaged) != 0 {
		t.Fatalf("kernels = %+v, error = %v", kernels, err)
	}
}

func TestScanReportsTheUbuntuBaseOfAProxmoxKernel(t *testing.T) {
	const name = "proxmox-kernel-9.1.12-4-pve-signed"
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), dpkgStatus(name))
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/info", name+".list"), "/boot/vmlinuz-9.1.12-4-pve\n")
	writeTestFile(t, filepath.Join(root, "usr/share/doc", name, "changelog.gz"), gzipped(t, `synth-kernel (9.1.12-4) bookworm; urgency=medium

  * cherry-pick a fix from Ubuntu-9.1.0-99.99

 -- Synth Maintainer <synth@example.com>  Mon, 04 May 2099 10:00:00 +0200

synth-kernel (9.1.12-3) bookworm; urgency=medium

  * update sources to Ubuntu-9.1.0-62.65i1

synth-kernel (9.1.12-2) bookworm; urgency=medium

  * update submodule and patches for Ubuntu-9.1.0-58.60
`))

	requireQualifiers(t, scannedQualifiers(t, root, qualifierUbuntuKernel), map[string]string{name: "9.1.0-62.65"})
}

func TestKernelReleaseOfPackageFiles(t *testing.T) {
	tests := map[string]struct {
		files []string
		want  string
	}{
		"modules folder of an rpm":   {[]string{"/lib/modules/9.14.0-427.el9.x86_64/vmlinuz", "/lib/modules/9.14.0-427.el9.x86_64/config"}, "9.14.0-427.el9.x86_64"},
		"compressed image":           {[]string{"/usr/lib/modules/9.4.0-25-default/Image.gz"}, "9.4.0-25-default"},
		"uncompressed debug symbols": {[]string{"/usr/lib/debug/boot/vmlinux-9.1.0-2-synth", "/lib/modules/9.1.0-2-synth/build"}, ""},
		"modules only":               {[]string{"/lib/modules/9.1.0-2-synth/kernel/synth.ko"}, ""},
	}
	for name, test := range tests {
		t.Run(name, func(t *testing.T) {
			var contents kernelContents
			for _, file := range test.files {
				contents.add(file)
			}
			if got := contents.kernelRelease(); got != test.want {
				t.Fatalf("release = %q, want %q", got, test.want)
			}
		})
	}
}

// rpm keeps several versions of one kernel package installed.
func TestEveryVersionOfAnRPMKernelPackageKeepsItsOwnRelease(t *testing.T) {
	packages := []endpointinventory.Package{
		{Manager: "rpm", Name: "kernel-core", Version: "9.14.0-1.el9", PURL: "pkg:rpm/rocky/kernel-core@9.14.0-1.el9?arch=x86_64"},
		{Manager: "rpm", Name: "kernel-core", Version: "9.14.0-2.el9", PURL: "pkg:rpm/rocky/kernel-core@9.14.0-2.el9?arch=x86_64"},
	}
	kernels := hostKernels{packages: map[installedPackage]map[string]string{
		{manager: "rpm", name: "kernel-core", version: "9.14.0-1.el9"}: {qualifierKernel: "9.14.0-1.el9.x86_64"},
		{manager: "rpm", name: "kernel-core", version: "9.14.0-2.el9"}: {qualifierKernel: "9.14.0-2.el9.x86_64"},
	}}

	for _, pkg := range kernels.addTo(packages) {
		want := "pkg:rpm/rocky/kernel-core@" + pkg.Version + "?arch=x86_64&kernel=" + pkg.Version + ".x86_64"
		if pkg.PURL != want {
			t.Fatalf("PURL = %q, want %q", pkg.PURL, want)
		}
	}
}

// A restart changes no package, so the report of a skipped scan must carry the release.
func TestEveryReportCarriesTheRunningKernel(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), dpkgStatus("synth-pkg"))
	writeTestFile(t, filepath.Join(root, "proc/sys/kernel/osrelease"), "9.1.0-2-synth\n")
	cfg := applicationScanConfig(t, root)
	cfg.ApplicationPackages = false
	runner := NewRunner(cfg)
	runner.hostRoot = root

	for _, want := range []struct{ release, state string }{
		{"9.1.0-2-synth", scanStateScanned},
		{"9.1.0-3-synth", "unchanged"},
	} {
		writeTestFile(t, filepath.Join(root, "proc/sys/kernel/osrelease"), want.release+"\n")
		payload, err := runner.Run(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		if payload.State != want.state || payload.Metadata["running_kernel"] != want.release {
			t.Fatalf("state = %s, running kernel = %v, want %+v", payload.State, payload.Metadata["running_kernel"], want)
		}
	}
}

func TestAContainerHasNoKernelOfItsOwn(t *testing.T) {
	for marker, body := range map[string]string{
		"run/systemd/container": "lxc\n",
		".dockerenv":            "",
		"proc/1/environ":        "PATH=/bin\x00container=lxc\x00",
	} {
		t.Run(marker, func(t *testing.T) {
			root := t.TempDir()
			writeTestFile(t, filepath.Join(root, "proc/sys/kernel/osrelease"), "9.1.0-2-synth\n")
			if got := runningKernel(root); got != "9.1.0-2-synth" {
				t.Fatalf("running kernel without %s = %q", marker, got)
			}
			writeTestFile(t, filepath.Join(root, marker), body)
			if got := runningKernel(root); got != "" {
				t.Fatalf("running kernel = %q, want none", got)
			}
		})
	}
}

func scannedQualifiers(t *testing.T, root, key string) map[string]string {
	t.Helper()
	payload := runTestScan(t, func(cfg *Config) { cfg.ScanRoots = []string{root} })
	if payload.SBOM == nil {
		t.Fatalf("scan state = %s/%s, metadata = %v", payload.State, payload.CoverageState, payload.Metadata)
	}

	values := map[string]string{}
	for _, component := range payload.SBOM.Components {
		identity, err := purl.FromString(component.PURL)
		if err != nil {
			t.Fatal(err)
		}
		values[component.Name] = ""
		for _, qualifier := range identity.Qualifiers {
			if qualifier.Key == key {
				values[component.Name] = qualifier.Value
			}
		}
	}

	return values
}

func requireQualifiers(t *testing.T, got, want map[string]string) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("packages = %v, want %v", got, want)
	}
	for name, value := range want {
		if got[name] != value {
			t.Fatalf("%s = %q, want %q", name, got[name], value)
		}
	}
}

func gzipped(t *testing.T, body string) string {
	t.Helper()
	var buffer bytes.Buffer
	writer := gzip.NewWriter(&buffer)
	if _, err := writer.Write([]byte(body)); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}

	return buffer.String()
}
