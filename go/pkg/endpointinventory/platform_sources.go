/*
 * Copyright 2025 Carver Automation Corporation.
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

import "slices"

// Sources that the agent reads itself on macOS and Windows, where there is no
// scanner add-on.
const (
	PackageSourceWindows      = "windows"
	PackageSourceMacOS        = "macos"
	PackageSourceHomebrew     = "homebrew"
	PackageSourceApplications = "applications"
)

// PlatformSources returns the sources that the agent itself collects on goos,
// or nil where the inventory comes from the scanner add-on.
func PlatformSources(goos string) []string {
	switch goos {
	case "darwin":
		return []string{PackageSourceMacOS, PackageSourceHomebrew, PackageSourceApplications}
	case "windows":
		return []string{PackageSourceWindows}
	default:
		return nil
	}
}

// readOSInfo describes the system that cfg collects. A system that cannot be
// identified is reported without a name; the source itself reports the error.
func readOSInfo(cfg Config) OSInfo {
	switch {
	case slices.Contains(cfg.Sources, PackageSourceMacOS):
		version, err := readMacOSVersion(cfg.root)
		if err != nil {
			return OSInfo{}
		}

		return OSInfo{Name: "macOS", ID: "macos", Version: version, VersionID: version, PrettyName: "macOS " + version}
	case slices.Contains(cfg.Sources, PackageSourceWindows):
		version, err := readWindowsVersion()
		if err != nil {
			return OSInfo{}
		}

		return version.osInfo()
	default:
		osInfo, _ := ReadOSRelease(cfg.OSReleasePath)

		return osInfo
	}
}

// newPackage builds a package with an encoded PURL.
func newPackage(manager, purlTypeValue string, namespace []string, name, version string) Package {
	return Package{
		Name:      name,
		Version:   version,
		Manager:   manager,
		Ecosystem: purlTypeValue,
		PURL:      buildPURL(purlTypeValue, namespace, name, version, version != "", nil, nil),
	}
}
