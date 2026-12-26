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

package agent

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

// ErrAddonSystemdUnitNotOwned is returned when teardown is requested for a unit that
// nothing on the host shows the updater installed.
var ErrAddonSystemdUnitNotOwned = errors.New("systemd unit was not installed by the add-on updater")

// addonUnitNamePattern is the name every add-on bundle gives its units:
// "serviceradar-", then characters an add-on ID may contain, then the unit type.
var addonUnitNamePattern = regexp.MustCompile(`^serviceradar-[a-z0-9][a-z0-9_-]*\.(service|timer)$`)

// trustedToolCommand builds an invocation of a host tool the updater runs. The tool
// gets a fixed environment: the updater is setuid-root on package installations, and
// the environment it was started with belongs to its unprivileged caller.
func trustedToolCommand(ctx context.Context, path string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C"}
	return cmd
}

// unitsInstalledByUpdater returns the units teardown may act on. A unit without
// evidence that the updater installed it is refused, unless systemd and the unit
// directory confirm there is nothing left of it to remove. Timers come before the
// services they start, so the service that identifies an unmarked timer outlasts it.
func (h systemHost) unitsInstalledByUpdater(ctx context.Context, units []string) ([]string, error) {
	installed := make([]string, 0, len(units))
	for _, unit := range units {
		ok, err := h.unitInstalledByUpdater(unit)
		if err != nil {
			return nil, err
		}
		if ok {
			installed = append(installed, unit)
			continue
		}
		err = h.confirmUnitsRemoved(ctx, []string{unit})
		if errors.Is(err, ErrAddonSystemdUnitStillActive) {
			return nil, fmt.Errorf("%w: %w", ErrAddonSystemdUnitNotOwned, err)
		}
		if err != nil {
			return nil, err
		}
	}
	slices.SortFunc(installed, func(a, b string) int {
		aTimer, bTimer := strings.HasSuffix(a, ".timer"), strings.HasSuffix(b, ".timer")
		if aTimer != bTimer {
			if aTimer {
				return -1
			}
			return 1
		}
		return strings.Compare(a, b)
	})

	return installed, nil
}

// unitInstalledByUpdater reports whether the root-owned unit directory shows that the
// updater installed a unit: its ownership marker names an add-on, or, for a unit
// installed before markers existed, its service executes from an add-on tree. A timer
// executes nothing itself, so the service of the same name decides for it.
func (h systemHost) unitInstalledByUpdater(unit string) (bool, error) {
	owner, err := readSystemdUnitOwner(h.unitDir, unit)
	if err != nil && !errors.Is(err, errSystemdOwnerMarkerIncomplete) {
		return false, err
	}
	if owner != "" {
		return true, nil
	}

	service := strings.TrimSuffix(strings.TrimSuffix(unit, ".timer"), ".service") + ".service"
	data, err := os.ReadFile(filepath.Join(h.unitDir, service))
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("read installed unit %s: %w", service, err)
	}
	roots := append([]string{defaultPrivilegedAddonRoot}, writableAddonRoots("")...)
	for _, path := range systemdUnitCommandPaths(data) {
		for _, root := range roots {
			if pathIsWithin(path, root) {
				return true, nil
			}
		}
	}

	return false, nil
}
