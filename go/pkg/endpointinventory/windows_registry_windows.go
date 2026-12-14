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
	"errors"
	"fmt"
	"strconv"

	"golang.org/x/sys/windows/registry"
)

const windowsCurrentVersionKey = `SOFTWARE\Microsoft\Windows NT\CurrentVersion`

var errWindowsVersionIncomplete = errors.New("windows version is incomplete in the registry")

func readWindowsVersion() (windowsVersion, error) {
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, windowsCurrentVersionKey, registry.QUERY_VALUE|registry.WOW64_64KEY)
	if err != nil {
		return windowsVersion{}, fmt.Errorf("open windows version key: %w", err)
	}
	defer func() { _ = key.Close() }()

	var version windowsVersion
	for name, target := range map[string]*uint64{
		"CurrentMajorVersionNumber": &version.major,
		"CurrentMinorVersionNumber": &version.minor,
		"UBR":                       &version.revision,
	} {
		if *target, _, err = key.GetIntegerValue(name); err != nil {
			return windowsVersion{}, fmt.Errorf("%w: %s: %w", errWindowsVersionIncomplete, name, err)
		}
	}

	build, _, err := key.GetStringValue("CurrentBuild")
	if err != nil {
		return windowsVersion{}, fmt.Errorf("%w: CurrentBuild: %w", errWindowsVersionIncomplete, err)
	}
	if version.build, err = strconv.ParseUint(build, 10, 32); err != nil {
		return windowsVersion{}, fmt.Errorf("%w: CurrentBuild: %w", errWindowsVersionIncomplete, err)
	}

	// Older releases do not have all of these.
	for name, target := range map[string]*string{
		"ProductName":      &version.productName,
		"InstallationType": &version.installationType,
		"DisplayVersion":   &version.displayVersion,
		"ReleaseId":        &version.releaseID,
	} {
		value, _, err := key.GetStringValue(name)
		if err != nil && !errors.Is(err, registry.ErrNotExist) {
			return windowsVersion{}, fmt.Errorf("read windows version value %s: %w", name, err)
		}
		*target = value
	}

	return version, nil
}
