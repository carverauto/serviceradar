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
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"reflect"
	"strconv"
	"syscall"
	"testing"
)

// A timer add-on's devices are opened by the service the timer starts, so the
// grant goes on that service and not on the timer. Only that service's group
// may traverse the installed bundle.
func TestInstallAddonSystemdUnitsGrantsTimerDevicesToItsService(t *testing.T) {
	fixture := newDeviceInstallFixture(t, "tss")
	serviceUser, serviceGroup := currentTestIdentity(t)
	if other := groupOtherThanDefault(t, serviceUser, fixture.root); other != nil {
		serviceGroup = other
	}
	service := fmt.Sprintf("[Service]\nType=oneshot\nUser=%s\nGroup=%s\nExecStart=/bin/true\n", serviceUser.Username, serviceGroup.Name)
	units := map[string][]byte{
		"serviceradar-ref.timer":       []byte("[Timer]\nOnCalendar=hourly\nUnit=serviceradar-ref-run.service\n"),
		"serviceradar-ref-run.service": []byte(service),
	}
	if err := fixture.installBundle(t, "1.0.0", units, "serviceradar-ref.timer", []string{testTPMDevice}); err != nil {
		t.Fatalf("install: %v", err)
	}
	want := map[string][]string{
		"DevicePolicy": {"closed"}, "DeviceAllow": {"/dev/tpmrm0 rw"}, "BindPaths": {"-/dev/tpmrm0"}, "SupplementaryGroups": {"tss"},
	}
	if got := fixture.unitDeviceDirectives(t, "serviceradar-ref-run.service"); !reflect.DeepEqual(got, want) {
		t.Fatalf("service device drop-in = %v, want %v", got, want)
	}
	if got := fixture.unitDeviceDirectives(t, "serviceradar-ref.timer"); got != nil {
		t.Fatalf("timer got a device drop-in: %v", got)
	}
	info, err := os.Stat(filepath.Join(fixture.root, "privileged", "ref", addonVersionsDir, "1.0.0"))
	if err != nil {
		t.Fatal(err)
	}
	if got := info.Mode().Perm(); got != 0o750 {
		t.Fatalf("installed bundle dir mode = %v, want 0750: the service group may traverse it and others may not", got)
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		t.Fatalf("no ownership for the installed bundle dir")
	}
	if got := strconv.FormatUint(uint64(stat.Gid), 10); got != serviceGroup.Gid {
		t.Fatalf("installed bundle dir group = %s, want the service group %s", got, serviceGroup.Gid)
	}
}

// A bundle whose services run as root grants its directory to nobody else.
func TestRootServiceBundleIsOwnerOnly(t *testing.T) {
	fixture := newDeviceInstallFixture(t)
	if err := fixture.install(t, "1.0.0"); err != nil {
		t.Fatalf("install: %v", err)
	}
	info, err := os.Stat(filepath.Join(fixture.root, "privileged", "ref", addonVersionsDir, "1.0.0"))
	if err != nil {
		t.Fatal(err)
	}
	if got := info.Mode().Perm(); got != 0o700 {
		t.Fatalf("installed bundle dir mode = %v, want 0700 for a root service", got)
	}
}

// One directory group cannot serve services that run under different groups,
// so such a bundle is refused and nothing of it is installed.
func TestBundleWithServicesInDifferentGroupsIsRefused(t *testing.T) {
	fixture := newDeviceInstallFixture(t)
	_, serviceGroup := currentTestIdentity(t)
	if serviceGroup.Gid == "0" {
		t.Skip("needs a non-root primary group")
	}
	units := map[string][]byte{
		testDeviceUnit:                   []byte("[Service]\nGroup=" + serviceGroup.Gid + "\nExecStart=/bin/true\n"),
		"serviceradar-ref-other.service": []byte("[Service]\nGroup=0\nExecStart=/bin/true\n"),
	}
	err := fixture.installBundle(t, "1.0.0", units, testDeviceUnit, nil)
	if !errors.Is(err, ErrAddonSystemdServiceGroupsMixed) || !IsPermanentAddonInstallError(err) {
		t.Fatalf("install = %v, want a permanent mixed-group refusal", err)
	}
	if _, err := os.Stat(filepath.Join(fixture.root, "privileged", "ref", addonVersionsDir, "1.0.0")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("refused bundle left installed: %v", err)
	}
}

func currentTestIdentity(t *testing.T) (*user.User, *user.Group) {
	t.Helper()
	u, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	g, err := user.LookupGroupId(u.Gid)
	if err != nil {
		t.Fatal(err)
	}
	return u, g
}

// groupOtherThanDefault returns a group of u that a new directory under dir
// would not get by default, so an assertion on the group can fail.
func groupOtherThanDefault(t *testing.T, u *user.User, dir string) *user.Group {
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
		return nil
	}
	ids, err := u.GroupIds()
	if err != nil {
		return nil
	}
	for _, id := range ids {
		if id == strconv.FormatUint(uint64(stat.Gid), 10) {
			continue
		}
		if g, err := user.LookupGroupId(id); err == nil {
			return g
		}
	}
	return nil
}
