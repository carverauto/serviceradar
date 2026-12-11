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
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/carverauto/serviceradar/proto"
)

const (
	testDeviceUnit = "serviceradar-ref.service"
	testTPMDevice  = "/dev/tpmrm0"
	testPCSCSocket = "/run/pcscd/pcscd.comm"
)

type deviceInstallFixture struct {
	root    string
	unitDir string
	host    systemHost
}

func newDeviceInstallFixture(t *testing.T, groups ...string) deviceInstallFixture {
	t.Helper()
	root := t.TempDir()
	unitDir := filepath.Join(root, "systemd")
	if err := os.MkdirAll(unitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	host := fixtureSystemHost(unitDir)
	host.systemctlPath = installMockSystemctl(t, t.TempDir())
	host.groupExists = func(name string) bool {
		for _, group := range groups {
			if group == name {
				return true
			}
		}
		return false
	}
	return deviceInstallFixture{root: root, unitDir: unitDir, host: host}
}

func (f deviceInstallFixture) install(t *testing.T, version string, devices ...string) error {
	t.Helper()
	units := map[string][]byte{testDeviceUnit: []byte("[Service]\nExecStart=/bin/true\n")}
	return f.installBundle(t, version, units, testDeviceUnit, devices)
}

func (f deviceInstallFixture) installBundle(t *testing.T, version string, units map[string][]byte, enable string, devices []string) error {
	t.Helper()
	artifact, sha, sig, key := createTestSignedAddonTarball(t, "serviceradar-ref", units)
	names := make([]string, 0, len(units))
	for name := range units {
		names = append(names, name)
	}
	return f.host.installUnits(context.Background(), AddonSystemdInstallRequest{
		RuntimeRoot:      f.root,
		PrivilegedRoot:   filepath.Join(f.root, "privileged"),
		AddonID:          "ref",
		Version:          version,
		BinaryName:       "serviceradar-ref",
		ArtifactPath:     artifact,
		ArtifactSHA256:   sha,
		Signature:        sig,
		SigningPublicKey: key,
		Units:            names,
		Enable:           enable,
		Devices:          devices,
	})
}

// deviceDirectives reads the device drop-in as systemd would: each directive's
// assignments in order. A missing drop-in yields nil.
func (f deviceInstallFixture) deviceDirectives(t *testing.T) map[string][]string {
	t.Helper()
	return f.unitDeviceDirectives(t, testDeviceUnit)
}

func (f deviceInstallFixture) unitDeviceDirectives(t *testing.T, unit string) map[string][]string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(f.unitDir, unit+".d", systemdDeviceDropInFileName))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		t.Fatal(err)
	}
	directives := map[string][]string{}
	for _, line := range strings.Split(string(raw), "\n") {
		key, value, ok := strings.Cut(line, "=")
		if ok && !strings.HasPrefix(line, "#") {
			directives[key] = append(directives[key], value)
		}
	}
	return directives
}

// The unit may open the declared devices and no other device node: under
// systemd's DevicePolicy=closed only DeviceAllow= entries (and the standard
// pseudo devices) are reachable.
func TestInstallAddonSystemdUnitsGrantsOnlyDeclaredDevices(t *testing.T) {
	cases := map[string]struct {
		groups  []string
		devices []string
		want    map[string][]string
	}{
		"TPM": {
			groups:  []string{"tss"},
			devices: []string{testTPMDevice},
			want: map[string][]string{
				"DevicePolicy": {"closed"}, "DeviceAllow": {"/dev/tpmrm0 rw"}, "SupplementaryGroups": {"tss"},
			},
		},
		"PC/SC on a host that does not gate the socket by group": {
			devices: []string{testPCSCSocket},
			want:    map[string][]string{"DevicePolicy": {"closed"}},
		},
		"both, declared twice": {
			groups:  []string{"pcscd", "tss"},
			devices: []string{testTPMDevice, testPCSCSocket, testTPMDevice},
			want: map[string][]string{
				"DevicePolicy": {"closed"}, "DeviceAllow": {"/dev/tpmrm0 rw"}, "SupplementaryGroups": {"tss pcscd"},
			},
		},
		"nothing declared": {groups: []string{"tss"}},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			fixture := newDeviceInstallFixture(t, tc.groups...)
			if err := fixture.install(t, "1.0.0", tc.devices...); err != nil {
				t.Fatalf("install: %v", err)
			}
			if got := fixture.deviceDirectives(t); !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("device drop-in = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestInstallAddonSystemdUnitsRefusesUngrantableDevices(t *testing.T) {
	t.Run("device outside the allowlist", func(t *testing.T) {
		fixture := newDeviceInstallFixture(t, "tss")
		err := fixture.install(t, "1.0.0", testTPMDevice, "/dev/mem")
		if !errors.Is(err, ErrAddonDeviceNotAllowed) || !IsPermanentAddonInstallError(err) {
			t.Fatalf("install = %v, want a permanent device-not-allowed refusal", err)
		}
		if _, statErr := os.Stat(filepath.Join(fixture.unitDir, testDeviceUnit)); !errors.Is(statErr, os.ErrNotExist) {
			t.Fatalf("unit was installed despite the refusal: %v", statErr)
		}
	})

	t.Run("device whose group the host lacks", func(t *testing.T) {
		fixture := newDeviceInstallFixture(t)
		err := fixture.install(t, "1.0.0", testTPMDevice)
		if !errors.Is(err, ErrAddonDeviceGroupMissing) || !IsPermanentAddonInstallError(err) {
			t.Fatalf("install = %v, want a permanent missing-group refusal", err)
		}
		if _, statErr := os.Stat(filepath.Join(fixture.unitDir, testDeviceUnit)); !errors.Is(statErr, os.ErrNotExist) {
			t.Fatalf("unit was left installed after the refusal: %v", statErr)
		}
		if got := fixture.deviceDirectives(t); got != nil {
			t.Fatalf("device drop-in left behind: %v", got)
		}
	})
}

// A timer add-on's devices are opened by the service the timer starts, so the
// grant goes on that service and not on the timer.
func TestInstallAddonSystemdUnitsGrantsTimerDevicesToItsService(t *testing.T) {
	fixture := newDeviceInstallFixture(t, "tss")
	units := map[string][]byte{
		"serviceradar-ref.timer":       []byte("[Timer]\nOnCalendar=hourly\nUnit=serviceradar-ref-run.service\n"),
		"serviceradar-ref-run.service": []byte("[Service]\nType=oneshot\nExecStart=/bin/true\n"),
	}
	if err := fixture.installBundle(t, "1.0.0", units, "serviceradar-ref.timer", []string{testTPMDevice}); err != nil {
		t.Fatalf("install: %v", err)
	}
	want := map[string][]string{
		"DevicePolicy": {"closed"}, "DeviceAllow": {"/dev/tpmrm0 rw"}, "SupplementaryGroups": {"tss"},
	}
	if got := fixture.unitDeviceDirectives(t, "serviceradar-ref-run.service"); !reflect.DeepEqual(got, want) {
		t.Fatalf("service device drop-in = %v, want %v", got, want)
	}
	if got := fixture.unitDeviceDirectives(t, "serviceradar-ref.timer"); got != nil {
		t.Fatalf("timer got a device drop-in: %v", got)
	}
}

// Withdrawing a device from the manifest withdraws the grant on the next install.
func TestInstallAddonSystemdUnitsWithdrawsDevicesTheManifestDrops(t *testing.T) {
	fixture := newDeviceInstallFixture(t, "tss")
	if err := fixture.install(t, "1.0.0", testTPMDevice); err != nil {
		t.Fatalf("install 1.0.0: %v", err)
	}
	if err := fixture.install(t, "2.0.0"); err != nil {
		t.Fatalf("install 2.0.0: %v", err)
	}
	if got := fixture.deviceDirectives(t); got != nil {
		t.Fatalf("device drop-in survived its withdrawal: %v", got)
	}
}

// Only a systemd unit can be granted a device, so a sidecar add-on that
// declares one is refused before its artifact is fetched.
func TestSidecarAddonDeclaringDevicesIsRefused(t *testing.T) {
	srv, hits := statusServer(t, 200)
	pl := newDeliveryTestPushLoop(t)
	assignment := sidecar404Assignment("ref", srv.URL)
	assignment.Devices = []string{testTPMDevice}

	_, _ = pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{assignment})

	failure, ok := pl.addonDeliveryFailureSnapshot()["ref"]
	if !ok || !strings.Contains(failure.reason, ErrAddonDevicesNeedSystemd.Error()) {
		t.Fatalf("recorded failure = %+v (present %v), want a device-needs-systemd refusal", failure, ok)
	}
	if n := atomic.LoadInt64(hits); n != 0 {
		t.Fatalf("artifact was fetched %d times for a refused add-on", n)
	}
}
