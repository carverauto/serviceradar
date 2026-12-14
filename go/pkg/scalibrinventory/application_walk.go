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
	"cmp"
	"context"
	"errors"
	"fmt"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"

	"github.com/google/osv-scalibr/annotator"
	apkduplicate "github.com/google/osv-scalibr/annotator/osduplicate/apk"
	dpkgduplicate "github.com/google/osv-scalibr/annotator/osduplicate/dpkg"
	rpmduplicate "github.com/google/osv-scalibr/annotator/osduplicate/rpm"
	cpb "github.com/google/osv-scalibr/binary/proto/config_go_proto"
	"github.com/google/osv-scalibr/extractor"
	scalibrfilesystem "github.com/google/osv-scalibr/extractor/filesystem"
	"github.com/google/osv-scalibr/extractor/filesystem/language/dotnet/depsjson"
	"github.com/google/osv-scalibr/extractor/filesystem/language/java/archive"
	"github.com/google/osv-scalibr/extractor/filesystem/language/javascript/packagejson"
	"github.com/google/osv-scalibr/extractor/filesystem/language/php/composerlock"
	"github.com/google/osv-scalibr/extractor/filesystem/misc/vscodeextensions"
	"github.com/google/osv-scalibr/extractor/filesystem/osv"
	scalibrfs "github.com/google/osv-scalibr/fs"
	scalibrinventory "github.com/google/osv-scalibr/inventory"
	"github.com/google/osv-scalibr/log"
	"github.com/google/osv-scalibr/plugin"
	"github.com/google/osv-scalibr/stats"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
)

const (
	// applicationMaxFileSize admits large self-contained archives and binaries,
	// which the limit for package databases would leave out.
	applicationMaxFileSize = 1 << 30
	// applicationMaxArchiveBytes bounds what is unpacked from one Java archive,
	// nested archives included.
	applicationMaxArchiveBytes = 1 << 30

	managerVSCode = "vscode"
)

var (
	errReaderCrashed            = errors.New("the reader crashed on this file")
	errDistributionFilesUnknown = errors.New("cannot read the file lists of the distribution")
)

// applicationWalk holds what a walk could not read, next to the packages that
// it found.
type applicationWalk struct {
	unreadableFolders int
	unreadableFiles   map[string]int
	packages          map[string]int
}

// readApplications walks the scan roots and returns the libraries of installed
// applications. It returns an error when it could not look at everything that
// it was told to.
func readApplications(ctx context.Context, cfg Config) (applicationResult, error) {
	log.SetLogger(warningLogger{&log.DefaultLogger{}})

	_, names, err := selectedReaders(cfg)
	if err != nil {
		return applicationResult{}, err
	}
	extractors, err := buildReaders(names)
	if err != nil {
		return applicationResult{}, err
	}

	walk := &applicationWalk{unreadableFiles: map[string]int{}, packages: map[string]int{}}
	guarded := make([]scalibrfilesystem.Extractor, 0, len(extractors))
	for _, next := range filterExtractorsByCapabilities(extractors, scanCapabilities(cfg)) {
		guarded = append(guarded, guardedReader{Extractor: next, walk: walk})
	}

	mounts, err := hostMounts(ctx)
	if err != nil {
		return applicationResult{}, err
	}

	roots := hostScanRoots(cfg, func() { walk.unreadableFolders++ })
	pathsToExtract, err := pathsByRoot(cfg.PathsToExtract, roots)
	if err != nil {
		return applicationResult{}, err
	}

	var found []endpointinventory.Package
	for _, root := range roots {
		if len(cfg.PathsToExtract) > 0 && len(pathsToExtract[root.Path]) == 0 {
			continue
		}
		inv, statuses, err := scalibrfilesystem.Run(ctx, &scalibrfilesystem.Config{
			ReadSymlinks:   cfg.ReadSymlinks,
			Extractors:     guarded,
			PathsToExtract: pathsToExtract[root.Path],
			DirsToSkip:     applicationSkipDirectories(root.Path, cfg.DirsToSkip, mounts),
			ScanRoots:      []*scalibrfs.ScanRoot{root},
			MaxInodes:      cfg.MaxInodes,
			Stats:          stats.NoopCollector{},
		})
		if err != nil {
			return applicationResult{}, err
		}
		for _, status := range statuses {
			walk.unreadableFiles[status.Name] += len(status.Status.FileErrors)
		}
		// Without the file lists of the package databases, a library of the
		// distribution cannot be told from any other.
		if err := markDistributionFiles(ctx, root, &inv); err != nil {
			return applicationResult{}, err
		}
		found = append(found, walk.installed(inv.Packages, root.Path, cfg.CollectPaths)...)
	}

	return applicationResult{Packages: joinPaths(found), Diagnostics: walk.diagnostics(guarded)}, nil
}

// pathsByRoot returns the paths to read below each scan root. osv-scalibr refuses
// a path outside of the root that it walks.
func pathsByRoot(paths []string, roots []*scalibrfs.ScanRoot) (map[string][]string, error) {
	byRoot := make(map[string][]string, len(roots))
	for _, name := range paths {
		absolute, err := filepath.Abs(name)
		if err != nil {
			return nil, err
		}

		known := false
		for _, root := range roots {
			folder, err := filepath.Abs(root.Path)
			if err != nil {
				return nil, err
			}
			if relative, err := filepath.Rel(folder, absolute); err == nil && filepath.IsLocal(relative) {
				byRoot[root.Path] = append(byRoot[root.Path], absolute)
				known = true
			}
		}
		if !known {
			return nil, fmt.Errorf("%w: %s", scalibrfilesystem.ErrNotRelativeToScanRoots, name)
		}
	}

	return byRoot, nil
}

// guardedReader keeps one file that a reader cannot handle from ending the
// scan.
type guardedReader struct {
	scalibrfilesystem.Extractor
	walk *applicationWalk
}

func (g guardedReader) FileRequired(file scalibrfilesystem.FileAPI) bool {
	required := false
	err := catchCrash(func() { required = g.Extractor.FileRequired(file) })
	if err != nil {
		log.Warnf("%s: %v", g.Name(), err)
	} else if !required {
		return false
	}

	info, statErr := file.Stat()
	if err != nil || statErr == nil && info.Size() > applicationMaxFileSize {
		g.walk.unreadableFiles[g.Name()]++

		return false
	}

	return true
}

func (g guardedReader) Extract(
	ctx context.Context,
	input *scalibrfilesystem.ScanInput,
) (scalibrinventory.Inventory, error) {
	var (
		found scalibrinventory.Inventory
		err   error
	)
	if crash := catchCrash(func() { found, err = g.Extractor.Extract(ctx, input) }); crash != nil {
		return scalibrinventory.Inventory{}, crash
	}

	return found, err
}

// catchCrash runs read and returns its panic as an error.
func catchCrash(read func()) (err error) {
	defer func() {
		if cause := recover(); cause != nil {
			err = fmt.Errorf("%w: %v", errReaderCrashed, cause)
		}
	}()
	read()

	return nil
}

// warningLogger leaves out the progress of the walk, which is a line every two
// seconds.
type warningLogger struct{ *log.DefaultLogger }

func (warningLogger) Infof(string, ...any) {}
func (warningLogger) Info(...any)          {}

// markDistributionFiles marks the packages whose files belong to a package of
// the distribution. The scan reports that package already, and the distribution
// can change the library without changing the library's own version.
func markDistributionFiles(ctx context.Context, root *scalibrfs.ScanRoot, inv *scalibrinventory.Inventory) error {
	if runtime.GOOS != "linux" {
		return nil
	}

	var annotators []annotator.Annotator
	for _, create := range []func(*cpb.PluginConfig) (annotator.Annotator, error){
		dpkgduplicate.New, rpmduplicate.New, apkduplicate.New,
	} {
		next, err := create(&cpb.PluginConfig{})
		if err != nil {
			return err
		}
		annotators = append(annotators, next)
	}

	statuses, err := annotator.Run(ctx, &annotator.Config{Annotators: annotators, ScanRoot: root}, inv)
	if err != nil {
		return err
	}

	var errs []error
	for _, status := range statuses {
		if status.Status.Status != plugin.ScanStatusSucceeded {
			errs = append(errs, fmt.Errorf("%w: %s: %s",
				errDistributionFilesUnknown, status.Name, status.Status.FailureReason))
		}
	}

	return errors.Join(errs...)
}

// installed converts the packages of one scan root that are libraries of
// installed applications.
func (w *applicationWalk) installed(
	found []*extractor.Package,
	root string,
	userNames bool,
) []endpointinventory.Package {
	packages := make([]endpointinventory.Package, 0, len(found))
	for _, pkg := range found {
		if len(pkg.ExploitabilitySignals) > 0 || !isInstalled(pkg) {
			continue
		}
		reader := pkg.Plugins[0]
		if !endpointinventory.IsCoordinate(pkg.Name, pkg.Version) {
			w.unreadableFiles[reader]++
			continue
		}
		w.packages[reader]++

		manager := firstNonEmpty(strings.TrimSpace(pkg.PURLType), "scalibr")
		if reader == vscodeextensions.Name {
			manager = managerVSCode
		}
		purl := ""
		if packageURL := pkg.PURL(); packageURL != nil {
			// They describe how a package was found, not which one it is.
			packageURL.Qualifiers = nil
			purl = packageURL.String()
		}
		packages = append(packages, endpointinventory.Package{
			Name:      strings.TrimSpace(pkg.Name),
			Version:   strings.TrimSpace(pkg.Version),
			Manager:   manager,
			Ecosystem: pkg.Ecosystem().String(),
			PURL:      purl,
			Paths:     packagePaths(pkg, root, userNames),
		})
	}

	return packages
}

// installedManifest matches the manifest of a package directly below node_modules.
// Any project has a package.json, and only such a package was installed from a
// registry.
var installedManifest = regexp.MustCompile(`(?:^|/)node_modules/(?:@[^/]+/)?[^/]+/package\.json$`)

// isInstalled tells a library from the other things that its reader reports.
func isInstalled(pkg *extractor.Package) bool {
	if pkg.Plugins[0] == packagejson.Name {
		return installedManifest.MatchString(pkg.Location.PathOrEmpty())
	}

	switch details := pkg.Metadata.(type) {
	case *osv.DepGroupMetadata:
		// A deployment leaves out the development packages that Composer locks.
		return pkg.Plugins[0] != composerlock.Name || !slices.Contains(details.DepGroupVals, "dev")
	case *depsjson.Metadata:
		// A .NET application lists itself and its own parts as projects.
		return details.Type != "project"
	}

	return true
}

func packagePaths(pkg *extractor.Package, root string, userNames bool) []string {
	location := strings.ToValidUTF8(strings.TrimSpace(packageLocation(pkg)), "�")
	if location == "" {
		return nil
	}
	if !userNames {
		return []string{maskedPath(root, location)}
	}

	return []string{path.Join(filepath.ToSlash(root), location)}
}

// packageLocation returns the path of a package below the scan root. The path of
// a library in a nested Java archive goes on inside of the outer archive.
func packageLocation(pkg *extractor.Package) string {
	// For Java, these are all archives from the outer to the inner one, and at
	// the end the manifest.
	files := pkg.Location.Related
	if pkg.Plugins[0] != archive.Name || len(files) < 2 || files[len(files)-2].File == nil {
		return pkg.Location.PathOrEmpty()
	}

	return files[len(files)-2].File.Path
}

// maskedPath returns the path of a location below the scan root without the names
// of users. Both the host and the system below the root can have users' folders.
func maskedPath(root, location string) string {
	return maskUserName(path.Join(filepath.ToSlash(root), maskUserName(location)))
}

// maskUserName replaces the name of the folder that belongs to one user.
func maskUserName(location string) string {
	segments := strings.Split(strings.TrimPrefix(path.Clean("/"+location), "/"), "/")
	for _, homes := range [][]string{{"home"}, {"var", "home"}, {"Users"}} {
		// What is directly in the folder of all users belongs to no one.
		if len(segments) > len(homes)+1 && slices.Equal(segments[:len(homes)], homes) {
			segments[len(homes)] = "*"
		}
	}

	return "/" + strings.Join(segments, "/")
}

// joinPaths keeps one entry for each package version, with every path it was
// found at.
func joinPaths(packages []endpointinventory.Package) []endpointinventory.Package {
	type key struct{ manager, name, version, purl string }

	joined := make(map[key]*endpointinventory.Package, len(packages))
	order := make([]*endpointinventory.Package, 0, len(packages))
	for _, pkg := range packages {
		id := key{pkg.Manager, pkg.Name, pkg.Version, pkg.PURL}
		if known := joined[id]; known != nil {
			known.Paths = append(known.Paths, pkg.Paths...)
			continue
		}
		pkg.Paths = slices.Clone(pkg.Paths)
		joined[id] = &pkg
		order = append(order, &pkg)
	}

	result := make([]endpointinventory.Package, 0, len(order))
	for _, pkg := range order {
		slices.Sort(pkg.Paths)
		pkg.Paths = slices.Compact(pkg.Paths)
		result = append(result, *pkg)
	}

	return result
}

// diagnostics says how many files and folders could not be read. A file tree
// that nobody controls always has some, such as the broken manifests that
// libraries ship as test data, so they do not fail the scan.
func (w *applicationWalk) diagnostics(
	readers []scalibrfilesystem.Extractor,
) []endpointinventory.SourceSummary {
	summary := func(name string, unreadable int, what string) endpointinventory.SourceSummary {
		next := endpointinventory.SourceSummary{
			Source:       name,
			Name:         name,
			Type:         "scanner_plugin",
			State:        scanStateScanned,
			Detected:     true,
			PackageCount: w.packages[name],
		}
		if unreadable > 0 {
			next.Reason = fmt.Sprintf("%d %s could not be read", unreadable, what)
		}

		return next
	}

	diagnostics := make([]endpointinventory.SourceSummary, 0, len(readers)+1)
	if w.unreadableFolders > 0 {
		diagnostics = append(diagnostics, summary("application_folders", w.unreadableFolders, "folders"))
	}
	for _, reader := range readers {
		diagnostics = append(diagnostics, summary(reader.Name(), w.unreadableFiles[reader.Name()], "files"))
	}
	slices.SortFunc(diagnostics, func(a, b endpointinventory.SourceSummary) int {
		return cmp.Compare(a.Name, b.Name)
	})

	return diagnostics
}
