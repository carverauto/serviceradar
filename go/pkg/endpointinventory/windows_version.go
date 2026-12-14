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

import (
	"fmt"
	"regexp"
	"strings"
)

// firstWindows11Build separates Windows 11 from Windows 10. The registry calls
// both "Windows 10".
const firstWindows11Build = 22000

// windowsVersion holds the values of the registry key
// HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion that identify the product
// and its build.
type windowsVersion struct {
	productName      string
	installationType string
	displayVersion   string
	releaseID        string
	major            uint64
	minor            uint64
	build            uint64
	revision         uint64
}

// product returns the name under which Microsoft's security data lists this
// system, such as windows-11-24h2 or windows-server-2022.
func (v windowsVersion) product() string {
	version := strings.ToLower(firstNonEmpty(v.displayVersion, v.releaseID))
	name := "windows-10"
	if v.build >= firstWindows11Build {
		name = "windows-11"
	}
	if strings.Contains(strings.ToLower(v.installationType), "server") {
		name = "windows-server"
		if year := v.serverYear(); year != "" {
			version = year
		}
	}
	if version == "" {
		return name
	}

	return name + "-" + version
}

// serverYear returns the year in the name of a Windows Server release, or
// nothing for a release that is named after its half-year. The builds are listed
// because ProductName is not reliable: an annual release calls itself by the name
// of the last long-term one.
func (v windowsVersion) serverYear() string {
	switch v.build {
	case 14393:
		return "2016"
	case 17763:
		return "2019"
	case 20348:
		return "2022"
	case 17134, 18362, 18363, 19041, 19042, 25398:
		return ""
	case 26100:
		return "2025"
	}

	return regexp.MustCompile(`\b20\d\d\b`).FindString(v.productName)
}

func (v windowsVersion) fullBuild() string {
	return fmt.Sprintf("%d.%d.%d.%d", v.major, v.minor, v.build, v.revision)
}

func (v windowsVersion) osInfo() OSInfo {
	return OSInfo{
		Name:       "Windows",
		ID:         "windows",
		Version:    v.fullBuild(),
		VersionID:  v.fullBuild(),
		PrettyName: v.product(),
	}
}

func collectWindowsPackages() ([]Package, error) {
	version, err := readWindowsVersion()
	if err != nil {
		return nil, err
	}

	return []Package{version.osPackage()}, nil
}

func (v windowsVersion) osPackage() Package {
	return newPackage(PackageSourceWindows, "windows", []string{"microsoft"}, v.product(), v.fullBuild())
}
