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

package endpointinventory

import (
	"slices"
	"sort"
	"strings"
)

// PackageSetDeltaSchema identifies the delta wire format embedded in a
// ScanPayload when an upload carries a delta rather than a full anchor.
const PackageSetDeltaSchema = "serviceradar.endpoint_inventory.package_delta.v1"

// PackageSetDelta is the change-only representation of a package set transition.
// Packages are aligned by manager, name, architecture and version, because a host
// can have several versions of one package at once. A new version is therefore an
// "added" entry and the old one a "removed" entry. A "changed" entry is the same
// package version with another PURL, other paths or another origin.
// BasePackageSetHash is the hash core must currently hold for the delta to
// apply; TargetPackageSetHash is the hash after the delta is applied (used for
// reconciliation).
type PackageSetDelta struct {
	Schema               string    `json:"schema"`
	BasePackageSetHash   string    `json:"base_package_set_hash"`
	TargetPackageSetHash string    `json:"target_package_set_hash"`
	HashAlgorithm        string    `json:"hash_algorithm,omitempty"`
	Added                []Package `json:"added"`
	Removed              []Package `json:"removed"`
	Changed              []Package `json:"changed"`
}

// IsEmpty reports whether the delta carries no package transitions.
func (d *PackageSetDelta) IsEmpty() bool {
	return d == nil || (len(d.Added) == 0 && len(d.Removed) == 0 && len(d.Changed) == 0)
}

// packageCoordinate is the identity used to align packages across two sets when
// computing a delta. Core aligns them by the same four fields.
func packageCoordinate(pkg Package) string {
	return strings.Join([]string{
		normalizePURLToken(pkg.Manager),
		normalizePURLToken(pkg.Name),
		normalizePURLToken(pkg.Arch),
		strings.TrimSpace(pkg.Version),
	}, "\x00")
}

// ComputePackageSetDelta diffs a previous package set against the current one
// and returns the change-only representation. The returned delta is
// deterministic (added/removed/changed are each sorted by coordinate).
func ComputePackageSetDelta(previous, current []Package, baseHash, targetHash string) *PackageSetDelta {
	prevByCoord := indexPackagesByCoordinate(previous)
	currByCoord := indexPackagesByCoordinate(current)

	delta := &PackageSetDelta{
		Schema:               PackageSetDeltaSchema,
		BasePackageSetHash:   baseHash,
		TargetPackageSetHash: targetHash,
		HashAlgorithm:        HashAlgorithm,
		Added:                []Package{},
		Removed:              []Package{},
		Changed:              []Package{},
	}

	for coord, currPkg := range currByCoord {
		prevPkg, existed := prevByCoord[coord]
		if !existed {
			delta.Added = append(delta.Added, currPkg)
			continue
		}
		if !packageIdentityEqual(prevPkg, currPkg) {
			delta.Changed = append(delta.Changed, currPkg)
		}
	}

	for coord, prevPkg := range prevByCoord {
		if _, stillPresent := currByCoord[coord]; !stillPresent {
			delta.Removed = append(delta.Removed, prevPkg)
		}
	}

	sortPackagesByCoordinate(delta.Added)
	sortPackagesByCoordinate(delta.Removed)
	sortPackagesByCoordinate(delta.Changed)

	return delta
}

func indexPackagesByCoordinate(packages []Package) map[string]Package {
	index := make(map[string]Package, len(packages))
	for _, pkg := range packages {
		if strings.TrimSpace(pkg.Name) == "" || strings.TrimSpace(pkg.Manager) == "" {
			continue
		}
		// Last write wins for duplicate coordinates; the hash treats them as one.
		index[packageCoordinate(pkg)] = pkg
	}

	return index
}

func packageIdentityEqual(a, b Package) bool {
	return CanonicalPackagePURL(a) == CanonicalPackagePURL(b) &&
		slices.Equal(hashPaths(a.Paths), hashPaths(b.Paths)) &&
		sameOrigin(hashOrigin(a.Origin), hashOrigin(b.Origin))
}

func sameOrigin(a, b *PackageOrigin) bool {
	if a == nil || b == nil {
		return a == b
	}

	return *a == *b
}

func sortPackagesByCoordinate(packages []Package) {
	sort.Slice(packages, func(i, j int) bool {
		return packageCoordinate(packages[i]) < packageCoordinate(packages[j])
	})
}
