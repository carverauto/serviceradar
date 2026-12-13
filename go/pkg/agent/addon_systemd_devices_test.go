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
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/proto"
)

const (
	testDeviceUnit = "serviceradar-ref.service"
	testTPMDevice  = "/dev/tpmrm0"
	testPCSCSocket = "/run/pcscd/pcscd.comm"
)

type deviceInstallFixture struct {
	root      string
	unitDir   string
	host      systemHost
	resources agentaddon.Resources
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
	t.Setenv("SYSTEMCTL_UNIT_DIR", unitDir)
	host.groupExists = func(name string) (bool, error) {
		return slices.Contains(groups, name), nil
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
	names := make([]string, 0, len(units))
	for name := range units {
		names = append(names, name)
	}
	return f.installRequestedUnits(t, version, units, names, enable, devices)
}

// installRequestedUnits installs only the named units of a bundle.
func (f deviceInstallFixture) installRequestedUnits(t *testing.T, version string, units map[string][]byte, names []string, enable string, devices []string) error {
	t.Helper()
	artifact, sha, sig, key := createTestSignedAddonTarball(t, "serviceradar-ref", units)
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
		Resources:        f.resources,
	})
}

// deviceDirectives reads the device drop-in as systemd would: each [Service]
// directive's assignments in order. A missing drop-in yields nil.
func (f deviceInstallFixture) deviceDirectives(t *testing.T) map[string][]string {
	t.Helper()
	return f.unitDeviceDirectives(t, testDeviceUnit)
}

// unitDeviceDirectives parses the drop-in at the contractual path
// <unit>.d/51-serviceradar-devices.conf.
func (f deviceInstallFixture) unitDeviceDirectives(t *testing.T, unit string) map[string][]string {
	t.Helper()
	return f.dropInDirectives(t, unit, "51-serviceradar-devices.conf")
}

// dropInDirectives parses one of a unit's drop-ins. A directive outside
// [Service] is a failure: systemd would not apply it to the unit's processes.
func (f deviceInstallFixture) dropInDirectives(t *testing.T, unit, fileName string) map[string][]string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(f.unitDir, unit+".d", fileName))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		t.Fatal(err)
	}
	directives := map[string][]string{}
	section := ""
	for _, line := range strings.Split(string(raw), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			section = line
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok || section != "[Service]" {
			t.Fatalf("%s drop-in %s line %q is not a [Service] directive", unit, fileName, line)
		}
		directives[key] = append(directives[key], value)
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
				"DevicePolicy": {"closed"}, "DeviceAllow": {"/dev/tpmrm0 rw"}, "BindPaths": {"-/dev/tpmrm0"}, "SupplementaryGroups": {"tss"},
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
				"DevicePolicy": {"closed"}, "DeviceAllow": {"/dev/tpmrm0 rw"}, "BindPaths": {"-/dev/tpmrm0"}, "SupplementaryGroups": {"tss pcscd"},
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

// Every unit the updater installs carries a marker naming the add-on that
// installed it, in a file systemd does not load as configuration.
func TestInstalledUnitsCarryTheirOwner(t *testing.T) {
	fixture := newDeviceInstallFixture(t)
	if err := fixture.install(t, "1.0.0"); err != nil {
		t.Fatalf("install: %v", err)
	}
	dropIns := filepath.Join(fixture.unitDir, testDeviceUnit+".d")
	got, err := os.ReadFile(filepath.Join(dropIns, "serviceradar-addon-owner"))
	if err != nil || string(got) != "ref\n" {
		t.Fatalf("ownership marker = %q (%v), want it to name the add-on", got, err)
	}
	confs, err := filepath.Glob(filepath.Join(dropIns, "*.conf"))
	if err != nil || len(confs) != 0 {
		t.Fatalf("drop-ins systemd loads = %v (%v), want the marker not among them", confs, err)
	}
}

func TestInstallAddonSystemdUnitsRefusesUngrantableDevices(t *testing.T) {
	for name, device := range map[string]string{
		"device outside the allowlist":           "/dev/mem",
		"allowlisted path with a trailing space": testTPMDevice + " ",
	} {
		t.Run(name, func(t *testing.T) {
			fixture := newDeviceInstallFixture(t, "tss")
			err := fixture.install(t, "1.0.0", testTPMDevice, device)
			if !errors.Is(err, ErrAddonDeviceNotAllowed) || !IsPermanentAddonInstallError(err) {
				t.Fatalf("install = %v, want a permanent device-not-allowed refusal", err)
			}
			if _, statErr := os.Stat(filepath.Join(fixture.unitDir, testDeviceUnit)); !errors.Is(statErr, os.ErrNotExist) {
				t.Fatalf("unit was installed despite the refusal: %v", statErr)
			}
		})
	}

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

// The grant follows the unit systemd actually starts: when a drop-in already
// on the host points the timer at another bundled service, the install is
// refused rather than granting the service the bundle names.
func TestTimerRetargetedOnTheHostIsRefused(t *testing.T) {
	fixture := newDeviceInstallFixture(t, "tss")
	override := filepath.Join(fixture.unitDir, "serviceradar-ref.timer.d")
	if err := os.MkdirAll(override, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(override, "override.conf"), []byte("[Timer]\nUnit=serviceradar-ref-other.service\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	units := map[string][]byte{
		"serviceradar-ref.timer":         []byte("[Timer]\nOnCalendar=hourly\n"),
		"serviceradar-ref.service":       []byte("[Service]\nType=oneshot\nExecStart=/bin/true\n"),
		"serviceradar-ref-other.service": []byte("[Service]\nType=oneshot\nExecStart=/bin/true\n"),
	}
	err := fixture.installBundle(t, "1.0.0", units, "serviceradar-ref.timer", []string{testTPMDevice})
	if !errors.Is(err, ErrAddonSystemdTimerTargetMismatch) || !IsPermanentAddonInstallError(err) {
		t.Fatalf("install = %v, want a permanent timer-target refusal", err)
	}
	for unit := range units {
		if got := fixture.unitDeviceDirectives(t, unit); got != nil {
			t.Fatalf("%s was granted devices: %v", unit, got)
		}
		if _, err := os.Stat(filepath.Join(fixture.unitDir, unit)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("%s left installed after the refusal: %v", unit, err)
		}
	}
	if _, err := os.Stat(filepath.Join(fixture.root, "privileged", "ref", addonVersionsDir, "1.0.0")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("refused bundle left installed: %v", err)
	}
}

// Only a device grant needs the timer's effective target: a timer that grants
// nothing installs even when a host drop-in points it elsewhere.
func TestDeviceFreeTimerIgnoresHostRetarget(t *testing.T) {
	fixture := newDeviceInstallFixture(t)
	override := filepath.Join(fixture.unitDir, "serviceradar-ref.timer.d")
	if err := os.MkdirAll(override, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(override, "override.conf"), []byte("[Timer]\nUnit=serviceradar-ref-other.service\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	units := map[string][]byte{
		"serviceradar-ref.timer":         []byte("[Timer]\nOnCalendar=hourly\n"),
		"serviceradar-ref.service":       []byte("[Service]\nType=oneshot\nExecStart=/bin/true\n"),
		"serviceradar-ref-other.service": []byte("[Service]\nType=oneshot\nExecStart=/bin/true\n"),
	}
	if err := fixture.installBundle(t, "1.0.0", units, "serviceradar-ref.timer", nil); err != nil {
		t.Fatalf("install = %v, want success for a timer that grants no device", err)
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

// A timer that moves to another bundled service, and stops declaring devices,
// leaves no grant on the service it used to start.
func TestInstallAddonSystemdUnitsWithdrawsDevicesFromAFormerTimerTarget(t *testing.T) {
	fixture := newDeviceInstallFixture(t, "tss")
	bundle := func(target string) map[string][]byte {
		return map[string][]byte{
			"serviceradar-ref.timer":     []byte("[Timer]\nOnCalendar=hourly\nUnit=" + target + "\n"),
			"serviceradar-ref-a.service": []byte("[Service]\nType=oneshot\nExecStart=/bin/true\n"),
			"serviceradar-ref-b.service": []byte("[Service]\nType=oneshot\nExecStart=/bin/true\n"),
		}
	}
	if err := fixture.installBundle(t, "1.0.0", bundle("serviceradar-ref-a.service"), "serviceradar-ref.timer", []string{testTPMDevice}); err != nil {
		t.Fatalf("install 1.0.0: %v", err)
	}
	if fixture.unitDeviceDirectives(t, "serviceradar-ref-a.service") == nil {
		t.Fatal("1.0.0 did not grant its timer's service")
	}
	if err := fixture.installBundle(t, "2.0.0", bundle("serviceradar-ref-b.service"), "serviceradar-ref.timer", nil); err != nil {
		t.Fatalf("install 2.0.0: %v", err)
	}
	for _, unit := range []string{"serviceradar-ref-a.service", "serviceradar-ref-b.service"} {
		if got := fixture.unitDeviceDirectives(t, unit); got != nil {
			t.Fatalf("%s kept a device drop-in after the withdrawal: %v", unit, got)
		}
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

// A device refusal stops being reported once the assignment no longer asks for
// it: when the add-on is disabled, or corrected to a compiled-in capability.
func TestDeviceRefusalClearsWhenTheAssignmentChanges(t *testing.T) {
	corrections := map[string]func(*proto.AddonAssignmentConfig){
		"disabled": func(a *proto.AddonAssignmentConfig) { a.Enabled = false },
		"config toggle": func(a *proto.AddonAssignmentConfig) {
			a.Supervision = addonSupervisionConfigToggle
			a.Devices = nil
		},
	}
	for name, correct := range corrections {
		t.Run(name, func(t *testing.T) {
			srv, _ := statusServer(t, 200)
			pl := newDeliveryTestPushLoop(t)
			assignment := sidecar404Assignment("ref", srv.URL)
			assignment.Devices = []string{testTPMDevice}
			_, _ = pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{assignment})
			if _, ok := pl.addonDeliveryFailureSnapshot()["ref"]; !ok {
				t.Fatal("the device refusal was not recorded")
			}

			correct(assignment)
			_, _ = pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{assignment})
			if failure, ok := pl.addonDeliveryFailureSnapshot()["ref"]; ok {
				t.Fatalf("obsolete refusal still reported: %+v", failure)
			}
		})
	}
}

// A local override that pins one field keeps the pushed device declaration, so
// it cannot launch the add-on without the grant or its systemd requirement.
func TestLocalAddonOverrideKeepsPushedDevices(t *testing.T) {
	path := filepath.Join(t.TempDir(), addonLocalOverrideFile)
	if err := os.WriteFile(path, []byte(`{"addons":[{"addon_id":"ref","enabled":true}]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	pushed := []*proto.AddonAssignmentConfig{{AddonId: "ref", Enabled: false, Devices: []string{testTPMDevice}}}

	got, err := applyLocalAddonOverrides(pushed, path)
	if err != nil {
		t.Fatalf("apply overrides: %v", err)
	}
	if len(got) != 1 || !got[0].GetEnabled() || !reflect.DeepEqual(got[0].GetDevices(), []string{testTPMDevice}) {
		t.Fatalf("override result = %v, want the pushed devices kept and the add-on enabled", got)
	}
}

// The activation record keeps the installed grant, so an assignment that
// declares different devices for the same artifact is not current and is
// reinstalled, adding or withdrawing the drop-in.
func TestSystemdActivationIsCurrentOnlyForTheInstalledDevices(t *testing.T) {
	cases := map[string]struct {
		installed, declared []string
		current             bool
	}{
		"withdrawn":           {installed: []string{testTPMDevice}, current: false},
		"added":               {declared: []string{testTPMDevice}, current: false},
		"unchanged":           {installed: []string{testTPMDevice}, declared: []string{testTPMDevice}, current: true},
		"reordered":           {installed: []string{testTPMDevice, testPCSCSocket}, declared: []string{testPCSCSocket, testTPMDevice}, current: true},
		"none on either side": {current: true},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			if err := writeAddonSystemdActivationMetadata(dir, addonSystemdActivationMetadata{
				AddonID: "ref", Version: "1.0.0", BinaryName: "serviceradar-ref", ArtifactSHA256: "ab",
				Units: []string{testDeviceUnit}, Enable: testDeviceUnit, Devices: tc.installed,
			}); err != nil {
				t.Fatal(err)
			}
			got := systemdAddonActivationCurrent(dir, "1.0.0", "serviceradar-ref", "ab", "", "", []string{testDeviceUnit}, tc.declared)
			if got != tc.current {
				t.Fatalf("activation current = %v, want %v", got, tc.current)
			}
		})
	}
}

// A record written before devices were recorded has no grant, so an install
// that declares none stays current and is not reinstalled.
func TestSystemdActivationRecordWithoutDevicesFieldHasNoGrant(t *testing.T) {
	dir := t.TempDir()
	legacy := `{"addon_id":"ref","version":"1.0.0","binary_name":"serviceradar-ref","artifact_sha256":"ab","units":["` + testDeviceUnit + `"]}`
	if err := os.WriteFile(filepath.Join(dir, addonSystemdActivationMetaFile), []byte(legacy), 0o600); err != nil {
		t.Fatal(err)
	}
	if !systemdAddonActivationCurrent(dir, "1.0.0", "serviceradar-ref", "ab", "", "", []string{testDeviceUnit}, nil) {
		t.Fatal("a legacy record must stay current for an add-on that declares no devices")
	}
	if systemdAddonActivationCurrent(dir, "1.0.0", "serviceradar-ref", "ab", "", "", []string{testDeviceUnit}, []string{testTPMDevice}) {
		t.Fatal("a legacy record must not be current for an add-on that now declares a device")
	}
}

// Pinning the pushed artifact reference keeps the gateway download request,
// while pointing at another artifact drops it.
func TestLocalAddonOverrideKeepsDownloadRequestForThePushedArtifact(t *testing.T) {
	base := &proto.AddonAssignmentConfig{
		AddonId: "ref", ArtifactObjectKey: "addons/ref/1.0.0.tar.gz", ArtifactSha256: "abcd",
		DownloadUrl: "https://gateway.example.com/artifact", DownloadToken: "token",
	}
	cases := map[string]struct {
		override localAddonAssignment
		keep     bool
	}{
		"same reference":   {localAddonAssignment{AddonID: "ref", ArtifactObjectKey: "addons/ref/1.0.0.tar.gz", ArtifactSha256: "ABCD"}, true},
		"other object key": {localAddonAssignment{AddonID: "ref", ArtifactObjectKey: "addons/ref/dev.tar.gz"}, false},
		"other digest":     {localAddonAssignment{AddonID: "ref", ArtifactSha256: "ef01"}, false},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			got := tc.override.mergeOnto(base)
			wantURL, wantToken := "", ""
			if tc.keep {
				wantURL, wantToken = base.GetDownloadUrl(), base.GetDownloadToken()
			}
			if got.GetDownloadUrl() != wantURL || got.GetDownloadToken() != wantToken {
				t.Fatalf("download request = (%q, %q), want (%q, %q)", got.GetDownloadUrl(), got.GetDownloadToken(), wantURL, wantToken)
			}
		})
	}
}

// An install that may change the device grant first drops the record of the
// previous one, so a failed install cannot leave a record that matches a later
// assignment while the host still carries a different grant.
func TestFailedSystemdInstallLeavesNoActivationRecord(t *testing.T) {
	const version = "1.1.0"
	runtimeRoot := t.TempDir()
	addonDir := filepath.Join(resolveAddonArtifactRoot(runtimeRoot), "ref")
	versionDir := filepath.Join(addonDir, addonVersionsDir, version)
	if err := os.MkdirAll(versionDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(versionDir, testDeviceUnit), []byte("[Unit]\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := switchAddonCurrentSymlink(addonDir, filepath.Join(addonVersionsDir, version)); err != nil {
		t.Fatal(err)
	}
	sha := sha256Hex([]byte("ref-1.1.0"))
	if err := writeAddonSystemdActivationMetadata(versionDir, addonSystemdActivationMetadata{
		AddonID: "ref", Version: version, BinaryName: "serviceradar-ref",
		ArtifactSHA256: sha, Units: []string{testDeviceUnit}, Enable: testDeviceUnit,
	}); err != nil {
		t.Fatal(err)
	}

	failInstall := func(context.Context, AddonSystemdInstallRequest) error { return errTestUpdaterFailed }
	err := newSystemdAddonPushLoop(t).reconcileStagedSystemdUnits(
		context.Background(),
		&proto.AddonAssignmentConfig{AddonId: "ref", Version: version, ArtifactSha256: sha, Devices: []string{testTPMDevice}},
		addonSupervisionSystemdService,
		runtimeRoot,
		filepath.Join(addonVersionsDir, version),
		failInstall,
	)
	if err == nil {
		t.Fatal("reconcile succeeded with a failing updater")
	}
	if systemdAddonActivationCurrent(versionDir, version, "serviceradar-ref", sha, "", "", []string{testDeviceUnit}, nil) {
		t.Fatal("the previous activation record survived a failed install that changed the grant")
	}
}

// A refused same-version replacement leaves the installed artifact in place,
// whether the device grant or the timer target is refused, so the running unit
// never executes the refused binary.
func TestRefusedSameVersionReplacementKeepsTheInstalledArtifact(t *testing.T) {
	const timer = "serviceradar-ref.timer"
	service := []byte("[Service]\nExecStart=/bin/true\n")
	cases := map[string]struct {
		installed   map[string][]byte
		replacement map[string][]byte
		enable      string
		devices     []string
		want        error
	}{
		"missing required group": {
			installed:   map[string][]byte{testDeviceUnit: service},
			replacement: map[string][]byte{testDeviceUnit: service},
			enable:      testDeviceUnit,
			devices:     []string{testTPMDevice},
			want:        ErrAddonDeviceGroupMissing,
		},
		"unbundled timer target": {
			installed: map[string][]byte{
				timer:          []byte("[Timer]\nOnCalendar=hourly\n"),
				testDeviceUnit: service,
			},
			replacement: map[string][]byte{
				timer:          []byte("[Timer]\nOnCalendar=hourly\nUnit=serviceradar-ref-elsewhere.service\n"),
				testDeviceUnit: service,
			},
			enable:  timer,
			devices: []string{testPCSCSocket},
			want:    ErrAddonSystemdEnableNotListed,
		},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			fixture := newDeviceInstallFixture(t)
			install := func(units map[string][]byte, binary string, devices []string) error {
				files := map[string][]byte{"serviceradar-ref": []byte(binary)}
				names := make([]string, 0, len(units))
				for unit, data := range units {
					files[unit] = data
					names = append(names, unit)
				}
				artifact, sha, sig, key := createTestSignedAddonTarball(t, "serviceradar-ref", files)
				return fixture.host.installUnits(context.Background(), AddonSystemdInstallRequest{
					RuntimeRoot:      fixture.root,
					PrivilegedRoot:   filepath.Join(fixture.root, "privileged"),
					AddonID:          "ref",
					Version:          "1.0.0",
					BinaryName:       "serviceradar-ref",
					ArtifactPath:     artifact,
					ArtifactSHA256:   sha,
					Signature:        sig,
					SigningPublicKey: key,
					Units:            names,
					Enable:           tc.enable,
					Devices:          devices,
				})
			}

			const installed = "#!/bin/sh\necho installed\n"
			if err := install(tc.installed, installed, nil); err != nil {
				t.Fatalf("install: %v", err)
			}
			if err := install(tc.replacement, "#!/bin/sh\necho replacement\n", tc.devices); !errors.Is(err, tc.want) {
				t.Fatalf("replacement = %v, want %v", err, tc.want)
			}
			got, err := os.ReadFile(filepath.Join(fixture.root, "privileged", "ref", addonCurrentLink, "serviceradar-ref"))
			if err != nil {
				t.Fatal(err)
			}
			if string(got) != installed {
				t.Fatalf("current binary = %q, want the installed one kept", got)
			}
		})
	}
}

// The replacement is checked while it is still unpublished: when its last
// check refuses it, the installed tree at that moment still serves the
// installed binary, so a timer firing then cannot run the refused one.
func TestRefusedReplacementIsNeverPublished(t *testing.T) {
	fixture := newDeviceInstallFixture(t)
	privRoot := filepath.Join(fixture.root, "privileged")
	observed := filepath.Join(t.TempDir(), "observed")
	setcap := filepath.Join(t.TempDir(), "setcap")
	script := "#!/bin/sh\ncat '" + filepath.Join(privRoot, "ref", addonCurrentLink, "serviceradar-ref") + "' > '" + observed + "'\nexit 1\n"
	if err := os.WriteFile(setcap, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	fixture.host.setcapPath = setcap

	install := func(binary string, capabilities []string) error {
		unit := []byte("[Service]\nExecStart=/bin/true\n")
		artifact, sha, sig, key := createTestSignedAddonTarball(t, "serviceradar-ref", map[string][]byte{
			testDeviceUnit:     unit,
			"serviceradar-ref": []byte(binary),
		})
		return fixture.host.installUnits(context.Background(), AddonSystemdInstallRequest{
			RuntimeRoot:      fixture.root,
			PrivilegedRoot:   privRoot,
			AddonID:          "ref",
			Version:          "1.0.0",
			BinaryName:       "serviceradar-ref",
			ArtifactPath:     artifact,
			ArtifactSHA256:   sha,
			Signature:        sig,
			SigningPublicKey: key,
			Units:            []string{testDeviceUnit},
			Enable:           testDeviceUnit,
			Capabilities:     capabilities,
		})
	}

	const installed = "#!/bin/sh\necho installed\n"
	if err := install(installed, nil); err != nil {
		t.Fatalf("install: %v", err)
	}
	if err := install("#!/bin/sh\necho replacement\n", []string{"cap_net_raw"}); err == nil {
		t.Fatal("replacement installed despite a failing setcap")
	}
	got, err := os.ReadFile(observed)
	if err != nil {
		t.Fatalf("setcap did not run: %v", err)
	}
	if string(got) != installed {
		t.Fatalf("current binary while the replacement was refused = %q, want the installed one", got)
	}
}

// A request the updater refuses on its own terms is refused before the
// candidate is prepared, so its binary is never extracted, granted file
// capabilities, or published.
func TestInvalidInstallRequestIsRefusedBeforePreparation(t *testing.T) {
	cases := map[string]struct {
		edit func(*AddonSystemdInstallRequest)
		want error
	}{
		"resource slice": {
			edit: func(r *AddonSystemdInstallRequest) { r.Resources = agentaddon.Resources{Slice: "workers"} },
			want: ErrAddonSystemdSliceUnsafe,
		},
		"state snapshot path": {
			edit: func(r *AddonSystemdInstallRequest) { r.StateSnapshotPath = filepath.Join(t.TempDir(), "state.json") },
			want: ErrAddonUnsafePath,
		},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			fixture := newDeviceInstallFixture(t)
			invoked := filepath.Join(t.TempDir(), "invoked")
			setcap := filepath.Join(t.TempDir(), "setcap")
			if err := os.WriteFile(setcap, []byte("#!/bin/sh\ntouch '"+invoked+"'\n"), 0o755); err != nil {
				t.Fatal(err)
			}
			fixture.host.setcapPath = setcap

			artifact, sha, sig, key := createTestSignedAddonTarball(t, "serviceradar-ref", map[string][]byte{
				testDeviceUnit: []byte("[Service]\nExecStart=/bin/true\n"),
			})
			req := AddonSystemdInstallRequest{
				RuntimeRoot:      fixture.root,
				PrivilegedRoot:   filepath.Join(fixture.root, "privileged"),
				AddonID:          "ref",
				Version:          "1.0.0",
				BinaryName:       "serviceradar-ref",
				ArtifactPath:     artifact,
				ArtifactSHA256:   sha,
				Signature:        sig,
				SigningPublicKey: key,
				Units:            []string{testDeviceUnit},
				Enable:           testDeviceUnit,
				Capabilities:     []string{"cap_net_raw"},
			}
			tc.edit(&req)
			if err := fixture.host.installUnits(context.Background(), req); !errors.Is(err, tc.want) {
				t.Fatalf("install = %v, want %v", err, tc.want)
			}
			if _, err := os.Stat(invoked); err == nil {
				t.Fatal("the candidate was prepared before the request was refused")
			}
			if _, err := os.Lstat(filepath.Join(fixture.root, "privileged", "ref", addonVersionsDir, "1.0.0")); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("the candidate was published: %v", err)
			}
		})
	}
}

// Restaging the same version stages exactly the new bundle: a unit the
// replacement dropped is gone, so discovery does not offer the updater a unit
// the verified bundle no longer contains.
func TestSameVersionRestagingDropsRemovedUnits(t *testing.T) {
	var payload []byte
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(payload)
	}))
	defer srv.Close()

	root := t.TempDir()
	stage := func(files map[string][]byte) {
		t.Helper()
		payload = makeAddonTarGz(t, files)
		a := &proto.AddonAssignmentConfig{
			AddonId:           "ref",
			Version:           "1.0.0",
			ArtifactObjectKey: "addons/ref/linux-amd64.tar.gz",
			ArtifactSha256:    sha256Hex(payload),
			BinaryPath:        "/opt/serviceradar/addons/ref/serviceradar-ref",
			DownloadUrl:       srv.URL,
			Supervision:       addonSupervisionSystemdService,
		}
		if _, err := stageAddonArtifactWithClient(context.Background(), nil, srv.Client(), root, a, ""); err != nil {
			t.Fatalf("stage: %v", err)
		}
	}
	const auxiliary = "serviceradar-ref-aux.service"
	binary := []byte("#!/bin/sh\nexit 0\n")
	stage(map[string][]byte{"serviceradar-ref": binary, testDeviceUnit: []byte("[Service]\n"), auxiliary: []byte("[Service]\n")})
	stage(map[string][]byte{"serviceradar-ref": binary, testDeviceUnit: []byte("[Service]\nExecStart=/bin/true\n")})

	current := filepath.Join(root, "ref", addonCurrentLink)
	if _, err := os.Stat(filepath.Join(current, testDeviceUnit)); err != nil {
		t.Fatalf("kept unit missing: %v", err)
	}
	if _, err := os.Stat(filepath.Join(current, auxiliary)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("dropped unit still staged: %v", err)
	}
}

// A staging directory an earlier agent overlaid with a rebuild keeps the unit
// the rebuild dropped beside a receipt for the new archive. A receipt from that
// earlier format is not trusted, so the archive is staged again once and
// discovery sees only the units it ships.
func TestOverlaidLegacyStagingIsRestaged(t *testing.T) {
	const obsolete = "serviceradar-ref-old.service"
	payload := makeAddonTarGz(t, map[string][]byte{
		"serviceradar-ref": []byte("#!/bin/sh\nexit 0\n"),
		testDeviceUnit:     []byte("[Service]\nExecStart=/bin/true\n"),
	})
	fetches := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		fetches++
		_, _ = w.Write(payload)
	}))
	defer srv.Close()

	root := t.TempDir()
	a := &proto.AddonAssignmentConfig{
		AddonId:           "ref",
		Version:           "1.0.0",
		ArtifactObjectKey: "addons/ref/linux-amd64.tar.gz",
		ArtifactSha256:    sha256Hex(payload),
		BinaryPath:        "/opt/serviceradar/addons/ref/serviceradar-ref",
		DownloadUrl:       srv.URL,
		Supervision:       addonSupervisionSystemdService,
	}
	stage := func() {
		t.Helper()
		if _, err := stageAddonArtifactWithClient(context.Background(), nil, srv.Client(), root, a, ""); err != nil {
			t.Fatalf("stage: %v", err)
		}
	}
	stage()
	stage()
	if fetches != 1 {
		t.Fatalf("fetches for a consistent staging = %d, want 1", fetches)
	}

	current := filepath.Join(root, "ref", addonCurrentLink)
	receiptPath := filepath.Join(current, addonStageMetaFile)
	raw, err := os.ReadFile(receiptPath)
	if err != nil {
		t.Fatal(err)
	}
	var receipt map[string]any
	if err := json.Unmarshal(raw, &receipt); err != nil {
		t.Fatal(err)
	}
	delete(receipt, "format")
	legacy, err := json.Marshal(receipt)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(receiptPath, legacy, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(current, obsolete), []byte("[Service]\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	stage()
	stage()
	if fetches != 2 {
		t.Fatalf("fetches after a legacy receipt = %d, want the archive fetched again exactly once", fetches)
	}
	units, err := readStagedSystemdUnits(current)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{testDeviceUnit}; !slices.Equal(units, want) {
		t.Fatalf("staged units = %v, want %v", units, want)
	}
}

// Per-file staging keeps its cache across the receipt change, but its directory
// is not trusted for systemd unit discovery: switching the same artifact to
// systemd stages it again whole, so a unit the archive does not ship is gone.
func TestPerFileStagingIsRestagedForSystemd(t *testing.T) {
	const obsolete = "serviceradar-ref-old.service"
	payload := makeAddonTarGz(t, map[string][]byte{
		"serviceradar-ref": []byte("#!/bin/sh\nexit 0\n"),
		testDeviceUnit:     []byte("[Service]\nExecStart=/bin/true\n"),
	})
	fetches := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		fetches++
		_, _ = w.Write(payload)
	}))
	defer srv.Close()

	root := t.TempDir()
	a := &proto.AddonAssignmentConfig{
		AddonId:           "ref",
		Version:           "1.0.0",
		ArtifactObjectKey: "addons/ref/linux-amd64.tar.gz",
		ArtifactSha256:    sha256Hex(payload),
		BinaryPath:        "/opt/serviceradar/addons/ref/serviceradar-ref",
		DownloadUrl:       srv.URL,
		Supervision:       addonSupervisionAgentSidecar,
	}
	stage := func() {
		t.Helper()
		if _, err := stageAddonArtifactWithClient(context.Background(), nil, srv.Client(), root, a, ""); err != nil {
			t.Fatalf("stage: %v", err)
		}
	}
	stage()
	current := filepath.Join(root, "ref", addonCurrentLink)
	if err := os.WriteFile(filepath.Join(current, obsolete), []byte("[Service]\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	stage()
	if fetches != 1 {
		t.Fatalf("fetches for an unchanged sidecar = %d, want 1", fetches)
	}

	a.Supervision = addonSupervisionSystemdService
	stage()
	stage()
	if fetches != 2 {
		t.Fatalf("fetches after switching to systemd = %d, want the archive fetched again exactly once", fetches)
	}
	units, err := readStagedSystemdUnits(current)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{testDeviceUnit}; !slices.Equal(units, want) {
		t.Fatalf("staged units = %v, want %v", units, want)
	}
}

// A same-version per-file replacement that fails part way leaves no receipt
// behind, so restoring the systemd assignment fetches its archive again rather
// than trusting a directory the failed overlay already changed.
func TestInterruptedOverlayInvalidatesSystemdReceipt(t *testing.T) {
	original := makeAddonTarGz(t, map[string][]byte{
		"serviceradar-ref": []byte("#!/bin/sh\nexit 0\n"),
		testDeviceUnit:     []byte("[Service]\nExecStart=/bin/true\n"),
	})
	broken := makeAddonTarGz(t, map[string][]byte{"README": []byte("no executable\n")})
	served := original
	fetches := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		fetches++
		_, _ = w.Write(served)
	}))
	defer srv.Close()

	root := t.TempDir()
	a := &proto.AddonAssignmentConfig{
		AddonId:           "ref",
		Version:           "1.0.0",
		ArtifactObjectKey: "addons/ref/linux-amd64.tar.gz",
		ArtifactSha256:    sha256Hex(original),
		BinaryPath:        "/opt/serviceradar/addons/ref/serviceradar-ref",
		DownloadUrl:       srv.URL,
		Supervision:       addonSupervisionSystemdService,
	}
	if _, err := stageAddonArtifactWithClient(context.Background(), nil, srv.Client(), root, a, ""); err != nil {
		t.Fatalf("stage: %v", err)
	}

	served = broken
	a.Supervision = addonSupervisionAgentSidecar
	a.ArtifactSha256 = sha256Hex(broken)
	if _, err := stageAddonArtifactWithClient(context.Background(), nil, srv.Client(), root, a, ""); !errors.Is(err, ErrAddonTarballBinaryMissing) {
		t.Fatalf("stage broken replacement = %v, want a missing-binary failure", err)
	}

	served = original
	a.Supervision = addonSupervisionSystemdService
	a.ArtifactSha256 = sha256Hex(original)
	if _, err := stageAddonArtifactWithClient(context.Background(), nil, srv.Client(), root, a, ""); err != nil {
		t.Fatalf("restage original: %v", err)
	}
	if fetches != 3 {
		t.Fatalf("fetches = %d, want the original archive fetched again after the failed overlay", fetches)
	}
	retained, err := os.ReadFile(StagedAddonArtifactPath(filepath.Join(root, "ref", addonCurrentLink)))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(retained, original) {
		t.Fatal("retained archive is not the original release")
	}
}

// A same-version replacement that fails after publication puts back both the
// installed binary and its device grant.
func TestFailedSameVersionActivationRestoresBinaryAndGrant(t *testing.T) {
	fixture := newDeviceInstallFixture(t, "tss")
	scratch := t.TempDir()
	failRestart := filepath.Join(scratch, "fail-restart")
	observedBinary := filepath.Join(scratch, "observed-binary")
	observedGrant := filepath.Join(scratch, "observed-grant")
	currentBinary := filepath.Join(fixture.root, "privileged", "ref", addonCurrentLink, "serviceradar-ref")
	dropIn := filepath.Join(fixture.unitDir, testDeviceUnit+".d", systemdDeviceDropInFileName)
	systemctl := filepath.Join(scratch, "systemctl")
	script := "#!/bin/sh\ncase \"$1\" in\n" +
		"  restart) if [ -e '" + failRestart + "' ]; then\n" +
		"    cp '" + currentBinary + "' '" + observedBinary + "'\n" +
		"    if [ -e '" + dropIn + "' ]; then echo present; else echo absent; fi > '" + observedGrant + "'\n" +
		"    echo 'fixture refused restart' >&2; exit 42\n" +
		"  fi ;;\n" +
		"  show) printf 'ActiveState=active\\nSubState=running\\nResult=success\\n' ;;\nesac\nexit 0\n"
	if err := os.WriteFile(systemctl, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	fixture.host.systemctlPath = systemctl

	install := func(binary string, devices ...string) error {
		artifact, sha, sig, key := createTestSignedAddonTarball(t, "serviceradar-ref", map[string][]byte{
			testDeviceUnit:     []byte("[Service]\nExecStart=/bin/true\n"),
			"serviceradar-ref": []byte(binary),
		})
		return fixture.host.installUnits(context.Background(), AddonSystemdInstallRequest{
			RuntimeRoot:      fixture.root,
			PrivilegedRoot:   filepath.Join(fixture.root, "privileged"),
			AddonID:          "ref",
			Version:          "1.0.0",
			BinaryName:       "serviceradar-ref",
			ArtifactPath:     artifact,
			ArtifactSHA256:   sha,
			Signature:        sig,
			SigningPublicKey: key,
			Units:            []string{testDeviceUnit},
			Enable:           testDeviceUnit,
			Devices:          devices,
		})
	}

	const installed = "#!/bin/sh\necho installed\n"
	if err := install(installed, testTPMDevice); err != nil {
		t.Fatalf("install: %v", err)
	}
	if err := os.WriteFile(failRestart, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	const replacement = "#!/bin/sh\necho replacement\n"
	if err := install(replacement); err == nil || !strings.Contains(err.Error(), "fixture refused restart") {
		t.Fatalf("replacement = %v, want the restart refusal", err)
	}
	if got, err := os.ReadFile(observedBinary); err != nil || string(got) != replacement {
		t.Fatalf("binary at restart = %q (%v), want the replacement", got, err)
	}
	if got, err := os.ReadFile(observedGrant); err != nil || strings.TrimSpace(string(got)) != "absent" {
		t.Fatalf("device grant at restart = %q (%v), want it withdrawn", got, err)
	}

	got, err := os.ReadFile(currentBinary)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != installed {
		t.Fatalf("current binary = %q, want the installed one restored", got)
	}
	want := map[string][]string{
		"DevicePolicy":        {"closed"},
		"DeviceAllow":         {testTPMDevice + " rw"},
		"BindPaths":           {"-" + testTPMDevice},
		"SupplementaryGroups": {"tss"},
	}
	if got := fixture.deviceDirectives(t); !reflect.DeepEqual(got, want) {
		t.Fatalf("device grant after rollback = %v, want %v", got, want)
	}
}

var (
	errGroupDatabaseUnavailable = errors.New("group database unavailable")
	errTestUpdaterFailed        = errors.New("updater failed")
)

// A group lookup that fails, rather than reporting the group unknown, is
// retried: it neither refuses the TPM permanently nor grants PC/SC without
// the group.
func TestDeviceGroupLookupFailureIsRetryable(t *testing.T) {
	for _, device := range []string{testTPMDevice, testPCSCSocket} {
		t.Run(device, func(t *testing.T) {
			fixture := newDeviceInstallFixture(t)
			fixture.host.groupExists = func(string) (bool, error) { return false, errGroupDatabaseUnavailable }
			err := fixture.install(t, "1.0.0", device)
			if !errors.Is(err, errGroupDatabaseUnavailable) || IsPermanentAddonInstallError(err) {
				t.Fatalf("install = %v, want a retryable lookup failure", err)
			}
			if got := fixture.deviceDirectives(t); got != nil {
				t.Fatalf("device drop-in written despite the failed lookup: %v", got)
			}
		})
	}
}

// A timer that is neither started now nor granted devices is installed without
// resolving its target, as before device grants existed.
func TestTimerWithoutDevicesDoesNotNeedABundledTarget(t *testing.T) {
	fixture := newDeviceInstallFixture(t)
	units := map[string][]byte{
		"serviceradar-ref.timer": []byte("[Timer]\nOnCalendar=hourly\nUnit=serviceradar-ref-elsewhere.service\n"),
	}
	if err := fixture.installBundle(t, "1.0.0", units, "serviceradar-ref.timer", nil); err != nil {
		t.Fatalf("install: %v", err)
	}
	if err := fixture.installBundle(t, "1.0.1", units, "serviceradar-ref.timer", []string{testPCSCSocket}); !errors.Is(err, ErrAddonSystemdEnableNotListed) {
		t.Fatalf("install with devices = %v, want the unbundled timer target refused", err)
	}
}
