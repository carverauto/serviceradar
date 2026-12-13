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
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	agentnetprobe "github.com/carverauto/serviceradar/go/pkg/agent/netprobe"
	"github.com/carverauto/serviceradar/go/pkg/agent/sidecar"
	agentgateway "github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
	"github.com/rs/zerolog"
	"google.golang.org/grpc"
	goproto "google.golang.org/protobuf/proto"
)

var errTestSectionBoom = errors.New("section boom")

// testNetprobeAddonStatusName is the AddonStatus entry name of the netprobe add-on.
const testNetprobeAddonStatusName = "addon:" + testNetprobeAddonID

const (
	testCfgEscalated      = "cfg-escalated"
	testCfgV1             = "cfg-v1"
	testCfgV2             = "cfg-v2"
	testCfgV3             = "cfg-v3"
	testCfgV4             = "cfg-v4"
	testCfgV5             = "cfg-v5"
	testCfgVisibility     = "cfg-visibility"
	testArtifactSignature = "test-signature"
)

// icmpCheckCount reports how many ICMP checks the config apply installed — the
// observable proof that the check section (which runs AFTER the add-on and visibility
// sections) was still evaluated in the same cycle.
func icmpCheckCount(pl *PushLoop) int {
	pl.icmpMu.RLock()
	defer pl.icmpMu.RUnlock()

	return len(pl.icmpChecks)
}

func testICMPCheck() *proto.AgentCheckConfig {
	return &proto.AgentCheckConfig{
		CheckId:     "check-1",
		CheckType:   "icmp",
		Name:        "ping core",
		Target:      "192.0.2.10",
		Enabled:     true,
		IntervalSec: 30,
		TimeoutSec:  5,
	}
}

func TestApplyConfigResponseMissingPluginSectionRevokesPriorAssignmentsBeforeAck(t *testing.T) {
	tests := []struct {
		name       string
		configJSON []byte
	}{
		{name: "plugin section omitted", configJSON: []byte(`{}`)},
		{name: "legacy JSON malformed", configJSON: []byte(`{"plugins":`)},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			manager := newTestPluginManager(t)
			assignment := newTestProxmoxHostAuthorityAssignment(t, testConsoleAuthorityOptions())

			manager.mu.Lock()
			manager.streams[assignment.AssignmentID] = assignment
			manager.mu.Unlock()

			runCtx, executionID, err := manager.registerStreamingExecution(t.Context(), assignment)
			if err != nil {
				t.Fatalf("register streaming execution: %v", err)
			}
			defer manager.unregisterStreamingExecution(executionID)

			loop := newTestPushLoop(t, &Server{
				config:        &ServerConfig{AgentID: "agent-plugin-downgrade"},
				pluginManager: manager,
			}, nil, 30*time.Second, logger.NewTestLogger())
			loop.setConfigVersion("cfg-with-plugin")

			if !loop.applyConfigResponse(t.Context(), &proto.AgentConfigResponse{
				ConfigVersion: "cfg-without-plugin",
				ConfigJson:    tt.configJSON,
			}, "control") {
				t.Fatal("full config response was not committed")
			}

			select {
			case <-runCtx.Done():
			case <-time.After(time.Second):
				t.Fatal("removed plugin assignment did not cancel its active streaming execution")
			}

			manager.mu.RLock()
			remainingStreams := len(manager.streams)
			manager.mu.RUnlock()
			if remainingStreams != 0 {
				t.Fatalf("remaining plugin streams = %d, want 0", remainingStreams)
			}
			if got := loop.getConfigVersion(); got != "cfg-without-plugin" {
				t.Fatalf("committed config version = %q, want cfg-without-plugin", got)
			}
			if proofs := loop.buildConfigAck("cfg-without-plugin").GetAppliedPluginAssignments(); len(proofs) != 0 {
				t.Fatalf("config ack retained revoked assignment proofs: %#v", proofs)
			}
		})
	}
}

// Incident shape 1 (Bumblebee wedge, weeks of `Deferring config version update because
// Bumblebee config did not apply`): a TRANSIENT Bumblebee failure must defer the version
// commit so delivery retries — but the remaining sections in the same cycle must still
// be evaluated and applied.
func TestApplyConfigResponseBumblebeeTransientDefersWithoutSkippingLaterSections(t *testing.T) {
	dir := t.TempDir()
	pl := newTestPushLoop(t, &Server{
		config: &ServerConfig{
			AgentID: "agent-1",
			Bumblebee: &BumblebeeStatusConfig{
				CatalogPath: filepath.Join(dir, "catalog", "current"),
				ProfilePath: filepath.Join(dir, "profile", "runtime.json"),
				TmpDir:      filepath.Join(dir, "tmp"),
			},
		},
	}, nil, 30*time.Second, logger.NewTestLogger())
	pl.setConfigVersion(testOldConfigVersion)

	// Enabled Bumblebee with a catalog but no object store: transient
	// (ErrCatalogObjectStoreUnavailable) — the incident's permission-denied class.
	ok := pl.applyConfigResponse(context.Background(), &proto.AgentConfigResponse{
		ConfigVersion: testNewConfigVersion,
		BumblebeeConfig: &proto.BumblebeeConfig{
			Enabled: true,
			Catalog: &proto.BumblebeeCatalogAssignment{
				SnapshotRef: "snapshot-1",
				ObjectKey:   "bumblebee/catalogs/snapshot-1/catalog.json",
				Sha256:      strings.Repeat("0", 64),
			},
		},
		Checks: []*proto.AgentCheckConfig{testICMPCheck()},
	}, "poll")

	if ok {
		t.Fatal("applyConfigResponse() = true, want false: a transient Bumblebee failure must defer the version")
	}
	if got := pl.getConfigVersion(); got != testOldConfigVersion {
		t.Fatalf("config version = %q, want %s (transient failures defer the commit)", got, testOldConfigVersion)
	}
	if got := icmpCheckCount(pl); got != 1 {
		t.Fatalf("icmp checks applied = %d, want 1: later sections must still apply in the same cycle", got)
	}
	// One transient attempt is recorded as transient (reported on the hello) and stays
	// below the escalation bound, so it defers rather than committing.
	failure, ok := pl.configSectionFailureSnapshot()[configSectionBumblebee]
	if !ok || failure.disposition != addonDeliveryTransientFailure || failure.attempts != 1 {
		t.Fatalf("bumblebee failure = %+v (recorded=%v), want one transient attempt", failure, ok)
	}
}

// A transient add-on assignment failure (5xx artifact download) used to EARLY-RETURN and
// skip the sysmon/plugin/visibility/check sections for the cycle. It must now defer the
// version while the remaining sections still apply.
func TestApplyConfigResponseTransientAddonFailureStillAppliesLaterSections(t *testing.T) {
	srv, hits := statusServer(t, http.StatusInternalServerError)
	pl := newDeliveryTestPushLoop(t)
	pl.setConfigVersion(testOldConfigVersion)

	ok := pl.applyConfigResponse(context.Background(), &proto.AgentConfigResponse{
		ConfigVersion: testNewConfigVersion,
		Addons:        []*proto.AddonAssignmentConfig{sidecar404Assignment("netprobe", srv.URL)},
		Checks:        []*proto.AgentCheckConfig{testICMPCheck()},
	}, "poll")

	if ok {
		t.Fatal("applyConfigResponse() = true, want false: a transient add-on failure must defer the version")
	}
	if got := pl.getConfigVersion(); got != testOldConfigVersion {
		t.Fatalf("config version = %q, want %s (deferred)", got, testOldConfigVersion)
	}
	if *hits == 0 {
		t.Fatal("expected the artifact endpoint to be hit")
	}
	if got := icmpCheckCount(pl); got != 1 {
		t.Fatalf("icmp checks applied = %d, want 1: the check section must not be skipped by an add-on defer", got)
	}
	// The heavy idempotent pass completed, so a resend of the same version skips it.
	if got := pl.getLastAttemptedConfigVersion(); got != testNewConfigVersion {
		t.Fatalf("last attempted version = %q, want %s", got, testNewConfigVersion)
	}
}

// Incident shape 2 (netprobe flow-attribution outage): a PERMANENT visibility failure
// (type-invalid netprobe add-on config_json) must NOT wedge the config apply — the
// version commits and acks, the failing section is reported on the ack with its error
// verbatim, and the netprobe add-on reads unhealthy instead of healthy/running.
func TestApplyConfigResponseNetprobeParseErrorCommitsAndReportsSection(t *testing.T) {
	netprobeSidecar := agentnetprobe.NewSidecar(agentnetprobe.SidecarConfig{Logger: zerolog.Nop()})
	manager := &recordingSidecarLifecycleManager{}
	pl := newTestPushLoop(t, &Server{
		config:          &ServerConfig{AgentID: "agent-1"},
		netprobeSidecar: netprobeSidecar,
		sidecarManager:  manager,
		sidecarStatus:   manager,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)
	pl.setConfigVersion(testOldConfigVersion)

	// A corrupt row that still exceeds the decoder's bounded compatibility:
	// capture_interfaces must be an array, scalar string, or null.
	badNetprobe := &proto.AddonAssignmentConfig{
		AddonId:     agentnetprobe.DefaultSidecarName,
		Enabled:     true,
		Supervision: addonSupervisionSystemdService,
		ConfigJson:  []byte(`{"capture_interfaces": 42}`),
	}

	resp := &proto.AgentConfigResponse{
		ConfigVersion:    testNewConfigVersion,
		VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
		Addons:           []*proto.AddonAssignmentConfig{badNetprobe},
		Checks:           []*proto.AgentCheckConfig{testICMPCheck()},
	}

	if !pl.applyConfigResponse(context.Background(), resp, "control") {
		t.Fatal("applyConfigResponse() = false, want true: a permanent section failure must not defer the version")
	}
	if got := pl.getConfigVersion(); got != testNewConfigVersion {
		t.Fatalf("config version = %q, want %s (permanent failures commit + ack)", got, testNewConfigVersion)
	}
	if got := icmpCheckCount(pl); got != 1 {
		t.Fatalf("icmp checks applied = %d, want 1: other sections still apply", got)
	}

	failures := pl.configSectionFailureSnapshot()
	failure, ok := failures[configSectionVisibility]
	if !ok {
		t.Fatalf("expected a recorded visibility section failure, got %v", failures)
	}
	if failure.disposition != addonDeliveryPermanentFailure {
		t.Fatalf("visibility failure disposition = %v, want permanent", failure.disposition)
	}
	if !strings.Contains(failure.reason, "capture_interfaces") {
		t.Fatalf("visibility failure reason = %q, want the decoder error verbatim", failure.reason)
	}
	if len(failure.addonIDs) != 1 || failure.addonIDs[0] != agentnetprobe.DefaultSidecarName {
		t.Fatalf("visibility failure addonIDs = %q, want [%q]", failure.addonIDs, agentnetprobe.DefaultSidecarName)
	}
	if failure.since.IsZero() {
		t.Fatal("visibility failure must carry a since timestamp")
	}

	// The ack carries the failed section status; the other sections read success.
	statuses := pl.configSectionStatuses()
	bySection := make(map[string]*proto.ConfigSectionStatus, len(statuses))
	for _, status := range statuses {
		bySection[status.GetSection()] = status
	}
	vis := bySection[configSectionVisibility]
	if vis.GetDisposition() != configSectionDispositionPermanent {
		t.Fatalf("ack visibility disposition = %q, want %q", vis.GetDisposition(), configSectionDispositionPermanent)
	}
	if !strings.Contains(vis.GetError(), "capture_interfaces") || vis.GetSince() == 0 {
		t.Fatalf("ack visibility status = %v, want the verbatim error and a since timestamp", vis)
	}
	for _, section := range []string{configSectionBumblebee, configSectionEndpointInventory, configSectionAddons} {
		if got := bySection[section].GetDisposition(); got != configSectionDispositionSuccess {
			t.Fatalf("ack %s disposition = %q, want success", section, got)
		}
	}
}

// Permanent failures escalate once: an identical failing payload delivered again (even
// under a new config version) is skipped without re-attempting the apply, and the
// original observation time is preserved.
func TestApplyConfigResponsePermanentFailureNotReattemptedForIdenticalPayload(t *testing.T) {
	netprobeSidecar := agentnetprobe.NewSidecar(agentnetprobe.SidecarConfig{Logger: zerolog.Nop()})
	manager := &recordingSidecarLifecycleManager{}
	pl := newTestPushLoop(t, &Server{
		config:          &ServerConfig{AgentID: "agent-1"},
		netprobeSidecar: netprobeSidecar,
		sidecarManager:  manager,
		sidecarStatus:   manager,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)

	badNetprobe := &proto.AddonAssignmentConfig{
		AddonId:     agentnetprobe.DefaultSidecarName,
		Enabled:     true,
		Supervision: addonSupervisionSystemdService,
		ConfigJson:  []byte(`{"capture_interfaces": 42}`),
	}
	makeResp := func(version string) *proto.AgentConfigResponse {
		return &proto.AgentConfigResponse{
			ConfigVersion:    version,
			VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
			Addons:           []*proto.AddonAssignmentConfig{badNetprobe},
		}
	}

	if !pl.applyConfigResponse(context.Background(), makeResp("v1"), "control") {
		t.Fatal("first apply must commit despite the permanent failure")
	}
	first := pl.configSectionFailureSnapshot()[configSectionVisibility]
	if first.version != "v1" {
		t.Fatalf("recorded version = %q, want v1", first.version)
	}

	// A new config version with the IDENTICAL section payload: the section is skipped,
	// the recorded state (version of first observation, since) is unchanged.
	if !pl.applyConfigResponse(context.Background(), makeResp("v2"), "control") {
		t.Fatal("second apply must commit as well")
	}
	second := pl.configSectionFailureSnapshot()[configSectionVisibility]
	if second.version != "v1" || !second.since.Equal(first.since) {
		t.Fatalf("identical payload must not be re-recorded: got version=%q since=%v, want version=v1 since=%v",
			second.version, second.since, first.since)
	}
}

// applyConfigSection: the state machine skips re-running an apply whose identical
// payload already failed permanently, re-runs it when the payload changes, and clears
// the record on success.
func TestApplyConfigSectionSkipAndRecovery(t *testing.T) {
	pl := newDeliveryTestPushLoop(t)

	calls := 0
	failing := func() (addonDeliveryDisposition, error) {
		calls++
		return addonDeliveryPermanentFailure, errTestSectionBoom
	}

	if got := pl.applyConfigSection(configSectionBumblebee, "v1", "hash-a", failing); got != addonDeliveryPermanentFailure {
		t.Fatalf("disposition = %v, want permanent", got)
	}
	if calls != 1 {
		t.Fatalf("apply calls = %d, want 1", calls)
	}

	// Identical payload: skipped (no re-attempt, no re-log).
	if got := pl.applyConfigSection(configSectionBumblebee, "v1", "hash-a", failing); got != addonDeliveryPermanentFailure {
		t.Fatalf("disposition = %v, want permanent from recorded state", got)
	}
	if calls != 1 {
		t.Fatalf("apply calls = %d, want 1: identical payloads must not be re-attempted", calls)
	}

	// Changed payload: re-evaluated.
	succeeded := func() (addonDeliveryDisposition, error) { return addonDeliverySucceeded, nil }
	if got := pl.applyConfigSection(configSectionBumblebee, "v2", "hash-b", succeeded); got != addonDeliverySucceeded {
		t.Fatalf("disposition = %v, want success after payload change", got)
	}
	if failures := pl.configSectionFailureSnapshot(); len(failures) != 0 {
		t.Fatalf("success must clear the recorded failure, got %v", failures)
	}
}

// A permanently-failing add-on config section synthesizes an unhealthy `addon:<id>`
// status entry — and, unlike artifact-delivery failures, OVERRIDES a running entry,
// because the process is alive but running with the wrong config.
func TestConfigApplyFailureStatusesOverridesRunningAddon(t *testing.T) {
	pl := newDeliveryTestPushLoop(t)
	pl.recordConfigSectionFailure(
		configSectionVisibility, "hash-a", "v1",
		&addonConfigApplyError{addonID: "netprobe", err: errTestSectionBoom},
		addonDeliveryPermanentFailure,
	)

	// No existing entry: one is synthesized.
	statuses := pl.configApplyFailureStatuses(nil)
	if len(statuses) != 1 {
		t.Fatalf("synthesized statuses = %d, want 1 (%v)", len(statuses), statuses)
	}
	if statuses[0].GetName() != testNetprobeAddonStatusName ||
		statuses[0].GetState() != string(agentaddon.StateUnhealthy) ||
		!strings.Contains(statuses[0].GetLastError(), "section boom") {
		t.Fatalf("synthesized status = %v, want unhealthy addon:netprobe with the failure reason", statuses[0])
	}

	// A RUNNING entry for the same add-on is overridden in place (config-broken must not
	// read as healthy), and no duplicate entry is appended.
	existing := []*proto.SidecarStatus{{Name: testNetprobeAddonStatusName, State: string(agentaddon.StateRunning)}}
	extra := pl.configApplyFailureStatuses(existing)
	if len(extra) != 0 {
		t.Fatalf("expected no synthesized duplicates, got %v", extra)
	}
	if existing[0].GetState() != string(agentaddon.StateUnhealthy) {
		t.Fatalf("existing status state = %q, want unhealthy override", existing[0].GetState())
	}
	if !strings.Contains(existing[0].GetLastError(), "config apply failed") {
		t.Fatalf("existing status last_error = %q, want the config-apply reason", existing[0].GetLastError())
	}
}

// Section failures without an add-on attribution do not touch the AddonStatus model.
func TestConfigApplyFailureStatusesIgnoresUnattributedSections(t *testing.T) {
	pl := newDeliveryTestPushLoop(t)
	pl.recordConfigSectionFailure(
		configSectionBumblebee, "hash-a", "v1", errTestSectionBoom, addonDeliveryPermanentFailure)

	if statuses := pl.configApplyFailureStatuses(nil); len(statuses) != 0 {
		t.Fatalf("expected no addon statuses for an unattributed section failure, got %v", statuses)
	}
}

// Re-recording the identical failure keeps the original since timestamp (escalate once);
// a different reason for the same section replaces the record with a fresh observation.
func TestRecordConfigSectionFailureIdenticalKeepsSince(t *testing.T) {
	pl := newDeliveryTestPushLoop(t)

	pl.recordConfigSectionFailure(configSectionAddons, "", "v1", errTestSectionBoom, addonDeliveryPermanentFailure)
	first := pl.configSectionFailureSnapshot()[configSectionAddons]

	pl.recordConfigSectionFailure(configSectionAddons, "", "v2", errTestSectionBoom, addonDeliveryPermanentFailure)
	second := pl.configSectionFailureSnapshot()[configSectionAddons]
	if !second.since.Equal(first.since) || second.version != "v1" {
		t.Fatalf("identical failure must keep the original record, got %+v want %+v", second, first)
	}

	pl.recordConfigSectionFailure(configSectionAddons, "", "v3", errTestPermanentDelivery, addonDeliveryPermanentFailure)
	third := pl.configSectionFailureSnapshot()[configSectionAddons]
	if third.version != "v3" || third.reason == second.reason {
		t.Fatalf("a changed failure reason must be re-recorded, got %+v", third)
	}
}

// A permanent per-add-on delivery failure surfaces as a permanent `addons` section
// status on the ack (aggregated reason), without deferring the version.
func TestApplyConfigResponseAddonPermanentFailureReportedOnAckSection(t *testing.T) {
	srv, _ := statusServer(t, http.StatusNotFound)
	pl := newDeliveryTestPushLoop(t)

	if !pl.applyConfigResponse(context.Background(), &proto.AgentConfigResponse{
		ConfigVersion: "v1",
		Addons:        []*proto.AddonAssignmentConfig{sidecar404Assignment("netprobe", srv.URL)},
	}, "poll") {
		t.Fatal("a permanent add-on delivery failure must not defer the version")
	}

	statuses := pl.configSectionStatuses()
	for _, status := range statuses {
		if status.GetSection() != configSectionAddons {
			continue
		}
		if status.GetDisposition() != configSectionDispositionPermanent {
			t.Fatalf("addons section disposition = %q, want permanent", status.GetDisposition())
		}
		if !strings.Contains(status.GetError(), "netprobe") {
			t.Fatalf("addons section error = %q, want the failing add-on id", status.GetError())
		}
		return
	}
	t.Fatal("no addons section status found on the ack")
}

// backdateConfigSectionFailure moves a recorded section failure's first-seen time into
// the past, standing in for the wall-clock time that passes between config resends.
func backdateConfigSectionFailure(t *testing.T, pl *PushLoop, section string) {
	t.Helper()

	pl.configSectionMu.Lock()
	defer pl.configSectionMu.Unlock()

	failure, ok := pl.configSectionFailures[section]
	if !ok {
		t.Fatalf("no recorded %s failure to backdate", section)
	}
	failure.since = failure.since.Add(-transientSectionEscalationAge)
	pl.configSectionFailures[section] = failure
}

func requireCommittedConfigVersion(t *testing.T, pl *PushLoop, want string) {
	t.Helper()
	if got := pl.getConfigVersion(); got != want {
		t.Fatalf("committed version = %q, want %q", got, want)
	}
}

func requireArtifactDownloads(t *testing.T, hits *int64, want int64, why string) {
	t.Helper()
	if got := atomic.LoadInt64(hits); got != want {
		t.Fatalf("artifact downloads = %d, want %d: %s", got, want, why)
	}
}

func requireAddonUnhealthy(t *testing.T, pl *PushLoop, addonID string) {
	t.Helper()
	statuses := pl.configApplyFailureStatuses(nil)
	if len(statuses) != 1 || statuses[0].GetName() != "addon:"+addonID ||
		statuses[0].GetState() != string(agentaddon.StateUnhealthy) {
		t.Fatalf("add-on statuses = %v, want %s unhealthy", statuses, addonID)
	}
}

func requireEscalatedSection(t *testing.T, pl *PushLoop, section string) {
	t.Helper()
	failure := pl.configSectionFailureSnapshot()[section]
	if !failure.escalated || failure.disposition != addonDeliveryPermanentFailure {
		t.Fatalf("%s failure = %+v, want escalated", section, failure)
	}
}

// sentConfigAcks returns the config acks the agent sent on the control stream.
func sentConfigAcks(stream *fakeControlStreamClient) []*proto.ConfigAck {
	stream.mu.Lock()
	defer stream.mu.Unlock()

	var acks []*proto.ConfigAck
	for _, req := range stream.sent {
		if ack := req.GetConfigAck(); ack != nil {
			acks = append(acks, ack)
		}
	}

	return acks
}

func sectionStatus(statuses []*proto.ConfigSectionStatus, section string) *proto.ConfigSectionStatus {
	for _, status := range statuses {
		if status.GetSection() == section {
			return status
		}
	}

	return nil
}

// An add-on assignment that never stops failing transiently (here a 5xx artifact
// download; in the field, a native add-on whose new version never passes health) used
// to defer the version commit forever. Once the escalation bound is reached for the
// same payload, the version commits and the ack reports the add-on section as a
// permanent failure naming the add-on, which also reads unhealthy rather than applied.
func TestControlConfigTransientAddonFailureEscalatesAfterBound(t *testing.T) {
	srv, _ := statusServer(t, http.StatusServiceUnavailable)
	pl := newDeliveryTestPushLoop(t)
	pl.setConfigVersion(testOldConfigVersion)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	cfg := &proto.AgentConfigResponse{
		ConfigVersion: testNewConfigVersion,
		Addons:        []*proto.AddonAssignmentConfig{sidecar404Assignment("netprobe", srv.URL)},
	}

	// Reaching the attempt count quickly (a burst of resends) is not enough on its own.
	for range transientSectionEscalationAttempts {
		pl.applyControlConfig(t.Context(), cfg, sender)
	}
	if acks := sentConfigAcks(stream); len(acks) != 0 {
		t.Fatalf("sent %d config acks before the escalation age, want 0", len(acks))
	}
	if got := pl.getConfigVersion(); got != testOldConfigVersion {
		t.Fatalf("config version = %q, want %s while the bound is not reached", got, testOldConfigVersion)
	}

	backdateConfigSectionFailure(t, pl, configSectionAddons)
	firstSeen := pl.configSectionFailureSnapshot()[configSectionAddons].since

	pl.applyControlConfig(t.Context(), cfg, sender)

	acks := sentConfigAcks(stream)
	if len(acks) != 1 {
		t.Fatalf("sent %d config acks after the bound, want 1", len(acks))
	}
	if got := acks[0].GetConfigVersion(); got != testNewConfigVersion {
		t.Fatalf("acked version = %q, want %s", got, testNewConfigVersion)
	}
	if got := pl.getConfigVersion(); got != testNewConfigVersion {
		t.Fatalf("committed version = %q, want %s", got, testNewConfigVersion)
	}

	addons := sectionStatus(acks[0].GetSectionStatuses(), configSectionAddons)
	if addons.GetDisposition() != configSectionDispositionPermanent {
		t.Fatalf("ack addons disposition = %q, want %q", addons.GetDisposition(), configSectionDispositionPermanent)
	}
	if !strings.Contains(addons.GetError(), "netprobe") {
		t.Fatalf("ack addons error = %q, want it to name the add-on", addons.GetError())
	}
	if addons.GetSince() != firstSeen.Unix() {
		t.Fatalf("ack addons since = %d, want the first transient observation %d", addons.GetSince(), firstSeen.Unix())
	}

	statuses := pl.configApplyFailureStatuses(nil)
	if len(statuses) != 1 || statuses[0].GetName() != testNetprobeAddonStatusName ||
		statuses[0].GetState() != string(agentaddon.StateUnhealthy) {
		t.Fatalf("add-on statuses = %v, want addon:netprobe unhealthy", statuses)
	}
}

// The escalation is per payload: an escalated section is still re-attempted (the
// condition may clear), a changed payload starts a fresh count, and a success clears the
// state so the same payload failing again starts over as transient.
func TestApplyConfigSectionTransientEscalationReArms(t *testing.T) {
	pl := newDeliveryTestPushLoop(t)

	calls := 0
	transient := func() (addonDeliveryDisposition, error) {
		calls++
		return addonDeliveryTransientFailure, errTestSectionBoom
	}
	succeeded := func() (addonDeliveryDisposition, error) { return addonDeliverySucceeded, nil }

	for range transientSectionEscalationAttempts {
		if got := pl.applyConfigSection(configSectionBumblebee, "v1", "hash-a", transient); got != addonDeliveryTransientFailure {
			t.Fatalf("disposition before the bound = %v, want transient", got)
		}
	}
	backdateConfigSectionFailure(t, pl, configSectionBumblebee)

	if got := pl.applyConfigSection(configSectionBumblebee, "v2", "hash-a", transient); got != addonDeliveryPermanentFailure {
		t.Fatalf("disposition at the bound = %v, want permanent", got)
	}
	callsAtEscalation := calls
	if got := pl.applyConfigSection(configSectionBumblebee, "v3", "hash-a", transient); got != addonDeliveryPermanentFailure {
		t.Fatalf("disposition after escalation = %v, want permanent", got)
	}
	if calls != callsAtEscalation+1 {
		t.Fatal("an escalated transient section must still be re-attempted, not skipped")
	}

	if got := pl.applyConfigSection(configSectionBumblebee, "v4", "hash-b", transient); got != addonDeliveryTransientFailure {
		t.Fatalf("disposition after a payload change = %v, want transient", got)
	}
	if got := pl.configSectionFailureSnapshot()[configSectionBumblebee]; got.attempts != 1 || got.version != "v4" {
		t.Fatalf("failure after a payload change = %+v, want a fresh count from v4", got)
	}

	backdateConfigSectionFailure(t, pl, configSectionBumblebee)
	if got := pl.applyConfigSection(configSectionBumblebee, "v5", "hash-b", succeeded); got != addonDeliverySucceeded {
		t.Fatalf("disposition on success = %v, want success", got)
	}
	if got := pl.applyConfigSection(configSectionBumblebee, "v6", "hash-b", transient); got != addonDeliveryTransientFailure {
		t.Fatalf("disposition after a success = %v, want transient", got)
	}
}

// While a section defers the commit no ack is sent, so the hello carries the current
// section state, transient failures included. Before the first apply attempt there is
// no state to report and the field is omitted.
func TestControlHelloReportsTransientSectionStatuses(t *testing.T) {
	srv, _ := statusServer(t, http.StatusServiceUnavailable)
	pl := newDeliveryTestPushLoop(t)
	pl.setConfigVersion(testOldConfigVersion)

	if got := pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(); got != nil {
		t.Fatalf("hello section statuses before any apply = %v, want none", got)
	}

	if pl.applyConfigResponse(t.Context(), &proto.AgentConfigResponse{
		ConfigVersion: testNewConfigVersion,
		Addons:        []*proto.AddonAssignmentConfig{sidecar404Assignment("netprobe", srv.URL)},
	}, "poll") {
		t.Fatal("a transient add-on failure must defer the version")
	}

	hello := pl.buildControlHelloRequest().GetHello()
	if got := hello.GetConfigVersion(); got != testOldConfigVersion {
		t.Fatalf("hello config version = %q, want the committed %s", got, testOldConfigVersion)
	}
	addons := sectionStatus(hello.GetConfigSectionStatuses(), configSectionAddons)
	if addons.GetDisposition() != configSectionDispositionTransient ||
		!strings.Contains(addons.GetError(), "netprobe") || addons.GetSince() == 0 {
		t.Fatalf("hello addons status = %v, want transient_failure naming netprobe with a since time", addons)
	}
	if got := sectionStatus(hello.GetConfigSectionStatuses(), configSectionBumblebee).GetDisposition(); got != configSectionDispositionSuccess {
		t.Fatalf("hello bumblebee disposition = %q, want success", got)
	}
}

// gateAddonManager fails supervisor Apply until fail is cleared.
type gateAddonManager struct {
	recordingAddonManager
	fail bool
}

func (m *gateAddonManager) Apply(_ context.Context, specs []agentaddon.Spec) error {
	m.applyCalls++
	m.applied = append([]agentaddon.Spec(nil), specs...)
	if m.fail {
		return errTransientSupervisorFailure
	}

	return nil
}

func osPackageSidecarAssignment(addonID, binaryPath string) *proto.AddonAssignmentConfig {
	return &proto.AddonAssignmentConfig{
		AddonId:     addonID,
		Enabled:     true,
		Version:     "1.0.0",
		Delivery:    "os_package",
		Supervision: addonSupervisionAgentSidecar,
		BinaryPath:  binaryPath,
	}
}

func newAddonManagerPushLoop(t *testing.T, manager agentaddon.AddonManager) *PushLoop {
	t.Helper()

	pl := newTestPushLoop(t, &Server{
		config:       &ServerConfig{AgentID: "agent-test"},
		addonManager: manager,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)

	return pl
}

// A committed version with no escalated section stays on the unchanged-version
// short-circuit: sections are not applied again.
func TestSameVersionShortCircuitSkipsSectionsWhenNoneEscalated(t *testing.T) {
	manager := &recordingAddonManager{}
	pl := newAddonManagerPushLoop(t, manager)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	cfg := &proto.AgentConfigResponse{
		ConfigVersion: "cfg-committed",
		Addons: []*proto.AddonAssignmentConfig{
			osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon"),
		},
	}

	pl.applyControlConfig(t.Context(), cfg, sender)
	if manager.applyCalls != 1 {
		t.Fatalf("supervisor Apply calls = %d, want 1", manager.applyCalls)
	}
	if got := pl.getConfigVersion(); got != "cfg-committed" {
		t.Fatalf("committed version = %q, want cfg-committed", got)
	}

	pl.recordConfigSectionFailure(
		configSectionBumblebee, "unrelated-payload", "v0", errTestSectionBoom, addonDeliveryPermanentFailure)

	pl.applyControlConfig(t.Context(), cfg, sender)

	if manager.applyCalls != 1 {
		t.Fatalf("supervisor Apply calls = %d, want 1: a non-escalated committed version must not re-run sections", manager.applyCalls)
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionBumblebee]; !ok {
		t.Fatal("same-version short-circuit re-ran the bumblebee section")
	}
	if got := pl.getConfigVersion(); got != "cfg-committed" {
		t.Fatalf("committed version = %q, want cfg-committed", got)
	}
}

// A full same-version control delivery re-runs only that section. A later
// delivery whose failure has cleared succeeds, drops the record, and acks the
// committed version with a success status. An unchanged failure is not acked again.
// The post-ack poll is NotModified; TestEscalatedSectionRetriesOnNotModifiedPoll
// covers that path.
func TestEscalatedSectionRetriesOnSameVersionDelivery(t *testing.T) {
	manager := &gateAddonManager{fail: true}
	pl := newAddonManagerPushLoop(t, manager)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	cfg := &proto.AgentConfigResponse{
		ConfigVersion: testCfgEscalated,
		Addons: []*proto.AddonAssignmentConfig{
			osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon"),
		},
	}

	for range transientSectionEscalationAttempts {
		pl.applyControlConfig(t.Context(), cfg, sender)
	}
	if acks := sentConfigAcks(stream); len(acks) != 0 {
		t.Fatalf("sent %d config acks before the escalation age, want 0", len(acks))
	}

	backdateConfigSectionFailure(t, pl, configSectionAddons)
	pl.applyControlConfig(t.Context(), cfg, sender)

	acks := sentConfigAcks(stream)
	if len(acks) != 1 {
		t.Fatalf("sent %d config acks at escalation, want 1", len(acks))
	}
	if got := sectionStatus(acks[0].GetSectionStatuses(), configSectionAddons).GetDisposition(); got != configSectionDispositionPermanent {
		t.Fatalf("ack addons disposition = %q, want permanent", got)
	}
	statuses := pl.configApplyFailureStatuses(nil)
	if len(statuses) != 1 || statuses[0].GetName() != "addon:"+testPowerDNSAddonID ||
		statuses[0].GetState() != string(agentaddon.StateUnhealthy) {
		t.Fatalf("add-on statuses = %v, want addon:%s unhealthy", statuses, testPowerDNSAddonID)
	}
	callsAtEscalation := manager.applyCalls

	pl.recordConfigSectionFailure(
		configSectionBumblebee, "unrelated-payload", "v0", errTestSectionBoom, addonDeliveryPermanentFailure)

	pl.applyControlConfig(t.Context(), cfg, sender)
	if manager.applyCalls != callsAtEscalation+1 {
		t.Fatalf("supervisor Apply calls = %d, want %d: the escalated section must be retried", manager.applyCalls, callsAtEscalation+1)
	}
	if acks := sentConfigAcks(stream); len(acks) != 1 {
		t.Fatalf("sent %d config acks while the escalated failure was unchanged, want 1", len(acks))
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionAddons]; !failure.escalated {
		t.Fatalf("addons failure = %+v, want it to stay escalated", failure)
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionBumblebee]; !ok {
		t.Fatal("same-version retry re-ran a section that was not escalated")
	}

	manager.fail = false
	pl.applyControlConfig(t.Context(), cfg, sender)

	if manager.applyCalls != callsAtEscalation+2 {
		t.Fatalf("supervisor Apply calls = %d, want %d", manager.applyCalls, callsAtEscalation+2)
	}
	acks = sentConfigAcks(stream)
	if len(acks) != 2 {
		t.Fatalf("sent %d config acks after the section recovered, want 2", len(acks))
	}
	if got := acks[1].GetConfigVersion(); got != testCfgEscalated {
		t.Fatalf("recovery ack version = %q, want cfg-escalated", got)
	}
	recovered := sectionStatus(acks[1].GetSectionStatuses(), configSectionAddons)
	if recovered.GetDisposition() != configSectionDispositionSuccess || recovered.GetError() != "" {
		t.Fatalf("recovery ack addons status = %+v, want success with an empty error", recovered)
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionAddons]; ok {
		t.Fatal("recovered add-on section failure record was not cleared")
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionBumblebee]; !ok {
		t.Fatal("recovery re-ran a section that was not escalated")
	}
	if got := pl.getConfigVersion(); got != testCfgEscalated {
		t.Fatalf("committed version = %q, want cfg-escalated", got)
	}
	if statuses := pl.configApplyFailureStatuses(nil); len(statuses) != 0 {
		t.Fatalf("add-on statuses after recovery = %v, want none unhealthy", statuses)
	}
	helloAddons := sectionStatus(pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(), configSectionAddons)
	if helloAddons.GetDisposition() != configSectionDispositionSuccess {
		t.Fatalf("hello addons disposition = %q, want success", helloAddons.GetDisposition())
	}

	callsAfterRecovery := manager.applyCalls
	pl.applyControlConfig(t.Context(), cfg, sender)
	if manager.applyCalls != callsAfterRecovery {
		t.Fatalf("supervisor Apply calls = %d, want %d: a cleared section must not be retried on the next same-version delivery", manager.applyCalls, callsAfterRecovery)
	}
}

// A supervisor Apply failure names the add-ons that built a spec and the add-ons
// whose delivery was deferred and so never reached the supervisor.
func TestSupervisorApplyFailureUnionsDeferredAddonIDs(t *testing.T) {
	srv, _ := statusServer(t, http.StatusServiceUnavailable)
	pl := newAddonManagerPushLoop(t, &gateAddonManager{fail: true})

	disposition, err := pl.applyAddonAssignments(t.Context(), []*proto.AddonAssignmentConfig{
		osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon"),
		sidecar404Assignment("netprobe", srv.URL),
	})
	if disposition != addonDeliveryTransientFailure {
		t.Fatalf("disposition = %v, want transient", disposition)
	}

	var deferred *addonAssignmentsDeferredError
	if !errors.As(err, &deferred) {
		t.Fatalf("error = %v, want addonAssignmentsDeferredError", err)
	}
	if len(deferred.addonIDs) != 2 || deferred.addonIDs[0] != testPowerDNSAddonID || deferred.addonIDs[1] != testNetprobeAddonID {
		t.Fatalf("deferred addon IDs = %v, want [%s netprobe]", deferred.addonIDs, testPowerDNSAddonID)
	}
}

// Core attributes a deferred add-on section error to an add-on only when the id is
// followed by end-of-string or one of ',' ';' ':' (AddonRolloutArtifact
// section_names_addon?), so a per-add-on reason must not break that match.
func TestDeferredAddonSectionErrorNamesEachAddonForCore(t *testing.T) {
	err := &addonAssignmentsDeferredError{
		addonIDs: []string{testPowerDNSAddonID, testNetprobeAddonID},
		reasons:  map[string]string{testPowerDNSAddonID: "addon artifact gateway download failed: status 503"},
		err:      errAddonAssignmentsDeferred,
	}

	text := err.Error()
	for _, id := range []string{testPowerDNSAddonID, testNetprobeAddonID} {
		named := regexp.MustCompile(`(?:^|\s)` + regexp.QuoteMeta(id) + `(?:$|[,;:])`)
		if !named.MatchString(text) {
			t.Fatalf("section error %q does not name %s in the form core matches", text, id)
		}
	}
	if !strings.Contains(text, "status 503") {
		t.Fatalf("section error %q omits the per-add-on reason", text)
	}
}

// Before this process has attempted a config apply, the hello omits section statuses
// even when a section failure is already recorded, so it cannot report the sections
// the first apply has not reached yet as succeeded.
func TestHelloOmitsSectionStatusesBeforeFirstApplyCompletes(t *testing.T) {
	pl := newAddonManagerPushLoop(t, &recordingAddonManager{})
	pl.recordConfigSectionFailure(configSectionBumblebee, "hash", "v1", errTestSectionBoom, addonDeliveryTransientFailure)

	if got := pl.helloConfigSectionStatuses(); got != nil {
		t.Fatalf("hello section statuses = %v, want none before the first apply attempt completes", got)
	}

	pl.setLastAttemptedConfigVersion("v1")
	if got := pl.helloConfigSectionStatuses(); len(got) == 0 {
		t.Fatal("hello section statuses empty after an attempted apply, want the recorded section state")
	}
}

// pollConfigServer answers the unary GetConfig the agent poll loop calls.
type pollConfigServer struct {
	proto.UnimplementedAgentGatewayServiceServer
	mu      sync.Mutex
	respond func(*proto.AgentConfigRequest) *proto.AgentConfigResponse
}

func (s *pollConfigServer) GetConfig(_ context.Context, req *proto.AgentConfigRequest) (*proto.AgentConfigResponse, error) {
	s.mu.Lock()
	respond := s.respond
	s.mu.Unlock()
	if respond == nil {
		return &proto.AgentConfigResponse{NotModified: true}, nil
	}

	return respond(req), nil
}

// attachPollGateway connects pl.gateway to a local server that serves respond.
func attachPollGateway(t *testing.T, pl *PushLoop, respond func(*proto.AgentConfigRequest) *proto.AgentConfigResponse) {
	t.Helper()
	t.Setenv("SR_ALLOW_INSECURE", "true")

	lis, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := grpc.NewServer()
	proto.RegisterAgentGatewayServiceServer(server, &pollConfigServer{respond: respond})
	go func() { _ = server.Serve(lis) }()
	t.Cleanup(server.Stop)

	client := agentgateway.NewGatewayClient(lis.Addr().String(), nil, logger.NewTestLogger())
	t.Cleanup(func() { _ = client.Disconnect() })
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := client.Connect(ctx); err != nil {
		t.Fatalf("connect gateway: %v", err)
	}
	pl.gateway = client
}

// notModifiedDecoy is a poll body whose section fields must never be applied.
func notModifiedDecoy() *proto.AgentConfigResponse {
	return &proto.AgentConfigResponse{
		NotModified: true,
		Addons: []*proto.AddonAssignmentConfig{
			osPackageSidecarAssignment("decoy-addon", "/no/such/decoy"),
		},
	}
}

func cloneConfig(cfg *proto.AgentConfigResponse) *proto.AgentConfigResponse {
	cloned, _ := goproto.Clone(cfg).(*proto.AgentConfigResponse)
	return cloned
}

// After the escalation ack, polls are NotModified and carry no section payload.
// The poll still retries the escalated section from the retained full response,
// and a status change acks the committed version. An unchanged failure does not.
func TestEscalatedSectionRetriesOnNotModifiedPoll(t *testing.T) {
	manager := &gateAddonManager{fail: true}
	pl := newAddonManagerPushLoop(t, manager)
	full := &proto.AgentConfigResponse{
		ConfigVersion: testCfgEscalated,
		Addons: []*proto.AddonAssignmentConfig{
			osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon"),
		},
	}
	var phase atomic.Int32
	attachPollGateway(t, pl, func(*proto.AgentConfigRequest) *proto.AgentConfigResponse {
		if phase.Load() == 0 {
			return cloneConfig(full)
		}
		return notModifiedDecoy()
	})

	for range transientSectionEscalationAttempts {
		pl.fetchAndApplyConfig(t.Context())
	}
	if got := pl.getConfigVersion(); got != "" {
		t.Fatalf("committed version = %q, want empty before the escalation age", got)
	}
	backdateConfigSectionFailure(t, pl, configSectionAddons)
	pl.fetchAndApplyConfig(t.Context())
	if got := pl.getConfigVersion(); got != testCfgEscalated {
		t.Fatalf("committed version = %q, want cfg-escalated", got)
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionAddons]; !failure.escalated {
		t.Fatalf("addons failure = %+v, want escalated", failure)
	}
	callsAtEscalation := manager.applyCalls

	pl.recordConfigSectionFailure(
		configSectionBumblebee, "unrelated-payload", "v0", errTestSectionBoom, addonDeliveryPermanentFailure)
	stream := &fakeControlStreamClient{}
	pl.applyControlConfig(t.Context(), notModifiedDecoy(), newControlStreamSender(stream))
	if manager.applyCalls != callsAtEscalation+1 {
		t.Fatalf("supervisor Apply calls = %d, want %d: control NotModified must retry the retained section", manager.applyCalls, callsAtEscalation+1)
	}
	if len(manager.applied) != 1 || manager.applied[0].ID != testPowerDNSAddonID {
		t.Fatalf("applied specs = %#v, want the retained %s assignment", manager.applied, testPowerDNSAddonID)
	}
	if acks := sentConfigAcks(stream); len(acks) != 0 {
		t.Fatalf("sent %d config acks while the escalated failure was unchanged, want 0", len(acks))
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionBumblebee]; !ok {
		t.Fatal("NotModified retry re-ran a section that was not escalated")
	}

	manager.fail = false
	phase.Store(1)
	pl.setControlStreamSender(newControlStreamSender(stream))
	pl.fetchAndApplyConfig(t.Context())

	if manager.applyCalls != callsAtEscalation+2 {
		t.Fatalf("supervisor Apply calls = %d, want %d", manager.applyCalls, callsAtEscalation+2)
	}
	if len(manager.applied) != 1 || manager.applied[0].ID != testPowerDNSAddonID {
		t.Fatalf("applied specs = %#v, want the retained %s assignment", manager.applied, testPowerDNSAddonID)
	}
	acks := sentConfigAcks(stream)
	if len(acks) != 1 {
		t.Fatalf("sent %d config acks after the NotModified poll recovered, want 1", len(acks))
	}
	if got := acks[0].GetConfigVersion(); got != testCfgEscalated {
		t.Fatalf("recovery ack version = %q, want cfg-escalated", got)
	}
	recovered := sectionStatus(acks[0].GetSectionStatuses(), configSectionAddons)
	if recovered.GetDisposition() != configSectionDispositionSuccess || recovered.GetError() != "" {
		t.Fatalf("recovery ack addons status = %+v, want success with an empty error", recovered)
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionAddons]; ok {
		t.Fatal("recovered add-on section failure record was not cleared")
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionBumblebee]; !ok {
		t.Fatal("recovery re-ran a section that was not escalated")
	}
	if got := pl.getConfigVersion(); got != testCfgEscalated {
		t.Fatalf("committed version = %q, want cfg-escalated", got)
	}
	if statuses := pl.configApplyFailureStatuses(nil); len(statuses) != 0 {
		t.Fatalf("add-on statuses after recovery = %v, want none unhealthy", statuses)
	}
	helloAddons := sectionStatus(pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(), configSectionAddons)
	if helloAddons.GetDisposition() != configSectionDispositionSuccess {
		t.Fatalf("hello addons disposition = %q, want success", helloAddons.GetDisposition())
	}

	pl.fetchAndApplyConfig(t.Context())
	if manager.applyCalls != callsAtEscalation+2 {
		t.Fatalf("supervisor Apply calls = %d, want %d: a cleared section must not be retried on the next poll", manager.applyCalls, callsAtEscalation+2)
	}
	if acks := sentConfigAcks(stream); len(acks) != 1 {
		t.Fatalf("sent %d config acks when the poll changed nothing, want 1", len(acks))
	}
}

// An escalated section keeps the config version of its first observation when the
// same payload fails again under a later hash. NotModified polls of that later
// hash still retry it from the retained response until it succeeds.
func TestEscalatedSectionRetriesAfterLaterConfigHash(t *testing.T) {
	manager := &gateAddonManager{fail: true}
	pl := newAddonManagerPushLoop(t, manager)
	addon := osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon")
	v1 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV1,
		Addons:        []*proto.AddonAssignmentConfig{addon},
	}
	v2 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV2,
		Addons:        []*proto.AddonAssignmentConfig{addon},
	}
	var phase atomic.Int32
	attachPollGateway(t, pl, func(*proto.AgentConfigRequest) *proto.AgentConfigResponse {
		switch phase.Load() {
		case 0:
			return cloneConfig(v1)
		case 1:
			return cloneConfig(v2)
		default:
			return notModifiedDecoy()
		}
	})

	for range transientSectionEscalationAttempts {
		pl.fetchAndApplyConfig(t.Context())
	}
	backdateConfigSectionFailure(t, pl, configSectionAddons)
	pl.fetchAndApplyConfig(t.Context())
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1", got)
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionAddons]; !failure.escalated || failure.version != testCfgV1 {
		t.Fatalf("addons failure = %+v, want escalated at cfg-v1", failure)
	}

	phase.Store(1)
	pl.fetchAndApplyConfig(t.Context())
	failure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if got := pl.getConfigVersion(); got != testCfgV2 {
		t.Fatalf("committed version = %q, want cfg-v2", got)
	}
	if !failure.escalated || failure.version != testCfgV1 {
		t.Fatalf("addons failure = %+v, want escalated and still first-seen cfg-v1", failure)
	}
	callsAfterV2 := manager.applyCalls

	phase.Store(2)
	stream := &fakeControlStreamClient{}
	pl.setControlStreamSender(newControlStreamSender(stream))
	pl.fetchAndApplyConfig(t.Context())
	if manager.applyCalls != callsAfterV2+1 {
		t.Fatalf("supervisor Apply calls = %d, want %d: a later hash must keep retrying the escalated section", manager.applyCalls, callsAfterV2+1)
	}
	if len(manager.applied) != 1 || manager.applied[0].ID != testPowerDNSAddonID {
		t.Fatalf("applied specs = %#v, want the retained %s assignment", manager.applied, testPowerDNSAddonID)
	}
	if acks := sentConfigAcks(stream); len(acks) != 0 {
		t.Fatalf("sent %d config acks while the escalated failure was unchanged, want 0", len(acks))
	}
	if got := pl.configSectionFailureSnapshot()[configSectionAddons].version; got != testCfgV1 {
		t.Fatalf("addons failure version = %q, want the first observation cfg-v1", got)
	}

	manager.fail = false
	pl.fetchAndApplyConfig(t.Context())
	if _, ok := pl.configSectionFailureSnapshot()[configSectionAddons]; ok {
		t.Fatal("recovered add-on section failure record was not cleared")
	}
	acks := sentConfigAcks(stream)
	if len(acks) != 1 {
		t.Fatalf("sent %d config acks after the later hash recovered, want 1", len(acks))
	}
	if got := acks[0].GetConfigVersion(); got != testCfgV2 {
		t.Fatalf("recovery ack version = %q, want cfg-v2", got)
	}
	recovered := sectionStatus(acks[0].GetSectionStatuses(), configSectionAddons)
	if recovered.GetDisposition() != configSectionDispositionSuccess || recovered.GetError() != "" {
		t.Fatalf("recovery ack addons status = %+v, want success with an empty error", recovered)
	}
	helloAddons := sectionStatus(pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(), configSectionAddons)
	if helloAddons.GetDisposition() != configSectionDispositionSuccess {
		t.Fatalf("hello addons disposition = %q, want success", helloAddons.GetDisposition())
	}
	if got := pl.getConfigVersion(); got != testCfgV2 {
		t.Fatalf("committed version = %q, want cfg-v2", got)
	}

	callsAfterSuccess := manager.applyCalls
	pl.fetchAndApplyConfig(t.Context())
	if manager.applyCalls != callsAfterSuccess {
		t.Fatalf("supervisor Apply calls = %d, want %d: a cleared section must not be retried on the next poll", manager.applyCalls, callsAfterSuccess)
	}
	if acks := sentConfigAcks(stream); len(acks) != 1 {
		t.Fatalf("sent %d config acks when the poll changed nothing, want 1", len(acks))
	}
}

// A later version that fails transiently must not replace the retained body of the
// version that is still committed. NotModified polls keep retrying the escalated
// add-on from that committed body.
func TestNotModifiedRetriesCommittedBodyAfterDeferredVersion(t *testing.T) {
	dir := t.TempDir()
	manager := &gateAddonManager{fail: true}
	pl := newTestPushLoop(t, &Server{
		config: &ServerConfig{
			AgentID: "agent-test",
			Bumblebee: &BumblebeeStatusConfig{
				CatalogPath: filepath.Join(dir, "catalog", "current"),
				ProfilePath: filepath.Join(dir, "profile", "runtime.json"),
				TmpDir:      filepath.Join(dir, "tmp"),
			},
		},
		addonManager: manager,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)

	addon := osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon")
	v1 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV1,
		Addons:        []*proto.AddonAssignmentConfig{addon},
	}
	v2 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV2,
		Addons:        []*proto.AddonAssignmentConfig{addon},
		BumblebeeConfig: &proto.BumblebeeConfig{
			Enabled: true,
			Catalog: &proto.BumblebeeCatalogAssignment{
				SnapshotRef: "snapshot-1",
				ObjectKey:   "bumblebee/catalogs/snapshot-1/catalog.json",
				Sha256:      strings.Repeat("0", 64),
			},
		},
	}
	var phase atomic.Int32
	attachPollGateway(t, pl, func(*proto.AgentConfigRequest) *proto.AgentConfigResponse {
		switch phase.Load() {
		case 0:
			return cloneConfig(v1)
		case 1:
			return cloneConfig(v2)
		default:
			return notModifiedDecoy()
		}
	})

	for range transientSectionEscalationAttempts {
		pl.fetchAndApplyConfig(t.Context())
	}
	backdateConfigSectionFailure(t, pl, configSectionAddons)
	pl.fetchAndApplyConfig(t.Context())
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1", got)
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionAddons]; !failure.escalated {
		t.Fatalf("addons failure = %+v, want escalated", failure)
	}

	phase.Store(1)
	pl.fetchAndApplyConfig(t.Context())
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1 after the deferred version", got)
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionAddons]; !failure.escalated {
		t.Fatalf("addons failure = %+v, want the escalated record kept for the unchanged payload", failure)
	}
	bumblebee := pl.configSectionFailureSnapshot()[configSectionBumblebee]
	if bumblebee.disposition != addonDeliveryTransientFailure || bumblebee.attempts != 1 {
		t.Fatalf("bumblebee failure = %+v, want one transient attempt deferring cfg-v2", bumblebee)
	}
	callsAfterDeferral := manager.applyCalls

	phase.Store(2)
	stream := &fakeControlStreamClient{}
	pl.setControlStreamSender(newControlStreamSender(stream))
	pl.fetchAndApplyConfig(t.Context())
	if manager.applyCalls != callsAfterDeferral+1 {
		t.Fatalf("supervisor Apply calls = %d, want %d: NotModified must retry the committed add-on", manager.applyCalls, callsAfterDeferral+1)
	}
	if len(manager.applied) != 1 || manager.applied[0].ID != testPowerDNSAddonID {
		t.Fatalf("applied specs = %#v, want the retained %s assignment", manager.applied, testPowerDNSAddonID)
	}
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1", got)
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionAddons]; !failure.escalated {
		t.Fatalf("addons failure = %+v, want it to stay escalated", failure)
	}

	manager.fail = false
	pl.fetchAndApplyConfig(t.Context())
	if _, ok := pl.configSectionFailureSnapshot()[configSectionAddons]; ok {
		t.Fatal("recovered add-on section failure record was not cleared")
	}
	acks := sentConfigAcks(stream)
	if len(acks) == 0 {
		t.Fatal("sent no config ack after the committed add-on recovered")
	}
	if got := acks[len(acks)-1].GetConfigVersion(); got != testCfgV1 {
		t.Fatalf("recovery ack version = %q, want cfg-v1", got)
	}
	recovered := sectionStatus(acks[len(acks)-1].GetSectionStatuses(), configSectionAddons)
	if recovered.GetDisposition() != configSectionDispositionSuccess || recovered.GetError() != "" {
		t.Fatalf("recovery ack addons status = %+v, want success with an empty error", recovered)
	}
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1", got)
	}
}

// A NotModified poll is also how a core blip is reported. It retries the retained
// body, but a failure recorded for a different payload must stay deferred.
func TestNotModifiedDoesNotClearNewerAddonDeferral(t *testing.T) {
	manager := &gateAddonManager{fail: true}
	pl := newAddonManagerPushLoop(t, manager)
	v1Addon := osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon")
	v2Addon := osPackageSidecarAssignment("snmp-checker", "/usr/local/lib/serviceradar/bin/serviceradar-snmp-checker")
	v1 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV1,
		Addons:        []*proto.AddonAssignmentConfig{v1Addon},
	}
	v2 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV2,
		Addons:        []*proto.AddonAssignmentConfig{v2Addon},
	}
	var phase atomic.Int32
	attachPollGateway(t, pl, func(*proto.AgentConfigRequest) *proto.AgentConfigResponse {
		switch phase.Load() {
		case 0:
			return cloneConfig(v1)
		case 1:
			return cloneConfig(v2)
		default:
			return notModifiedDecoy()
		}
	})

	for range transientSectionEscalationAttempts {
		pl.fetchAndApplyConfig(t.Context())
	}
	backdateConfigSectionFailure(t, pl, configSectionAddons)
	pl.fetchAndApplyConfig(t.Context())
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1", got)
	}

	phase.Store(1)
	pl.fetchAndApplyConfig(t.Context())
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1 while cfg-v2 is deferred", got)
	}
	deferred := pl.configSectionFailureSnapshot()[configSectionAddons]
	if deferred.disposition != addonDeliveryTransientFailure || deferred.escalated || deferred.attempts != 1 || deferred.version != testCfgV2 || deferred.payloadHash == "" {
		t.Fatalf("addons failure = %+v, want a new transient for cfg-v2", deferred)
	}
	callsAfterDeferral := manager.applyCalls

	manager.fail = false
	phase.Store(2)
	stream := &fakeControlStreamClient{}
	pl.setControlStreamSender(newControlStreamSender(stream))
	pl.fetchAndApplyConfig(t.Context())

	if manager.applyCalls != callsAfterDeferral {
		t.Fatalf("supervisor Apply calls = %d, want %d: a NotModified poll must not apply a different payload", manager.applyCalls, callsAfterDeferral)
	}
	got := pl.configSectionFailureSnapshot()[configSectionAddons]
	if got.payloadHash != deferred.payloadHash || got.attempts != deferred.attempts || got.version != deferred.version ||
		got.disposition != deferred.disposition || got.escalated != deferred.escalated || !got.since.Equal(deferred.since) || got.reason != deferred.reason {
		t.Fatalf("addons failure = %+v, want the cfg-v2 record unchanged (%+v)", got, deferred)
	}
	if version := pl.getConfigVersion(); version != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1", version)
	}
	if acks := sentConfigAcks(stream); len(acks) != 0 {
		t.Fatalf("sent %d config acks for a NotModified blip, want 0", len(acks))
	}
	helloAddons := sectionStatus(pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(), configSectionAddons)
	if helloAddons.GetDisposition() != configSectionDispositionTransient || helloAddons.GetError() == "" {
		t.Fatalf("hello addons status = %+v, want the cfg-v2 transient failure", helloAddons)
	}
}

func systemdNetprobeAssignment() *proto.AddonAssignmentConfig {
	return &proto.AddonAssignmentConfig{
		AddonId:     agentnetprobe.DefaultSidecarName,
		Enabled:     true,
		Version:     "1.0.0",
		Delivery:    "os_package",
		Supervision: addonSupervisionSystemdService,
	}
}

// A visibility failure that escalates blocks systemd netprobe activation. The
// next NotModified poll retries visibility from the retained response and, once
// that succeeds, runs the add-on section in the same cycle so the unit activation
// is attempted. The unsigned assignment is rejected, which is the activation.
func TestVisibilityEscalationRecoveryActivatesBlockedNetprobe(t *testing.T) {
	dir := t.TempDir()
	lifecycle := &recordingSidecarLifecycleManager{
		statuses: []sidecar.Status{{
			Name:       agentnetprobe.DefaultSidecarName,
			ConfigPath: filepath.Join(dir, "netprobe.json"),
		}},
		startAttachErr: errStartAttachTest,
	}
	addons := &recordingAddonManager{}
	pl := newTestPushLoop(t, &Server{
		config:          &ServerConfig{AgentID: "agent-test"},
		addonManager:    addons,
		netprobeSidecar: agentnetprobe.NewSidecar(agentnetprobe.SidecarConfig{Logger: zerolog.Nop()}),
		sidecarManager:  lifecycle,
		sidecarStatus:   lifecycle,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)

	full := &proto.AgentConfigResponse{
		ConfigVersion:    testCfgVisibility,
		VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
		Addons: []*proto.AddonAssignmentConfig{
			systemdNetprobeAssignment(),
			osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon"),
		},
	}
	var phase atomic.Int32
	attachPollGateway(t, pl, func(*proto.AgentConfigRequest) *proto.AgentConfigResponse {
		if phase.Load() == 0 {
			return cloneConfig(full)
		}
		return notModifiedDecoy()
	})

	for range transientSectionEscalationAttempts {
		pl.fetchAndApplyConfig(t.Context())
	}
	backdateConfigSectionFailure(t, pl, configSectionVisibility)
	pl.fetchAndApplyConfig(t.Context())

	if got := pl.getConfigVersion(); got != testCfgVisibility {
		t.Fatalf("committed version = %q, want cfg-visibility", got)
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionVisibility]; !failure.escalated {
		t.Fatalf("visibility failure = %+v, want escalated", failure)
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionAddons]; ok {
		t.Fatal("add-on section was escalated; the netprobe should have been activation-blocked")
	}
	if _, ok := pl.addonDeliveryFailureSnapshot()[agentnetprobe.DefaultSidecarName]; ok {
		t.Fatal("netprobe was activated while visibility was still failed")
	}
	attachCallsAtEscalation := lifecycle.startAttachCalls
	applyCallsAtEscalation := addons.applyCalls
	if attachCallsAtEscalation == 0 || applyCallsAtEscalation == 0 {
		t.Fatalf("StartAttach calls = %d, supervisor Apply calls = %d, want both to have run", attachCallsAtEscalation, applyCallsAtEscalation)
	}

	pl.recordConfigSectionFailure(
		configSectionBumblebee, "unrelated-payload", "v0", errTestSectionBoom, addonDeliveryPermanentFailure)
	lifecycle.startAttachErr = nil
	phase.Store(1)
	stream := &fakeControlStreamClient{}
	pl.setControlStreamSender(newControlStreamSender(stream))
	pl.fetchAndApplyConfig(t.Context())

	if lifecycle.startAttachCalls != attachCallsAtEscalation+1 {
		t.Fatalf("StartAttach calls = %d, want %d", lifecycle.startAttachCalls, attachCallsAtEscalation+1)
	}
	if addons.applyCalls != applyCallsAtEscalation+1 {
		t.Fatalf("supervisor Apply calls = %d, want %d: visibility recovery must re-run add-ons", addons.applyCalls, applyCallsAtEscalation+1)
	}
	if len(addons.applied) != 1 || addons.applied[0].ID != testPowerDNSAddonID {
		t.Fatalf("applied specs = %#v, want the retained %s assignment", addons.applied, testPowerDNSAddonID)
	}
	netprobeFailure, ok := pl.addonDeliveryFailureSnapshot()[agentnetprobe.DefaultSidecarName]
	if !ok || !strings.Contains(netprobeFailure.reason, "signature") {
		t.Fatalf("netprobe delivery failure = %+v, want the activation to reach signature verification", netprobeFailure)
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionVisibility]; ok {
		t.Fatal("visibility failure record was not cleared")
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionBumblebee]; !ok {
		t.Fatal("visibility recovery re-ran a section that was not escalated")
	}
	if got := pl.getConfigVersion(); got != testCfgVisibility {
		t.Fatalf("committed version = %q, want cfg-visibility", got)
	}
	acks := sentConfigAcks(stream)
	if len(acks) != 1 {
		t.Fatalf("sent %d config acks after visibility recovered, want 1", len(acks))
	}
	if got := acks[0].GetConfigVersion(); got != testCfgVisibility {
		t.Fatalf("recovery ack version = %q, want cfg-visibility", got)
	}
	if got := sectionStatus(acks[0].GetSectionStatuses(), configSectionVisibility).GetDisposition(); got != configSectionDispositionSuccess {
		t.Fatalf("ack visibility disposition = %q, want success", got)
	}
	helloVisibility := sectionStatus(pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(), configSectionVisibility)
	if helloVisibility.GetDisposition() != configSectionDispositionSuccess {
		t.Fatalf("hello visibility disposition = %q, want success", helloVisibility.GetDisposition())
	}

	pl.fetchAndApplyConfig(t.Context())
	if lifecycle.startAttachCalls != attachCallsAtEscalation+1 {
		t.Fatalf("StartAttach calls = %d, want %d: visibility must not be retried once it has recovered", lifecycle.startAttachCalls, attachCallsAtEscalation+1)
	}
	if addons.applyCalls != applyCallsAtEscalation+1 {
		t.Fatalf("supervisor Apply calls = %d, want %d: a later NotModified poll must not re-run add-ons", addons.applyCalls, applyCallsAtEscalation+1)
	}
	if acks := sentConfigAcks(stream); len(acks) != 1 {
		t.Fatalf("sent %d config acks when the poll changed nothing, want 1", len(acks))
	}
}

// A newer visibility payload that fails transiently replaces the visibility record
// and defers the commit. A NotModified poll still retries the committed add-on, and
// the open visibility failure keeps systemd netprobe from activating against the
// bootstrap that write did not finish.
func TestMismatchedVisibilityFailureBlocksNetprobeOnAddonRetry(t *testing.T) {
	dir := t.TempDir()
	lifecycle := &recordingSidecarLifecycleManager{
		statuses: []sidecar.Status{{
			Name:       agentnetprobe.DefaultSidecarName,
			ConfigPath: filepath.Join(dir, "netprobe.json"),
		}},
		startAttachErr: errStartAttachTest,
	}
	manager := &gateAddonManager{fail: true}
	pl := newTestPushLoop(t, &Server{
		config:          &ServerConfig{AgentID: "agent-test"},
		addonManager:    manager,
		netprobeSidecar: agentnetprobe.NewSidecar(agentnetprobe.SidecarConfig{Logger: zerolog.Nop()}),
		sidecarManager:  lifecycle,
		sidecarStatus:   lifecycle,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)

	addons := []*proto.AddonAssignmentConfig{
		systemdNetprobeAssignment(),
		osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon"),
	}
	v1 := &proto.AgentConfigResponse{
		ConfigVersion:    testCfgV1,
		VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
		Addons:           addons,
	}
	v2 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV2,
		VisibilityConfig: &proto.VisibilityConfig{
			Enabled:           true,
			CaptureInterfaces: []string{"eth0"},
		},
		Addons: addons,
	}
	var phase atomic.Int32
	attachPollGateway(t, pl, func(*proto.AgentConfigRequest) *proto.AgentConfigResponse {
		switch phase.Load() {
		case 0:
			return cloneConfig(v1)
		case 1:
			return cloneConfig(v2)
		default:
			return notModifiedDecoy()
		}
	})

	for range transientSectionEscalationAttempts {
		pl.fetchAndApplyConfig(t.Context())
	}
	backdateConfigSectionFailure(t, pl, configSectionVisibility)
	backdateConfigSectionFailure(t, pl, configSectionAddons)
	pl.fetchAndApplyConfig(t.Context())
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1", got)
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionVisibility]; !failure.escalated {
		t.Fatalf("visibility failure = %+v, want escalated", failure)
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionAddons]; !failure.escalated {
		t.Fatalf("addons failure = %+v, want escalated", failure)
	}
	if _, ok := pl.addonDeliveryFailureSnapshot()[agentnetprobe.DefaultSidecarName]; ok {
		t.Fatal("netprobe was activated while visibility was still failed")
	}

	phase.Store(1)
	pl.fetchAndApplyConfig(t.Context())
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1 while cfg-v2 visibility is deferred", got)
	}
	deferred := pl.configSectionFailureSnapshot()[configSectionVisibility]
	if deferred.disposition != addonDeliveryTransientFailure || deferred.escalated || deferred.attempts != 1 || deferred.version != testCfgV2 {
		t.Fatalf("visibility failure = %+v, want one transient attempt for cfg-v2", deferred)
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionAddons]; !failure.escalated {
		t.Fatalf("addons failure = %+v, want the escalated record kept for the unchanged payload", failure)
	}
	attachCallsAfterDeferral := lifecycle.startAttachCalls
	applyCallsAfterDeferral := manager.applyCalls

	phase.Store(2)
	pl.fetchAndApplyConfig(t.Context())
	if manager.applyCalls != applyCallsAfterDeferral+1 {
		t.Fatalf("supervisor Apply calls = %d, want %d: NotModified must retry the committed add-on", manager.applyCalls, applyCallsAfterDeferral+1)
	}
	if lifecycle.startAttachCalls != attachCallsAfterDeferral {
		t.Fatalf("StartAttach calls = %d, want %d: the mismatched visibility record must not be applied", lifecycle.startAttachCalls, attachCallsAfterDeferral)
	}
	if netprobeFailure, ok := pl.addonDeliveryFailureSnapshot()[agentnetprobe.DefaultSidecarName]; ok {
		t.Fatalf("netprobe delivery failure = %+v, want activation to stay blocked", netprobeFailure)
	}
	got := pl.configSectionFailureSnapshot()[configSectionVisibility]
	if got.payloadHash != deferred.payloadHash || got.attempts != deferred.attempts || got.version != deferred.version ||
		got.disposition != deferred.disposition || got.escalated != deferred.escalated || !got.since.Equal(deferred.since) || got.reason != deferred.reason {
		t.Fatalf("visibility failure = %+v, want the cfg-v2 record unchanged (%+v)", got, deferred)
	}
	if version := pl.getConfigVersion(); version != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1", version)
	}
}

// An escalated systemd netprobe delivery stays recorded when a later visibility
// failure blocks activation. The blocked add-on is not applied, and the section
// does not succeed over that record.
func TestActivationHeldAddonDecision(t *testing.T) {
	transient := &configSectionFailure{
		payloadHash: "hash-a",
		disposition: addonDeliveryTransientFailure,
		attempts:    1,
		reason:      "download failed",
	}
	permanent := &configSectionFailure{
		payloadHash: "hash-a",
		disposition: addonDeliveryPermanentFailure,
		reason:      "classified",
	}
	escalated := &configSectionFailure{
		payloadHash: "hash-a",
		disposition: addonDeliveryPermanentFailure,
		escalated:   true,
		attempts:    transientSectionEscalationAttempts,
		reason:      "escalated",
	}

	tests := []struct {
		name         string
		recorded     *configSectionFailure
		recordedHash string
		payloadHash  string
		visibility   addonDeliveryDisposition
		want         addonDeliveryDisposition
		wantTouch    bool
	}{
		{
			name:       "no record visibility transient",
			visibility: addonDeliveryTransientFailure,
			want:       addonDeliverySucceeded,
		},
		{
			name:       "no record visibility permanent",
			visibility: addonDeliveryPermanentFailure,
			want:       addonDeliverySucceeded,
		},
		{
			name:         "matching transient defers while visibility is transient",
			recorded:     transient,
			recordedHash: transient.payloadHash,
			payloadHash:  transient.payloadHash,
			visibility:   addonDeliveryTransientFailure,
			want:         addonDeliveryTransientFailure,
		},
		{
			name:         "matching transient does not defer once visibility is permanent",
			recorded:     transient,
			recordedHash: transient.payloadHash,
			payloadHash:  transient.payloadHash,
			visibility:   addonDeliveryPermanentFailure,
			want:         addonDeliverySucceeded,
		},
		{
			name:         "matching classified permanent",
			recorded:     permanent,
			recordedHash: permanent.payloadHash,
			payloadHash:  permanent.payloadHash,
			visibility:   addonDeliveryTransientFailure,
			want:         addonDeliveryPermanentFailure,
		},
		{
			name:         "matching classified permanent with permanent visibility",
			recorded:     permanent,
			recordedHash: permanent.payloadHash,
			payloadHash:  permanent.payloadHash,
			visibility:   addonDeliveryPermanentFailure,
			want:         addonDeliveryPermanentFailure,
		},
		{
			name:         "matching escalated",
			recorded:     escalated,
			recordedHash: escalated.payloadHash,
			payloadHash:  escalated.payloadHash,
			visibility:   addonDeliveryTransientFailure,
			want:         addonDeliveryPermanentFailure,
		},
		{
			name:         "matching escalated with permanent visibility",
			recorded:     escalated,
			recordedHash: escalated.payloadHash,
			payloadHash:  escalated.payloadHash,
			visibility:   addonDeliveryPermanentFailure,
			want:         addonDeliveryPermanentFailure,
		},
		{
			name:         "different hash transient record defers while visibility is transient",
			recorded:     transient,
			recordedHash: transient.payloadHash,
			payloadHash:  "hash-b",
			visibility:   addonDeliveryTransientFailure,
			want:         addonDeliveryTransientFailure,
		},
		{
			name:         "different hash permanent record defers while visibility is transient",
			recorded:     permanent,
			recordedHash: permanent.payloadHash,
			payloadHash:  "hash-b",
			visibility:   addonDeliveryTransientFailure,
			want:         addonDeliveryTransientFailure,
		},
		{
			name:         "different hash escalated record defers while visibility is transient",
			recorded:     escalated,
			recordedHash: escalated.payloadHash,
			payloadHash:  "hash-b",
			visibility:   addonDeliveryTransientFailure,
			want:         addonDeliveryTransientFailure,
		},
		{
			name:         "different hash transient record is recorded once visibility is permanent",
			recorded:     transient,
			recordedHash: transient.payloadHash,
			payloadHash:  "hash-b",
			visibility:   addonDeliveryPermanentFailure,
			want:         addonDeliveryPermanentFailure,
			wantTouch:    true,
		},
		{
			name:         "different hash permanent record is recorded once visibility is permanent",
			recorded:     permanent,
			recordedHash: permanent.payloadHash,
			payloadHash:  "hash-b",
			visibility:   addonDeliveryPermanentFailure,
			want:         addonDeliveryPermanentFailure,
			wantTouch:    true,
		},
		{
			name:         "different hash escalated record is recorded once visibility is permanent",
			recorded:     escalated,
			recordedHash: escalated.payloadHash,
			payloadHash:  "hash-b",
			visibility:   addonDeliveryPermanentFailure,
			want:         addonDeliveryPermanentFailure,
			wantTouch:    true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var before configSectionFailure
			if tt.recorded != nil {
				before = *tt.recorded
			}
			got, touch := activationHeldAddonDecision(tt.recorded, tt.recordedHash, tt.payloadHash, tt.visibility)
			if got != tt.want || touch != tt.wantTouch {
				t.Fatalf("activationHeldAddonDecision() = (%v, touch %v), want (%v, touch %v)", got, touch, tt.want, tt.wantTouch)
			}
			if tt.recorded != nil && (tt.recorded.payloadHash != before.payloadHash ||
				tt.recorded.disposition != before.disposition || tt.recorded.attempts != before.attempts ||
				tt.recorded.escalated != before.escalated || tt.recorded.reason != before.reason) {
				t.Fatalf("recorded failure = %+v, want unchanged %+v", *tt.recorded, before)
			}
			if tt.recordedHash != tt.payloadHash && tt.recorded != nil && !touch &&
				got == tt.recorded.disposition && tt.recorded.disposition == addonDeliveryPermanentFailure {
				t.Fatal("a different payload reused the recorded permanent disposition")
			}
			if tt.recordedHash != tt.payloadHash && tt.recorded != nil && tt.visibility == addonDeliveryPermanentFailure && got == addonDeliverySucceeded {
				t.Fatal("a different payload was reported as applied")
			}
		})
	}
}

func TestBlockedNetprobeKeepsEscalatedAddonFailure(t *testing.T) {
	srv, hits := statusServer(t, http.StatusServiceUnavailable)
	dir := t.TempDir()
	lifecycle := &recordingSidecarLifecycleManager{
		statuses: []sidecar.Status{{
			Name:       agentnetprobe.DefaultSidecarName,
			ConfigPath: filepath.Join(dir, "netprobe.json"),
		}},
	}
	pl := newTestPushLoop(t, &Server{
		config: &ServerConfig{AgentID: "agent-test"},
		addonManager: agentaddon.NewManager(agentaddon.Config{
			RuntimeDir: filepath.Join(dir, "addons"),
		}),
		netprobeSidecar: agentnetprobe.NewSidecar(agentnetprobe.SidecarConfig{Logger: zerolog.Nop()}),
		sidecarManager:  lifecycle,
		sidecarStatus:   lifecycle,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)
	pl.setConfigVersion(testOldConfigVersion)

	assignment := sidecar404Assignment(agentnetprobe.DefaultSidecarName, srv.URL)
	assignment.Supervision = addonSupervisionSystemdService
	assignment.ArtifactSignature = testArtifactSignature
	v1 := &proto.AgentConfigResponse{
		ConfigVersion:    testCfgV1,
		VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
		Addons:           []*proto.AddonAssignmentConfig{assignment},
	}

	for range transientSectionEscalationAttempts {
		if pl.applyConfigResponse(t.Context(), cloneConfig(v1), "poll") {
			t.Fatal("netprobe delivery must defer the version before the escalation bound")
		}
	}
	backdateConfigSectionFailure(t, pl, configSectionAddons)
	if !pl.applyConfigResponse(t.Context(), cloneConfig(v1), "poll") {
		t.Fatal("escalated netprobe delivery must commit the version")
	}
	requireCommittedConfigVersion(t, pl, testCfgV1)
	escalated := pl.configSectionFailureSnapshot()[configSectionAddons]
	if !escalated.escalated || escalated.disposition != addonDeliveryPermanentFailure || escalated.attempts < transientSectionEscalationAttempts {
		t.Fatalf("addons failure = %+v, want an escalated netprobe delivery", escalated)
	}
	if len(escalated.addonIDs) != 1 || escalated.addonIDs[0] != agentnetprobe.DefaultSidecarName {
		t.Fatalf("addons failure addonIDs = %q, want [%s]", escalated.addonIDs, agentnetprobe.DefaultSidecarName)
	}
	hitsAtEscalation := atomic.LoadInt64(hits)

	lifecycle.statuses[0].ConfigPath = dir
	v2 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV2,
		VisibilityConfig: &proto.VisibilityConfig{
			Enabled:           true,
			CaptureInterfaces: []string{"eth0"},
		},
		Addons: []*proto.AddonAssignmentConfig{assignment},
	}
	if pl.applyConfigResponse(t.Context(), cloneConfig(v2), "poll") {
		t.Fatal("a transient visibility failure must defer cfg-v2")
	}
	requireCommittedConfigVersion(t, pl, testCfgV1)
	requireArtifactDownloads(t, hits, hitsAtEscalation, "activation-blocked netprobe must not be downloaded")
	got := pl.configSectionFailureSnapshot()[configSectionAddons]
	if got.payloadHash != escalated.payloadHash || got.attempts != escalated.attempts || got.version != escalated.version ||
		got.disposition != escalated.disposition || !got.escalated || !got.since.Equal(escalated.since) || got.reason != escalated.reason ||
		len(got.addonIDs) != 1 || got.addonIDs[0] != agentnetprobe.DefaultSidecarName {
		t.Fatalf("addons failure = %+v, want the escalated record unchanged (%+v)", got, escalated)
	}
	helloAddons := sectionStatus(pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(), configSectionAddons)
	if helloAddons.GetDisposition() != configSectionDispositionPermanent || !strings.Contains(helloAddons.GetError(), agentnetprobe.DefaultSidecarName) ||
		helloAddons.GetSince() != escalated.since.Unix() {
		t.Fatalf("hello addons status = %+v, want the escalated netprobe failure", helloAddons)
	}
	requireAddonUnhealthy(t, pl, agentnetprobe.DefaultSidecarName)
	visibility := pl.configSectionFailureSnapshot()[configSectionVisibility]
	if visibility.disposition != addonDeliveryTransientFailure || visibility.escalated || visibility.attempts != 1 {
		t.Fatalf("visibility failure = %+v, want one transient attempt", visibility)
	}
}

// A netprobe download that has failed once stays on that record while a new
// visibility payload fails. Once visibility escalates, the unchanged add-on
// record no longer defers the commit and is not counted as another attempt.
func TestMatchingTransientAddonCommitsWhenVisibilityEscalates(t *testing.T) {
	srv, hits := statusServer(t, http.StatusServiceUnavailable)
	dir := t.TempDir()
	lifecycle := &recordingSidecarLifecycleManager{
		statuses: []sidecar.Status{{
			Name:       agentnetprobe.DefaultSidecarName,
			ConfigPath: filepath.Join(dir, "netprobe.json"),
		}},
	}
	pl := newTestPushLoop(t, &Server{
		config: &ServerConfig{AgentID: "agent-test"},
		addonManager: agentaddon.NewManager(agentaddon.Config{
			RuntimeDir: filepath.Join(dir, "addons"),
		}),
		netprobeSidecar: agentnetprobe.NewSidecar(agentnetprobe.SidecarConfig{Logger: zerolog.Nop()}),
		sidecarManager:  lifecycle,
		sidecarStatus:   lifecycle,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)
	pl.setConfigVersion(testOldConfigVersion)

	assignment := sidecar404Assignment(agentnetprobe.DefaultSidecarName, srv.URL)
	assignment.Supervision = addonSupervisionSystemdService
	assignment.ArtifactSignature = testArtifactSignature
	v1 := &proto.AgentConfigResponse{
		ConfigVersion:    testCfgV1,
		VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
		Addons:           []*proto.AddonAssignmentConfig{assignment},
	}
	if pl.applyConfigResponse(t.Context(), cloneConfig(v1), "poll") {
		t.Fatal("the first netprobe download must defer the version")
	}
	recorded := pl.configSectionFailureSnapshot()[configSectionAddons]
	if recorded.disposition != addonDeliveryTransientFailure || recorded.escalated || recorded.attempts != 1 {
		t.Fatalf("addons failure = %+v, want one transient download", recorded)
	}
	hitsAfterDownload := atomic.LoadInt64(hits)

	lifecycle.statuses[0].ConfigPath = dir
	v2 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV2,
		VisibilityConfig: &proto.VisibilityConfig{
			Enabled:           true,
			CaptureInterfaces: []string{"eth0"},
		},
		Addons: []*proto.AddonAssignmentConfig{assignment},
	}
	for range transientSectionEscalationAttempts {
		if pl.applyConfigResponse(t.Context(), cloneConfig(v2), "poll") {
			t.Fatal("visibility must defer cfg-v2 before its escalation bound")
		}
	}
	if got := pl.configSectionFailureSnapshot()[configSectionAddons]; got.attempts != recorded.attempts || got.payloadHash != recorded.payloadHash ||
		got.disposition != recorded.disposition || !got.since.Equal(recorded.since) || got.reason != recorded.reason {
		t.Fatalf("addons failure = %+v, want the one-download record unchanged (%+v)", got, recorded)
	}
	if got := atomic.LoadInt64(hits); got != hitsAfterDownload {
		t.Fatalf("artifact downloads = %d, want %d while activation is blocked", got, hitsAfterDownload)
	}

	backdateConfigSectionFailure(t, pl, configSectionVisibility)
	if !pl.applyConfigResponse(t.Context(), cloneConfig(v2), "poll") {
		t.Fatal("cfg-v2 must commit once visibility has escalated")
	}
	if got := pl.getConfigVersion(); got != testCfgV2 {
		t.Fatalf("committed version = %q, want cfg-v2", got)
	}
	got := pl.configSectionFailureSnapshot()[configSectionAddons]
	if got.attempts != recorded.attempts || got.payloadHash != recorded.payloadHash || got.disposition != recorded.disposition ||
		got.escalated != recorded.escalated || !got.since.Equal(recorded.since) || got.reason != recorded.reason {
		t.Fatalf("addons failure = %+v, want the one-download record unchanged (%+v)", got, recorded)
	}
	if hitsNow := atomic.LoadInt64(hits); hitsNow != hitsAfterDownload {
		t.Fatalf("artifact downloads = %d, want %d: the blocked pass must not download", hitsNow, hitsAfterDownload)
	}
	helloAddons := sectionStatus(pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(), configSectionAddons)
	if helloAddons.GetDisposition() != configSectionDispositionTransient || !strings.Contains(helloAddons.GetError(), agentnetprobe.DefaultSidecarName) ||
		helloAddons.GetSince() != recorded.since.Unix() {
		t.Fatalf("hello addons status = %+v, want the original transient netprobe failure", helloAddons)
	}
	visibility := pl.configSectionFailureSnapshot()[configSectionVisibility]
	if !visibility.escalated || visibility.disposition != addonDeliveryPermanentFailure {
		t.Fatalf("visibility failure = %+v, want escalated", visibility)
	}
}

// A later netprobe assignment stays uncommitted while visibility is still
// transient. Once visibility escalates, that assignment is recorded as a
// blocked failure and the version commits without downloading it. The
// visibility retry then runs the new assignment.
func TestChangedAddonPayloadCommitsWhenVisibilityEscalates(t *testing.T) {
	srv, hits := statusServer(t, http.StatusServiceUnavailable)
	dir := t.TempDir()
	configPath := filepath.Join(dir, "netprobe.json")
	lifecycle := &recordingSidecarLifecycleManager{
		statuses: []sidecar.Status{{
			Name:       agentnetprobe.DefaultSidecarName,
			ConfigPath: configPath,
		}},
	}
	pl := newTestPushLoop(t, &Server{
		config: &ServerConfig{AgentID: "agent-test"},
		addonManager: agentaddon.NewManager(agentaddon.Config{
			RuntimeDir: filepath.Join(dir, "addons"),
		}),
		netprobeSidecar: agentnetprobe.NewSidecar(agentnetprobe.SidecarConfig{Logger: zerolog.Nop()}),
		sidecarManager:  lifecycle,
		sidecarStatus:   lifecycle,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)
	pl.setConfigVersion(testOldConfigVersion)

	assignment := sidecar404Assignment(agentnetprobe.DefaultSidecarName, srv.URL)
	assignment.Supervision = addonSupervisionSystemdService
	assignment.ArtifactSignature = testArtifactSignature
	v1 := &proto.AgentConfigResponse{
		ConfigVersion:    testCfgV1,
		VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
		Addons:           []*proto.AddonAssignmentConfig{assignment},
	}
	for range transientSectionEscalationAttempts {
		pl.applyConfigResponse(t.Context(), cloneConfig(v1), "poll")
	}
	backdateConfigSectionFailure(t, pl, configSectionAddons)
	if !pl.applyConfigResponse(t.Context(), cloneConfig(v1), "poll") {
		t.Fatal("escalated netprobe delivery must commit cfg-v1")
	}
	escalated := pl.configSectionFailureSnapshot()[configSectionAddons]
	hitsAtEscalation := atomic.LoadInt64(hits)

	changed := sidecar404Assignment(agentnetprobe.DefaultSidecarName, srv.URL)
	changed.Supervision = addonSupervisionSystemdService
	changed.ArtifactSignature = testArtifactSignature
	changed.Version = "2.0.0"
	lifecycle.statuses[0].ConfigPath = dir
	v2 := &proto.AgentConfigResponse{
		ConfigVersion:    testCfgV2,
		VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
		Addons:           []*proto.AddonAssignmentConfig{changed},
	}
	for range transientSectionEscalationAttempts {
		if pl.applyConfigResponse(t.Context(), cloneConfig(v2), "poll") {
			t.Fatal("cfg-v2 must stay uncommitted while visibility is still transient")
		}
	}
	requireCommittedConfigVersion(t, pl, testCfgV1)
	if got := pl.configSectionFailureSnapshot()[configSectionAddons]; got.payloadHash != escalated.payloadHash || got.attempts != escalated.attempts ||
		!got.escalated || !got.since.Equal(escalated.since) {
		t.Fatalf("addons failure = %+v, want the cfg-v1 record unchanged while visibility is transient (%+v)", got, escalated)
	}
	backdateConfigSectionFailure(t, pl, configSectionVisibility)
	if !pl.applyConfigResponse(t.Context(), cloneConfig(v2), "poll") {
		t.Fatal("cfg-v2 must commit once visibility has escalated")
	}
	requireCommittedConfigVersion(t, pl, testCfgV2)
	requireArtifactDownloads(t, hits, hitsAtEscalation, "the blocked assignment must not be downloaded")
	blocked := pl.configSectionFailureSnapshot()[configSectionAddons]
	if blocked.payloadHash == escalated.payloadHash || blocked.escalated || blocked.attempts != 0 ||
		blocked.disposition != addonDeliveryPermanentFailure || blocked.version != testCfgV2 ||
		len(blocked.addonIDs) != 1 || blocked.addonIDs[0] != agentnetprobe.DefaultSidecarName {
		t.Fatalf("addons failure = %+v, want cfg-v2 recorded as a blocked netprobe failure", blocked)
	}
	helloAddons := sectionStatus(pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(), configSectionAddons)
	if helloAddons.GetDisposition() != configSectionDispositionPermanent || !strings.Contains(helloAddons.GetError(), agentnetprobe.DefaultSidecarName) ||
		helloAddons.GetSince() != blocked.since.Unix() || helloAddons.GetSince() == escalated.since.Unix() {
		t.Fatalf("hello addons status = %+v, want the cfg-v2 blocked netprobe failure", helloAddons)
	}
	requireAddonUnhealthy(t, pl, agentnetprobe.DefaultSidecarName)
	requireEscalatedSection(t, pl, configSectionVisibility)

	lifecycle.statuses[0].ConfigPath = configPath
	if !pl.applyConfigResponse(t.Context(), cloneConfig(v2), "poll") {
		t.Fatal("visibility recovery must retry the blocked netprobe assignment")
	}
	requireCommittedConfigVersion(t, pl, testCfgV2)
	requireArtifactDownloads(t, hits, hitsAtEscalation+1, "visibility recovery must download the new assignment")
	applied := pl.configSectionFailureSnapshot()[configSectionAddons]
	if applied.payloadHash != blocked.payloadHash || applied.attempts != 1 || applied.escalated ||
		applied.disposition != addonDeliveryTransientFailure || applied.version != testCfgV2 {
		t.Fatalf("addons failure = %+v, want the recovered assignment attempted", applied)
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionVisibility]; ok {
		t.Fatal("visibility failure record was not cleared once the bootstrap write succeeded")
	}
}

// openPostCommitAddonTransient escalates visibility, then recovers it on a
// NotModified poll whose add-on supervisor fails. The add-on section is left
// transient on the committed version.
func openPostCommitAddonTransient(t *testing.T) (*PushLoop, *gateAddonManager, *fakeControlStreamClient, *atomic.Int32) {
	t.Helper()

	dir := t.TempDir()
	lifecycle := &recordingSidecarLifecycleManager{
		statuses: []sidecar.Status{{
			Name:       agentnetprobe.DefaultSidecarName,
			ConfigPath: filepath.Join(dir, "netprobe.json"),
		}},
		startAttachErr: errStartAttachTest,
	}
	manager := &gateAddonManager{}
	pl := newTestPushLoop(t, &Server{
		config:          &ServerConfig{AgentID: "agent-test"},
		addonManager:    manager,
		netprobeSidecar: agentnetprobe.NewSidecar(agentnetprobe.SidecarConfig{Logger: zerolog.Nop()}),
		sidecarManager:  lifecycle,
		sidecarStatus:   lifecycle,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)

	full := &proto.AgentConfigResponse{
		ConfigVersion:    testCfgVisibility,
		VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
		Addons: []*proto.AddonAssignmentConfig{
			systemdNetprobeAssignment(),
			osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon"),
		},
	}
	phase := &atomic.Int32{}
	attachPollGateway(t, pl, func(*proto.AgentConfigRequest) *proto.AgentConfigResponse {
		if phase.Load() == 0 {
			return cloneConfig(full)
		}
		return notModifiedDecoy()
	})

	for range transientSectionEscalationAttempts {
		pl.fetchAndApplyConfig(t.Context())
	}
	backdateConfigSectionFailure(t, pl, configSectionVisibility)
	pl.fetchAndApplyConfig(t.Context())
	if failure := pl.configSectionFailureSnapshot()[configSectionVisibility]; !failure.escalated {
		t.Fatalf("visibility failure = %+v, want escalated", failure)
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionAddons]; ok {
		t.Fatal("add-on section failed while netprobe activation was blocked")
	}

	pl.recordConfigSectionFailure(
		configSectionBumblebee, "unrelated-payload", "v0", errTestSectionBoom, addonDeliveryPermanentFailure)
	lifecycle.startAttachErr = nil
	manager.fail = true
	phase.Store(1)
	stream := &fakeControlStreamClient{}
	pl.setControlStreamSender(newControlStreamSender(stream))
	callsBeforeRecovery := manager.applyCalls
	pl.fetchAndApplyConfig(t.Context())

	if manager.applyCalls != callsBeforeRecovery+1 {
		t.Fatalf("supervisor Apply calls = %d, want %d on visibility recovery", manager.applyCalls, callsBeforeRecovery+1)
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionVisibility]; ok {
		t.Fatal("visibility failure record was not cleared")
	}
	addons := pl.configSectionFailureSnapshot()[configSectionAddons]
	if addons.disposition != addonDeliveryTransientFailure || addons.escalated || addons.attempts != 1 || addons.version != testCfgVisibility {
		t.Fatalf("addons failure after recovery = %+v, want a new transient for cfg-visibility", addons)
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionBumblebee]; !ok {
		t.Fatal("recovery re-ran a section recorded for another version")
	}
	if got := pl.getConfigVersion(); got != testCfgVisibility {
		t.Fatalf("committed version = %q, want cfg-visibility", got)
	}

	return pl, manager, stream, phase
}

func TestPostCommitAddonTransientRetriesUntilSuccess(t *testing.T) {
	dir := t.TempDir()
	manager := &gateAddonManager{}
	pl := newTestPushLoop(t, &Server{
		config: &ServerConfig{
			AgentID: "agent-test",
			Bumblebee: &BumblebeeStatusConfig{
				CatalogPath: filepath.Join(dir, "catalog", "current"),
				ProfilePath: filepath.Join(dir, "profile", "runtime.json"),
				TmpDir:      filepath.Join(dir, "tmp"),
			},
		},
		addonManager: manager,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)

	addon := osPackageSidecarAssignment(testPowerDNSAddonID, "/usr/local/lib/serviceradar/bin/serviceradar-powerdns-addon")
	v1 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV1,
		Addons:        []*proto.AddonAssignmentConfig{addon},
	}
	v2 := &proto.AgentConfigResponse{
		ConfigVersion: testCfgV2,
		Addons:        []*proto.AddonAssignmentConfig{addon},
		BumblebeeConfig: &proto.BumblebeeConfig{
			Enabled: true,
			Catalog: &proto.BumblebeeCatalogAssignment{
				SnapshotRef: "snapshot-1",
				ObjectKey:   "bumblebee/catalogs/snapshot-1/catalog.json",
				Sha256:      strings.Repeat("0", 64),
			},
		},
	}
	var phase atomic.Int32
	attachPollGateway(t, pl, func(*proto.AgentConfigRequest) *proto.AgentConfigResponse {
		switch phase.Load() {
		case 0:
			return cloneConfig(v1)
		case 1:
			return cloneConfig(v2)
		default:
			return notModifiedDecoy()
		}
	})

	pl.fetchAndApplyConfig(t.Context())
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1", got)
	}

	manager.fail = true
	phase.Store(1)
	pl.fetchAndApplyConfig(t.Context())
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1 while cfg-v2 is deferred", got)
	}
	if failure := pl.configSectionFailureSnapshot()[configSectionAddons]; failure.disposition != addonDeliveryTransientFailure || failure.attempts != 1 {
		t.Fatalf("addons failure = %+v, want one transient attempt", failure)
	}
	callsAfterDeferral := manager.applyCalls
	stream := &fakeControlStreamClient{}
	pl.setControlStreamSender(newControlStreamSender(stream))

	phase.Store(2)
	pl.fetchAndApplyConfig(t.Context())
	if manager.applyCalls != callsAfterDeferral+1 {
		t.Fatalf("supervisor Apply calls = %d, want %d: the transient add-on section must be retried", manager.applyCalls, callsAfterDeferral+1)
	}
	if got := pl.configSectionFailureSnapshot()[configSectionAddons].attempts; got != 2 {
		t.Fatalf("addon attempts = %d, want 2", got)
	}
	if acks := sentConfigAcks(stream); len(acks) != 0 {
		t.Fatalf("sent %d config acks while the transient failure was unchanged, want 0", len(acks))
	}

	manager.fail = false
	pl.fetchAndApplyConfig(t.Context())

	if _, ok := pl.configSectionFailureSnapshot()[configSectionAddons]; ok {
		t.Fatal("recovered add-on section failure record was not cleared")
	}
	if _, ok := pl.configSectionFailureSnapshot()[configSectionBumblebee]; !ok {
		t.Fatal("add-on recovery cleared the newer bumblebee deferral")
	}
	acks := sentConfigAcks(stream)
	if len(acks) != 1 {
		t.Fatalf("sent %d config acks after the add-on section recovered, want 1", len(acks))
	}
	if got := acks[0].GetConfigVersion(); got != testCfgV1 {
		t.Fatalf("recovery ack version = %q, want cfg-v1", got)
	}
	recovered := sectionStatus(acks[0].GetSectionStatuses(), configSectionAddons)
	if recovered.GetDisposition() != configSectionDispositionSuccess || recovered.GetError() != "" {
		t.Fatalf("recovery ack addons status = %+v, want success", recovered)
	}
	helloAddons := sectionStatus(pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(), configSectionAddons)
	if helloAddons.GetDisposition() != configSectionDispositionSuccess {
		t.Fatalf("hello addons disposition = %q, want success", helloAddons.GetDisposition())
	}
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version = %q, want cfg-v1", got)
	}

	callsAfterSuccess := manager.applyCalls
	pl.fetchAndApplyConfig(t.Context())
	if manager.applyCalls != callsAfterSuccess {
		t.Fatalf("supervisor Apply calls = %d, want %d after the section cleared", manager.applyCalls, callsAfterSuccess)
	}
	if acks := sentConfigAcks(stream); len(acks) != 1 {
		t.Fatalf("sent %d config acks when the poll changed nothing, want 1", len(acks))
	}
}

func TestPostCommitAddonTransientRetriesUntilEscalation(t *testing.T) {
	pl, manager, stream, _ := openPostCommitAddonTransient(t)

	pl.fetchAndApplyConfig(t.Context())
	failure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if failure.attempts != 2 || failure.escalated || failure.disposition != addonDeliveryTransientFailure {
		t.Fatalf("addons failure before the age bound = %+v, want transient attempts 2", failure)
	}
	if acks := sentConfigAcks(stream); len(acks) != 1 {
		t.Fatalf("sent %d config acks before escalation, want 1", len(acks))
	}

	backdateConfigSectionFailure(t, pl, configSectionAddons)
	callsBeforeEscalation := manager.applyCalls
	pl.fetchAndApplyConfig(t.Context())

	failure = pl.configSectionFailureSnapshot()[configSectionAddons]
	if !failure.escalated || failure.disposition != addonDeliveryPermanentFailure || failure.attempts < transientSectionEscalationAttempts {
		t.Fatalf("addons failure at the bound = %+v, want escalated permanent", failure)
	}
	if manager.applyCalls != callsBeforeEscalation+1 {
		t.Fatalf("supervisor Apply calls = %d, want %d at escalation", manager.applyCalls, callsBeforeEscalation+1)
	}
	acks := sentConfigAcks(stream)
	if len(acks) != 2 {
		t.Fatalf("sent %d config acks at escalation, want 2", len(acks))
	}
	if got := acks[1].GetConfigVersion(); got != testCfgVisibility {
		t.Fatalf("escalation ack version = %q, want cfg-visibility", got)
	}
	escalated := sectionStatus(acks[1].GetSectionStatuses(), configSectionAddons)
	if escalated.GetDisposition() != configSectionDispositionPermanent {
		t.Fatalf("escalation ack addons disposition = %q, want permanent", escalated.GetDisposition())
	}
	helloAddons := sectionStatus(pl.buildControlHelloRequest().GetHello().GetConfigSectionStatuses(), configSectionAddons)
	if helloAddons.GetDisposition() != configSectionDispositionPermanent {
		t.Fatalf("hello addons disposition = %q, want permanent", helloAddons.GetDisposition())
	}
	if got := pl.getConfigVersion(); got != testCfgVisibility {
		t.Fatalf("committed version = %q, want cfg-visibility", got)
	}

	pl.fetchAndApplyConfig(t.Context())
	if manager.applyCalls != callsBeforeEscalation+2 {
		t.Fatalf("supervisor Apply calls = %d, want %d: an escalated section must still be retried", manager.applyCalls, callsBeforeEscalation+2)
	}
	if acks := sentConfigAcks(stream); len(acks) != 2 {
		t.Fatalf("sent %d config acks while the escalated failure was unchanged, want 2", len(acks))
	}
}

func TestTransientAddonFailureEscalatesAndCommitsWhenUnrelatedAddonUpdates(t *testing.T) {
	srv, hits := statusServer(t, http.StatusServiceUnavailable)
	manager := &recordingAddonManager{}
	pl := newAddonManagerPushLoop(t, manager)
	pl.setConfigVersion(testOldConfigVersion)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)

	makeCfg := func(version, anomalyBaseline string) *proto.AgentConfigResponse {
		healthy := osPackageSidecarAssignment("anomaly", "/usr/local/lib/serviceradar/bin/serviceradar-anomaly-addon")
		healthy.ConfigJson = []byte(`{"baseline": "` + anomalyBaseline + `"}`)
		failing := sidecar404Assignment("netprobe", srv.URL)
		return &proto.AgentConfigResponse{
			ConfigVersion: version,
			Addons:        []*proto.AddonAssignmentConfig{healthy, failing},
			Checks:        []*proto.AgentCheckConfig{testICMPCheck()},
		}
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV1, "b1"), sender)
	firstFailure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if firstFailure.disposition != addonDeliveryTransientFailure || firstFailure.attempts != 1 {
		t.Fatalf("v1 addons failure = %+v, want transient attempt 1", firstFailure)
	}
	if len(manager.applied) != 1 || manager.applied[0].ID != "anomaly" {
		t.Fatalf("applied healthy specs on v1 = %#v, want [anomaly]", manager.applied)
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV2, "b2"), sender)
	secondFailure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if secondFailure.attempts != 2 || !secondFailure.since.Equal(firstFailure.since) {
		t.Fatalf("v2 addons failure = %+v, want attempts=2 and since=%v preserved when only healthy anomaly changed", secondFailure, firstFailure.since)
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV3, "b3"), sender)
	thirdFailure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if thirdFailure.attempts != 3 || !thirdFailure.since.Equal(firstFailure.since) {
		t.Fatalf("v3 addons failure = %+v, want attempts=3 and since=%v preserved", thirdFailure, firstFailure.since)
	}

	backdateConfigSectionFailure(t, pl, configSectionAddons)
	backdatedSince := pl.configSectionFailureSnapshot()[configSectionAddons].since

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV4, "b4"), sender)
	if got := pl.getConfigVersion(); got != testCfgV4 {
		t.Fatalf("committed version at bound = %q, want cfg-v4", got)
	}
	acks := sentConfigAcks(stream)
	if len(acks) != 1 || acks[0].GetConfigVersion() != testCfgV4 {
		t.Fatalf("sent acks at bound = %+v, want 1 ack for cfg-v4", acks)
	}

	// A subsequent config version where only the healthy anomaly add-on updates must
	// commit immediately without resetting the escalated netprobe failure back to transient.
	pl.applyControlConfig(t.Context(), makeCfg(testCfgV5, "b5"), sender)
	if got := pl.getConfigVersion(); got != testCfgV5 {
		t.Fatalf("committed version after healthy add-on update = %q, want cfg-v5", got)
	}
	acks = sentConfigAcks(stream)
	if len(acks) != 2 || acks[1].GetConfigVersion() != testCfgV5 {
		t.Fatalf("sent acks after cfg-v5 = %+v, want 2nd ack for cfg-v5", acks)
	}
	fifthFailure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if !fifthFailure.escalated || fifthFailure.disposition != addonDeliveryPermanentFailure || !fifthFailure.since.Equal(backdatedSince) {
		t.Fatalf("v5 addons failure = %+v, want escalated permanent failure preserved", fifthFailure)
	}

	// NotModified delivery must still retry the escalated netprobe assignment from the retained cfg-v5.
	hitsBeforeNotModified := atomic.LoadInt64(hits)
	pl.applyControlConfig(t.Context(), notModifiedDecoy(), sender)
	if got := atomic.LoadInt64(hits); got != hitsBeforeNotModified+1 {
		t.Fatalf("artifact downloads on NotModified = %d, want %d (must retry retained netprobe assignment)", got, hitsBeforeNotModified+1)
	}
}

func TestTransientAddonFailureEscalatesDespiteRotatingDownloadToken(t *testing.T) {
	srv, _ := statusServer(t, http.StatusServiceUnavailable)
	manager := &recordingAddonManager{}
	pl := newAddonManagerPushLoop(t, manager)
	pl.setConfigVersion(testOldConfigVersion)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)

	makeCfg := func(version, anomalyBaseline, freshToken string) *proto.AgentConfigResponse {
		healthy := osPackageSidecarAssignment("anomaly", "/usr/local/lib/serviceradar/bin/serviceradar-anomaly-addon")
		healthy.ConfigJson = []byte(`{"baseline": "` + anomalyBaseline + `"}`)
		failing := sidecar404Assignment("netprobe", srv.URL)
		failing.DownloadToken = freshToken
		return &proto.AgentConfigResponse{
			ConfigVersion: version,
			Addons:        []*proto.AddonAssignmentConfig{healthy, failing},
			Checks:        []*proto.AgentCheckConfig{testICMPCheck()},
		}
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV1, "b1", "tok-1"), sender)
	firstFailure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if firstFailure.disposition != addonDeliveryTransientFailure || firstFailure.attempts != 1 {
		t.Fatalf("v1 addons failure = %+v, want transient attempt 1", firstFailure)
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV2, "b2", "tok-2"), sender)
	secondFailure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if secondFailure.attempts != 2 || !secondFailure.since.Equal(firstFailure.since) {
		t.Fatalf("v2 addons failure = %+v, want attempts=2 and since=%v preserved across DownloadToken mint", secondFailure, firstFailure.since)
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV3, "b3", "tok-3"), sender)
	thirdFailure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if thirdFailure.attempts != 3 || !thirdFailure.since.Equal(firstFailure.since) {
		t.Fatalf("v3 addons failure = %+v, want attempts=3 and since=%v preserved across DownloadToken mint", thirdFailure, firstFailure.since)
	}

	backdateConfigSectionFailure(t, pl, configSectionAddons)
	pl.applyControlConfig(t.Context(), makeCfg(testCfgV4, "b4", "tok-4"), sender)
	if got := pl.getConfigVersion(); got != testCfgV4 {
		t.Fatalf("committed version at bound = %q, want cfg-v4", got)
	}
}

func TestPermanentAddonFailureCommitsImmediatelyAndPreservesSinceAcrossHealthyAddonUpdates(t *testing.T) {
	srv, _ := statusServer(t, http.StatusNotFound)
	manager := &recordingAddonManager{}
	pl := newAddonManagerPushLoop(t, manager)
	pl.setConfigVersion(testOldConfigVersion)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)

	makeCfg := func(version, anomalyBaseline, freshToken string) *proto.AgentConfigResponse {
		healthy := osPackageSidecarAssignment("anomaly", "/usr/local/lib/serviceradar/bin/serviceradar-anomaly-addon")
		healthy.ConfigJson = []byte(`{"baseline": "` + anomalyBaseline + `"}`)
		failing := sidecar404Assignment("bumblebee", srv.URL)
		failing.DownloadToken = freshToken
		return &proto.AgentConfigResponse{
			ConfigVersion: version,
			Addons:        []*proto.AddonAssignmentConfig{healthy, failing},
			Checks:        []*proto.AgentCheckConfig{testICMPCheck()},
		}
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV1, "b1", "tok-1"), sender)
	if got := pl.getConfigVersion(); got != testCfgV1 {
		t.Fatalf("committed version on permanent failure = %q, want %q", got, testCfgV1)
	}
	firstFailure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if firstFailure.disposition != addonDeliveryPermanentFailure || len(firstFailure.addonIDs) != 1 || firstFailure.addonIDs[0] != "bumblebee" {
		t.Fatalf("v1 permanent addons failure = %+v, want permanent attributed to [bumblebee]", firstFailure)
	}

	// Updating healthy anomaly's ConfigJson and rotating DownloadToken must commit v2
	// while keeping the permanent failure's original since timestamp unchanged.
	pl.applyControlConfig(t.Context(), makeCfg(testCfgV2, "b2", "tok-2"), sender)
	if got := pl.getConfigVersion(); got != testCfgV2 {
		t.Fatalf("committed version after healthy add-on update = %q, want %q", got, testCfgV2)
	}
	secondFailure := pl.configSectionFailureSnapshot()[configSectionAddons]
	if !secondFailure.since.Equal(firstFailure.since) || secondFailure.version != testCfgV1 {
		t.Fatalf("healthy add-on update reset permanent failure record: got %+v, want since=%v version=%s", secondFailure, firstFailure.since, testCfgV1)
	}
}

func TestTransientVisibilityFailureEscalatesAndCommitsWhenUnrelatedAddonUpdates(t *testing.T) {
	dir := t.TempDir()
	lifecycle := &recordingSidecarLifecycleManager{
		statuses: []sidecar.Status{{
			Name:       agentnetprobe.DefaultSidecarName,
			ConfigPath: filepath.Join(dir, "netprobe.json"),
		}},
		startAttachErr: errStartAttachTest,
	}
	addons := &recordingAddonManager{}
	pl := newTestPushLoop(t, &Server{
		config:          &ServerConfig{AgentID: "agent-test"},
		addonManager:    addons,
		netprobeSidecar: agentnetprobe.NewSidecar(agentnetprobe.SidecarConfig{Logger: zerolog.Nop()}),
		sidecarManager:  lifecycle,
		sidecarStatus:   lifecycle,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)
	pl.setConfigVersion(testOldConfigVersion)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)

	makeCfg := func(version, anomalyBaseline string) *proto.AgentConfigResponse {
		healthy := osPackageSidecarAssignment("anomaly", "/usr/local/lib/serviceradar/bin/serviceradar-anomaly-addon")
		healthy.ConfigJson = []byte(`{"baseline": "` + anomalyBaseline + `"}`)
		return &proto.AgentConfigResponse{
			ConfigVersion:    version,
			VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
			Addons: []*proto.AddonAssignmentConfig{
				systemdNetprobeAssignment(),
				healthy,
			},
		}
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV1, "b1"), sender)
	first := pl.configSectionFailureSnapshot()[configSectionVisibility]
	if first.disposition != addonDeliveryTransientFailure || first.attempts != 1 {
		t.Fatalf("v1 visibility failure = %+v, want transient attempt 1", first)
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV2, "b2"), sender)
	second := pl.configSectionFailureSnapshot()[configSectionVisibility]
	if second.attempts != 2 || !second.since.Equal(first.since) {
		t.Fatalf("v2 visibility failure = %+v, want attempts=2 and since=%v preserved when unrelated add-on changed", second, first.since)
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV3, "b3"), sender)
	third := pl.configSectionFailureSnapshot()[configSectionVisibility]
	if third.attempts != 3 || !third.since.Equal(first.since) {
		t.Fatalf("v3 visibility failure = %+v, want attempts=3 and since=%v preserved", third, first.since)
	}

	backdateConfigSectionFailure(t, pl, configSectionVisibility)
	pl.applyControlConfig(t.Context(), makeCfg(testCfgV4, "b4"), sender)
	if got := pl.getConfigVersion(); got != testCfgV4 {
		t.Fatalf("committed version at bound = %q, want cfg-v4", got)
	}

	pl.applyControlConfig(t.Context(), makeCfg(testCfgV5, "b5"), sender)
	if got := pl.getConfigVersion(); got != testCfgV5 {
		t.Fatalf("committed version after unrelated add-on update = %q, want cfg-v5", got)
	}
}

func TestFailingConfigSectionReportedInAgentStatusWithReason(t *testing.T) {
	srv, _ := statusServer(t, http.StatusServiceUnavailable)
	dir := t.TempDir()
	lifecycle := &recordingSidecarLifecycleManager{
		statuses: []sidecar.Status{{
			Name:       agentnetprobe.DefaultSidecarName,
			ConfigPath: filepath.Join(dir, "netprobe.json"),
		}},
		startAttachErr: errStartAttachTest,
	}
	pl := newTestPushLoop(t, &Server{
		config: &ServerConfig{
			AgentID: "agent-test",
			Bumblebee: &BumblebeeStatusConfig{
				CatalogPath: filepath.Join(dir, "catalog", "current"),
				ProfilePath: filepath.Join(dir, "profile", "runtime.json"),
				TmpDir:      filepath.Join(dir, "tmp"),
			},
		},
		addonManager: agentaddon.NewManager(agentaddon.Config{
			RuntimeDir: filepath.Join(dir, "addons"),
		}),
		netprobeSidecar: agentnetprobe.NewSidecar(agentnetprobe.SidecarConfig{Logger: zerolog.Nop()}),
		sidecarManager:  lifecycle,
		sidecarStatus:   lifecycle,
	}, nil, 30*time.Second, logger.NewTestLogger())
	setHostNetworkVisibilitySupportForTest(pl, true)
	pl.setConfigVersion(testOldConfigVersion)

	ok := pl.applyConfigResponse(t.Context(), &proto.AgentConfigResponse{
		ConfigVersion:    testNewConfigVersion,
		VisibilityConfig: &proto.VisibilityConfig{Enabled: true},
		BumblebeeConfig: &proto.BumblebeeConfig{
			Enabled: true,
			Catalog: &proto.BumblebeeCatalogAssignment{
				SnapshotRef: "snapshot-1",
				ObjectKey:   "bumblebee/catalogs/snapshot-1/catalog.json",
				Sha256:      strings.Repeat("0", 64),
			},
		},
		Addons: []*proto.AddonAssignmentConfig{
			systemdNetprobeAssignment(),
			sidecar404Assignment("powerdns", srv.URL),
		},
	}, "poll")
	if ok {
		t.Fatal("applyConfigResponse() = true, want false while sections fail transiently")
	}

	gwStatus := pl.buildAgentCapabilityGatewayStatus(pl.server.config, pl.server.sidecarStatus, pl.server.addonManager)
	var decoded struct {
		Sidecars              []*proto.SidecarStatus       `json:"sidecars"`
		ConfigSectionStatuses []*proto.ConfigSectionStatus `json:"config_section_statuses"`
	}
	if err := json.Unmarshal(gwStatus.GetMessage(), &decoded); err != nil {
		t.Fatalf("unmarshal agent status payload: %v", err)
	}

	bumblebeeStatus := sectionStatus(decoded.ConfigSectionStatuses, configSectionBumblebee)
	if bumblebeeStatus == nil || bumblebeeStatus.GetDisposition() != configSectionDispositionTransient ||
		!strings.Contains(bumblebeeStatus.GetError(), "object store") {
		t.Fatalf("agent status bumblebee section = %+v, want transient_failure with object store reason", bumblebeeStatus)
	}

	visibilityStatus := sectionStatus(decoded.ConfigSectionStatuses, configSectionVisibility)
	if visibilityStatus == nil || visibilityStatus.GetDisposition() != configSectionDispositionTransient ||
		!strings.Contains(visibilityStatus.GetError(), errStartAttachTest.Error()) {
		t.Fatalf("agent status visibility section = %+v, want transient_failure with attach reason", visibilityStatus)
	}

	addonsStatus := sectionStatus(decoded.ConfigSectionStatuses, configSectionAddons)
	if addonsStatus == nil || addonsStatus.GetDisposition() != configSectionDispositionTransient ||
		!strings.Contains(addonsStatus.GetError(), "powerdns") ||
		!strings.Contains(addonsStatus.GetError(), "503") {
		t.Fatalf("agent status addons section = %+v, want transient_failure naming powerdns and its HTTP 503 reason", addonsStatus)
	}

	var netprobeSidecar *proto.SidecarStatus
	for _, sc := range decoded.Sidecars {
		if sc.GetName() == testNetprobeAddonStatusName {
			netprobeSidecar = sc
			break
		}
	}
	if netprobeSidecar == nil || netprobeSidecar.GetState() != string(agentaddon.StateUnhealthy) ||
		!strings.Contains(netprobeSidecar.GetLastError(), errStartAttachTest.Error()) {
		t.Fatalf("agent status netprobe sidecar = %+v, want unhealthy with transient visibility failure reason", netprobeSidecar)
	}
}
