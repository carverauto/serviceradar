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
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"slices"
	"time"

	scalibrfs "github.com/google/osv-scalibr/fs"
	"github.com/google/osv-scalibr/log"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
)

const (
	applicationSource = "application_packages"

	reasonApplicationScanIncomplete = "application_scan_incomplete"
	reasonApplicationPathsOmitted   = "application_paths_omitted"

	// maxRecordedPackageBytes is the share of one durable record that the bill of
	// materials may take. The agent sends it in a form that compresses less, with
	// the remainder of the scan: a fifth more was measured.
	maxRecordedPackageBytes = edgerecord.MaxPayloadBytes * 2 / 3
)

var errPackageRecordTooLarge = errors.New("the packages of the host exceed one record")

// applicationScan is what the application readers found.
type applicationScan struct {
	packages    []endpointinventory.Package
	diagnostics []endpointinventory.SourceSummary
	endedAt     time.Time
}

// scanApplications looks for application libraries in a process of its own, so
// that nothing it meets can keep the packages of the operating system from
// being reported. A scan that did not finish returns the libraries of the
// previous one: what it did not reach has not been removed from the host.
func scanApplications(
	ctx context.Context,
	cfg Config,
	system []endpointinventory.Package,
	previous []endpointinventory.Package,
) applicationScan {
	started := time.Now()
	summary := endpointinventory.SourceSummary{
		Source:   applicationSource,
		Name:     applicationSource,
		Type:     "scanner",
		State:    scanStateScanned,
		Detected: true,
	}

	found, err := runApplicationScan(ctx, cfg)
	if err == nil {
		omitted := false
		found.Packages, omitted, err = fitRecord(cfg, system, found.Packages)
		if omitted {
			summary.Reason = reasonApplicationPathsOmitted
		}
	}
	if err != nil {
		known := applicationPackages(previous)
		if !cfg.CollectPaths {
			maskKnownPaths(cfg, known)
		}
		known, reduced := fitKnownLibraries(cfg, system, known)
		found = applicationResult{Packages: known}
		summary.State = sourceStateError
		summary.Reason = reasonApplicationScanIncomplete
		summary.Error = err.Error()
		if reduced != "" {
			log.Warnf("application scan did not finish: %s", reduced)
			summary.Error += "; " + reduced
		}
	}
	summary.PackageCount = len(found.Packages)
	summary.DurationMillis = time.Since(started).Milliseconds()

	return applicationScan{
		packages:    found.Packages,
		diagnostics: append([]endpointinventory.SourceSummary{summary}, found.Diagnostics...),
		endedAt:     time.Now().UTC(),
	}
}

// applicationPackages returns the application libraries among packages.
func applicationPackages(packages []endpointinventory.Package) []endpointinventory.Package {
	return slices.DeleteFunc(slices.Clone(packages), isSystemPackage)
}

// maskKnownPaths gives the libraries of a scan that may have reported the names of
// users the paths that a scan without these names reports.
func maskKnownPaths(cfg Config, known []endpointinventory.Package) {
	roots := hostScanRoots(cfg, nil)
	// A root inside of another one is the longer one, and the names below it can
	// only be found while its own path is still complete.
	slices.SortFunc(roots, func(a, b *scalibrfs.ScanRoot) int { return cmp.Compare(len(b.Path), len(a.Path)) })

	for index := range known {
		paths := slices.Clone(known[index].Paths)
		for position, location := range paths {
			for _, root := range roots {
				if relative, err := filepath.Rel(root.Path, location); err == nil && filepath.IsLocal(relative) {
					location = maskedPath(root.Path, relative)
				}
			}
			paths[position] = maskUserName(location)
		}
		slices.Sort(paths)
		known[index].Paths = slices.Compact(paths)
	}
}

// fitKnownLibraries returns what can be reported of the libraries of the
// previous scan next to the packages of the system, and says what was left out.
func fitKnownLibraries(
	cfg Config,
	system, known []endpointinventory.Package,
) (fitting []endpointinventory.Package, reduced string) {
	fitting, pathsOmitted, err := fitRecord(cfg, system, known)
	switch {
	case err != nil:
		return nil, fmt.Sprintf("left out %d known libraries: %v", len(known), err)
	case pathsOmitted:
		return fitting, fmt.Sprintf("left out the paths of %d known libraries", len(known))
	}

	return fitting, ""
}

// fitRecord leaves out the paths of the libraries when the packages would
// otherwise not fit into the record that carries the scan, so that a host with
// very many libraries is still reported. It returns an error when they do not
// fit without paths either, or are more than the configuration allows.
func fitRecord(
	cfg Config,
	system, libraries []endpointinventory.Package,
) (fitting []endpointinventory.Package, pathsOmitted bool, err error) {
	if count := len(system) + len(libraries); count > cfg.MaxPackages {
		return nil, false, fmt.Errorf("%w: got %d, max %d", errPackageLimitExceeded, count, cfg.MaxPackages)
	}

	size, err := recordSize(cfg, system, libraries)
	if err != nil {
		return nil, false, err
	}
	if size <= maxRecordedPackageBytes {
		return libraries, false, nil
	}

	withoutPaths := slices.Clone(libraries)
	for index := range withoutPaths {
		withoutPaths[index].Paths = nil
	}
	if size, err = recordSize(cfg, system, withoutPaths); err != nil {
		return nil, false, err
	}
	if size > maxRecordedPackageBytes {
		return nil, false, fmt.Errorf("%w: %d packages, %d bytes",
			errPackageRecordTooLarge, len(system)+len(libraries), size)
	}

	return withoutPaths, true, nil
}

// recordSize returns how many bytes of the record the bill of materials takes.
func recordSize(cfg Config, system, libraries []endpointinventory.Package) (int, error) {
	data, err := json.Marshal(endpointinventory.BuildCycloneDX(
		cfg.Config, time.Time{}, endpointinventory.OSInfo{}, slices.Concat(system, libraries),
	))
	if err != nil {
		return 0, err
	}
	_, encoded, err := edgerecord.EncodeRecordPayload(data)

	return len(encoded), err
}

func applicationScanTimeout(cfg Config) time.Duration {
	timeout, err := time.ParseDuration(cfg.ApplicationScanTimeout)
	if err != nil || timeout <= 0 {
		return defaultApplicationScanTimeout
	}

	return timeout
}
