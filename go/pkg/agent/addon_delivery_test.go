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
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

const (
	testOldConfigVersion = "old-version"
	testNewConfigVersion = "new-version"
)

// Static test errors (err113: tests must not construct dynamic errors inline).
var (
	errTestPermanentDelivery = errors.New("boom")
	errTestTransientDelivery = errors.New("dial tcp: connection refused")
)

// newDeliveryTestPushLoop builds a PushLoop with a real (temp-dir) add-on manager and a
// logger, suitable for exercising applyConfigResponse/applyAddonAssignments end to end.
func newDeliveryTestPushLoop(t *testing.T) *PushLoop {
	t.Helper()

	server := &Server{
		config: &ServerConfig{AgentID: "agent-test"},
		addonManager: agentaddon.NewManager(agentaddon.Config{
			RuntimeDir: filepath.Join(t.TempDir(), "addons"),
		}),
	}

	pl := newTestPushLoop(t, server, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)

	return pl
}

// statusServer returns an httptest server that always responds with the given HTTP status.
func statusServer(t *testing.T, status int) (*httptest.Server, *int64) {
	t.Helper()

	var hits int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		atomic.AddInt64(&hits, 1)
		w.WriteHeader(status)
	}))
	t.Cleanup(srv.Close)

	return srv, &hits
}

const (
	unavailableSidecarVersion = "1.0.0"
	testAddonSignature        = "c2ln"
)

func sidecar404Assignment(addonID, downloadURL string) *proto.AddonAssignmentConfig {
	return &proto.AddonAssignmentConfig{
		AddonId:           addonID,
		Enabled:           true,
		Version:           unavailableSidecarVersion,
		Delivery:          addonDeliveryPushedArtifact,
		Supervision:       addonSupervisionAgentSidecar,
		ArtifactObjectKey: "native-addons/" + addonID + "/1.0.0/linux/amd64/addon.tar.gz",
		ArtifactSha256:    sha256Hex([]byte("artifact-bytes")),
		BinaryPath:        "/var/lib/serviceradar/agent/addons/" + addonID + "/current/serviceradar-" + addonID,
		DownloadUrl:       downloadURL,
		DownloadToken:     "tok",
	}
}

// A permanent (404) add-on artifact delivery failure must NOT wedge the config-version
// ack — the live ns05 bug. The agent records the failure and acks the version so every
// other config section stops being re-applied every poll.
func TestApplyConfigResponseAcksVersionWhenAddonDownload404s(t *testing.T) {
	srv, hits := statusServer(t, http.StatusNotFound)
	pl := newDeliveryTestPushLoop(t)
	pl.setConfigVersion(testOldConfigVersion)

	ok := pl.applyConfigResponse(context.Background(), &proto.AgentConfigResponse{
		ConfigVersion: testNewConfigVersion,
		Addons:        []*proto.AddonAssignmentConfig{sidecar404Assignment("netprobe", srv.URL)},
	}, "poll")

	if !ok {
		t.Fatal("applyConfigResponse() = false, want true: a permanent 404 must not block the ack")
	}
	if got := pl.getConfigVersion(); got != testNewConfigVersion {
		t.Fatalf("config version = %q, want %s (the ack must proceed)", got, testNewConfigVersion)
	}
	if atomic.LoadInt64(hits) == 0 {
		t.Fatal("expected the gateway artifact endpoint to be hit at least once")
	}

	// The failure is recorded so it can be surfaced as per-add-on status.
	failures := pl.addonDeliveryFailureSnapshot()
	if _, ok := failures["netprobe"]; !ok {
		t.Fatalf("expected a recorded delivery failure for netprobe, got %v", failures)
	}
}

// A permanent 404 add-on failure surfaces as an unhealthy `addon:<id>` status entry so the
// control plane shows the failure instead of the add-on silently vanishing.
func TestAddonDeliveryFailureSurfacesAsStatus(t *testing.T) {
	srv, _ := statusServer(t, http.StatusNotFound)
	pl := newDeliveryTestPushLoop(t)

	// A permanent 404 must NOT block the config ack: applyAddonAssignments reports a
	// permanent (non-deferring) disposition while recording the failure for status
	// surfacing, so the section is visible on the ack without wedging the version.
	disposition, err := pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{
		sidecar404Assignment("netprobe", srv.URL),
	})
	if disposition != addonDeliveryPermanentFailure || err == nil {
		t.Fatalf("applyAddonAssignments() = %v (%v), want a reported permanent failure that does not defer the ack", disposition, err)
	}
	if _, ok := pl.addonDeliveryFailureSnapshot()["netprobe"]; !ok {
		t.Fatal("expected a recorded delivery failure for netprobe")
	}
}

// On a system that runs only signed add-ons, an unsigned one is refused before
// anything is downloaded and its status says why. Neither a path to a program
// already on the host nor a signature without an artifact gets around that.
func TestUnsignedAddonIsRefusedWhereSignaturesAreRequired(t *testing.T) {
	for name, tc := range map[string]struct {
		requireSigned bool
		change        func(*proto.AddonAssignmentConfig)
		refused       bool
	}{
		"unsigned":                  {true, func(*proto.AddonAssignmentConfig) {}, true},
		"unsigned without artifact": {true, func(a *proto.AddonAssignmentConfig) { a.ArtifactObjectKey = "" }, true},
		"signature without artifact": {true, func(a *proto.AddonAssignmentConfig) {
			a.ArtifactObjectKey, a.ArtifactSignature = "", testAddonSignature
		}, true},
		"signature with blank artifact": {true, func(a *proto.AddonAssignmentConfig) {
			a.ArtifactObjectKey, a.ArtifactSignature = "  ", testAddonSignature
		}, true},
		"signed, manifest spelling": {true, func(a *proto.AddonAssignmentConfig) {
			a.Delivery, a.ArtifactSignature = "pushed-artifact", testAddonSignature
		}, true},
		"signed, padded delivery": {true, func(a *proto.AddonAssignmentConfig) {
			a.Delivery, a.ArtifactSignature = " pushed_artifact ", testAddonSignature
		}, true},
		"signed, unknown delivery": {true, func(a *proto.AddonAssignmentConfig) { a.Delivery, a.ArtifactSignature = "sideload", testAddonSignature }, true},
		"signed":                   {true, func(a *proto.AddonAssignmentConfig) { a.ArtifactSignature = testAddonSignature }, false},
		"signature not required":   {false, func(*proto.AddonAssignmentConfig) {}, false},
	} {
		t.Run(name, func(t *testing.T) {
			srv, hits := statusServer(t, http.StatusNotFound)
			pl := newDeliveryTestPushLoop(t)
			pl.addonHost.requireSigned = tc.requireSigned
			assignment := sidecar404Assignment("ref", srv.URL)
			tc.change(assignment)

			disposition, _ := pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{assignment})
			if disposition != addonDeliveryPermanentFailure {
				t.Fatalf("disposition = %v, want a permanent failure", disposition)
			}
			if downloaded := atomic.LoadInt64(hits) > 0; downloaded == tc.refused {
				t.Fatalf("artifact requested = %v, want %v", downloaded, !tc.refused)
			}
			if running := pl.server.addonManager.Status(); len(running) != 0 {
				t.Fatalf("add-on was handed to the supervisor: %+v", running)
			}
			statuses := pl.addonDeliveryFailureStatuses(nil)
			if len(statuses) != 1 {
				t.Fatalf("got %d failure statuses, want 1", len(statuses))
			}
			if got := strings.Contains(statuses[0].GetLastError(), errAddonUnsignedRefused.Error()); got != tc.refused {
				t.Fatalf("last_error %q, want refusal reported = %v", statuses[0].GetLastError(), tc.refused)
			}
		})
	}
}

// Correcting what made an unsigned add-on refused takes effect at once instead of
// waiting out the delivery backoff.
func TestCorrectedUnsignedAddonIsRetriedWithoutBackoff(t *testing.T) {
	for name, tc := range map[string]struct {
		correct func(*proto.AddonAssignmentConfig)
		want    error
	}{
		"signature added":      {func(a *proto.AddonAssignmentConfig) { a.ArtifactSignature = testAddonSignature }, ErrAddonArtifactDownloadFailed},
		"os_package delivery":  {func(a *proto.AddonAssignmentConfig) { a.Delivery = addonDeliveryOSPackage }, nil},
		"compiled_in delivery": {func(a *proto.AddonAssignmentConfig) { a.Delivery = addonDeliveryCompiledIn }, nil},
	} {
		t.Run(name, func(t *testing.T) {
			srv, _ := statusServer(t, http.StatusNotFound)
			pl := newDeliveryTestPushLoop(t)
			pl.addonHost.requireSigned = true
			assignment := sidecar404Assignment("ref", srv.URL)
			now := time.Now()

			if _, _, err := pl.deliverAddonArtifact(context.Background(), assignment, assignment.GetDelivery(), now); !errors.Is(err, errAddonUnsignedRefused) {
				t.Fatalf("unsigned delivery err = %v, want %v", err, errAddonUnsignedRefused)
			}
			tc.correct(assignment)
			if _, _, err := pl.deliverAddonArtifact(context.Background(), assignment, assignment.GetDelivery(), now); !errors.Is(err, tc.want) {
				t.Fatalf("corrected delivery err = %v, want %v", err, tc.want)
			}
		})
	}
}

// Refusing an unsigned pushed update must not stop a version that is already running;
// the running status is annotated with the failed candidate's version and refusal reason.
func TestUnsignedUpdateKeepsRunningAddonVersionWhenSignaturesAreRequired(t *testing.T) {
	srv, hits := statusServer(t, http.StatusNotFound)
	addons := &recordingAddonManager{}
	pl := newTestPushLoop(t, &Server{
		config:       &ServerConfig{AgentID: "agent-test"},
		addonManager: addons,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)
	pl.addonHost.requireSigned = true

	const candidateVersion = "2.0.0"

	runningSpec := agentaddon.Spec{
		ID:         "ref",
		Version:    unavailableSidecarVersion,
		BinaryPath: "/var/lib/serviceradar/agent/addons/ref/versions/1.0.0/serviceradar-ref",
	}
	pl.rememberAddonSpec(runningSpec)

	unsignedUpdate := sidecar404Assignment("ref", srv.URL)
	unsignedUpdate.Version = candidateVersion

	disposition, _ := pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{unsignedUpdate})
	if disposition != addonDeliveryPermanentFailure {
		t.Fatalf("disposition = %v, want permanent failure", disposition)
	}
	if atomic.LoadInt64(hits) != 0 {
		t.Fatalf("artifact requested %d times, want 0 (must refuse before download)", atomic.LoadInt64(hits))
	}
	if len(addons.applied) != 1 || addons.applied[0].Version != unavailableSidecarVersion || addons.applied[0].BinaryPath != runningSpec.BinaryPath {
		t.Fatalf("applied specs = %+v, want previously running 1.0.0 spec kept", addons.applied)
	}

	existing := []*proto.SidecarStatus{{
		Name:    "addon:ref",
		State:   string(agentaddon.StateRunning),
		Version: unavailableSidecarVersion,
	}}
	if extra := pl.addonDeliveryFailureStatuses(existing); len(extra) != 0 {
		t.Fatalf("expected no duplicate status entry for running add-on, got %+v", extra)
	}
	if existing[0].GetState() != string(agentaddon.StateRunning) || existing[0].GetVersion() != unavailableSidecarVersion {
		t.Fatalf("running status was altered: %+v", existing[0])
	}
	if existing[0].GetDesiredVersion() != candidateVersion || !strings.Contains(existing[0].GetApplyError(), errAddonUnsignedRefused.Error()) {
		t.Fatalf("running status missing unsigned refusal annotation: %+v", existing[0])
	}
}

// On a system that requires signatures, an addons.local.json entry naming only
// binary_path defaults to pushed_artifact and is refused; adding delivery=os_package
// takes effect immediately on the next reconcile without waiting out delivery backoff.
func TestLocalAddonOverrideRequiresOSPackageWhenSignaturesAreRequired(t *testing.T) {
	dir := t.TempDir()
	overridePath := filepath.Join(dir, addonLocalOverrideFile)
	binaryPath := "/usr/local/lib/serviceradar/bin/serviceradar-local-addon"

	unsignedOverride := fmt.Sprintf(`{"addons":[{"addon_id":"local","version":"0.1.0","binary_path":%q}]}`, binaryPath)
	if err := os.WriteFile(overridePath, []byte(unsignedOverride), 0o600); err != nil {
		t.Fatalf("write unsigned local override: %v", err)
	}

	addons := &recordingAddonManager{}
	pl := newTestPushLoop(t, &Server{
		config:       &ServerConfig{AgentID: "agent-test"},
		configDir:    dir,
		addonManager: addons,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)
	pl.addonHost.requireSigned = true

	disposition, _ := pl.applyAddonAssignments(context.Background(), nil)
	if disposition != addonDeliveryPermanentFailure {
		t.Fatalf("unsigned local override disposition = %v, want permanent failure", disposition)
	}
	if len(addons.applied) != 0 {
		t.Fatalf("unsigned local override was applied: %+v", addons.applied)
	}
	statuses := pl.addonDeliveryFailureStatuses(nil)
	if len(statuses) != 1 || statuses[0].GetState() != string(agentaddon.StateUnhealthy) || !strings.Contains(statuses[0].GetLastError(), errAddonUnsignedRefused.Error()) {
		t.Fatalf("unsigned local override failure statuses = %+v, want unhealthy refusal", statuses)
	}

	osPackageOverride := fmt.Sprintf(`{"addons":[{"addon_id":"local","version":"0.1.0","binary_path":%q,"delivery":"os_package"}]}`, binaryPath)
	if err := os.WriteFile(overridePath, []byte(osPackageOverride), 0o600); err != nil {
		t.Fatalf("write os_package local override: %v", err)
	}

	disposition, err := pl.applyAddonAssignments(context.Background(), nil)
	if disposition != addonDeliverySucceeded || err != nil {
		t.Fatalf("os_package local override disposition = %v (%v), want immediate success without backoff", disposition, err)
	}
	if len(addons.applied) != 1 || addons.applied[0].ID != "local" || addons.applied[0].BinaryPath != binaryPath {
		t.Fatalf("os_package local override applied specs = %+v, want local binary", addons.applied)
	}
	if statuses := pl.addonDeliveryFailureStatuses(nil); len(statuses) != 0 {
		t.Fatalf("expected failure status cleared after os_package override, got %+v", statuses)
	}
}

// The status helper emits an unhealthy entry carrying the failure reason.
func TestAddonDeliveryFailureStatusesEmitsUnhealthy(t *testing.T) {
	srv, _ := statusServer(t, http.StatusNotFound)
	pl := newDeliveryTestPushLoop(t)

	_, _ = pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{
		sidecar404Assignment("rdp", srv.URL),
	})

	statuses := pl.addonDeliveryFailureStatuses(nil)
	if len(statuses) != 1 {
		t.Fatalf("expected 1 delivery-failure status, got %d (%v)", len(statuses), statuses)
	}
	if statuses[0].GetName() != "addon:rdp" {
		t.Fatalf("status name = %q, want addon:rdp", statuses[0].GetName())
	}
	if statuses[0].GetState() != string(agentaddon.StateUnhealthy) {
		t.Fatalf("status state = %q, want %s", statuses[0].GetState(), agentaddon.StateUnhealthy)
	}
	if statuses[0].GetLastError() == "" {
		t.Fatal("expected the failure reason in last_error")
	}

	// An add-on with a real status entry already present is not duplicated as a failure,
	// and the running entry is annotated with the failed candidate's desired_version and apply_error.
	existing := []*proto.SidecarStatus{{Name: "addon:rdp", State: string(agentaddon.StateRunning), Version: "0.9.0"}}
	if got := pl.addonDeliveryFailureStatuses(existing); len(got) != 0 {
		t.Fatalf("expected no duplicate failure status when a real status exists, got %v", got)
	}
	if existing[0].GetVersion() != "0.9.0" || existing[0].GetState() != string(agentaddon.StateRunning) {
		t.Fatalf("existing running entry was overwritten: %+v", existing[0])
	}
	if existing[0].GetDesiredVersion() != unavailableSidecarVersion || existing[0].GetApplyError() == "" || existing[0].GetApplyDisposition() != configSectionDispositionPermanent || existing[0].GetApplyObservedAt() == 0 {
		t.Fatalf("existing entry was not annotated with candidate failure details: %+v", existing[0])
	}
}

// A refused reinstall of the running version, such as a changed device grant,
// keeps the running state and reports the outstanding failure until it clears.
func TestAddonDeliveryFailureAnnotatesTheRunningSameVersion(t *testing.T) {
	srv, _ := statusServer(t, http.StatusOK)
	pl := newDeliveryTestPushLoop(t)
	assignment := sidecar404Assignment("ref", srv.URL)
	assignment.Devices = []string{testTPMDevice}
	_, _ = pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{assignment})

	existing := []*proto.SidecarStatus{{Name: "addon:ref", State: string(agentaddon.StateRunning), Version: assignment.GetVersion()}}
	if got := pl.addonDeliveryFailureStatuses(existing); len(got) != 0 {
		t.Fatalf("expected no duplicate failure status, got %v", got)
	}
	if existing[0].GetState() != string(agentaddon.StateRunning) || existing[0].GetVersion() != assignment.GetVersion() {
		t.Fatalf("running entry was overwritten: %+v", existing[0])
	}
	if existing[0].GetDesiredVersion() != assignment.GetVersion() ||
		!strings.Contains(existing[0].GetApplyError(), ErrAddonDevicesNeedSystemd.Error()) ||
		existing[0].GetApplyDisposition() != configSectionDispositionPermanent ||
		existing[0].GetApplyObservedAt() == 0 {
		t.Fatalf("running entry was not annotated with the refusal: %+v", existing[0])
	}

	pl.clearAddonDeliveryFailure("ref")
	cleared := []*proto.SidecarStatus{{Name: "addon:ref", State: string(agentaddon.StateRunning), Version: assignment.GetVersion()}}
	_ = pl.addonDeliveryFailureStatuses(cleared)
	if cleared[0].GetApplyError() != "" || cleared[0].GetDesiredVersion() != "" {
		t.Fatalf("cleared failure still reported: %+v", cleared[0])
	}
}

// Backoff: a permanently-404ing artifact is not re-downloaded on every poll. The same
// (addon, version, sha, config) is hit once, then suppressed inside the backoff window.
func TestAddonDeliveryBackoffSuppressesRapidRedownload(t *testing.T) {
	srv, hits := statusServer(t, http.StatusNotFound)
	pl := newDeliveryTestPushLoop(t)
	assignment := sidecar404Assignment("netprobe", srv.URL)

	// First poll: hits the gateway, records the permanent failure.
	_, _ = pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{assignment})
	afterFirst := atomic.LoadInt64(hits)
	if afterFirst == 0 {
		t.Fatal("expected the first poll to hit the gateway")
	}

	// Several more polls inside the backoff window must NOT re-download.
	for i := 0; i < 5; i++ {
		_, _ = pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{assignment})
	}
	if got := atomic.LoadInt64(hits); got != afterFirst {
		t.Fatalf("gateway hits = %d, want %d: backoff must suppress re-download of the same broken artifact", got, afterFirst)
	}

	// Every poll still acked the config (a permanent disposition never defers).
	if disposition, _ := pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{assignment}); disposition == addonDeliveryTransientFailure {
		t.Fatal("a backed-off permanent failure must still let the ack proceed")
	}
}

// A changed assignment (new version / sha / config) resets the backoff and is retried
// immediately — the operator re-pushing the add-on must not be throttled.
func TestAddonDeliveryBackoffResetsOnAssignmentChange(t *testing.T) {
	srv, hits := statusServer(t, http.StatusNotFound)
	pl := newDeliveryTestPushLoop(t)

	v1 := sidecar404Assignment("netprobe", srv.URL)
	_, _ = pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{v1})
	afterV1 := atomic.LoadInt64(hits)

	// Inside the backoff window but with a NEW version+sha: must retry (hit the gateway).
	v2 := sidecar404Assignment("netprobe", srv.URL)
	v2.Version = "1.0.1"
	v2.ArtifactSha256 = sha256Hex([]byte("different-artifact-bytes"))
	_, _ = pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{v2})

	if got := atomic.LoadInt64(hits); got <= afterV1 {
		t.Fatalf("gateway hits = %d, want > %d: a changed assignment must reset backoff", got, afterV1)
	}
}

// Recovery: once the backoff window elapses, the next reconcile re-attempts delivery (it
// must not permanently give up), so an artifact that later becomes available installs.
func TestAddonDeliveryRetriesAfterBackoffWindow(t *testing.T) {
	srv, hits := statusServer(t, http.StatusNotFound)
	pl := newDeliveryTestPushLoop(t)
	assignment := sidecar404Assignment("netprobe", srv.URL)

	now := time.Now()
	// First attempt fails permanently (404) and is recorded at `now`.
	if _, disp, err := pl.deliverAddonArtifact(context.Background(), assignment, addonDeliveryPushedArtifact, now); disp != addonDeliveryPermanentFailure || err == nil {
		t.Fatalf("first attempt disposition=%d err=%v, want permanent failure", disp, err)
	}
	afterFirst := atomic.LoadInt64(hits)

	// Still inside the window: suppressed (no new hit).
	if _, _, err := pl.deliverAddonArtifact(context.Background(), assignment, addonDeliveryPushedArtifact, now.Add(time.Minute)); !errors.Is(err, errAddonDeliveryBackoff) {
		t.Fatalf("within window err=%v, want errAddonDeliveryBackoff", err)
	}
	if got := atomic.LoadInt64(hits); got != afterFirst {
		t.Fatalf("gateway hits = %d, want %d (suppressed within backoff)", got, afterFirst)
	}

	// Past the window: the artifact is re-fetched (proving the agent did not give up). It
	// still 404s here, but the gateway IS hit again, so a now-available object would install.
	if _, _, err := pl.deliverAddonArtifact(context.Background(), assignment, addonDeliveryPushedArtifact, now.Add(addonDeliveryFailureBackoff+time.Second)); errors.Is(err, errAddonDeliveryBackoff) {
		t.Fatal("past the backoff window the delivery must be retried, not suppressed")
	}
	if got := atomic.LoadInt64(hits); got <= afterFirst {
		t.Fatalf("gateway hits = %d, want > %d: a retry past the window must re-fetch the artifact", got, afterFirst)
	}
}

// A successful delivery clears any recorded failure (so a later failure is reported fresh
// and not suppressed by a stale backoff).
func TestAddonDeliverySuccessClearsRecordedFailure(t *testing.T) {
	pl := newDeliveryTestPushLoop(t)
	a := &proto.AddonAssignmentConfig{AddonId: "compiled", Version: "1.0.0"}

	// Seed a recorded failure outside the backoff window, then a delivery with no
	// artifact reference (nothing to stage -> success) must clear it (and not be
	// suppressed, since we are past the backoff window).
	pl.recordAddonDeliveryFailure(a, errTestPermanentDelivery, time.Now().Add(-addonDeliveryFailureBackoff-time.Minute))
	if _, disp, err := pl.deliverAddonArtifact(context.Background(), a, "compiled_in", time.Now()); err != nil || disp != addonDeliverySucceeded {
		t.Fatalf("deliver disp=%d err=%v, want success (no artifact to stage)", disp, err)
	}
	if failures := pl.addonDeliveryFailureSnapshot(); len(failures) != 0 {
		t.Fatalf("expected the recorded failure to be cleared on success, got %v", failures)
	}
}

// A TRANSIENT failure (5xx gateway response) defers the ack so delivery is retried
// promptly, and is NOT backed off.
func TestApplyConfigResponseDefersAndDoesNotBackoffOnTransient5xx(t *testing.T) {
	srv, hits := statusServer(t, http.StatusBadGateway)
	pl := newDeliveryTestPushLoop(t)
	pl.setConfigVersion(testOldConfigVersion)
	assignment := sidecar404Assignment("netprobe", srv.URL)

	ok := pl.applyConfigResponse(context.Background(), &proto.AgentConfigResponse{
		ConfigVersion: testNewConfigVersion,
		Addons:        []*proto.AddonAssignmentConfig{assignment},
	}, "poll")

	if ok {
		t.Fatal("applyConfigResponse() = true, want false: a transient 5xx must defer the ack")
	}
	if got := pl.getConfigVersion(); got != testOldConfigVersion {
		t.Fatalf("config version = %q, want %s (deferred)", got, testOldConfigVersion)
	}
	// A transient failure is not recorded as a permanent failure...
	if failures := pl.addonDeliveryFailureSnapshot(); len(failures) != 0 {
		t.Fatalf("transient failure must not be recorded as permanent, got %v", failures)
	}
	// ...and is not backed off, so the next poll retries immediately.
	afterFirst := atomic.LoadInt64(hits)
	_, _ = pl.applyAddonAssignments(context.Background(), []*proto.AddonAssignmentConfig{assignment})
	if got := atomic.LoadInt64(hits); got <= afterFirst {
		t.Fatalf("gateway hits = %d, want > %d: a transient failure must not be backed off", got, afterFirst)
	}
}

func TestClassifyAddonDeliveryError(t *testing.T) {
	tests := []struct {
		name string
		err  error
		want addonDeliveryDisposition
	}{
		{"nil", nil, addonDeliverySucceeded},
		{"incomplete", ErrAddonArtifactIncomplete, addonDeliveryPermanentFailure},
		{"hash mismatch", ErrAddonArtifactHashMismatch, addonDeliveryPermanentFailure},
		{"signature invalid", ErrAddonSignatureInvalid, addonDeliveryPermanentFailure},
		{"unsafe path", ErrAddonUnsafePath, addonDeliveryPermanentFailure},
		{"tarball unsafe", ErrAddonTarballUnsafe, addonDeliveryPermanentFailure},
		{"tarball too large", ErrAddonTarballTooLarge, addonDeliveryPermanentFailure},
		{"tarball binary missing", ErrAddonTarballBinaryMissing, addonDeliveryPermanentFailure},
		{"runtime config ambiguous", ErrAddonRuntimeConfigAmbiguous, addonDeliveryPermanentFailure},
		{"object store unavailable", ErrAddonObjectStoreUnavailable, addonDeliveryTransientFailure},
		{
			"download 404",
			&gatewayArtifactStatusError{sentinel: ErrAddonArtifactDownloadFailed, statusCode: http.StatusNotFound},
			addonDeliveryPermanentFailure,
		},
		{
			"download 403",
			&gatewayArtifactStatusError{sentinel: ErrAddonArtifactDownloadFailed, statusCode: http.StatusForbidden},
			addonDeliveryPermanentFailure,
		},
		{
			"download 502",
			&gatewayArtifactStatusError{sentinel: ErrAddonArtifactDownloadFailed, statusCode: http.StatusBadGateway},
			addonDeliveryTransientFailure,
		},
		{
			"download 500",
			&gatewayArtifactStatusError{sentinel: ErrAddonArtifactDownloadFailed, statusCode: http.StatusInternalServerError},
			addonDeliveryTransientFailure,
		},
		{"download no status", ErrAddonArtifactDownloadFailed, addonDeliveryTransientFailure},
		{"wrapped 404", fmt.Errorf("download addon artifact via gateway: %w", &gatewayArtifactStatusError{sentinel: ErrAddonArtifactDownloadFailed, statusCode: http.StatusNotFound}), addonDeliveryPermanentFailure},
		{"connectivity", errTestTransientDelivery, addonDeliveryTransientFailure},
		{"context canceled", context.Canceled, addonDeliveryTransientFailure},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := classifyAddonDeliveryError(tc.err); got != tc.want {
				t.Fatalf("classifyAddonDeliveryError(%v) = %d, want %d", tc.err, got, tc.want)
			}
		})
	}
}

// The gateway status error keeps errors.Is matching its sentinel while exposing the code.
func TestGatewayArtifactStatusErrorUnwrap(t *testing.T) {
	err := &gatewayArtifactStatusError{sentinel: ErrAddonArtifactDownloadFailed, statusCode: http.StatusNotFound}
	if !errors.Is(err, ErrAddonArtifactDownloadFailed) {
		t.Fatal("expected errors.Is to match the wrapped sentinel")
	}
	code, ok := gatewayArtifactStatusCode(err)
	if !ok || code != http.StatusNotFound {
		t.Fatalf("gatewayArtifactStatusCode = (%d, %v), want (404, true)", code, ok)
	}
}
