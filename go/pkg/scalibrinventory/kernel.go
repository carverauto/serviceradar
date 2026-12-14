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
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	rpmdb "github.com/erikvarga/go-rpmdb/pkg"
	dpkgfiles "github.com/google/osv-scalibr/common/linux/dpkg"
	"github.com/google/osv-scalibr/extractor/filesystem/os/apk"
	"github.com/google/osv-scalibr/extractor/filesystem/os/apk/apkutil"
	"github.com/google/osv-scalibr/extractor/filesystem/os/rpm"
	scalibrfs "github.com/google/osv-scalibr/fs"
	"github.com/google/osv-scalibr/purl"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
)

const (
	// metadataRunningKernelKey holds the release of the running kernel in every scan
	// report. It is not a package: it changes on a restart, without any package change.
	metadataRunningKernelKey = "running_kernel"
	// metadataKernelErrorKey says why the installed kernels could not be determined.
	metadataKernelErrorKey = "kernel_error"

	// qualifierKernel marks the PURL of a package that contains a kernel image. Its
	// value is the release of that kernel, as `uname -r` prints it.
	qualifierKernel = "kernel"
	// qualifierUbuntuKernel holds the version of the Ubuntu kernel that a Proxmox VE
	// kernel is built from.
	qualifierUbuntuKernel = "ubuntu_kernel"

	// A kernel that no package manager installed is reported as a package of its own.
	kernelPURLType    = "linux"
	kernelPackageName = "Kernel"
)

var (
	bootImagePath   = regexp.MustCompile(`^/?boot/(?:vmlinuz|vmlinux|Image)-(\d[^/]*?)(?:\.(?:gz|xz|zst))?$`)
	moduleImagePath = regexp.MustCompile(`^/?(?:usr/)?lib/modules/(\d[^/]*)/(?:vmlinuz|vmlinux|Image)(?:\.(?:gz|xz|zst))?$`)
	// Alpine names the image after the flavor and has the release only here.
	bootFlavorPath = regexp.MustCompile(`^/?boot/vmlinuz-[^/]+$`)
	modulesPath    = regexp.MustCompile(`^/?(?:usr/)?lib/modules/(\d[^/]*)(?:/|$)`)

	ubuntuKernelUpdate = regexp.MustCompile(`(?i)\bupdate\b.*\bUbuntu-(\d+\.\d+\.\d+-\d+\.\d+)`)
)

// installedPackage identifies a package of one package manager. The version is set only
// for rpm, which can have several versions of a kernel package installed at once.
type installedPackage struct {
	manager string
	name    string
	version string
}

// kernelContents collects what the files of one package say about a kernel.
type kernelContents struct {
	image   bool
	release string
	modules string
}

func (contents *kernelContents) add(file string) {
	for _, pattern := range []*regexp.Regexp{bootImagePath, moduleImagePath} {
		if match := pattern.FindStringSubmatch(file); match != nil {
			contents.image, contents.release = true, match[1]
			return
		}
	}
	if bootFlavorPath.MatchString(file) {
		contents.image = true
	} else if match := modulesPath.FindStringSubmatch(file); match != nil {
		contents.modules = match[1]
	}
}

// kernelRelease returns the release of the kernel image in the package, or "".
func (contents *kernelContents) kernelRelease() string {
	if !contents.image {
		return ""
	}

	return firstNonEmpty(contents.release, contents.modules)
}

// hostKernels are the kernels installed under the scan roots.
type hostKernels struct {
	// packages holds the PURL qualifiers of every package that contains a kernel image.
	packages map[installedPackage]map[string]string
	// unpackaged holds the releases of the kernels in /boot that no package installed.
	unpackaged []string
}

// readHostKernels finds the installed kernels. The release of a package's kernel comes
// from the file lists of the package databases and not from the package's name, because
// every distribution names its kernel packages in its own way. A kernel counts as not
// installed by a package only when all of these lists could be read.
func readHostKernels(ctx context.Context, roots []*scalibrfs.ScanRoot) (hostKernels, error) {
	kernels := hostKernels{packages: map[installedPackage]map[string]string{}}

	for _, root := range roots {
		releases, err := packagedKernels(ctx, root)
		if err != nil {
			return hostKernels{}, err
		}

		packaged := make(map[string]bool, len(releases))
		for pkg, release := range releases {
			packaged[release] = true
			kernels.packages[pkg] = map[string]string{
				qualifierKernel:       release,
				qualifierUbuntuKernel: ubuntuKernelVersion(root, pkg.name),
			}
		}

		installed, err := bootKernels(root)
		if err != nil {
			return hostKernels{}, err
		}
		for _, release := range installed {
			if !packaged[release] && !slices.Contains(kernels.unpackaged, release) {
				kernels.unpackaged = append(kernels.unpackaged, release)
			}
		}
	}

	return kernels, nil
}

// addTo marks the packages that contain a kernel image and adds the kernels that no
// package installed.
func (kernels hostKernels) addTo(packages []endpointinventory.Package) []endpointinventory.Package {
	for index := range packages {
		pkg := &packages[index]
		if qualifiers := kernels.packages[installedPackageOf(*pkg)]; qualifiers != nil {
			pkg.PURL = withQualifiers(pkg.PURL, qualifiers)
		}
	}
	for _, release := range kernels.unpackaged {
		packages = append(packages, kernelPackage(release))
	}

	return packages
}

func installedPackageOf(pkg endpointinventory.Package) installedPackage {
	key := installedPackage{manager: pkg.Manager, name: pkg.Name}
	if pkg.Manager == endpointinventory.PackageSourceRPM {
		key.version = pkg.Version
	}

	return key
}

// packagedKernels returns the kernel release of every installed package that contains a
// kernel image.
func packagedKernels(ctx context.Context, root *scalibrfs.ScanRoot) (map[installedPackage]string, error) {
	contents := map[installedPackage]*kernelContents{}
	add := func(pkg installedPackage, file string) {
		if contents[pkg] == nil {
			contents[pkg] = &kernelContents{}
		}
		contents[pkg].add(file)
	}

	if err := dpkgFiles(ctx, root, add); err != nil {
		return nil, fmt.Errorf("read dpkg file lists: %w", err)
	}
	if err := apkFiles(ctx, root, add); err != nil {
		return nil, fmt.Errorf("read apk file lists: %w", err)
	}
	if err := rpmFiles(ctx, root, add); err != nil {
		return nil, fmt.Errorf("read rpm file lists: %w", err)
	}

	releases := map[installedPackage]string{}
	for pkg, content := range contents {
		if release := content.kernelRelease(); release != "" {
			releases[pkg] = release
		}
	}

	return releases, nil
}

func dpkgFiles(ctx context.Context, root *scalibrfs.ScanRoot, add func(installedPackage, string)) error {
	files, err := dpkgfiles.NewListFilePathIterator(root.FS)
	if err != nil {
		return err
	}
	defer func() { _ = files.Close() }()

	for {
		file, err := files.Next(ctx)
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		name, _, _ := strings.Cut(strings.TrimSuffix(files.Name(), ".list"), ":")
		add(installedPackage{manager: endpointinventory.PackageSourceDpkg, name: name}, file)
	}
}

func apkFiles(ctx context.Context, root *scalibrfs.ScanRoot, add func(installedPackage, string)) error {
	for _, database := range packageDatabases()[apk.Name] {
		if err := apkDatabaseFiles(ctx, root, database, add); err != nil {
			return err
		}
	}

	return nil
}

func apkDatabaseFiles(
	ctx context.Context,
	root *scalibrfs.ScanRoot,
	database string,
	add func(installedPackage, string),
) error {
	file, err := root.FS.Open(database)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer func() { _ = file.Close() }()

	records := apkutil.NewScanner(file)
	for records.Scan() {
		if err := ctx.Err(); err != nil {
			return err
		}

		pkg := installedPackage{manager: endpointinventory.PackageSourceAPK, name: records.Record()["P"]}
		folder := ""
		for _, field := range records.FullRecord() {
			switch field.Key {
			case "F":
				folder = field.Value
				add(pkg, folder)
			case "R":
				add(pkg, path.Join(folder, field.Value))
			}
		}
	}

	return records.Err()
}

func rpmFiles(ctx context.Context, root *scalibrfs.ScanRoot, add func(installedPackage, string)) error {
	var read []fs.FileInfo
	for _, dir := range packageDatabases()[rpm.Name] {
		// Berkeley DB, NDB and SQLite, from old to new.
		for _, name := range []string{"Packages", "Packages.db", "rpmdb.sqlite"} {
			database := path.Join(dir, name)
			info, err := fs.Stat(root.FS, database)
			if errors.Is(err, fs.ErrNotExist) {
				continue
			}
			if err != nil {
				return err
			}
			if info.IsDir() || slices.ContainsFunc(read, func(other fs.FileInfo) bool { return os.SameFile(info, other) }) {
				continue
			}
			read = append(read, info)
			if err := rpmDatabaseFiles(ctx, root, database, add); err != nil {
				return err
			}
		}
	}

	return nil
}

func rpmDatabaseFiles(
	ctx context.Context,
	root *scalibrfs.ScanRoot,
	database string,
	add func(installedPackage, string),
) error {
	file, cleanup, err := scalibrfs.OpenOSPath(root, database, nil)
	if err != nil {
		return err
	}
	defer func() { _ = cleanup() }()

	db, err := rpmdb.Open(file)
	if err != nil {
		return err
	}
	defer func() { _ = db.Close() }()

	installed, err := db.ListPackagesWithContext(ctx)
	if err != nil {
		return err
	}
	for _, info := range installed {
		files, err := info.InstalledFileNames()
		if err != nil {
			return err
		}
		pkg := installedPackage{
			manager: endpointinventory.PackageSourceRPM,
			name:    info.Name,
			version: info.Version + "-" + info.Release,
		}
		for _, file := range files {
			add(pkg, file)
		}
	}

	return nil
}

// bootKernels returns the kernels in /boot by their release, which is in the name under
// which a kernel build installs its image.
func bootKernels(root *scalibrfs.ScanRoot) ([]string, error) {
	var files []string
	for _, pattern := range []string{"boot/vmlinuz-*", "boot/vmlinux-*", "boot/Image-*"} {
		matches, err := fs.Glob(root.FS, pattern)
		if err != nil {
			return nil, err
		}
		files = append(files, matches...)
	}

	releases := make([]string, 0, len(files))
	for _, file := range files {
		// A rescue image is a copy of a kernel that a package installed.
		if match := bootImagePath.FindStringSubmatch(file); match != nil && !strings.HasPrefix(match[1], "0-rescue-") {
			releases = append(releases, match[1])
		}
	}

	return releases, nil
}

func kernelPackage(release string) endpointinventory.Package {
	identity := purl.PackageURL{
		Type:       kernelPURLType,
		Name:       kernelPackageName,
		Version:    release,
		Qualifiers: purl.QualifiersFromMap(map[string]string{qualifierKernel: release}),
	}

	return endpointinventory.Package{
		Name:      kernelPackageName,
		Version:   release,
		Manager:   kernelPURLType,
		Ecosystem: kernelPURLType,
		PURL:      identity.String(),
	}
}

func withQualifiers(raw string, values map[string]string) string {
	identity, err := purl.FromString(raw)
	if err != nil {
		return raw
	}

	qualifiers := make(map[string]string, len(identity.Qualifiers)+len(values))
	for _, qualifier := range identity.Qualifiers {
		qualifiers[qualifier.Key] = qualifier.Value
	}
	maps.Copy(qualifiers, values)
	identity.Qualifiers = purl.QualifiersFromMap(qualifiers)

	return identity.String()
}

// ubuntuKernelVersion returns the version of the Ubuntu kernel that a Proxmox VE kernel
// package is built from, or "" for every other package. Proxmox publishes it only in the
// package's changelog, newest entry first. A package contains the base that its newest
// entry about one names.
func ubuntuKernelVersion(root *scalibrfs.ScanRoot, name string) string {
	if !strings.HasPrefix(name, "proxmox-kernel-") && !strings.HasPrefix(name, "pve-kernel-") {
		return ""
	}

	for _, file := range []string{"changelog.gz", "changelog.Debian.gz"} {
		if version := ubuntuKernelVersionIn(root, path.Join("usr/share/doc", name, file)); version != "" {
			return version
		}
	}

	return ""
}

func ubuntuKernelVersionIn(root *scalibrfs.ScanRoot, name string) string {
	file, err := root.FS.Open(name)
	if err != nil {
		return ""
	}
	defer func() { _ = file.Close() }()

	changelog, err := gzip.NewReader(file)
	if err != nil {
		return ""
	}
	defer func() { _ = changelog.Close() }()

	lines := bufio.NewScanner(changelog)
	for lines.Scan() {
		if match := ubuntuKernelUpdate.FindStringSubmatch(lines.Text()); match != nil {
			return match[1]
		}
	}

	return ""
}

// runningKernel returns the release of the kernel that the host under root runs, or "" in
// a container, which runs the kernel of another host.
func runningKernel(root string) string {
	for _, marker := range []string{"run/systemd/container", ".dockerenv", "run/.containerenv"} {
		if _, err := os.Stat(filepath.Join(root, marker)); err == nil {
			return ""
		}
	}
	environment, _ := os.ReadFile(filepath.Join(root, "proc/1/environ"))
	if bytes.HasPrefix(environment, []byte("container=")) || bytes.Contains(environment, []byte("\x00container=")) {
		return ""
	}

	release, err := os.ReadFile(filepath.Join(root, "proc/sys/kernel/osrelease"))
	if err != nil {
		return ""
	}

	return strings.TrimSpace(string(release))
}
