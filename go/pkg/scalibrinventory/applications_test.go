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
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	scalibrfilesystem "github.com/google/osv-scalibr/extractor/filesystem"
	"github.com/google/osv-scalibr/extractor/filesystem/language/javascript/packagejson"
	scalibrfs "github.com/google/osv-scalibr/fs"
	scalibrinventory "github.com/google/osv-scalibr/inventory"
	"github.com/google/osv-scalibr/stats"
	"github.com/shirou/gopsutil/v3/disk"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
)

const (
	// crashEnvironment makes the process of an application scan crash.
	crashEnvironment = "SCALIBRINVENTORY_TEST_CRASH"
	// scanTimeoutThatExpires ends an application scan before it can finish.
	scanTimeoutThatExpires = "1ns"
)

// TestMain lets the scanner start this program for an application scan, as it
// starts itself.
func TestMain(m *testing.M) {
	if !slices.Contains(os.Args[1:], "-"+ApplicationScanFlag) {
		os.Exit(m.Run())
	}
	if os.Getenv(crashEnvironment) != "" {
		panic("a reader crashed outside of its own goroutine")
	}
	if err := ServeApplicationScan(context.Background(), os.Stdin, os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

// hostTree writes files below a new directory that a test scans as a host.
func hostTree(t *testing.T, files map[string]string) string {
	t.Helper()

	root := t.TempDir()
	for name, content := range files {
		file := filepath.Join(root, filepath.FromSlash(name))
		require.NoError(t, os.MkdirAll(filepath.Dir(file), 0o755))
		require.NoError(t, os.WriteFile(file, []byte(content), 0o600))
	}

	return root
}

func applicationScanConfig(t *testing.T, root string) Config {
	t.Helper()

	state := t.TempDir()
	cfg := DefaultConfig()
	cfg.Enabled = true
	cfg.ApplicationPackages = true
	cfg.AgentID = scalibrTestAgentID
	cfg.ScanRoots = []string{root}
	cfg.SpoolDir = filepath.Join(state, "spool")
	cfg.CacheDir = filepath.Join(state, "cache")
	cfg.TmpDir = filepath.Join(state, "tmp")
	cfg.DpkgStatusPath = filepath.Join(root, "var/lib/dpkg/status")
	cfg.APKInstalledPath = filepath.Join(root, "lib/apk/db/installed")
	cfg.RPMDatabasePaths = []string{filepath.Join(root, "var/lib/rpm")}

	return cfg
}

// scanHost returns the reported packages as "manager name version", each with
// the paths it was found at relative to the scanned directory.
func scanHost(t *testing.T, cfg Config) (*endpointinventory.ScanPayload, map[string][]string) {
	t.Helper()

	payload, err := NewRunner(cfg).Run(context.Background())
	require.NoError(t, err)
	require.NotNil(t, payload.SBOM, "the scan must stay complete: %+v", payload.Diagnostics)
	require.Equal(t, coverageComplete, payload.CoverageState)

	found := make(map[string][]string, len(payload.SBOM.Components))
	for _, component := range payload.SBOM.Components {
		var paths []string
		for _, location := range component.Locations() {
			relative, err := filepath.Rel(cfg.ScanRoots[0], location)
			require.NoError(t, err)
			paths = append(paths, filepath.ToSlash(relative))
		}
		found[fmt.Sprintf("%s %s %s", component.Properties[0].Value, component.Name, component.Version)] = paths
	}

	return payload, found
}

func diagnostic(t *testing.T, payload *endpointinventory.ScanPayload, name string) endpointinventory.SourceSummary {
	t.Helper()

	for _, summary := range payload.Diagnostics {
		if summary.Name == name {
			return summary
		}
	}
	t.Fatalf("no diagnostic %s in %+v", name, payload.Diagnostics)

	return endpointinventory.SourceSummary{}
}

const dpkgStatusFixture = `Package: example-tool
Status: install ok installed
Architecture: amd64
Version: 1.2-3
Description: invented package

`

func TestRunReportsInstalledLibrariesNextToSystemPackages(t *testing.T) {
	const manifest = `{"name": %q, "version": %q}`

	root := hostTree(t, map[string]string{
		"etc/os-release":      "ID=debian\nVERSION_ID=\"13\"\n",
		"var/lib/dpkg/status": dpkgStatusFixture,
		// One library version in two applications, and another version of it.
		"srv/one/node_modules/example-left-pad/package.json":           fmt.Sprintf(manifest, "example-left-pad", "1.0.0"),
		"srv/two/node_modules/example-left-pad/package.json":           fmt.Sprintf(manifest, "example-left-pad", "1.0.0"),
		"srv/three/node_modules/example-left-pad/package.json":         fmt.Sprintf(manifest, "example-left-pad", "1.3.0"),
		"srv/one/node_modules/@acme/example-widget/package.json":       fmt.Sprintf(manifest, "@acme/example-widget", "2.0.0"),
		"opt/venv/lib/python3/site-packages/rq-2.0.dist-info/METADATA": "Metadata-Version: 2.1\nName: example-requests\nVersion: 2.0.0\n",
		// The application itself and files inside of a library are not installed packages.
		"srv/one/package.json": fmt.Sprintf(manifest, "example-application", "9.0.0"),
		"srv/one/node_modules/example-left-pad/test/fixture/package.json": fmt.Sprintf(manifest, "example-fixture", "0.1.0"),
		// Libraries ship broken manifests as test data, and any user can write one
		// that core could not store.
		"srv/one/node_modules/example-broken/package.json": "{not json",
		"srv/one/node_modules/example-long/package.json":   fmt.Sprintf(manifest, "example-long", strings.Repeat("9", 4096)),
		"srv/php/composer.lock": `{
			"packages": [{"name": "acme/example-mailer", "version": "3.1.0"}],
			"packages-dev": [{"name": "acme/example-unit", "version": "4.0.0"}]
		}`,
		"srv/java/example-service.jar": archiveOf(t, "BOOT-INF/lib/example-logging.jar",
			archiveOf(t, "META-INF/maven/com.example/example-logging/pom.properties",
				"groupId=com.example\nartifactId=example-logging\nversion=2.14.0\n")),
		"home/alice/app/node_modules/example-home/package.json": fmt.Sprintf(manifest, "example-home", "1.0.0"),
		// The libraries of another system.
		"snap/example/1/node_modules/example-snapped/package.json": fmt.Sprintf(manifest, "example-snapped", "1.0.0"),
	})
	cfg := applicationScanConfig(t, root)

	payload, found := scanHost(t, cfg)

	expected := map[string][]string{
		"dpkg example-tool 1.2-3": nil,
		"npm example-left-pad 1.0.0": {
			"srv/one/node_modules/example-left-pad/package.json",
			"srv/two/node_modules/example-left-pad/package.json",
		},
		"npm example-left-pad 1.3.0":               {"srv/three/node_modules/example-left-pad/package.json"},
		"npm @acme/example-widget 2.0.0":           {"srv/one/node_modules/@acme/example-widget/package.json"},
		"npm example-home 1.0.0":                   {"home/*/app/node_modules/example-home/package.json"},
		"pypi example-requests 2.0.0":              {"opt/venv/lib/python3/site-packages/rq-2.0.dist-info/METADATA"},
		"composer acme/example-mailer 3.1.0":       {"srv/php/composer.lock"},
		"maven com.example:example-logging 2.14.0": {"srv/java/example-service.jar/BOOT-INF/lib/example-logging.jar"},
	}
	require.Equal(t, expected, found)
	require.Equal(t, "2 files could not be read", diagnostic(t, payload, "javascript/packagejson").Reason)
	require.Equal(t, len(expected)-1, diagnostic(t, payload, applicationSource).PackageCount)
	require.Contains(t, payload.SBOM.Metadata.Properties,
		endpointinventory.CycloneDXProperty{Name: "serviceradar:redaction_paths", Value: "user_names_masked"})
	left, err := os.ReadDir(cfg.TmpDir)
	require.NoError(t, err)
	require.Empty(t, left)

	cfg.CollectPaths = true
	payload, found = scanHost(t, cfg)
	require.Equal(t, []string{"home/alice/app/node_modules/example-home/package.json"}, found["npm example-home 1.0.0"])
	require.Contains(t, payload.SBOM.Metadata.Properties,
		endpointinventory.CycloneDXProperty{Name: "serviceradar:redaction_paths", Value: "collected_when_available"})
}

// archiveOf returns a Java archive with one file.
func archiveOf(t *testing.T, name, content string) string {
	t.Helper()

	var jar bytes.Buffer
	writer := zip.NewWriter(&jar)
	require.NoError(t, writer.AddFS(fstest.MapFS{name: {Data: []byte(content)}}))
	require.NoError(t, writer.Close())

	return jar.String()
}

func TestRunReportsOnlySystemPackagesUnlessApplicationPackagesAreOn(t *testing.T) {
	root := hostTree(t, map[string]string{
		"etc/os-release":      "ID=debian\nVERSION_ID=\"13\"\n",
		"var/lib/dpkg/status": dpkgStatusFixture,
		"srv/one/node_modules/example-left-pad/package.json": `{"name": "example-left-pad", "version": "1.0.0"}`,
		"srv/go/go.mod": "module example.com/app\n\nrequire example.com/library v1.5.0\n",
	})
	cfg := applicationScanConfig(t, root)
	cfg.ApplicationPackages = DefaultConfig().ApplicationPackages

	_, found := scanHost(t, cfg)
	require.Equal(t, map[string][]string{"dpkg example-tool 1.2-3": nil}, found)

	// A reader that the configuration names runs all the same.
	cfg.ScaLibrPlugins = append(cfg.ScaLibrPlugins, "go/gomod")
	_, found = scanHost(t, cfg)
	require.Contains(t, found, "golang example.com/library 1.5.0")
	require.NotContains(t, found, "npm example-left-pad 1.0.0")
}

// The package of the distribution is reported already.
func TestRunLeavesOutLibrariesOfTheDistribution(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("only Linux has distribution packages")
	}

	root := hostTree(t, map[string]string{
		"etc/os-release":                                                "ID=debian\nVERSION_ID=\"13\"\n",
		"var/lib/dpkg/status":                                           dpkgStatusFixture,
		"var/lib/dpkg/info/example-tool.list":                           "/usr/lib/python3/dist-packages/et-2.0.dist-info/METADATA\n",
		"usr/lib/python3/dist-packages/et-2.0.dist-info/METADATA":       "Metadata-Version: 2.1\nName: example-owned\nVersion: 2.0.0\n",
		"usr/local/lib/python3/dist-packages/rq-2.0.dist-info/METADATA": "Metadata-Version: 2.1\nName: example-requests\nVersion: 2.0.0\n",
	})

	_, found := scanHost(t, applicationScanConfig(t, root))
	require.Contains(t, found, "pypi example-requests 2.0.0")
	require.NotContains(t, found, "pypi example-owned 2.0.0")
}

// What an application scan did not reach has not been removed from the host,
// and whatever ends it must not keep the packages of the system from being
// reported.
func TestRunKeepsKnownLibrariesWhenTheApplicationScanDoesNotFinish(t *testing.T) {
	for name, test := range map[string]struct {
		limit func(*Config)
		want  error
	}{
		"time":     {func(cfg *Config) { cfg.ApplicationScanTimeout = scanTimeoutThatExpires }, errApplicationTimeLimit},
		"memory":   {func(cfg *Config) { cfg.ApplicationMaxMemory = 1 }, errApplicationMemoryLimit},
		"output":   {func(cfg *Config) { cfg.MaxOutputBytes = 8 << 10 }, errApplicationOutputLimit},
		"packages": {func(cfg *Config) { cfg.MaxPackages = 3 }, errPackageLimitExceeded},
		"files":    {func(cfg *Config) { cfg.MaxInodes = 8 }, errApplicationScanFailed},
		"crash":    {func(*Config) {}, errApplicationScanCrashed},
	} {
		t.Run(name, func(t *testing.T) {
			root := hostTree(t, map[string]string{
				"etc/os-release":      "ID=debian\nVERSION_ID=\"13\"\n",
				"var/lib/dpkg/status": dpkgStatusFixture,
				"srv/one/node_modules/example-left-pad/package.json": `{"name": "example-left-pad", "version": "1.0.0"}`,
			})
			cfg := applicationScanConfig(t, root)
			_, found := scanHost(t, cfg)
			require.Contains(t, found, "npm example-left-pad 1.0.0")

			updated := strings.Replace(dpkgStatusFixture, "1.2-3", "1.2-4", 1)
			require.NoError(t, os.WriteFile(cfg.DpkgStatusPath, []byte(updated), 0o600))
			for _, library := range []string{"example-two", "example-three"} {
				directory := filepath.Join(root, "srv/one/node_modules", library)
				require.NoError(t, os.MkdirAll(directory, 0o755))
				require.NoError(t, os.WriteFile(filepath.Join(directory, "package.json"),
					fmt.Appendf(nil, `{"name": %q, "version": "1.0.0"}`, library), 0o600))
			}
			cfg.ForceFreshScan = true
			test.limit(&cfg)
			if errors.Is(test.want, errApplicationScanCrashed) {
				t.Setenv(crashEnvironment, "1")
			}

			payload, found := scanHost(t, cfg)
			require.Equal(t, map[string][]string{
				"dpkg example-tool 1.2-4":    nil,
				"npm example-left-pad 1.0.0": {"srv/one/node_modules/example-left-pad/package.json"},
			}, found)
			summary := diagnostic(t, payload, applicationSource)
			require.Equal(t, sourceStateError, summary.State)
			require.Contains(t, summary.Error, test.want.Error())
			left, err := os.ReadDir(cfg.TmpDir)
			require.NoError(t, err)
			require.Empty(t, left)
		})
	}
}

// The previous scan can have been allowed to report the names of users.
func TestKnownLibrariesLoseUserNamesWhenPathsAreNoLongerCollected(t *testing.T) {
	const manifest = `{"name": "example-home", "version": "1.0.0"}`

	root := hostTree(t, map[string]string{
		"var/lib/dpkg/status": dpkgStatusFixture,
		"home/casey-example/app/node_modules/example-home/package.json":                      manifest,
		"home/robin-example/app/node_modules/example-home/package.json":                      manifest,
		"srv/guest/home/jamie-example/app/node_modules/example-home/package.json":            manifest,
		"home/casey-example/guest/home/jamie-example/node_modules/example-home/package.json": manifest,
	})
	cfg := applicationScanConfig(t, root)
	cfg.ScanRoots = []string{root, filepath.Join(root, "srv/guest"), filepath.Join(root, "home/casey-example/guest")}
	cfg.CollectPaths = true
	_, found := scanHost(t, cfg)
	require.Contains(t, found["npm example-home 1.0.0"], "home/casey-example/app/node_modules/example-home/package.json")

	cfg.CollectPaths = false
	cfg.ApplicationScanTimeout = scanTimeoutThatExpires
	for range 2 {
		cfg.ForceFreshScan = true
		payload, found := scanHost(t, cfg)

		require.Equal(t, sourceStateError, diagnostic(t, payload, applicationSource).State)
		require.Equal(t, []string{
			"home/*/app/node_modules/example-home/package.json",
			"home/*/guest/home/*/node_modules/example-home/package.json",
			"srv/guest/home/*/app/node_modules/example-home/package.json",
		}, found["npm example-home 1.0.0"])
		cache, err := endpointinventory.ReadCacheManifest(cfg.Config)
		require.NoError(t, err)
		for _, report := range []any{payload.SBOM, cache} {
			encoded, err := json.Marshal(report)
			require.NoError(t, err)
			require.Contains(t, string(encoded), "example-home")
			for _, user := range []string{"casey-example", "robin-example", "jamie-example"} {
				require.NotContains(t, string(encoded), user)
			}
		}
	}
}

// blinkingFS answers every second read of a folder with nothing, as if the files
// that were next had disappeared.
type blinkingFS struct{ scalibrfs.FS }

func (b blinkingFS) Open(name string) (fs.File, error) {
	file, err := b.FS.Open(name)
	if folder, ok := file.(fs.ReadDirFile); ok {
		return &blinkingFolder{ReadDirFile: folder}, err
	}

	return file, err
}

type blinkingFolder struct {
	fs.ReadDirFile
	reads int
}

func (b *blinkingFolder) ReadDir(count int) (entries []fs.DirEntry, err error) {
	if b.reads++; b.reads%2 == 0 {
		entries, err = b.ReadDirFile.ReadDir(count)
	}

	return entries, err
}

// crashingReader crashes on the package "second", in the method of this name.
type crashingReader struct {
	scalibrfilesystem.Extractor
	method string
}

func (c crashingReader) crash(method, file string) {
	if c.method == method && strings.Contains(file, "/second/") {
		panic("invented crash in " + method)
	}
}

func (c crashingReader) FileRequired(file scalibrfilesystem.FileAPI) bool {
	c.crash("FileRequired", file.Path())

	return c.Extractor.FileRequired(file)
}

func (c crashingReader) Extract(ctx context.Context, input *scalibrfilesystem.ScanInput) (scalibrinventory.Inventory, error) {
	c.crash("Extract", input.Path)

	return c.Extractor.Extract(ctx, input)
}

func TestWalkSurvivesChangingFoldersAndCrashingReaders(t *testing.T) {
	files := map[string]string{}
	for _, name := range []string{"first", "second", "third"} {
		files["srv/node_modules/"+name+"/package.json"] = fmt.Sprintf(`{"name": %q, "version": "1.0.0"}`, name)
	}
	root := hostTree(t, files)
	readers, err := buildReaders([]string{packagejson.Name})
	require.NoError(t, err)

	for method, expected := range map[string][]string{
		"":             {"first", "second", "third"},
		"FileRequired": {"first", "third"},
		"Extract":      {"first", "third"},
	} {
		t.Run(method, func(t *testing.T) {
			walk := &applicationWalk{unreadableFiles: map[string]int{}}
			inv, statuses, err := scalibrfilesystem.Run(context.Background(), &scalibrfilesystem.Config{
				Extractors: []scalibrfilesystem.Extractor{guardedReader{crashingReader{readers[0], method}, walk}},
				ScanRoots:  []*scalibrfs.ScanRoot{{FS: hostFS{FS: blinkingFS{scalibrfs.DirFS(root)}}, Path: root}},
				Stats:      stats.NoopCollector{},
			})
			require.NoError(t, err)
			require.Len(t, statuses, 1)

			found := make([]string, 0, len(inv.Packages))
			for _, pkg := range inv.Packages {
				found = append(found, pkg.Name)
			}
			require.ElementsMatch(t, expected, found)
			require.Equal(t, 3-len(expected), walk.unreadableFiles[packagejson.Name]+len(statuses[0].Status.FileErrors))
		})
	}
}

func TestApplicationSkipDirectoriesLeavesOutFileSystemsOfOtherSystems(t *testing.T) {
	shared := disk.PartitionStat{Mountpoint: "/mnt/shared files", Fstype: "nfs4"}
	mounts := []disk.PartitionStat{
		shared,
		{Mountpoint: "/", Fstype: "overlay"},
		{Mountpoint: "/srv", Fstype: "xfs"},
		{Mountpoint: "/usr", Fstype: "overlay"},
		{Mountpoint: "/data/containers/example/merged", Fstype: "overlay"},
		{Mountpoint: "/home/alice/remote", Fstype: "fuse.sshfs"},
	}
	without := applicationSkipDirectories("/", nil, nil)

	added := slices.DeleteFunc(applicationSkipDirectories("/", []string{"/srv/cache"}, mounts), func(folder string) bool {
		return slices.Contains(without, folder)
	})

	require.Equal(t, []string{"/data/containers/example/merged", "/home/alice/remote", "/mnt/shared files", "/srv/cache"}, added)
	require.NotContains(t, applicationSkipDirectories(shared.Mountpoint, nil, mounts), shared.Mountpoint,
		"a scan root that is such a mount was asked for")
}

// incompressiblePackages returns packages whose encoded size follows from their
// number, because digests do not compress.
func incompressiblePackages(manager string, count int) []endpointinventory.Package {
	digest := func(value string, index int) string {
		sum := sha256.Sum256(fmt.Appendf(nil, "%s-%d", value, index))

		return hex.EncodeToString(sum[:])
	}
	all := make([]endpointinventory.Package, 0, count)
	for index := range count {
		all = append(all, endpointinventory.Package{
			Name: digest("name", index), Version: "1.0.0", Manager: manager,
			Paths: []string{"/srv/" + digest("path", index)},
		})
	}

	return all
}

// The libraries of the previous scan must not make the report larger than the
// system packages of this scan leave room for.
func TestKnownLibrariesNeverTakeTheRoomOfSystemPackages(t *testing.T) {
	for name, test := range map[string]struct {
		system, libraries, maxPackages int
		wantLibraries                  int
		wantPaths                      bool
	}{
		"everything fits":      {10, 20, 30, 20, true},
		"too many packages":    {10, 20, 29, 0, false},
		"fits without paths":   {10, 9_000, 100_000, 9_000, false},
		"too large altogether": {11_000, 9_000, 100_000, 0, false},
	} {
		t.Run(name, func(t *testing.T) {
			cfg := applicationScanConfig(t, t.TempDir())
			cfg.MaxPackages = test.maxPackages
			cfg.ApplicationScanTimeout = scanTimeoutThatExpires
			system := incompressiblePackages("dpkg", test.system)
			previous := slices.Concat(system, incompressiblePackages("npm", test.libraries))

			got := scanApplications(t.Context(), cfg, system, previous)

			require.Len(t, got.packages, test.wantLibraries)
			require.Equal(t, test.wantPaths, len(got.packages) > 0 && got.packages[0].Paths != nil)
			require.Equal(t, test.wantLibraries, got.diagnostics[0].PackageCount)
			require.Equal(t, reasonApplicationScanIncomplete, got.diagnostics[0].Reason)
			require.Equal(t, !test.wantPaths, strings.Contains(got.diagnostics[0].Error, "left out"))
		})
	}
}

func TestRunReadsOnlyThePathsToExtractOfEveryScanRoot(t *testing.T) {
	library := func(name string) string { return fmt.Sprintf(`{"name": %q, "version": "1.0.0"}`, name) }
	first := hostTree(t, map[string]string{
		"app/node_modules/example-one/package.json":   library("example-one"),
		"other/node_modules/example-two/package.json": library("example-two"),
	})
	second := hostTree(t, map[string]string{
		"app/node_modules/example-three/package.json": library("example-three"),
	})
	cfg := applicationScanConfig(t, first)
	cfg.ScanRoots = []string{first, second}
	cfg.PathsToExtract = []string{filepath.Join(first, "app")}

	payload, found := scanHost(t, cfg)
	require.Equal(t, map[string][]string{
		"npm example-one 1.0.0": {"app/node_modules/example-one/package.json"},
	}, found)
	require.Equal(t, scanStateScanned, diagnostic(t, payload, applicationSource).State)

	cfg.PathsToExtract = append(cfg.PathsToExtract, t.TempDir())
	_, err := readApplications(t.Context(), cfg)
	require.ErrorIs(t, err, scalibrfilesystem.ErrNotRelativeToScanRoots)
}

func TestFitRecordLeavesOutPathsBeforePackages(t *testing.T) {
	packages := func(count int) []endpointinventory.Package { return incompressiblePackages("npm", count) }

	fitting, omitted, err := fitRecord(DefaultConfig(), nil, packages(1_000))
	require.NoError(t, err)
	require.False(t, omitted)
	require.Equal(t, packages(1_000), fitting)

	fitting, omitted, err = fitRecord(DefaultConfig(), nil, packages(9_000))
	require.NoError(t, err)
	require.True(t, omitted)
	require.Len(t, fitting, 9_000)
	require.Nil(t, fitting[0].Paths)

	_, _, err = fitRecord(DefaultConfig(), packages(11_000), packages(9_000))
	require.ErrorIs(t, err, errPackageRecordTooLarge)
}

func TestLoadConfigChecksApplicationSettingsAndFillsTheirDefaults(t *testing.T) {
	file := filepath.Join(t.TempDir(), "config.json")
	load := func(settings string) (Config, error) {
		require.NoError(t, os.WriteFile(file, []byte(`{"agent_id": "agent-ns01"`+settings+`}`), 0o600))

		return LoadConfig(file)
	}

	cfg, err := load("")
	require.NoError(t, err)
	require.False(t, cfg.ApplicationPackages)
	require.Equal(t, 30*time.Minute, applicationScanTimeout(cfg))
	require.EqualValues(t, 512<<20, cfg.ApplicationMaxMemory)

	_, err = load(`, "application_scan_timeout": "soon"`)
	require.ErrorIs(t, err, errInvalidApplicationTime)
	_, err = load(`, "application_max_memory": 1048576`)
	require.ErrorIs(t, err, errApplicationMemoryLow)
}
