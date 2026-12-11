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

// Declared device access for systemd-supervised native add-ons. An add-on
// manifest may list devices under `requires.devices`; each must be on the
// allowlist below. A device is named by the path the add-on opens: a device node,
// or the PC/SC daemon socket for smart cards. The root-owned updater grants
// exactly the declared devices to the enabled unit through a drop-in
// (DevicePolicy=closed, DeviceAllow=, SupplementaryGroups=, and BindPaths= so a
// device node is visible inside a PrivateDevices=true namespace), and refuses
// activation for anything else. An add-on that declares no device gets no device
// drop-in.

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/user"
	"path/filepath"
	"slices"
	"sort"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/agent/updaterflags"
)

// systemdDeviceDropInFileName sorts after the resource drop-in so both apply.
const systemdDeviceDropInFileName = "51-serviceradar-devices.conf"

// addonDeviceGrant is what one allowlisted device declaration renders to.
type addonDeviceGrant struct {
	// deviceNode is granted read/write through DeviceAllow=; empty for access
	// that does not go through a device node.
	deviceNode string
	// group is the supplementary group that owns the device or service socket.
	group string
	// groupRequired refuses activation when group does not exist on the host,
	// because the device cannot be opened without it.
	groupRequired bool
}

// allowedAddonDevice returns the grant for a device an add-on manifest may
// declare. This switch is the device allowlist. Extend it deliberately: each
// case widens what a signed add-on manifest can reach on the host.
func allowedAddonDevice(device string) (addonDeviceGrant, bool) {
	switch device {
	case "/dev/tpmrm0":
		// The kernel TPM resource manager, owned root:tss 0660.
		return addonDeviceGrant{deviceNode: "/dev/tpmrm0", group: "tss", groupRequired: true}, true
	case "/run/pcscd/pcscd.comm":
		// PC/SC smart cards through the pcscd socket, which is not a device
		// node. pcsc-lite authorizes clients itself (polkit on most
		// distributions); hosts that gate the socket with a pcscd group get
		// that group.
		return addonDeviceGrant{group: "pcscd"}, true
	default:
		return addonDeviceGrant{}, false
	}
}

var (
	// ErrAddonDeviceNotAllowed is returned for a declared device outside the
	// allowlist. Activation is refused.
	ErrAddonDeviceNotAllowed = errors.New("addon declared a device that is not allowed")
	// ErrAddonDeviceGroupMissing is returned when a declared device needs a host
	// group that does not exist, so the device could not be opened.
	ErrAddonDeviceGroupMissing = errors.New("addon device requires a host group that does not exist")
	// ErrAddonDevicesNeedSystemd is returned when an add-on that is not
	// systemd-supervised declares devices: the agent cannot grant them.
	ErrAddonDevicesNeedSystemd = errors.New("addon device access requires systemd supervision")
	// ErrAddonDeviceWithdrawalNeedsUpdater is returned when a unit still carries
	// a device grant that the installed agent-updater cannot remove. It is
	// retried, so the withdrawal completes once the updater is replaced.
	ErrAddonDeviceWithdrawalNeedsUpdater = errors.New("withdrawing an addon device grant requires an agent-updater with device access")
)

// declaredAddonDevices returns the declared devices sorted and de-duplicated,
// dropping wholly blank entries. Every other entry is kept verbatim, so a path
// is matched against the allowlist exactly as the manifest wrote it.
func declaredAddonDevices(devices []string) []string {
	out := make([]string, 0, len(devices))
	for _, device := range devices {
		if strings.TrimSpace(device) != "" {
			out = append(out, device)
		}
	}
	sort.Strings(out)
	return slices.Compact(out)
}

// normalizeAddonDevices validates declared devices against the allowlist and
// returns them sorted and de-duplicated.
func normalizeAddonDevices(devices []string) ([]string, error) {
	declared := declaredAddonDevices(devices)
	for _, device := range declared {
		if _, ok := allowedAddonDevice(device); !ok {
			return nil, fmt.Errorf("%w: %q", ErrAddonDeviceNotAllowed, device)
		}
	}
	return declared, nil
}

// renderSystemdDeviceDropIn renders the [Service] drop-in granting exactly the
// declared devices. groupExists reports whether a host group exists; optional
// groups that do not exist are left out, since systemd refuses to start a unit
// naming an unknown supplementary group. A failed lookup is returned as is, so
// the install is retried rather than refused or granted without the group.
func renderSystemdDeviceDropIn(devices []string, groupExists func(string) (bool, error)) (string, error) {
	normalized, err := normalizeAddonDevices(devices)
	if err != nil {
		return "", err
	}

	var b strings.Builder
	b.WriteString("# Generated by serviceradar-agent from the add-on manifest `requires.devices`.\n")
	b.WriteString("[Service]\n")
	b.WriteString("DevicePolicy=closed\n")

	var groups []string
	for _, device := range normalized {
		grant, _ := allowedAddonDevice(device)
		if grant.deviceNode != "" {
			fmt.Fprintf(&b, "DeviceAllow=%s rw\n", grant.deviceNode)
			fmt.Fprintf(&b, "BindPaths=-%s\n", grant.deviceNode)
		}
		if grant.group == "" {
			continue
		}
		exists, err := groupExists(grant.group)
		if err != nil {
			return "", fmt.Errorf("look up group %q for %s: %w", grant.group, device, err)
		}
		if !exists {
			if grant.groupRequired {
				return "", fmt.Errorf("%w: %s needs group %q", ErrAddonDeviceGroupMissing, device, grant.group)
			}
			continue
		}
		groups = append(groups, grant.group)
	}
	if len(groups) > 0 {
		fmt.Fprintf(&b, "SupplementaryGroups=%s\n", strings.Join(groups, " "))
	}
	return b.String(), nil
}

// hostGroupExists reports whether a host group exists. Only an unknown-group
// result means it does not; any other lookup failure is an error.
func hostGroupExists(name string) (bool, error) {
	_, err := user.LookupGroup(name)
	var unknown user.UnknownGroupError
	switch {
	case err == nil:
		return true, nil
	case errors.As(err, &unknown):
		return false, nil
	default:
		return false, err
	}
}

// syncSystemdDeviceDropIns makes deviceUnit the only unit in the bundle that
// carries the agent-owned device drop-in: it is written there when devices are
// declared and removed from every other bundled unit, so withdrawing a device,
// or moving a timer to another service, withdraws the former grant. snapshot is
// called for each drop-in directory before it changes, for rollback.
func (h systemHost) syncSystemdDeviceDropIns(
	deviceUnit string,
	staged []privilegedUnitPayload,
	devices []string,
	snapshot func(unit string) error,
) error {
	normalized, err := normalizeAddonDevices(devices)
	if err != nil {
		return err
	}
	content := ""
	if len(normalized) > 0 {
		if content, err = renderSystemdDeviceDropIn(normalized, h.groupExists); err != nil {
			return err
		}
	}
	for _, unit := range staged {
		if unit.name == deviceUnit && len(normalized) > 0 {
			continue
		}
		path := filepath.Join(h.unitDir, unit.name+".d", systemdDeviceDropInFileName)
		if _, err := os.Lstat(path); errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err := snapshot(unit.name); err != nil {
			return err
		}
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("remove systemd device drop-in for %s: %w", unit.name, err)
		}
	}
	if content == "" {
		return nil
	}

	if err := snapshot(deviceUnit); err != nil {
		return err
	}
	path := filepath.Join(h.unitDir, deviceUnit+".d", systemdDeviceDropInFileName)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return fmt.Errorf("create systemd drop-in dir for %s: %w", deviceUnit, err)
	}
	if err := os.WriteFile(path, []byte(content), systemdUnitFileMode); err != nil {
		return fmt.Errorf("write systemd device drop-in for %s: %w", deviceUnit, err)
	}
	return nil
}

// requireDeviceWithdrawal passes an empty --addon-devices when the request
// declares no devices but a bundled unit still carries a device drop-in, so
// the updater removes it. An updater that predates device access cannot, and
// the install is retried rather than restarting the unit with its former
// grant. A drop-in that cannot be looked up counts as present.
func requireDeviceWithdrawal(cmd *agentUpdaterArgs, req AddonSystemdInstallRequest, unitDir, updaterPath string) error {
	if len(declaredAddonDevices(req.Devices)) > 0 {
		return nil
	}
	granted := false
	for _, unit := range req.Units {
		_, err := os.Lstat(filepath.Join(unitDir, unit+".d", systemdDeviceDropInFileName))
		if err == nil || !errors.Is(err, fs.ErrNotExist) {
			granted = true
			break
		}
	}
	if !granted {
		return nil
	}
	if err := validateAgentUpdaterSupportsFlags(updaterPath, updaterflags.AddonDevices); err != nil {
		if errors.Is(err, errReleaseUpdaterFlagUnsupported) {
			return fmt.Errorf("%w: %s", ErrAddonDeviceWithdrawalNeedsUpdater, err.Error())
		}
		return err
	}
	cmd.set(updaterflags.AddonDevices, "")
	return nil
}

// deviceGrantUnit is the unit whose processes open the devices: the enabled
// service, or the bundled service an enabled timer starts.
func deviceGrantUnit(enable, timerService string) string {
	if strings.HasSuffix(enable, ".timer") {
		return timerService
	}
	return enable
}
