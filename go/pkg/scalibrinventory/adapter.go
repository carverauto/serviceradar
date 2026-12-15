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
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
	scalibrfilesystem "github.com/google/osv-scalibr/extractor/filesystem"
	apkmeta "github.com/google/osv-scalibr/extractor/filesystem/os/apk/metadata"
	dpkgmeta "github.com/google/osv-scalibr/extractor/filesystem/os/dpkg/metadata"
	rpmmeta "github.com/google/osv-scalibr/extractor/filesystem/os/rpm/metadata"
	scalibrfs "github.com/google/osv-scalibr/fs"
	scalibrinventory "github.com/google/osv-scalibr/inventory"
	"github.com/google/osv-scalibr/plugin"
	"github.com/google/osv-scalibr/result"
	"github.com/google/osv-scalibr/stats"
)

const (
	ProducerID = "serviceradar.scalibr.endpoint_inventory"
	// ProducerVersion keys the agent's inventory cache, so bumping it discards
	// cached hashes. Bump it whenever package_set_hash changes.
	ProducerVersion       = "0.1.9"
	DefaultScannerID      = "osv-scalibr"
	DefaultScannerVersion = "v0.5.4"
	defaultCadence        = "24h"

	defaultApplicationScanTimeout = 30 * time.Minute
	defaultApplicationMaxMemory   = 512 << 20
	minApplicationMaxMemory       = 128 << 20

	metadataScannerActivityKey = "scanner_activity"
	metadataScannerFindingsKey = "scanner_findings"

	scanStateScanned    = "scanned"
	scanStateNotScanned = "not_scanned"
	scanStateFailed     = "scan_failed"
	scanStatePartial    = "partial"

	coverageComplete = "complete"
	coveragePartial  = "partial"
	coverageFailed   = "failed"
	coverageUnknown  = "unknown"

	sourceStateError   = "error"
	sourceStatePartial = "partial"
	sourceStateSkipped = "skipped"
	sourceStateUnknown = "unknown"
)

var (
	errScaLibrScanFailed        = errors.New("scalibr endpoint inventory scan failed")
	errScanRootRequired         = errors.New("at least one scan root is required")
	errNilScaLibrScanResult     = errors.New("scalibr returned nil scan result")
	errPackageLimitExceeded     = errors.New("scalibr endpoint inventory package limit exceeded")
	errUnsupportedScaLibrPlugin = errors.New("unsupported scalibr endpoint inventory plugin")
)

type Config struct {
	endpointinventory.Config

	ScannerID      string   `json:"scanner_id"`
	ScannerVersion string   `json:"scanner_version"`
	ScaLibrPlugins []string `json:"scalibr_plugins"`
	ScanRoots      []string `json:"scan_roots"`
	PathsToExtract []string `json:"paths_to_extract"`
	DirsToSkip     []string `json:"dirs_to_skip"`
	NetworkOnline  bool     `json:"network_online"`
	ReadSymlinks   bool     `json:"read_symlinks"`
	MaxFileSize    int64    `json:"max_file_size"`
	MaxInodes      int      `json:"max_inodes"`

	// ApplicationPackages also reports libraries that are installed or deployed
	// outside the package databases of the operating system.
	ApplicationPackages    bool   `json:"application_packages"`
	ApplicationScanTimeout string `json:"application_scan_timeout"`
	ApplicationMaxMemory   int64  `json:"application_max_memory"`
}

func DefaultConfig() Config {
	base := endpointinventory.DefaultConfig()
	base.Cadence = defaultCadence
	base.CacheStaleThreshold = "26h"

	return Config{
		Config:         base,
		ScannerID:      DefaultScannerID,
		ScannerVersion: DefaultScannerVersion,
		ScaLibrPlugins: []string{"os/dpkg", "os/rpm", "os/apk"},
		ScanRoots:      []string{"/"},

		ApplicationScanTimeout: defaultApplicationScanTimeout.String(),
		ApplicationMaxMemory:   defaultApplicationMaxMemory,
	}
}

type Runner struct {
	cfg Config
	// hostRoot is where the files of the running system are.
	hostRoot string
}

func NewRunner(cfg Config) *Runner {
	return &Runner{cfg: cfg, hostRoot: "/"}
}

func (r *Runner) Run(ctx context.Context) (*endpointinventory.ScanPayload, error) {
	started := time.Now().UTC()
	configHash := computeConfigHash(r.cfg)
	identity := endpointinventory.CacheIdentity{
		AgentID:         r.cfg.AgentID,
		ConfigHash:      configHash,
		ProducerID:      ProducerID,
		ProducerVersion: ProducerVersion,
	}
	if !r.cfg.Enabled {
		return disabledPayload(r.cfg, started, configHash), nil
	}

	sourceMTimes := endpointinventory.CollectSourceMTimes(r.cfg.Config)
	cache, err := endpointinventory.ReadCacheManifest(r.cfg.Config)
	if err != nil {
		return nil, err
	}
	if endpointinventory.CacheCanSkipCollection(r.cfg.Config, identity, cache, sourceMTimes, started) {
		if endpointinventory.CacheNeedsReconcileUpload(cache) {
			return endpointinventory.ReplayCachedReconcileUpload(
				r.cfg.Config,
				identity,
				cache,
				sourceMTimes,
				started,
				endpointinventory.CachedReconcileReplay{
					CollectorVersion: ProducerVersion,
					EnabledPlugins:   enabledPlugins(r.cfg),
					Metadata: map[string]any{
						"scanner_family":           "endpoint_inventory",
						"scanner_producer_id":      ProducerID,
						"scanner_producer_version": ProducerVersion,
						"scanner_id":               firstNonEmpty(r.cfg.ScannerID, DefaultScannerID),
						"scanner_version":          r.cfg.ScannerVersion,
						metadataRunningKernelKey:   runningKernel(r.hostRoot),
					},
				},
			)
		}
		payload := r.unchangedPayload(started, configHash, cache, "cadence_not_due")
		if err := endpointinventory.RecordCachedScan(r.cfg.Config, identity, sourceMTimes, started); err == nil {
			return payload, nil
		} else if !errors.Is(err, endpointinventory.ErrCacheRefreshRequired) {
			return nil, err
		}
	}

	systemNames, applicationNames, err := selectedReaders(r.cfg)
	if err != nil {
		return r.failurePayload(started, configHash, nil, err), nil
	}
	extractors, err := buildReaders(systemNames)
	if err != nil {
		return r.failurePayload(started, configHash, nil, err), nil
	}

	scanRoots := hostScanRoots(r.cfg, nil)
	if len(scanRoots) == 0 {
		return r.failurePayload(started, configHash, nil, errScanRootRequired), nil
	}

	extractors = filterExtractorsByCapabilities(extractors, scanCapabilities(r.cfg))
	scanResult := runScaLibrFilesystemScan(ctx, started, r.cfg, scanRoots, extractors)
	// Without its kernels the list of packages is still right, so the scan does not fail.
	kernels, kernelErr := readHostKernels(ctx, scanRoots)
	// The same holds for origins: a package whose origin could not be read is
	// reported as one without origin evidence.
	origins, originErr := readPackageOrigins(ctx, scanRoots)
	var applications applicationScan
	if len(applicationNames) > 0 && scanResult.Status.Status == plugin.ScanStatusSucceeded {
		applications = scanApplications(
			ctx, r.cfg, origins.addTo(kernels.addTo(endpointPackages(scanResult.Inventory))), cachedPackages(cache, r.cfg.AgentID),
		)
	}
	payload, packages := r.payloadAndPackagesFromResult(started, configHash, scanResult, kernels, origins, applications)
	if kernelErr != nil {
		payload.Metadata[metadataKernelErrorKey] = kernelErr.Error()
	}
	if originErr != nil {
		payload.Metadata[metadataOriginErrorKey] = originErr.Error()
	}
	if payload.State == scanStateScanned && payload.CoverageState == coverageComplete {
		discarded, err := r.finalizeFullScan(
			r.cfg.Config,
			identity,
			payload,
			packages,
			sourceMTimes,
			started,
		)
		if err != nil {
			return nil, err
		}
		if discarded {
			return nil, nil
		}
	}

	return payload, nil
}

// hostScanRoots returns the scan roots of the configuration. unreadable is called
// for every folder that cannot be read, and can be nil.
func hostScanRoots(cfg Config, unreadable func()) []*scalibrfs.ScanRoot {
	roots := make([]*scalibrfs.ScanRoot, 0, len(cfg.ScanRoots))
	for _, root := range cfg.ScanRoots {
		if root = strings.TrimSpace(root); root != "" {
			roots = append(roots, &scalibrfs.ScanRoot{
				FS:   hostFS{FS: scalibrfs.DirFS(root), unreadable: unreadable},
				Path: root,
			})
		}
	}

	return roots
}

func scanCapabilities(cfg Config) *plugin.Capabilities {
	capabilities := &plugin.Capabilities{
		OS:              plugin.OSLinux,
		Network:         plugin.NetworkOffline,
		DirectFS:        true,
		RunningSystem:   true,
		ExtractFromDirs: true,
	}
	if cfg.NetworkOnline {
		capabilities.Network = plugin.NetworkOnline
	}

	return capabilities
}

// enabledPlugins returns the readers that the configuration names, and those
// that it turns on together as application packages.
func enabledPlugins(cfg Config) []string {
	enabled := slices.Clone(cfg.ScaLibrPlugins)
	_, applications, _ := selectedReaders(cfg)
	for _, name := range applications {
		if !slices.Contains(enabled, name) {
			enabled = append(enabled, name)
		}
	}

	return enabled
}

// cachedPackages returns the packages of the last complete scan of this agent,
// whatever configuration it ran with.
func cachedPackages(cache *endpointinventory.InventoryCacheManifest, agentID string) []endpointinventory.Package {
	if cache == nil || cache.AgentID != agentID {
		return nil
	}

	return cache.Packages
}

func (r *Runner) finalizeFullScan(
	cfg endpointinventory.Config,
	identity endpointinventory.CacheIdentity,
	payload *endpointinventory.ScanPayload,
	packages []endpointinventory.Package,
	sourceMTimes map[string]endpointinventory.SourceMTime,
	started time.Time,
) (bool, error) {
	err := endpointinventory.FinalizeFullScan(cfg, identity, payload, packages, sourceMTimes, started)
	if errors.Is(err, endpointinventory.ErrStaleFullScan) {
		return true, nil
	}

	return false, err
}

func (r *Runner) payloadAndPackagesFromResult(
	started time.Time,
	configHash string,
	scanResult *result.ScanResult,
	kernels hostKernels,
	origins packageOrigins,
	applications applicationScan,
) (*endpointinventory.ScanPayload, []endpointinventory.Package) {
	if scanResult == nil {
		return r.failurePayload(started, configHash, nil, errNilScaLibrScanResult), nil
	}

	endedAt := firstTime(applications.endedAt, scanResult.EndTime, time.Now().UTC())
	packages := origins.addTo(kernels.addTo(endpointPackages(scanResult.Inventory)))
	diagnostics := sourceDiagnostics(scanResult.PluginStatus)
	if len(diagnostics) == 0 && len(r.cfg.ScaLibrPlugins) > 0 {
		for _, name := range r.cfg.ScaLibrPlugins {
			diagnostics = append(diagnostics, endpointinventory.SourceSummary{
				Name:  name,
				Type:  "scanner_plugin",
				State: sourceStateSkipped,
			})
		}
	}
	if len(packages) > r.cfg.MaxPackages {
		return r.failurePayload(
			started,
			configHash,
			scanResult.PluginStatus,
			fmt.Errorf("%w: got %d, max %d", errPackageLimitExceeded, len(packages), r.cfg.MaxPackages),
		), nil
	}

	// The state of the scan is that of the package databases. The application
	// scan reports its own in the diagnostics.
	state, coverage := scanState(scanResult.Status, diagnostics, len(packages))
	packages = append(packages, applications.packages...)
	sortPackages(packages)
	diagnostics = append(diagnostics, applications.diagnostics...)
	var (
		sbom           *endpointinventory.CycloneDXBOM
		packageSetHash string
		artifactHash   string
	)
	if state == scanStateScanned && coverage == coverageComplete {
		completeSBOM := endpointinventory.BuildCycloneDX(r.cfg.Config, started, endpointinventory.OSInfo{}, packages)
		sbom = &completeSBOM
		packageSetHash = endpointinventory.ComputePackageSetHash(packages)
		artifactHash = endpointinventory.ComputeArtifactHash(completeSBOM)
	}
	activity := r.scanActivity(started, endedAt, configHash, state, coverage, diagnostics, artifactHash, int64(len(packages)))
	findings := scannerFindings(r.cfg, scanResult.Inventory, activity.ScanID)

	payload := &endpointinventory.ScanPayload{
		SchemaVersion:        endpointinventory.SchemaVersion,
		AgentID:              r.cfg.AgentID,
		ScanID:               activity.ScanID,
		CollectorVersion:     ProducerVersion,
		State:                state,
		CoverageState:        coverage,
		ConfigHash:           configHash,
		LastScanAt:           started,
		LastSuccessfulScanAt: successfulAt(state, endedAt),
		EnabledPlugins:       enabledPlugins(r.cfg),
		DetectedPlugins:      detectedPlugins(diagnostics),
		Diagnostics:          diagnostics,
		PackageCount:         len(packages),
		PackageSetHash:       packageSetHash,
		ArtifactHash:         artifactHash,
		HashAlgorithm:        endpointinventory.HashAlgorithm,
		UploadReason:         endpointinventory.UploadReasonChanged,
		DurationMillis:       endedAt.Sub(started).Milliseconds(),
		Truncated:            diagnosticsTruncated(diagnostics),
		SBOM:                 sbom,
		Metadata: map[string]any{
			"scanner_family":               "endpoint_inventory",
			"scanner_contract_version":     addon.ScannerContractVersion,
			"scanner_producer_id":          ProducerID,
			"scanner_producer_version":     ProducerVersion,
			"scanner_id":                   firstNonEmpty(r.cfg.ScannerID, DefaultScannerID),
			"scanner_version":              r.cfg.ScannerVersion,
			metadataRunningKernelKey:       runningKernel(r.hostRoot),
			"scanner_findings_count":       len(findings),
			metadataScannerActivityKey:     activity,
			metadataScannerFindingsKey:     findings,
			"scalibr_enabled_plugin_names": enabledPlugins(r.cfg),
		},
	}
	return payload, packages
}

func (r *Runner) unchangedPayload(
	scannedAt time.Time,
	configHash string,
	cache *endpointinventory.InventoryCacheManifest,
	reason string,
) *endpointinventory.ScanPayload {
	return &endpointinventory.ScanPayload{
		SchemaVersion:        endpointinventory.SchemaVersion,
		AgentID:              r.cfg.AgentID,
		ScanID:               newScanID(scannedAt, r.cfg.AgentID, configHash),
		CollectorVersion:     ProducerVersion,
		State:                "unchanged",
		CoverageState:        "unchanged",
		ConfigHash:           configHash,
		LastScanAt:           scannedAt,
		LastSuccessfulScanAt: cache.LastSuccessfulScanAt,
		EnabledPlugins:       enabledPlugins(r.cfg),
		DetectedPlugins:      detectedPlugins(cache.SourceSummaries),
		Diagnostics:          append([]endpointinventory.SourceSummary(nil), cache.SourceSummaries...),
		PackageCount:         cache.PackageCount,
		PackageSetHash:       cache.PackageSetHash,
		ArtifactHash:         cache.ArtifactHash,
		HashAlgorithm:        firstNonEmpty(cache.HashAlgorithm, endpointinventory.HashAlgorithm),
		UploadReason:         endpointinventory.UploadReasonUnchanged,
		Metadata: map[string]any{
			"reason":                       reason,
			"scans_since_full":             cache.ScansSinceFull + 1,
			"scanner_family":               "endpoint_inventory",
			"scanner_contract_version":     addon.ScannerContractVersion,
			"scanner_producer_id":          ProducerID,
			"scanner_producer_version":     ProducerVersion,
			"scanner_id":                   firstNonEmpty(r.cfg.ScannerID, DefaultScannerID),
			"scanner_version":              r.cfg.ScannerVersion,
			metadataRunningKernelKey:       runningKernel(r.hostRoot),
			"scalibr_enabled_plugin_names": enabledPlugins(r.cfg),
		},
	}
}

func (r *Runner) failurePayload(
	started time.Time,
	configHash string,
	statuses []*plugin.Status,
	err error,
) *endpointinventory.ScanPayload {
	endedAt := time.Now().UTC()
	diagnostics := sourceDiagnostics(statuses)
	if len(diagnostics) == 0 {
		diagnostics = []endpointinventory.SourceSummary{{
			Name:   firstNonEmpty(r.cfg.ScannerID, DefaultScannerID),
			Type:   "scanner",
			State:  "error",
			Reason: "scanner_error",
			Error:  err.Error(),
		}}
	}
	activity := r.scanActivity(started, endedAt, configHash, scanStateFailed, coverageFailed, diagnostics, "", 0)

	return &endpointinventory.ScanPayload{
		SchemaVersion:    endpointinventory.SchemaVersion,
		AgentID:          r.cfg.AgentID,
		ScanID:           activity.ScanID,
		CollectorVersion: ProducerVersion,
		State:            scanStateFailed,
		CoverageState:    coverageFailed,
		ConfigHash:       configHash,
		LastScanAt:       started,
		EnabledPlugins:   enabledPlugins(r.cfg),
		Diagnostics:      diagnostics,
		DurationMillis:   endedAt.Sub(started).Milliseconds(),
		Metadata: map[string]any{
			"scanner_family":           "endpoint_inventory",
			"scanner_contract_version": addon.ScannerContractVersion,
			"scanner_producer_id":      ProducerID,
			"scanner_producer_version": ProducerVersion,
			"scanner_id":               firstNonEmpty(r.cfg.ScannerID, DefaultScannerID),
			"scanner_version":          r.cfg.ScannerVersion,
			metadataRunningKernelKey:   runningKernel(r.hostRoot),
			"error":                    err.Error(),
			metadataScannerActivityKey: activity,
		},
	}
}

func disabledPayload(cfg Config, scannedAt time.Time, configHash string) *endpointinventory.ScanPayload {
	return &endpointinventory.ScanPayload{
		SchemaVersion:    endpointinventory.SchemaVersion,
		AgentID:          cfg.AgentID,
		ScanID:           "scalibr-endpoint-inventory-disabled",
		CollectorVersion: ProducerVersion,
		State:            scanStateNotScanned,
		CoverageState:    "disabled",
		ConfigHash:       configHash,
		LastScanAt:       scannedAt,
		EnabledPlugins:   enabledPlugins(cfg),
		Diagnostics:      []endpointinventory.SourceSummary{},
		Metadata: map[string]any{
			"scanner_family":           "endpoint_inventory",
			"scanner_contract_version": addon.ScannerContractVersion,
			"scanner_producer_id":      ProducerID,
			"scanner_producer_version": ProducerVersion,
			"scanner_id":               firstNonEmpty(cfg.ScannerID, DefaultScannerID),
			"scanner_version":          cfg.ScannerVersion,
			"reason":                   "disabled",
		},
	}
}

func (r *Runner) scanActivity(
	started time.Time,
	ended time.Time,
	configHash string,
	state string,
	coverage string,
	diagnostics []endpointinventory.SourceSummary,
	artifactHash string,
	packageCount int64,
) addon.ScannerScanActivity {
	artifacts := []addon.ScannerInventoryArtifact{}
	if artifactHash != "" {
		artifacts = append(artifacts, addon.ScannerInventoryArtifact{
			Kind:      "sbom",
			Format:    endpointinventory.CycloneDXFormat,
			Version:   endpointinventory.CycloneDXSpecVersion,
			MediaType: "application/vnd.cyclonedx+json",
			SHA256:    artifactHash,
			Metadata: map[string]string{
				"package_count": fmt.Sprintf("%d", packageCount),
			},
		})
	}

	return addon.ScannerScanActivity{
		SchemaVersion:   addon.ScannerContractVersion,
		ScanID:          newScanID(started, r.cfg.AgentID, configHash),
		ProducerID:      ProducerID,
		ProducerVersion: ProducerVersion,
		ScannerID:       firstNonEmpty(r.cfg.ScannerID, DefaultScannerID),
		ScannerVersion:  r.cfg.ScannerVersion,
		Target: addon.ScannerTarget{
			Type:    "host",
			AgentID: r.cfg.AgentID,
			Name:    r.cfg.AgentID,
			Annotations: map[string]string{
				"scan_roots": strings.Join(r.cfg.ScanRoots, ","),
			},
		},
		State:         scannerState(state),
		CoverageState: scannerCoverage(coverage),
		StartedAt:     started,
		EndedAt:       ended,
		ConfigHash:    configHash,
		Diagnostics:   scannerDiagnostics(diagnostics),
		Artifacts:     artifacts,
		Metadata:      scanSkipMetadata(r.cfg),
	}
}

func endpointPackages(inv scalibrinventory.Inventory) []endpointinventory.Package {
	packages := make([]endpointinventory.Package, 0, len(inv.Packages))
	for _, pkg := range inv.Packages {
		if pkg == nil || strings.TrimSpace(pkg.Name) == "" {
			continue
		}
		manager := packageManager(pkg.Plugins, pkg.PURLType)
		purl := ""
		if packageURL := pkg.PURL(); packageURL != nil {
			purl = packageURL.String()
		}
		packages = append(packages, endpointinventory.Package{
			Name:      strings.TrimSpace(pkg.Name),
			Version:   strings.TrimSpace(pkg.Version),
			Arch:      metadataArchitecture(pkg.Metadata),
			Manager:   manager,
			Ecosystem: firstNonEmpty(strings.TrimSpace(pkg.PURLType), pkg.Ecosystem().String()),
			PURL:      purl,
		})
	}

	return packages
}

func sortPackages(packages []endpointinventory.Package) {
	sort.Slice(packages, func(i, j int) bool {
		if packages[i].Manager == packages[j].Manager {
			if packages[i].Name == packages[j].Name {
				return packages[i].Version < packages[j].Version
			}
			return packages[i].Name < packages[j].Name
		}

		return packages[i].Manager < packages[j].Manager
	})
}

func sourceDiagnostics(statuses []*plugin.Status) []endpointinventory.SourceSummary {
	diagnostics := make([]endpointinventory.SourceSummary, 0, len(statuses))
	for _, status := range statuses {
		if status == nil {
			continue
		}
		summary := endpointinventory.SourceSummary{
			Source: status.Name,
			Name:   status.Name,
			Type:   "scanner_plugin",
			State:  sourceStateUnknown,
		}
		if status.Status != nil {
			summary.State = pluginState(status.Status.Status)
			if status.Status.FailureReason != "" {
				summary.Error = status.Status.FailureReason
				summary.Reason = "plugin_error"
			}
			if len(status.Status.FileErrors) > 0 {
				summary.Reason = "file_errors"
				if summary.Error == "" {
					summary.Error = fmt.Sprintf("%d file errors", len(status.Status.FileErrors))
				}
			}
		}
		summary.Detected = summary.State == "scanned" || summary.State == "partial"
		diagnostics = append(diagnostics, summary)
	}

	return diagnostics
}

func allDiagnosticsSucceeded(diagnostics []endpointinventory.SourceSummary) bool {
	if len(diagnostics) == 0 {
		return false
	}
	for _, diagnostic := range diagnostics {
		if diagnostic.State != scanStateScanned {
			return false
		}
	}

	return true
}

// runScaLibrFilesystemScan reads the package databases of every scan root. Unless the
// configuration names the paths to read, it visits only the places those databases can
// be: walking a whole host costs minutes on one with millions of files, and the walker
// crashes when a directory disappears while it is being read.
func runScaLibrFilesystemScan(
	ctx context.Context,
	started time.Time,
	cfg Config,
	scanRoots []*scalibrfs.ScanRoot,
	extractors []scalibrfilesystem.Extractor,
) *result.ScanResult {
	ctx, cancel := context.WithTimeout(ctx, endpointinventory.ScanTimeout(cfg.Config))
	defer cancel()

	if len(cfg.PathsToExtract) > 0 {
		inv, statuses, err := runScaLibrExtractors(ctx, cfg, scanRoots, cfg.PathsToExtract, extractors)

		return scaLibrResult(started, cfg, inv, statuses, err)
	}

	// One run per root: osv-scalibr applies the paths of one run to all of its roots.
	var (
		inv      scalibrinventory.Inventory
		statuses []*plugin.Status
	)
	for _, root := range scanRoots {
		paths := packageDatabasePaths(root, extractors)
		rootCfg := cfg
		if len(paths) > 0 {
			// The limit is for the files a walk comes across. An RPM database can be
			// larger, and leaving it out would report the host as having no packages.
			rootCfg.MaxFileSize = 0
		}

		rootInv, rootStatuses, err := runScaLibrExtractors(ctx, rootCfg, []*scalibrfs.ScanRoot{root}, paths, extractors)
		inv.Append(rootInv)
		if err != nil {
			return scaLibrResult(started, cfg, inv, nil, err)
		}
		statuses = append(statuses, rootStatuses...)
	}

	return scaLibrResult(started, cfg, inv, statuses, nil)
}

func runScaLibrExtractors(
	ctx context.Context,
	cfg Config,
	scanRoots []*scalibrfs.ScanRoot,
	paths []string,
	extractors []scalibrfilesystem.Extractor,
) (scalibrinventory.Inventory, []*plugin.Status, error) {
	rootPaths := make([]string, 0, len(scanRoots))
	for _, root := range scanRoots {
		rootPaths = append(rootPaths, root.Path)
	}

	return scalibrfilesystem.Run(ctx, &scalibrfilesystem.Config{
		ReadSymlinks:   cfg.ReadSymlinks,
		Extractors:     extractors,
		PathsToExtract: cloneStrings(paths),
		DirsToSkip:     cloneStrings(resolveSkipDirectories(rootPaths, cfg.DirsToSkip).Dirs),
		ScanRoots:      scanRoots,
		MaxInodes:      cfg.MaxInodes,
		MaxFileSize:    cfg.MaxFileSize,
		// osv-scalibr's filesystem walker calls stats.AfterInodeVisited on every inode
		// with no nil guard (extractor/filesystem/filesystem.go), so a nil Stats panics on
		// the first inode of every scan. Provide the library's no-op collector.
		Stats: stats.NoopCollector{},
	})
}

func scaLibrResult(
	started time.Time,
	cfg Config,
	inv scalibrinventory.Inventory,
	statuses []*plugin.Status,
	err error,
) *result.ScanResult {
	return &result.ScanResult{
		Version:      cfg.ScannerVersion,
		StartTime:    started,
		EndTime:      time.Now().UTC(),
		Status:       scaLibrAggregateScanStatus(inv, statuses, err),
		PluginStatus: statuses,
		Inventory:    inv,
	}
}

func scaLibrAggregateScanStatus(
	inv scalibrinventory.Inventory,
	statuses []*plugin.Status,
	scanErr error,
) *plugin.ScanStatus {
	switch {
	case scanErr != nil && inv.IsEmpty():
		return &plugin.ScanStatus{Status: plugin.ScanStatusFailed, FailureReason: scanErr.Error()}
	case scanErr != nil:
		return &plugin.ScanStatus{Status: plugin.ScanStatusPartiallySucceeded, FailureReason: scanErr.Error()}
	case !allPluginStatusesSucceeded(statuses):
		return &plugin.ScanStatus{Status: plugin.ScanStatusPartiallySucceeded}
	default:
		return &plugin.ScanStatus{Status: plugin.ScanStatusSucceeded}
	}
}

func filterExtractorsByCapabilities(
	extractors []scalibrfilesystem.Extractor,
	capabilities *plugin.Capabilities,
) []scalibrfilesystem.Extractor {
	if capabilities == nil {
		return extractors
	}
	out := make([]scalibrfilesystem.Extractor, 0, len(extractors))
	for _, extractor := range extractors {
		if extractor == nil {
			continue
		}
		if err := plugin.ValidateRequirements(extractor, capabilities); err == nil {
			out = append(out, extractor)
		}
	}

	return out
}

func scannerFindings(cfg Config, inv scalibrinventory.Inventory, parentScanID string) []addon.ScannerFinding {
	findings := make([]addon.ScannerFinding, 0, len(inv.PackageVulns)+len(inv.GenericFindings))
	target := addon.ScannerTarget{Type: "host", AgentID: cfg.AgentID, Name: cfg.AgentID}

	for _, vuln := range inv.PackageVulns {
		if vuln == nil || vuln.Vulnerability == nil {
			continue
		}
		pkgEvidence := map[string]any{}
		if vuln.Package != nil {
			pkgEvidence["package_name"] = vuln.Package.Name
			pkgEvidence["installed_version"] = vuln.Package.Version
			if purl := vuln.Package.PURL(); purl != nil {
				pkgEvidence["purl"] = purl.String()
			}
			pkgEvidence["plugins"] = append([]string(nil), vuln.Package.Plugins...)
		}
		findings = append(findings, addon.ScannerFinding{
			SchemaVersion:   addon.ScannerContractVersion,
			FindingID:       newFindingID(parentScanID, vuln.Vulnerability.GetId(), pkgEvidence),
			ParentScanID:    parentScanID,
			ProducerID:      ProducerID,
			ProducerVersion: ProducerVersion,
			OCSFClassUID:    2002,
			Title:           firstNonEmpty(vuln.Vulnerability.GetSummary(), vuln.Vulnerability.GetId()),
			Description:     vuln.Vulnerability.GetDetails(),
			Severity:        osvSeverity(vuln.Vulnerability.GetSeverity()),
			Status:          "open",
			Target:          target,
			Evidence: map[string]any{
				"advisory_id": vuln.Vulnerability.GetId(),
				"aliases":     append([]string(nil), vuln.Vulnerability.GetAliases()...),
				"package":     pkgEvidence,
				"plugins":     append([]string(nil), vuln.Plugins...),
			},
			References: osvReferences(vuln.Vulnerability.GetReferences()),
		})
	}

	for _, finding := range inv.GenericFindings {
		if finding == nil || finding.Adv == nil || finding.Adv.ID == nil {
			continue
		}
		id := firstNonEmpty(finding.Adv.ID.Reference, finding.Adv.ID.Publisher)
		findings = append(findings, addon.ScannerFinding{
			SchemaVersion:   addon.ScannerContractVersion,
			FindingID:       newFindingID(parentScanID, id, nil),
			ParentScanID:    parentScanID,
			ProducerID:      ProducerID,
			ProducerVersion: ProducerVersion,
			OCSFClassUID:    2004,
			Title:           firstNonEmpty(finding.Adv.Title, id),
			Description:     finding.Adv.Description,
			Severity:        genericSeverity(finding.Adv.Sev),
			Status:          "open",
			Target:          target,
			Evidence: map[string]any{
				"advisory_id": id,
				"publisher":   finding.Adv.ID.Publisher,
				"target":      genericTargetExtra(finding),
				"plugins":     append([]string(nil), finding.Plugins...),
			},
			Remediation: map[string]any{
				"recommendation": finding.Adv.Recommendation,
			},
		})
	}

	return findings
}

func scanState(status *plugin.ScanStatus, diagnostics []endpointinventory.SourceSummary, packageCount int) (string, string) {
	if status == nil {
		if hasDiagnosticFailure(diagnostics) {
			return scanStatePartial, coveragePartial
		}
		if packageCount > 0 && allDiagnosticsSucceeded(diagnostics) {
			return scanStateScanned, coverageComplete
		}
		if packageCount > 0 {
			return scanStatePartial, coveragePartial
		}
		return scanStateNotScanned, coverageUnknown
	}

	switch status.Status {
	case plugin.ScanStatusSucceeded:
		return scanStateScanned, coverageComplete
	case plugin.ScanStatusPartiallySucceeded:
		return scanStatePartial, coveragePartial
	case plugin.ScanStatusFailed:
		if packageCount > 0 {
			return scanStatePartial, coveragePartial
		}
		return scanStateFailed, coverageFailed
	case plugin.ScanStatusUnspecified:
		fallthrough
	default:
		if hasDiagnosticFailure(diagnostics) {
			return scanStatePartial, coveragePartial
		}
		return scanStateNotScanned, coverageUnknown
	}
}

func pluginState(state plugin.ScanStatusEnum) string {
	switch state {
	case plugin.ScanStatusSucceeded:
		return scanStateScanned
	case plugin.ScanStatusPartiallySucceeded:
		return sourceStatePartial
	case plugin.ScanStatusFailed:
		return sourceStateError
	case plugin.ScanStatusUnspecified:
		return sourceStateUnknown
	default:
		return sourceStateUnknown
	}
}

func scannerState(state string) string {
	switch state {
	case scanStateScanned, "unchanged":
		return addon.ScannerStateSucceeded
	case scanStateFailed:
		return addon.ScannerStateFailed
	case scanStatePartial:
		return addon.ScannerStatePartial
	default:
		return addon.ScannerStateSkipped
	}
}

func scannerCoverage(coverage string) string {
	switch coverage {
	case coverageComplete:
		return addon.ScannerCoverageComplete
	case coveragePartial:
		return addon.ScannerCoveragePartial
	case coverageFailed:
		return addon.ScannerCoverageFailed
	case "disabled", scanStateNotScanned, coverageUnknown:
		return addon.ScannerCoverageNotScanned
	default:
		return coverage
	}
}

func scannerDiagnostics(summaries []endpointinventory.SourceSummary) []addon.ScannerSourceDiagnostic {
	diagnostics := make([]addon.ScannerSourceDiagnostic, 0, len(summaries))
	for _, summary := range summaries {
		diagnostics = append(diagnostics, addon.ScannerSourceDiagnostic{
			Name:           firstNonEmpty(summary.Name, summary.Source),
			Type:           firstNonEmpty(summary.Type, "scanner_plugin"),
			State:          scannerStateFromDiagnostic(summary.State),
			Detected:       summary.Detected,
			PackageCount:   summary.PackageCount,
			FindingCount:   summary.FindingCount,
			Reason:         summary.Reason,
			Error:          summary.Error,
			Path:           summary.Path,
			DurationMillis: summary.DurationMillis,
			Truncated:      summary.Truncated,
		})
	}

	return diagnostics
}

func scannerStateFromDiagnostic(state string) string {
	switch state {
	case scanStateScanned:
		return addon.ScannerStateSucceeded
	case coveragePartial:
		return addon.ScannerStatePartial
	case sourceStateError:
		return addon.ScannerStateFailed
	case sourceStateSkipped, "unavailable":
		return addon.ScannerStateSkipped
	default:
		return state
	}
}

func packageManager(plugins []string, purlType string) string {
	for _, pluginName := range plugins {
		if strings.HasPrefix(pluginName, "os/") {
			return strings.TrimPrefix(pluginName, "os/")
		}
	}
	return firstNonEmpty(strings.TrimSpace(purlType), "scalibr")
}

func metadataArchitecture(metadata any) string {
	switch value := metadata.(type) {
	case *dpkgmeta.Metadata:
		return value.Architecture
	case *rpmmeta.Metadata:
		return value.Architecture
	case *apkmeta.Metadata:
		return value.Architecture
	default:
		return exportedStringField(metadata, "Architecture")
	}
}

func exportedStringField(value any, field string) string {
	if value == nil {
		return ""
	}
	rv := reflect.ValueOf(value)
	if rv.Kind() == reflect.Pointer {
		if rv.IsNil() {
			return ""
		}
		rv = rv.Elem()
	}
	if rv.Kind() != reflect.Struct {
		return ""
	}
	fieldValue := rv.FieldByName(field)
	if !fieldValue.IsValid() || fieldValue.Kind() != reflect.String {
		return ""
	}

	return fieldValue.String()
}

func detectedPlugins(diagnostics []endpointinventory.SourceSummary) []string {
	detected := make([]string, 0, len(diagnostics))
	for _, diagnostic := range diagnostics {
		if diagnostic.Detected || diagnostic.State == scanStateScanned || diagnostic.State == coveragePartial {
			detected = append(detected, firstNonEmpty(diagnostic.Name, diagnostic.Source))
		}
	}
	sort.Strings(detected)

	return detected
}

func diagnosticsTruncated(diagnostics []endpointinventory.SourceSummary) bool {
	for _, diagnostic := range diagnostics {
		if diagnostic.Truncated {
			return true
		}
	}

	return false
}

func allPluginStatusesSucceeded(statuses []*plugin.Status) bool {
	if len(statuses) == 0 {
		return false
	}

	for _, status := range statuses {
		if status == nil || status.Status == nil {
			return false
		}
		if status.Status.Status != plugin.ScanStatusSucceeded ||
			status.Status.FailureReason != "" ||
			len(status.Status.FileErrors) > 0 {
			return false
		}
	}

	return true
}

func hasDiagnosticFailure(diagnostics []endpointinventory.SourceSummary) bool {
	for _, diagnostic := range diagnostics {
		if diagnostic.State == sourceStateError || diagnostic.State == coveragePartial {
			return true
		}
	}

	return false
}

func successfulAt(state string, at time.Time) *time.Time {
	if state == scanStateFailed || state == scanStatePartial || state == scanStateNotScanned {
		return nil
	}
	return &at
}

func genericTargetExtra(finding *scalibrinventory.GenericFinding) string {
	if finding == nil || finding.Target == nil {
		return ""
	}
	return finding.Target.Extra
}

func genericSeverity(sev scalibrinventory.SeverityEnum) string {
	switch sev {
	case scalibrinventory.SeverityCritical:
		return "Critical"
	case scalibrinventory.SeverityHigh:
		return "High"
	case scalibrinventory.SeverityMedium:
		return "Medium"
	case scalibrinventory.SeverityLow:
		return "Low"
	case scalibrinventory.SeverityMinimal:
		return "Informational"
	case scalibrinventory.SeverityUnspecified:
		return ""
	default:
		return ""
	}
}

func osvSeverity(severities any) string {
	// The OSV schema can carry CVSS strings in several versions. Keep this
	// conservative here; feed enrichment owns exact scoring later in the pipeline.
	rv := reflect.ValueOf(severities)
	if !rv.IsValid() || rv.Kind() != reflect.Slice || rv.Len() == 0 {
		return ""
	}
	for i := 0; i < rv.Len(); i++ {
		score := strings.ToUpper(methodString(rv.Index(i).Interface(), "GetScore"))
		switch {
		case strings.Contains(score, "CRITICAL"):
			return "Critical"
		case strings.Contains(score, "HIGH"):
			return "High"
		case strings.Contains(score, "MEDIUM"):
			return "Medium"
		case strings.Contains(score, "LOW"):
			return "Low"
		}
	}

	return ""
}

func osvReferences(refs any) []string {
	rv := reflect.ValueOf(refs)
	if !rv.IsValid() || rv.Kind() != reflect.Slice {
		return nil
	}
	out := make([]string, 0, rv.Len())
	for i := 0; i < rv.Len(); i++ {
		url := strings.TrimSpace(methodString(rv.Index(i).Interface(), "GetUrl"))
		if url == "" {
			continue
		}
		out = append(out, url)
	}

	return out
}

func methodString(value any, name string) string {
	if value == nil {
		return ""
	}
	method := reflect.ValueOf(value).MethodByName(name)
	if !method.IsValid() || method.Type().NumIn() != 0 || method.Type().NumOut() != 1 {
		return ""
	}
	out := method.Call(nil)
	if len(out) != 1 || out[0].Kind() != reflect.String {
		return ""
	}

	return out[0].String()
}

func firstTime(values ...time.Time) time.Time {
	for _, value := range values {
		if !value.IsZero() {
			return value.UTC()
		}
	}

	return time.Now().UTC()
}

func computeConfigHash(cfg Config) string {
	data, err := json.Marshal(struct {
		ScannerID         string   `json:"scanner_id"`
		ScannerVersion    string   `json:"scanner_version"`
		Plugins           []string `json:"scalibr_plugins"`
		ScanRoots         []string `json:"scan_roots"`
		PathsToExtract    []string `json:"paths_to_extract"`
		DirsToSkip        []string `json:"dirs_to_skip"`
		NetworkOnline     bool     `json:"network_online"`
		ReadSymlinks      bool     `json:"read_symlinks"`
		MaxFileSize       int64    `json:"max_file_size"`
		MaxInodes         int      `json:"max_inodes"`
		Sources           []string `json:"sources"`
		DpkgStatusPath    string   `json:"dpkg_status_path"`
		APKInstalledPath  string   `json:"apk_installed_path"`
		RPMDatabasePaths  []string `json:"rpm_database_paths"`
		ScanTimeout       string   `json:"scan_timeout"`
		CollectPaths      bool     `json:"collect_paths"`
		CollectFileHashes bool     `json:"collect_file_hashes"`
		MaxPackages       int      `json:"max_packages"`
		MaxOutputBytes    int64    `json:"max_output_bytes"`

		ApplicationPackages    bool   `json:"application_packages"`
		ApplicationScanTimeout string `json:"application_scan_timeout"`
		ApplicationMaxMemory   int64  `json:"application_max_memory"`
	}{
		ScannerID:         cfg.ScannerID,
		ScannerVersion:    cfg.ScannerVersion,
		Plugins:           append([]string(nil), cfg.ScaLibrPlugins...),
		ScanRoots:         append([]string(nil), cfg.ScanRoots...),
		PathsToExtract:    append([]string(nil), cfg.PathsToExtract...),
		DirsToSkip:        append([]string(nil), cfg.DirsToSkip...),
		NetworkOnline:     cfg.NetworkOnline,
		ReadSymlinks:      cfg.ReadSymlinks,
		MaxFileSize:       cfg.MaxFileSize,
		MaxInodes:         cfg.MaxInodes,
		Sources:           append([]string(nil), cfg.Sources...),
		DpkgStatusPath:    cfg.DpkgStatusPath,
		APKInstalledPath:  cfg.APKInstalledPath,
		RPMDatabasePaths:  append([]string(nil), cfg.RPMDatabasePaths...),
		ScanTimeout:       cfg.ScanTimeout,
		CollectPaths:      cfg.CollectPaths,
		CollectFileHashes: cfg.CollectFileHashes,
		MaxPackages:       cfg.MaxPackages,
		MaxOutputBytes:    cfg.MaxOutputBytes,

		ApplicationPackages:    cfg.ApplicationPackages,
		ApplicationScanTimeout: cfg.ApplicationScanTimeout,
		ApplicationMaxMemory:   cfg.ApplicationMaxMemory,
	})
	if err != nil {
		return ""
	}
	sum := sha256.Sum256(data)

	return hex.EncodeToString(sum[:])
}

func newScanID(started time.Time, agentID string, configHash string) string {
	return "scan-" + stableHash(started.Format(time.RFC3339Nano), agentID, configHash)
}

func newFindingID(parentScanID string, nativeID string, evidence any) string {
	encoded, _ := json.Marshal(evidence)
	return "finding-" + stableHash(parentScanID, nativeID, string(encoded))
}

func stableHash(values ...string) string {
	hash := sha256.New()
	for _, value := range values {
		hash.Write([]byte(value))
		hash.Write([]byte{0})
	}

	return hex.EncodeToString(hash.Sum(nil))[:32]
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if strings.TrimSpace(value) != "" {
			return value
		}
	}

	return ""
}

func cloneStrings(values []string) []string {
	if len(values) == 0 {
		return nil
	}
	return append([]string(nil), values...)
}

func scanSkipMetadata(cfg Config) map[string]any {
	resolved := resolveSkipDirectories(cfg.ScanRoots, cfg.DirsToSkip)
	meta := map[string]any{
		"enabled_plugins":  enabledPlugins(cfg),
		"paths_to_extract": append([]string(nil), cfg.PathsToExtract...),
		"dirs_to_skip":     append([]string(nil), resolved.Dirs...),
	}
	if len(resolved.Ignored) > 0 {
		meta["dirs_to_skip_ignored"] = append([]string(nil), resolved.Ignored...)
	}
	return meta
}

func IsScanFailed(payload *endpointinventory.ScanPayload) bool {
	return payload != nil && (payload.State == scanStateFailed || payload.State == scanStatePartial)
}

func ScanFailedError() error {
	return errScaLibrScanFailed
}
