//go:build !windows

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
	"errors"
	"os"
	"os/user"
	"path/filepath"
	"reflect"
	"syscall"
	"testing"
)

const testSystemdRootUser = "root"

// A timer add-on's devices are opened by the service the timer starts, so the
// grant goes on that service and not on the timer.
func TestInstallAddonSystemdUnitsGrantsTimerDevicesToItsService(t *testing.T) {
	fixture := newDeviceInstallFixture(t, "tss")
	installTimerBundle(t, fixture, os.Getgid())
	want := map[string][]string{
		"DevicePolicy": {"closed"}, "DeviceAllow": {"/dev/tpmrm0 rw"}, "BindPaths": {"-/dev/tpmrm0"}, "SupplementaryGroups": {"tss"},
	}
	if got := fixture.unitDeviceDirectives(t, "serviceradar-ref-run.service"); !reflect.DeepEqual(got, want) {
		t.Fatalf("service device drop-in = %v, want %v", got, want)
	}
	if got := fixture.unitDeviceDirectives(t, "serviceradar-ref.timer"); got != nil {
		t.Fatalf("timer got a device drop-in: %v", got)
	}
}

// Only the group of the service a timer starts may traverse the installed
// bundle.
func TestTimerBundleBelongsToItsServiceGroup(t *testing.T) {
	fixture := newDeviceInstallFixture(t, "tss")
	serviceGID := groupOtherThanDefault(t, fixture.root)
	installTimerBundle(t, fixture, serviceGID)
	mode, gid := installedBundleAccess(t, fixture)
	if mode != 0o750 {
		t.Fatalf("installed bundle dir mode = %v, want 0750: the service group may traverse it and others may not", mode)
	}
	if gid != serviceGID {
		t.Fatalf("installed bundle dir group = %d, want the service group %d", gid, serviceGID)
	}
}

// installTimerBundle installs a timer add-on that declares the TPM and whose
// non-root service runs under serviceGID.
func installTimerBundle(t *testing.T, fixture deviceInstallFixture, serviceGID int) {
	t.Helper()
	fixture.host.serviceIdentity = inventedServiceIdentities(map[string]int{"ref-media": serviceGID})
	units := map[string][]byte{
		"serviceradar-ref.timer":       []byte("[Timer]\nOnCalendar=hourly\nUnit=serviceradar-ref-run.service\n"),
		"serviceradar-ref-run.service": []byte("[Service]\nType=oneshot\nUser=ref-svc\nGroup=ref-media\nExecStart=/bin/true\n"),
	}
	if err := fixture.installBundle(t, "1.0.0", units, "serviceradar-ref.timer", []string{testTPMDevice}); err != nil {
		t.Fatalf("install: %v", err)
	}
}

// A service launched as root grants its bundle to nobody else, whatever its
// Group=, so group members cannot run a root-launched binary outside the unit.
// Root services naming different groups are therefore not a conflict.
func TestRootServiceBundleIsOwnerOnly(t *testing.T) {
	cases := map[string]map[string][]byte{
		"no user": {
			testDeviceUnit: []byte("[Service]\nExecStart=/bin/true\n"),
		},
		"root user with a group": {
			testDeviceUnit: []byte("[Service]\nUser=root\nGroup=ref-media\nExecStart=/bin/true\n"),
		},
		"root services in different groups": {
			testDeviceUnit:                   []byte("[Service]\nGroup=ref-a\nExecStart=/bin/true\n"),
			"serviceradar-ref-other.service": []byte("[Service]\nGroup=ref-b\nExecStart=/bin/true\n"),
		},
	}
	for name, units := range cases {
		t.Run(name, func(t *testing.T) {
			fixture := newDeviceInstallFixture(t)
			if err := fixture.installBundle(t, "1.0.0", units, testDeviceUnit, nil); err != nil {
				t.Fatalf("install: %v", err)
			}
			if mode, _ := installedBundleAccess(t, fixture); mode != 0o700 {
				t.Fatalf("installed bundle dir mode = %v, want 0700 for a root service", mode)
			}
		})
	}
}

// One directory group cannot serve non-root services that run under different
// groups, so such a bundle is refused and nothing of it is installed.
func TestBundleWithServicesInDifferentGroupsIsRefused(t *testing.T) {
	fixture := newDeviceInstallFixture(t)
	fixture.host.serviceIdentity = inventedServiceIdentities(map[string]int{"ref-a": 60001, "ref-b": 60002})
	units := map[string][]byte{
		testDeviceUnit:                   []byte("[Service]\nUser=ref-a\nExecStart=/bin/true\n"),
		"serviceradar-ref-other.service": []byte("[Service]\nUser=ref-b\nExecStart=/bin/true\n"),
	}
	err := fixture.installBundle(t, "1.0.0", units, testDeviceUnit, nil)
	if !errors.Is(err, ErrAddonSystemdServiceIdentitiesMixed) || !IsPermanentAddonInstallError(err) {
		t.Fatalf("install = %v, want a permanent mixed-group refusal", err)
	}
	if _, err := os.Stat(filepath.Join(fixture.root, "privileged", "ref", addonVersionsDir, "1.0.0")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("refused bundle left installed: %v", err)
	}
}

// A root-launched service cannot share its bundle with a non-root companion:
// granting the companion's group would let its members run the root binary
// outside the unit, so the bundle is refused before it is published.
func TestBundleMixingRootAndNonRootServicesIsRefused(t *testing.T) {
	cases := map[string][]byte{
		"no user":   []byte("[Service]\nExecStart=/bin/true\n"),
		"root user": []byte("[Service]\nUser=root\nExecStart=/bin/true\n"),
	}
	for name, rootUnit := range cases {
		t.Run(name, func(t *testing.T) {
			fixture := newDeviceInstallFixture(t)
			resolveInvented := inventedServiceIdentities(map[string]int{"ref-svc": 60001})
			fixture.host.serviceIdentity = func(userName, groupName string) (int, bool, error) {
				if userName == testSystemdRootUser {
					return hostServiceIdentity(userName, groupName)
				}
				return resolveInvented(userName, groupName)
			}
			units := map[string][]byte{
				testDeviceUnit:                   rootUnit,
				"serviceradar-ref-other.service": []byte("[Service]\nUser=ref-svc\nExecStart=/bin/true\n"),
			}
			err := fixture.installBundle(t, "1.0.0", units, testDeviceUnit, nil)
			if !errors.Is(err, ErrAddonSystemdServiceIdentitiesMixed) || !IsPermanentAddonInstallError(err) {
				t.Fatalf("install = %v, want a permanent mixed-identity refusal", err)
			}
			if _, err := os.Stat(filepath.Join(fixture.root, "privileged", "ref", addonVersionsDir, "1.0.0")); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("refused bundle left installed: %v", err)
			}
		})
	}
}

// The bundle's group follows the identity each service runs under on this
// host: a drop-in the host keeps for a unit overrides the unit file's User=,
// and a service the request does not install still counts, since the group
// would reach its binary too.
func TestBundleAccessFollowsEffectiveServiceIdentities(t *testing.T) {
	const otherUnit = "serviceradar-ref-other.service"
	const bracketUnit = "serviceradar-ref[0].service"
	rootUnit := []byte("[Service]\nExecStart=/bin/true\n")
	nonRootUnit := []byte("[Service]\nUser=ref-a\nExecStart=/bin/true\n")
	cases := map[string]struct {
		units     map[string][]byte
		dropIns   map[string]string
		wantMixed bool
	}{
		"a drop-in makes the only service root": {
			units:   map[string][]byte{testDeviceUnit: nonRootUnit},
			dropIns: map[string]string{testDeviceUnit: "[Service]\nUser=\n"},
		},
		"a drop-in makes one of two services root": {
			units:     map[string][]byte{testDeviceUnit: nonRootUnit, otherUnit: nonRootUnit},
			dropIns:   map[string]string{otherUnit: "[Service]\nUser=root\n"},
			wantMixed: true,
		},
		"a bracketed service name uses its literal root override": {
			units:     map[string][]byte{testDeviceUnit: nonRootUnit, bracketUnit: nonRootUnit},
			dropIns:   map[string]string{bracketUnit: "[Service]\nUser=root\n"},
			wantMixed: true,
		},
		"a drop-in moves one of two services to another group": {
			units:     map[string][]byte{testDeviceUnit: nonRootUnit, otherUnit: nonRootUnit},
			dropIns:   map[string]string{otherUnit: "[Service]\nGroup=ref-b\n"},
			wantMixed: true,
		},
		"an unrequested bundled service is root": {
			units:     map[string][]byte{testDeviceUnit: nonRootUnit, otherUnit: rootUnit},
			wantMixed: true,
		},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			fixture := newDeviceInstallFixture(t)
			resolveInvented := inventedServiceIdentities(map[string]int{"ref-a": 60001, "ref-b": 60002})
			fixture.host.serviceIdentity = func(userName, groupName string) (int, bool, error) {
				if userName == testSystemdRootUser {
					return 0, true, nil
				}
				return resolveInvented(userName, groupName)
			}
			for unit, dropIn := range tc.dropIns {
				dir := filepath.Join(fixture.unitDir, unit+".d")
				if err := os.MkdirAll(dir, 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(dir, "90-site.conf"), []byte(dropIn), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			err := fixture.installRequestedUnits(t, "1.0.0", tc.units, []string{testDeviceUnit}, testDeviceUnit, nil)
			if tc.wantMixed {
				if !errors.Is(err, ErrAddonSystemdServiceIdentitiesMixed) || !IsPermanentAddonInstallError(err) {
					t.Fatalf("install = %v, want a permanent mixed-identity refusal", err)
				}
				return
			}
			if err != nil {
				t.Fatalf("install: %v", err)
			}
			if mode, _ := installedBundleAccess(t, fixture); mode != 0o700 {
				t.Fatalf("installed bundle dir mode = %v, want 0700 for a service the host runs as root", mode)
			}
		})
	}
}

// inventedServiceIdentities resolves invented non-root service identities: a
// service runs under its Group=, else a group named after its User=.
func inventedServiceIdentities(gids map[string]int) func(string, string) (int, bool, error) {
	return func(userName, groupName string) (int, bool, error) {
		name := groupName
		if name == "" {
			name = userName
		}
		gid, ok := gids[name]
		if !ok {
			return 0, false, user.UnknownGroupError(name)
		}
		return gid, false, nil
	}
}

func installedBundleAccess(t *testing.T, fixture deviceInstallFixture) (os.FileMode, int) {
	t.Helper()
	info, err := os.Stat(filepath.Join(fixture.root, "privileged", "ref", addonVersionsDir, "1.0.0"))
	if err != nil {
		t.Fatal(err)
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		t.Fatal("no ownership for the installed bundle dir")
	}
	return info.Mode().Perm(), int(stat.Gid)
}

// groupOtherThanDefault returns a group this process may assign that a new
// directory under dir would not get by default, so an assertion on the group
// can fail. It skips the test when the process has none.
func groupOtherThanDefault(t *testing.T, dir string) int {
	t.Helper()
	probe, err := os.MkdirTemp(dir, "probe-")
	if err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(probe)
	if err != nil {
		t.Fatal(err)
	}
	_ = os.Remove(probe)
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		t.Fatal("no ownership for a new directory")
	}
	if os.Geteuid() == 0 {
		return int(stat.Gid) + 1
	}
	gids, err := os.Getgroups()
	if err != nil {
		t.Fatal(err)
	}
	for _, gid := range gids {
		if gid != int(stat.Gid) {
			return gid
		}
	}
	t.Skip("this process may assign no group other than a new directory's default")
	return 0
}
