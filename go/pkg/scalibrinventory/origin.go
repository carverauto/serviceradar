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
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/url"
	"os"
	"path"
	"slices"
	"strings"

	"github.com/google/osv-scalibr/extractor/filesystem/os/apk"
	"github.com/google/osv-scalibr/extractor/filesystem/os/apk/apkutil"
	"github.com/google/osv-scalibr/extractor/filesystem/os/dpkg"
	"github.com/google/osv-scalibr/extractor/filesystem/os/rpm"
	scalibrfs "github.com/google/osv-scalibr/fs"
	"github.com/pierrec/lz4/v4"
	"github.com/ulikunitz/xz"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
)

const (
	// metadataOriginErrorKey says why the origin of the packages of a package manager
	// could not be read. Those packages are reported without origin evidence.
	metadataOriginErrorKey = "origin_error"

	aptListsDir           = "var/lib/apt/lists"
	apkWorldFile          = "etc/apk/world"
	apkRepositoriesFile   = "etc/apk/repositories"
	apkRepositoriesDir    = "etc/apk/repositories.d"
	aptPackagesListSuffix = "_Packages"

	// maxControlLine bounds one line of a dpkg status file or an apt package list.
	maxControlLine = 1 << 20
)

// originKey identifies an installed package of the operating system the way its
// package manager does: a host has one version of a deb or apk package per
// architecture, and rpm can have several.
type originKey struct {
	manager string
	name    string
	version string
	arch    string
}

func originKeyOf(pkg endpointinventory.Package) originKey {
	return originKey{manager: pkg.Manager, name: pkg.Name, version: pkg.Version, arch: pkg.Arch}
}

// packageOrigins holds the origin evidence of the installed packages of the
// operating system under the scan roots.
type packageOrigins map[originKey]endpointinventory.PackageOrigin

// readPackageOrigins reads where the installed deb, rpm and apk packages came from.
// The evidence of a package manager whose database cannot be read is left out, so
// its packages count as not collected rather than as collected and empty; the
// error says which.
func readPackageOrigins(ctx context.Context, roots []*scalibrfs.ScanRoot) (packageOrigins, error) {
	origins := packageOrigins{}
	readers := []struct {
		manager string
		read    func(context.Context, *scalibrfs.ScanRoot) (packageOrigins, error)
	}{
		{endpointinventory.PackageSourceDpkg, dpkgOrigins},
		{endpointinventory.PackageSourceRPM, rpmOrigins},
		{endpointinventory.PackageSourceAPK, apkOrigins},
	}

	var failures []error
	for _, root := range roots {
		for _, reader := range readers {
			found, err := reader.read(ctx, root)
			if err != nil {
				if ctxErr := ctx.Err(); ctxErr != nil {
					return nil, ctxErr
				}
				failures = append(failures, fmt.Errorf("%s origin under %s: %w", reader.manager, root.Path, err))
				continue
			}
			for key, origin := range found {
				if _, known := origins[key]; !known {
					origins[key] = origin
				}
			}
		}
	}

	return origins, errors.Join(failures...)
}

// addTo gives every package whose origin evidence was read that evidence.
func (origins packageOrigins) addTo(packages []endpointinventory.Package) []endpointinventory.Package {
	for index := range packages {
		if origin, ok := origins[originKeyOf(packages[index])]; ok {
			packages[index].Origin = &origin
		}
	}

	return packages
}

func collectedOrigin() endpointinventory.PackageOrigin {
	return endpointinventory.PackageOrigin{EvidenceVersion: endpointinventory.OriginEvidenceVersion}
}

// dpkgOrigins reads the Maintainer and Origin fields of every package in the dpkg
// status files, and the apt sources that have the installed version.
func dpkgOrigins(ctx context.Context, root *scalibrfs.ScanRoot) (packageOrigins, error) {
	files, err := dpkgStatusFiles(root)
	if err != nil {
		return nil, err
	}

	origins := packageOrigins{}
	for _, file := range files {
		err := readControlFile(ctx, root, file, func(fields map[string]string) {
			if fields["Package"] == "" || fields["Version"] == "" {
				return
			}
			origin := collectedOrigin()
			origin.DebMaintainer = fields["Maintainer"]
			origin.DebOrigin = fields["Origin"]
			origins[originKey{
				manager: endpointinventory.PackageSourceDpkg,
				name:    fields["Package"],
				version: fields["Version"],
				arch:    fields["Architecture"],
			}] = origin
		})
		if err != nil {
			return nil, fmt.Errorf("read %s: %w", file, err)
		}
	}
	if len(origins) == 0 {
		return origins, nil
	}

	archives, err := aptArchives(ctx, root, origins)
	if err != nil {
		return nil, err
	}
	for key, found := range archives {
		origin := origins[key]
		origin.AptSource = joinDistinct(found, func(archive aptArchive) string { return archive.source })
		origin.AptOrigin = joinDistinct(found, func(archive aptArchive) string { return archive.origin })
		origin.AptLabel = joinDistinct(found, func(archive aptArchive) string { return archive.label })
		origins[key] = origin
	}

	return origins, nil
}

// joinDistinct returns the distinct values of one field of archives that are not
// empty, sorted, one per line.
func joinDistinct(archives []aptArchive, field func(aptArchive) string) string {
	values := make([]string, 0, len(archives))
	for _, archive := range archives {
		if value := field(archive); value != "" {
			values = append(values, value)
		}
	}
	slices.Sort(values)

	return strings.Join(slices.Compact(values), "\n")
}

// dpkgStatusFiles returns the status files that the dpkg reader reads: the status
// file, the files of a distroless status.d folder and the opkg status file.
func dpkgStatusFiles(root *scalibrfs.ScanRoot) ([]string, error) {
	var (
		files []string
		seen  []fs.FileInfo
	)
	for _, database := range packageDatabases()[dpkg.Name] {
		info, err := fs.Stat(root.FS, database)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, err
		}

		candidates := []string{database}
		if info.IsDir() {
			entries, err := fs.ReadDir(root.FS, database)
			if err != nil {
				return nil, err
			}
			candidates = candidates[:0]
			for _, entry := range entries {
				if entry.Type().IsRegular() && !strings.HasSuffix(entry.Name(), ".md5sums") {
					candidates = append(candidates, path.Join(database, entry.Name()))
				}
			}
		}

		for _, candidate := range candidates {
			info, err := fs.Stat(root.FS, candidate)
			if err != nil {
				return nil, err
			}
			if slices.ContainsFunc(seen, func(other fs.FileInfo) bool { return os.SameFile(info, other) }) {
				continue
			}
			seen = append(seen, info)
			files = append(files, candidate)
		}
	}

	return files, nil
}

// aptArchive is an apt archive that has an installed version: its address and
// the Origin and Label of its Release file.
type aptArchive struct {
	source string
	origin string
	label  string
}

// aptArchives returns, for every installed package that an apt package list has,
// the archives of those lists. A list is named after the address it was fetched
// from, with every '/' turned into '_' and a '_' in the address escaped, so the
// name gives the archive: deb.example.org/debian/dists/stable/main.
func aptArchives(
	ctx context.Context,
	root *scalibrfs.ScanRoot,
	installed packageOrigins,
) (map[originKey][]aptArchive, error) {
	entries, err := fs.ReadDir(root.FS, aptListsDir)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}

	releases := map[string]aptRelease{}
	archives := map[originKey][]aptArchive{}
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		if _, compression, isList := aptPackageList(entry.Name()); isList &&
			!isSupportedAptListCompression(compression) {
			return nil, fmt.Errorf("%w: %s", errUnreadableAptList, entry.Name())
		}
		source, ok := aptListSource(entry.Name())
		if !ok {
			continue
		}
		list := path.Join(aptListsDir, entry.Name())
		release, err := aptListRelease(ctx, root, list, releases)
		if err != nil {
			return nil, err
		}
		archive := aptArchive{source: source, origin: release.origin, label: release.label}
		err = readControlFile(ctx, root, list, func(fields map[string]string) {
			key := originKey{
				manager: endpointinventory.PackageSourceDpkg,
				name:    fields["Package"],
				version: fields["Version"],
				arch:    fields["Architecture"],
			}
			if _, ok := installed[key]; ok {
				archives[key] = append(archives[key], archive)
			}
		})
		if err != nil {
			return nil, fmt.Errorf("read %s: %w", list, err)
		}
	}

	return archives, nil
}

// isSupportedAptListCompression reports whether an apt package list compression
// suffix can be read: none, gzip, lz4 or xz.
func isSupportedAptListCompression(compression string) bool {
	switch compression {
	case "", ".gz", ".lz4", ".xz":
		return true
	default:
		return false
	}
}

var errUnreadableAptList = errors.New("apt package list with an unreadable compression")

// aptPackageList returns the stem and compression suffix of the name of an apt
// package list, or false when the file is not a package list.
func aptPackageList(name string) (string, string, bool) {
	index := strings.LastIndex(name, aptPackagesListSuffix)
	if index < 0 {
		return "", "", false
	}
	compression := name[index+len(aptPackagesListSuffix):]
	if compression != "" && (compression[0] != '.' || strings.ContainsAny(compression[1:], "._")) {
		return "", "", false
	}

	return name[:index], compression, true
}

// aptListSource returns the source of an apt package list from its file name, or
// false when the file is not a package list in a compression that can be read.
func aptListSource(name string) (string, bool) {
	segments, ok := aptListSegments(name)
	if !ok {
		return "", false
	}
	for index, segment := range segments {
		decoded, err := url.PathUnescape(segment)
		if err != nil {
			return "", false
		}
		segments[index] = decoded
	}

	source := path.Clean(strings.Join(segments, "/"))
	if source == "." || source == "" {
		return "", false
	}

	return source, true
}

// aptListSegments returns the escaped path segments of the archive of an apt
// package list, without the binary-<arch> folder.
func aptListSegments(name string) ([]string, bool) {
	stem, compression, ok := aptPackageList(name)
	if !ok || !isSupportedAptListCompression(compression) {
		return nil, false
	}

	segments := strings.Split(stem, "_")
	if last := segments[len(segments)-1]; strings.HasPrefix(last, "binary-") {
		segments = segments[:len(segments)-1]
	}

	return segments, true
}

// aptRelease is the Origin and Label of the Release file of an apt archive.
type aptRelease struct {
	origin string
	label  string
}

// aptListRelease returns the Release file fields of the archive of a package list.
// The Release file is in a parent folder of the list, for a suite the one above
// its components and for a flat archive the same one; apt keeps it next to the
// list as InRelease or Release. An archive without one has no Origin or Label.
func aptListRelease(
	ctx context.Context,
	root *scalibrfs.ScanRoot,
	list string,
	read map[string]aptRelease,
) (aptRelease, error) {
	segments, _ := aptListSegments(path.Base(list))
	for end := len(segments); end >= min(len(segments), 2); end-- {
		for _, name := range []string{"InRelease", "Release"} {
			file := path.Join(path.Dir(list), strings.Join(segments[:end], "_")+"_"+name)
			if release, ok := read[file]; ok {
				return release, nil
			}
			release, err := readAptRelease(ctx, root, file)
			if errors.Is(err, fs.ErrNotExist) {
				continue
			}
			if err != nil {
				return aptRelease{}, fmt.Errorf("read %s: %w", file, err)
			}
			read[file] = release

			return release, nil
		}
	}

	return aptRelease{}, nil
}

// readAptRelease reads the Origin and Label of a Release file, or of the signed
// text of an InRelease file.
func readAptRelease(ctx context.Context, root *scalibrfs.ScanRoot, file string) (aptRelease, error) {
	var (
		release aptRelease
		found   bool
	)
	err := readControlFile(ctx, root, file, func(fields map[string]string) {
		_, hasOrigin := fields["Origin"]
		_, hasLabel := fields["Label"]
		_, hasSuite := fields["Suite"]
		if found || (!hasOrigin && !hasLabel && !hasSuite) {
			return
		}
		found = true
		release = aptRelease{origin: fields["Origin"], label: fields["Label"]}
	})

	return release, err
}

// readControlFile calls found with the single-line fields of every paragraph of a
// Debian control file, such as a dpkg status file or an apt package list.
// Continuation lines are skipped. A file ending in .gz, .lz4 or .xz is decompressed.
func readControlFile(
	ctx context.Context,
	root *scalibrfs.ScanRoot,
	name string,
	found func(map[string]string),
) error {
	file, err := root.FS.Open(name)
	if err != nil {
		return err
	}
	defer func() { _ = file.Close() }()

	var reader io.Reader = file
	switch path.Ext(name) {
	case ".gz":
		decompressed, err := gzip.NewReader(file)
		if err != nil {
			return err
		}
		defer func() { _ = decompressed.Close() }()
		reader = decompressed
	case ".lz4":
		reader = lz4.NewReader(file)
	case ".xz":
		decompressed, err := xz.NewReader(file)
		if err != nil {
			return err
		}
		reader = decompressed
	}

	lines := bufio.NewScanner(reader)
	lines.Buffer(make([]byte, 0, 64*1024), maxControlLine)
	fields := map[string]string{}
	for lines.Scan() {
		line := lines.Text()
		if strings.TrimSpace(line) == "" {
			if len(fields) > 0 {
				if err := ctx.Err(); err != nil {
					return err
				}
				found(fields)
				fields = map[string]string{}
			}
			continue
		}
		if line[0] == ' ' || line[0] == '\t' {
			continue
		}
		if key, value, ok := strings.Cut(line, ":"); ok {
			fields[key] = strings.TrimSpace(value)
		}
	}
	if err := lines.Err(); err != nil {
		return err
	}
	if len(fields) > 0 {
		found(fields)
	}

	return nil
}

// apkOrigins gives every installed apk package the repository that the world file
// pins it to through a repository tag: the last path segment of the repository
// that the tag names. A package that is not pinned, that is only installed as a
// dependency, or whose tag names no repository, has none.
func apkOrigins(ctx context.Context, root *scalibrfs.ScanRoot) (packageOrigins, error) {
	pins, err := apkWorldTags(root)
	if err != nil {
		return nil, err
	}
	repositories := map[string]string{}
	if len(pins) > 0 {
		if repositories, err = apkTagRepositories(root); err != nil {
			return nil, err
		}
	}
	tags := map[string]string{}
	for name, tag := range pins {
		tags[name] = repositories[tag]
	}

	origins := packageOrigins{}
	for _, database := range packageDatabases()[apk.Name] {
		if err := apkDatabaseOrigins(ctx, root, database, tags, origins); err != nil {
			return nil, err
		}
	}

	return origins, nil
}

func apkDatabaseOrigins(
	ctx context.Context,
	root *scalibrfs.ScanRoot,
	database string,
	tags map[string]string,
	origins packageOrigins,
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
		record := records.Record()
		if record["P"] == "" {
			continue
		}
		origin := collectedOrigin()
		origin.APKRepositoryTag = tags[record["P"]]
		origins[originKey{
			manager: endpointinventory.PackageSourceAPK,
			name:    record["P"],
			version: record["V"],
			arch:    record["A"],
		}] = origin
	}

	return records.Err()
}

// apkWorldTags returns the repository tag of every package that the world file
// pins to one, as in "name@tag" or "name@tag>=1.2".
func apkWorldTags(root *scalibrfs.ScanRoot) (map[string]string, error) {
	world, err := fs.ReadFile(root.FS, apkWorldFile)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}

	tags := map[string]string{}
	for _, dependency := range strings.Fields(string(world)) {
		if strings.HasPrefix(dependency, "!") {
			continue
		}
		name, rest, pinned := strings.Cut(dependency, "@")
		if !pinned {
			continue
		}
		if operator := strings.IndexAny(name, "=<>~"); operator >= 0 {
			name = name[:operator]
		}
		tag := rest
		if operator := strings.IndexAny(tag, "=<>~"); operator >= 0 {
			tag = tag[:operator]
		}
		if name != "" && tag != "" {
			tags[name] = tag
		}
	}

	return tags, nil
}

// apkTagRepositories returns, for every repository tag that the repositories file
// and the lists of repositories.d define, as in "@tag https://host/alpine/edge/testing",
// the last segment of the path of its repositories, distinct, sorted and one per
// line. A repository without a path names none.
func apkTagRepositories(root *scalibrfs.ScanRoot) (map[string]string, error) {
	files := []string{apkRepositoriesFile}
	entries, err := fs.ReadDir(root.FS, apkRepositoriesDir)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	for _, entry := range entries {
		if !entry.IsDir() && strings.HasSuffix(entry.Name(), ".list") {
			files = append(files, path.Join(apkRepositoriesDir, entry.Name()))
		}
	}

	segments := map[string][]string{}
	for _, file := range files {
		content, err := fs.ReadFile(root.FS, file)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, err
		}
		for line := range strings.Lines(string(content)) {
			line, _, _ = strings.Cut(line, "#")
			fields := strings.Fields(line)
			if len(fields) < 2 || !strings.HasPrefix(fields[0], "@") || len(fields[0]) == 1 {
				continue
			}
			repository, err := url.Parse(fields[1])
			if err != nil {
				continue
			}
			repositoryPath := strings.TrimRight(repository.Path, "/")
			if segment := repositoryPath[strings.LastIndex(repositoryPath, "/")+1:]; segment != "" {
				segments[fields[0][1:]] = append(segments[fields[0][1:]], segment)
			}
		}
	}

	repositories := make(map[string]string, len(segments))
	for tag, found := range segments {
		slices.Sort(found)
		repositories[tag] = strings.Join(slices.Compact(found), "\n")
	}

	return repositories, nil
}

// rpmOrigins reads the Vendor and Packager tags and the signing key of every
// installed rpm package.
func rpmOrigins(ctx context.Context, root *scalibrfs.ScanRoot) (packageOrigins, error) {
	origins := packageOrigins{}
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
				return nil, err
			}
			if info.IsDir() || slices.ContainsFunc(read, func(other fs.FileInfo) bool { return os.SameFile(info, other) }) {
				continue
			}
			read = append(read, info)
			if err := rpmDatabaseOrigins(ctx, root, database, origins); err != nil {
				return nil, fmt.Errorf("read %s: %w", database, err)
			}
		}
	}

	return origins, nil
}

func rpmDatabaseOrigins(ctx context.Context, root *scalibrfs.ScanRoot, database string, origins packageOrigins) error {
	file, cleanup, err := scalibrfs.OpenOSPath(root, database, nil)
	if err != nil {
		return err
	}
	defer func() { _ = cleanup() }()

	return readRPMHeaders(ctx, file, func(header rpmHeader) {
		if header.name == "" {
			return
		}
		origin := collectedOrigin()
		origin.RPMVendor = header.vendor
		origin.RPMPackager = header.packager
		origin.SigningKeyID = header.signingKey.id
		origin.SigningKeyFingerprint = header.signingKey.fingerprint
		origins[originKey{
			manager: endpointinventory.PackageSourceRPM,
			name:    header.name,
			version: header.version + "-" + header.release,
			arch:    header.arch,
		}] = origin
	})
}
