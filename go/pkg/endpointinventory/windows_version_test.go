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

import "testing"

func TestWindowsVersionNamesTheProductMicrosoftLists(t *testing.T) {
	t.Parallel()

	client := func(product, display, release string, build, revision uint64) windowsVersion {
		return windowsVersion{
			productName: product, installationType: "Client", displayVersion: display, releaseID: release,
			major: 10, build: build, revision: revision,
		}
	}
	server := func(product, installation, display string, build, revision uint64) windowsVersion {
		return windowsVersion{
			productName: product, installationType: installation, displayVersion: display, releaseID: "2009",
			major: 10, build: build, revision: revision,
		}
	}

	tests := []struct {
		name    string
		version windowsVersion
		want    string
	}{
		{
			"windows 11 calls itself windows 10", client("Windows 10 Pro", "24H2", "2009", 26100, 1234),
			"pkg:windows/microsoft/windows-11-24h2@10.0.26100.1234",
		},
		{
			"first windows 11 release", client("Windows 10 Pro", "21H2", "2009", 22000, 5),
			"pkg:windows/microsoft/windows-11-21h2@10.0.22000.5",
		},
		{
			"windows 10", client("Windows 10 Enterprise", "22H2", "2009", 19045, 99),
			"pkg:windows/microsoft/windows-10-22h2@10.0.19045.99",
		},
		{
			"windows 10 before display versions", client("Windows 10 Enterprise 2016 LTSB", "", "1607", 14393, 7),
			"pkg:windows/microsoft/windows-10-1607@10.0.14393.7",
		},
		{
			"first windows 10 release", client("Windows 10 Enterprise 2015 LTSB", "", "", 10240, 5),
			"pkg:windows/microsoft/windows-10@10.0.10240.5",
		},
		{
			"server with desktop", server("Windows Server 2022 Datacenter", "Server", "21H2", 20348, 41),
			"pkg:windows/microsoft/windows-server-2022@10.0.20348.41",
		},
		{
			"server core shares the build of windows 11", server("Windows Server 2025 Standard", "Server Core", "24H2", 26100, 8),
			"pkg:windows/microsoft/windows-server-2025@10.0.26100.8",
		},
		{
			"annual server release with the name of the last long-term one",
			server("Windows Server 2022 Datacenter", "Server Core", "23H2", 25398, 3),
			"pkg:windows/microsoft/windows-server-23h2@10.0.25398.3",
		},
		{
			"server release that is not known yet", server("Windows Server 2098 Standard", "Server", "97H2", 90000, 1),
			"pkg:windows/microsoft/windows-server-2098@10.0.90000.1",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()

			if got := tt.version.osPackage().PURL; got != tt.want {
				t.Fatalf("PURL = %q, want %q", got, tt.want)
			}
		})
	}
}
