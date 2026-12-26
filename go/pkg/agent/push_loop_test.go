package agent

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	agentnetprobe "github.com/carverauto/serviceradar/go/pkg/agent/netprobe"
	"github.com/carverauto/serviceradar/go/pkg/agent/sidecar"
	"github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/go/pkg/bumblebee"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/mapper"
	"github.com/carverauto/serviceradar/proto"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const (
	testCapabilityEnabled     = "enabled"
	testCapabilityUnavailable = "unavailable"
)

func TestMarshalJSONLimited(t *testing.T) {
	payload := map[string]string{"status": "ok"}

	data, err := marshalJSONLimited(payload, 1024)
	if err != nil {
		t.Fatalf("expected marshal to fit under limit: %v", err)
	}
	if string(data) != `{"status":"ok"}` {
		t.Fatalf("unexpected JSON payload: %s", data)
	}
}

func TestMarshalJSONLimitedRejectsOversizedPayload(t *testing.T) {
	payload := map[string]string{"status": strings.Repeat("x", 1024)}

	_, err := marshalJSONLimited(payload, 64)
	if !errors.Is(err, errJSONPayloadTooLarge) {
		t.Fatalf("expected payload limit error, got %v", err)
	}
}

func TestBuildNetprobeResultsPayloadsBoundsPayloadSize(t *testing.T) {
	updates := make([]map[string]any, 0, 80)
	for idx := 0; idx < 80; idx++ {
		updates = append(updates, map[string]any{
			"ip":         "192.0.2.10",
			"agent_id":   "agent-1",
			"gateway_id": "gateway-1",
			"partition":  "default",
			"source":     "passive-netprobe",
			"metadata": map[string]string{
				"payload":     strings.Repeat("x", 24*1024),
				"entry_count": "10",
			},
			"timestamp": time.Now().UTC().Format(time.RFC3339Nano),
		})
	}

	payloads, skipped, err := buildNetprobeResultsPayloads(updates, 256*1024, 2*1024*1024)
	if err != nil {
		t.Fatalf("buildNetprobeResultsPayloads() error = %v", err)
	}
	if skipped != 0 {
		t.Fatalf("skipped = %d, want 0", skipped)
	}
	if len(payloads) <= 1 {
		t.Fatalf("expected payloads to be split, got %d", len(payloads))
	}

	for idx, payload := range payloads {
		if len(payload) > 256*1024 {
			t.Fatalf("payload %d has %d bytes, want <= 256KiB", idx, len(payload))
		}
	}
}

func TestBuildNetprobeResultsPayloadsSkipsOversizedSingleUpdate(t *testing.T) {
	updates := []map[string]any{
		{
			"ip": "192.0.2.10",
			"metadata": map[string]string{
				"payload": strings.Repeat("x", 1024),
			},
		},
		{
			"ip": "192.0.2.11",
			"metadata": map[string]string{
				"payload": "ok",
			},
		},
	}

	payloads, skipped, err := buildNetprobeResultsPayloads(updates, 256, 1024)
	if err != nil {
		t.Fatalf("buildNetprobeResultsPayloads() error = %v", err)
	}
	if skipped != 1 {
		t.Fatalf("skipped = %d, want 1", skipped)
	}
	if len(payloads) != 1 {
		t.Fatalf("payload count = %d, want 1", len(payloads))
	}
	if !strings.Contains(string(payloads[0]), "192.0.2.11") {
		t.Fatalf("payload does not contain retained update: %s", payloads[0])
	}
}

func TestHashStatusMessageScrubsResponseTime(t *testing.T) {
	messageA := []byte(`{"state":"ok","response_time":123,"nested":{"response_time_ns":456,"value":1}}`)
	messageB := []byte(`{"nested":{"value":1,"response_time_ns":999},"response_time":999,"state":"ok"}`)

	hashA := hashStatusMessage(messageA)
	hashB := hashStatusMessage(messageB)

	if hashA == "" || hashB == "" {
		t.Fatalf("expected non-empty hashes, got %q and %q", hashA, hashB)
	}
	if hashA != hashB {
		t.Fatalf("expected hashes to match after scrubbing response_time fields, got %q and %q", hashA, hashB)
	}
}

func TestBuildStatusSignatureDetectsAvailabilityChange(t *testing.T) {
	message := []byte(`{"state":"ok"}`)

	statusesA := []*proto.GatewayServiceStatus{
		{
			ServiceName: "sweep",
			ServiceType: "sweep",
			Source:      "status",
			Available:   true,
			Message:     message,
		},
	}
	statusesB := []*proto.GatewayServiceStatus{
		{
			ServiceName: "sweep",
			ServiceType: "sweep",
			Source:      "status",
			Available:   false,
			Message:     message,
		},
	}

	signatureA := buildStatusSignature(statusesA)
	signatureB := buildStatusSignature(statusesB)

	if signatureA == signatureB {
		t.Fatalf("expected signatures to differ when availability changes")
	}
}

func TestBuildAgentCapabilityStatusResponseIncludesVisibilitySurfacesAndSidecars(t *testing.T) {
	sidecars := []*proto.SidecarStatus{
		{Name: "netprobe", State: "running", Pid: 1234, RestartCount: 1},
	}

	resp := buildAgentCapabilityStatusResponse(
		[]string{capabilityHostNetworkVisibility, capabilityHostNetworkVisibilityFingerprintEnabled},
		sidecars,
		true,
		agentnetprobe.CorpusRevisions{
			P0f:               "p0f-rev",
			Recog:             "recog-rev",
			Satori:            "satori-rev",
			RecogCorpusLoaded: true,
		},
		capabilityStatusPayload{Status: capabilityStatusAvailable},
		2,
	)

	if !resp.GetAvailable() {
		t.Fatal("agent capability status should be available")
	}
	if got := resp.GetSidecars(); len(got) != 0 {
		t.Fatalf("proto sidecars = %#v, want sidecars only in capability payload", got)
	}

	var payload agentCapabilityStatusPayload
	if err := json.Unmarshal(resp.GetMessage(), &payload); err != nil {
		t.Fatalf("failed to decode capability payload: %v", err)
	}

	if payload.HostNetworkVisibility.Fingerprint != testCapabilityEnabled {
		t.Fatalf("fingerprint = %q, want %s", payload.HostNetworkVisibility.Fingerprint, testCapabilityEnabled)
	}
	if !payload.HostNetworkVisibility.RunningAsRoot {
		t.Fatal("running_as_root = false, want true")
	}
	if payload.HostNetworkVisibility.CorpusRevisions == nil ||
		payload.HostNetworkVisibility.CorpusRevisions.Recog != "recog-rev" ||
		!payload.HostNetworkVisibility.CorpusRevisions.RecogCorpusLoaded {
		t.Fatalf("corpus revisions = %#v, want recog revision and loaded flag", payload.HostNetworkVisibility.CorpusRevisions)
	}
	if payload.HostNetworkVisibility.DPI != testCapabilityUnavailable ||
		payload.HostNetworkVisibility.FlowAttribution != testCapabilityUnavailable ||
		payload.HostNetworkVisibility.ProcessSnapshot != testCapabilityUnavailable {
		t.Fatalf("unexpected unavailable surfaces: %#v", payload.HostNetworkVisibility)
	}
	if payload.Sweep.BannerGrab.Status != capabilityStatusAvailable || payload.Sweep.BannerGrab.Reason != "" {
		t.Fatalf("banner grab capability = %#v, want available", payload.Sweep.BannerGrab)
	}
	if !payload.RemoteCapture.Active || payload.RemoteCapture.SessionCount != 2 {
		t.Fatalf("remote capture status = %#v, want active with two sessions", payload.RemoteCapture)
	}

	if len(payload.Sidecars) != 1 || payload.Sidecars[0].GetName() != "netprobe" {
		t.Fatalf("payload sidecars = %#v, want netprobe status", payload.Sidecars)
	}
}

func TestBuildAgentCapabilityStatusResponseMarksFingerprintUnavailable(t *testing.T) {
	resp := buildAgentCapabilityStatusResponse(
		[]string{capabilityHostNetworkVisibility, capabilityHostNetworkVisibilityFingerprintUnavailable},
		[]*proto.SidecarStatus{{Name: "netprobe", State: "circuit_open"}},
		false,
		agentnetprobe.CorpusRevisions{},
		capabilityStatusPayload{
			Status: capabilityStatusUnavailable,
			Reason: capabilityReasonNetprobeUnavailable,
		},
		0,
	)

	var payload agentCapabilityStatusPayload
	if err := json.Unmarshal(resp.GetMessage(), &payload); err != nil {
		t.Fatalf("failed to decode capability payload: %v", err)
	}

	if payload.HostNetworkVisibility.Fingerprint != testCapabilityUnavailable {
		t.Fatalf("fingerprint = %q, want %s", payload.HostNetworkVisibility.Fingerprint, testCapabilityUnavailable)
	}
	if containsCapability(payload.Capabilities, capabilityHostNetworkVisibilityFingerprintEnabled) {
		t.Fatalf("capabilities unexpectedly advertised enabled fingerprint: %#v", payload.Capabilities)
	}
	if payload.Sweep.BannerGrab.Status != capabilityStatusUnavailable ||
		payload.Sweep.BannerGrab.Reason != capabilityReasonNetprobeUnavailable {
		t.Fatalf("banner grab capability = %#v, want unavailable/netprobe reason", payload.Sweep.BannerGrab)
	}
}

func TestBuildAgentCapabilityGatewayStatusUsesSidecarProvider(t *testing.T) {
	pl := newTestPushLoop(
		t, &Server{
			config: &ServerConfig{AgentID: desktopConsoleAgentID, Partition: "default"},
			sidecarStatus: fakeSidecarStatusProvider{
				statuses: []sidecar.Status{{Name: "netprobe", State: sidecar.StateRunning, PID: 4321}},
			},
		},
		nil,
		30*time.Second,
		logger.NewTestLogger(),
	)

	status := pl.buildAgentCapabilityGatewayStatus(pl.server.config, pl.server.sidecarStatus, pl.server.addonManager)
	if status == nil {
		t.Fatal("expected agent capability gateway status")
	}
	if status.GetServiceName() != agentCapabilityServiceName {
		t.Fatalf("service_name = %q, want %q", status.GetServiceName(), agentCapabilityServiceName)
	}
	if status.GetAgentId() != desktopConsoleAgentID {
		t.Fatalf("agent_id = %q, want %s", status.GetAgentId(), desktopConsoleAgentID)
	}

	var payload agentCapabilityStatusPayload
	if err := json.Unmarshal(status.GetMessage(), &payload); err != nil {
		t.Fatalf("failed to decode capability payload: %v", err)
	}
	if len(payload.Sidecars) != 1 || payload.Sidecars[0].GetName() != "netprobe" {
		t.Fatalf("payload sidecars = %#v, want netprobe status", payload.Sidecars)
	}
	if payload.HostNetworkVisibility.Fingerprint != testCapabilityEnabled {
		t.Fatalf("fingerprint = %q, want %s", payload.HostNetworkVisibility.Fingerprint, testCapabilityEnabled)
	}
	if !containsCapability(payload.Capabilities, capabilityHostNetworkVisibilityFingerprintEnabled) {
		t.Fatalf("capabilities missing enabled fingerprint: %#v", payload.Capabilities)
	}
}

func TestSweepBannerGrabCapabilityStatusReasons(t *testing.T) {
	t.Parallel()

	runningSidecars := []*proto.SidecarStatus{{Name: "netprobe", State: string(sidecar.StateRunning)}}
	loadedCorpus := agentnetprobe.CorpusRevisions{RecogCorpusLoaded: true}

	noProfile := newTestPushLoop(t, &Server{}, nil, 30*time.Second, logger.NewTestLogger()).
		sweepBannerGrabCapabilityStatus(runningSidecars, loadedCorpus)
	if noProfile.Status != capabilityStatusUnavailable ||
		noProfile.Reason != capabilityReasonNoEnabledSweepProfile {
		t.Fatalf("no-profile status = %#v", noProfile)
	}

	configuredServer := &Server{
		services: []Service{&bannerGrabConfigMockService{enabled: true}},
	}
	pl := newTestPushLoop(t, configuredServer, nil, 30*time.Second, logger.NewTestLogger())

	noSidecar := pl.sweepBannerGrabCapabilityStatus(nil, loadedCorpus)
	if noSidecar.Status != capabilityStatusUnavailable ||
		noSidecar.Reason != capabilityReasonNetprobeUnavailable {
		t.Fatalf("no-sidecar status = %#v", noSidecar)
	}

	noCorpus := pl.sweepBannerGrabCapabilityStatus(runningSidecars, agentnetprobe.CorpusRevisions{})
	if noCorpus.Status != capabilityStatusUnavailable ||
		noCorpus.Reason != capabilityReasonRecogCorpusUnavailable {
		t.Fatalf("no-corpus status = %#v", noCorpus)
	}

	available := pl.sweepBannerGrabCapabilityStatus(runningSidecars, loadedCorpus)
	if available.Status != capabilityStatusAvailable || available.Reason != "" {
		t.Fatalf("available status = %#v", available)
	}
}

func TestSweepBannerGrabCapabilityAdvertisementTransitionsUnavailableWhenNetprobeStops(t *testing.T) {
	t.Parallel()

	cfg := &ServerConfig{AgentID: desktopConsoleAgentID, Partition: "default"}
	pl := newTestPushLoop(
		t, &Server{
			config:   cfg,
			services: []Service{&bannerGrabConfigMockService{enabled: true}},
		},
		nil,
		30*time.Second,
		logger.NewTestLogger(),
	)
	loadedCorpus := agentnetprobe.CorpusRevisions{RecogCorpusLoaded: true}

	runningSidecars := []*proto.SidecarStatus{{Name: "netprobe", State: string(sidecar.StateRunning)}}
	availableStatus := pl.sweepBannerGrabCapabilityStatus(runningSidecars, loadedCorpus)
	availablePayload := decodeAgentCapabilityPayload(t, buildAgentCapabilityStatusResponse(
		getAgentCapabilitiesForSidecars(cfg, runningSidecars, availableStatus.Status == capabilityStatusAvailable, socketProbe{}),
		runningSidecars,
		false,
		loadedCorpus,
		availableStatus,
		0,
	))

	if availablePayload.Sweep.BannerGrab.Status != capabilityStatusAvailable {
		t.Fatalf("available banner grab status = %#v", availablePayload.Sweep.BannerGrab)
	}
	if !containsCapability(availablePayload.Capabilities, capabilitySweepBannerGrabAvailable) {
		t.Fatalf("available capabilities missing banner grab availability: %#v", availablePayload.Capabilities)
	}

	stoppedSidecars := []*proto.SidecarStatus{{Name: "netprobe", State: string(sidecar.StateStopped)}}
	unavailableStatus := pl.sweepBannerGrabCapabilityStatus(stoppedSidecars, loadedCorpus)
	unavailablePayload := decodeAgentCapabilityPayload(t, buildAgentCapabilityStatusResponse(
		getAgentCapabilitiesForSidecars(cfg, stoppedSidecars, unavailableStatus.Status == capabilityStatusAvailable, socketProbe{}),
		stoppedSidecars,
		false,
		loadedCorpus,
		unavailableStatus,
		0,
	))

	if unavailablePayload.Sweep.BannerGrab.Status != capabilityStatusUnavailable ||
		unavailablePayload.Sweep.BannerGrab.Reason != capabilityReasonNetprobeUnavailable {
		t.Fatalf("stopped banner grab status = %#v, want unavailable/netprobe reason", unavailablePayload.Sweep.BannerGrab)
	}
	if containsCapability(unavailablePayload.Capabilities, capabilitySweepBannerGrabAvailable) {
		t.Fatalf("stopped capabilities still advertise available banner grab: %#v", unavailablePayload.Capabilities)
	}
	if !containsCapability(unavailablePayload.Capabilities, capabilitySweepBannerGrabUnavailable) {
		t.Fatalf("stopped capabilities missing unavailable banner grab marker: %#v", unavailablePayload.Capabilities)
	}
}

type bannerGrabConfigMockService struct {
	mockService
	enabled bool
}

func (s *bannerGrabConfigMockService) BannerGrabEnabled() bool {
	return s.enabled
}

func decodeAgentCapabilityPayload(t *testing.T, resp *proto.StatusResponse) agentCapabilityStatusPayload {
	t.Helper()

	var payload agentCapabilityStatusPayload
	if err := json.Unmarshal(resp.GetMessage(), &payload); err != nil {
		t.Fatalf("failed to decode capability payload: %v", err)
	}

	return payload
}

func TestApplyBumblebeeConfigDefersWhenCatalogStoreUnavailable(t *testing.T) {
	dir := t.TempDir()
	pl := &PushLoop{
		server: &Server{
			config: &ServerConfig{
				AgentID: "agent-1",
				Bumblebee: &BumblebeeStatusConfig{
					CatalogPath: filepath.Join(dir, "catalog", "current"),
					ProfilePath: filepath.Join(dir, "profile", "runtime.json"),
					TmpDir:      filepath.Join(dir, "tmp"),
				},
			},
		},
		logger: logger.NewTestLogger(),
	}

	disposition, _ := pl.applyBumblebeeConfig(context.Background(), &proto.BumblebeeConfig{
		Enabled: true,
		Catalog: &proto.BumblebeeCatalogAssignment{
			SnapshotRef: "snapshot-1",
			ObjectKey:   "bumblebee/catalogs/snapshot-1/catalog.json",
			Sha256:      strings.Repeat("0", 64),
		},
	}, nil)

	// A missing object store is transient (it can appear once the agent has a kv address),
	// so it must defer the config-version commit and retry rather than wedge it.
	if disposition != addonDeliveryTransientFailure {
		t.Fatalf("expected Bumblebee config application to transiently defer without an object store, got %v", disposition)
	}
}

func TestApplyBumblebeeConfigStagesCatalogAndWritesRuntimeProfile(t *testing.T) {
	dir := t.TempDir()
	catalogData := []byte(`{"schema_version":"serviceradar.bumblebee.catalog.v1","entries":[]}`)
	sum := sha256.Sum256(catalogData)
	sha := hex.EncodeToString(sum[:])
	profilePath := filepath.Join(dir, "profile", "runtime.json")
	catalogPath := filepath.Join(dir, "catalog", "current")

	pl := &PushLoop{
		server: &Server{
			config: &ServerConfig{
				AgentID: "agent-canonical",
				Bumblebee: &BumblebeeStatusConfig{
					CatalogPath: catalogPath,
					ProfilePath: profilePath,
					TmpDir:      filepath.Join(dir, "tmp"),
				},
			},
			objectStore: fakeBumblebeeObjectStore{data: catalogData},
		},
		logger: logger.NewTestLogger(),
	}

	disposition, _ := pl.applyBumblebeeConfig(context.Background(), &proto.BumblebeeConfig{
		Enabled:           true,
		AgentId:           "agent-from-control-plane",
		RootDiscoveryMode: "explicit",
		ExplicitRoots:     []string{"/srv/app"},
		Ecosystems:        []string{"npm"},
		ScanTimeout:       "3m",
		MaxFindings:       42,
		MaxOutputBytes:    2048,
		Catalog: &proto.BumblebeeCatalogAssignment{
			SnapshotRef: "snapshot-1",
			ObjectKey:   "bumblebee/catalogs/snapshot-1/catalog.json",
			Sha256:      sha,
		},
	}, nil)
	if disposition != addonDeliverySucceeded {
		t.Fatalf("expected Bumblebee config application to succeed, got %v", disposition)
	}

	if current, err := os.ReadFile(catalogPath); err != nil || string(current) != string(catalogData) {
		t.Fatalf("catalog current = %q, err=%v", current, err)
	}

	profileData, err := os.ReadFile(profilePath)
	if err != nil {
		t.Fatalf("read runtime profile: %v", err)
	}
	var profile bumblebee.RuntimeProfile
	if err := json.Unmarshal(profileData, &profile); err != nil {
		t.Fatalf("decode runtime profile: %v", err)
	}
	if profile.AgentID != "agent-canonical" {
		t.Fatalf("profile agent_id = %q, want canonical", profile.AgentID)
	}
	if profile.IncludeHomeRoots == nil || *profile.IncludeHomeRoots ||
		profile.IncludeRoot == nil || *profile.IncludeRoot {
		t.Fatalf("expected explicit-only root discovery profile: %#v", profile)
	}
	if profile.MaxFindings == nil || *profile.MaxFindings != 42 {
		t.Fatalf("profile max findings = %#v, want 42", profile.MaxFindings)
	}
}

func TestApplyBumblebeeConfigSkipsDisabledRuntimeProfileForKubernetesAgent(t *testing.T) {
	dir := t.TempDir()
	profilePath := filepath.Join(dir, "profile", "runtime.json")

	pl := &PushLoop{
		server: &Server{
			config: &ServerConfig{
				AgentID: kubernetesAgentID,
				Bumblebee: &BumblebeeStatusConfig{
					CatalogPath: filepath.Join(dir, "catalog", "current"),
					ProfilePath: profilePath,
					TmpDir:      filepath.Join(dir, "tmp"),
				},
			},
		},
		logger: logger.NewTestLogger(),
	}

	disposition, _ := pl.applyBumblebeeConfig(context.Background(), &proto.BumblebeeConfig{
		Enabled: false,
	}, nil)
	if disposition != addonDeliverySucceeded {
		t.Fatalf("expected disabled Kubernetes Bumblebee config application to succeed, got %v", disposition)
	}
	if _, err := os.Stat(profilePath); !os.IsNotExist(err) {
		t.Fatalf("expected no runtime profile to be written, stat err=%v", err)
	}
}

func TestEvaluateStatusPushHeartbeat(t *testing.T) {
	pl := newTestPushLoop(t, nil, nil, 30*time.Second, logger.NewTestLogger())
	statuses := []*proto.GatewayServiceStatus{
		{
			ServiceName: "sweep",
			ServiceType: "sweep",
			Source:      "status",
			Available:   true,
			Message:     []byte(`{"state":"ok"}`),
		},
	}

	start := time.Now()
	initial := pl.evaluateStatusPush(statuses, start)
	if !initial.shouldPush || initial.reason != statusPushReasonInitial {
		t.Fatalf("expected initial push, got %+v", initial)
	}
	pl.recordStatusPush(initial.signature, start)

	beforeHeartbeat := pl.evaluateStatusPush(statuses, start.Add(pl.getStatusHeartbeatInterval()/2))
	if beforeHeartbeat.shouldPush {
		t.Fatalf("expected no push before heartbeat, got %+v", beforeHeartbeat)
	}

	afterHeartbeat := pl.evaluateStatusPush(statuses, start.Add(pl.getStatusHeartbeatInterval()+time.Second))
	if !afterHeartbeat.shouldPush || afterHeartbeat.reason != statusPushReasonHeartbeat {
		t.Fatalf("expected heartbeat push, got %+v", afterHeartbeat)
	}
}

type fakeSidecarStatusProvider struct {
	statuses []sidecar.Status
}

func (f fakeSidecarStatusProvider) Status() []sidecar.Status {
	return f.statuses
}

type fakeBumblebeeObjectStore struct {
	data []byte
}

func (f fakeBumblebeeObjectStore) DownloadObject(context.Context, string) ([]byte, error) {
	return append([]byte(nil), f.data...), nil
}

func TestApplyConfigResponse_SkipsRedundantReapplyOnUnchangedVersion(t *testing.T) {
	t.Parallel()

	pl := &PushLoop{
		logger: logger.NewTestLogger(),
		server: &Server{config: &ServerConfig{AgentID: "agent-test"}},
	}
	pl.setConfigVersion("cfg-v1")

	// The control stream re-pushes a fresh (not_modified:false) config on every gateway
	// dependency write. A config whose version equals the one already applied must be a
	// no-op that still returns true (so the caller ACKs) without re-running the apply
	// pipeline; the matching version short-circuits before any sub-config is touched.
	resp := &proto.AgentConfigResponse{
		ConfigVersion: "cfg-v1",
	}

	if !pl.applyConfigResponse(context.Background(), resp, "control") {
		t.Fatal("applyConfigResponse(unchanged version) = false, want true (ack without re-apply)")
	}
	if got := pl.getConfigVersion(); got != "cfg-v1" {
		t.Fatalf("getConfigVersion() = %q, want unchanged %q", got, "cfg-v1")
	}
}

func TestCollectAllStatusesMapperRunReportTruncationAndEmptyJobIDSkip(t *testing.T) {
	t.Parallel()

	mapperSvc, err := NewMapperService(&mapper.Config{Workers: 1, MaxActiveJobs: 1}, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}

	if err := mapperSvc.publisher.PublishRunReport(t.Context(), &mapper.RunReport{
		JobID:       "",
		DiscoveryID: "disc-ignored",
		Status:      "error",
		Error:       "should be skipped",
	}); err != nil {
		t.Fatal(err)
	}

	longUTF8Err := strings.Repeat("é", 200) // 400 bytes
	if err := mapperSvc.publisher.PublishRunReport(t.Context(), &mapper.RunReport{
		JobID:          "job-uuid-42",
		JobName:        "core-switches",
		DiscoveryID:    "disc-42",
		TriggerSource:  "manual",
		Status:         "error",
		Error:          longUTF8Err,
		InterfaceCount: 0,
		TotalSeeds:     2,
		FailedSeeds:    2,
		CompletedAt:    "2026-12-25T17:00:00Z",
	}); err != nil {
		t.Fatal(err)
	}

	pl := newTestPushLoop(t, &Server{
		config:        &ServerConfig{AgentID: "agent-1", Partition: "default"},
		mapperService: mapperSvc,
	}, nil, 30*time.Second, logger.NewTestLogger())

	statuses := pl.collectAllStatuses(t.Context())
	var found *proto.GatewayServiceStatus
	for _, st := range statuses {
		if st.GetServiceType() == mapperRunStatusType {
			if found != nil {
				t.Fatalf("expected exactly one mapper_run_status entry, got multiple")
			}
			found = st
		}
	}
	if found == nil {
		t.Fatal("expected mapper_run_status entry in collectAllStatuses")
	}
	if found.GetServiceName() != "mapper_job:job-uuid-42" || found.GetAvailable() || found.GetSource() != "status" {
		t.Fatalf("unexpected status metadata: %+v", found)
	}
	if len(found.GetMessage()) >= 4096 {
		t.Fatalf("summary message exceeded 4096 bytes: %d", len(found.GetMessage()))
	}

	var decoded mapper.RunReport
	if err := json.Unmarshal(found.GetMessage(), &decoded); err != nil {
		t.Fatalf("expected valid JSON payload after UTF-8 truncation, got err=%v raw=%s", err, found.GetMessage())
	}
	if len(decoded.Error) > 256 || !utf8.ValidString(decoded.Error) {
		t.Fatalf("decoded error invalid or >256 bytes: len=%d valid=%v", len(decoded.Error), utf8.ValidString(decoded.Error))
	}
}

type mapperRunReportTestGateway struct {
	proto.UnimplementedAgentGatewayServiceServer

	mu         sync.Mutex
	failNext   bool
	unacked    bool
	onPush     func(*proto.GatewayStatusRequest)
	pushedReqs []*proto.GatewayStatusRequest
}

func (g *mapperRunReportTestGateway) Hello(context.Context, *proto.AgentHelloRequest) (*proto.AgentHelloResponse, error) {
	return &proto.AgentHelloResponse{Accepted: true, AgentId: "agent-1", GatewayId: "gw-ack-test"}, nil
}

func (g *mapperRunReportTestGateway) PushStatus(
	_ context.Context,
	req *proto.GatewayStatusRequest,
) (*proto.GatewayStatusResponse, error) {
	g.mu.Lock()
	fail := g.failNext
	unacked := g.unacked
	onPush := g.onPush
	g.pushedReqs = append(g.pushedReqs, req)
	g.mu.Unlock()

	if onPush != nil {
		onPush(req)
	}
	if fail {
		return nil, status.Error(codes.Unavailable, "gateway unavailable")
	}
	if unacked {
		return &proto.GatewayStatusResponse{Received: false}, nil
	}
	return &proto.GatewayStatusResponse{Received: true}, nil
}

func TestPushStatusAcksMapperRunReportsOnlyAfterConfirmedDelivery(t *testing.T) {
	t.Setenv("SR_ALLOW_INSECURE", "true")

	gw := &mapperRunReportTestGateway{failNext: true}
	lis, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	grpcServer := grpc.NewServer()
	proto.RegisterAgentGatewayServiceServer(grpcServer, gw)
	go func() { _ = grpcServer.Serve(lis) }()
	t.Cleanup(func() {
		grpcServer.Stop()
		_ = lis.Close()
	})

	client := agentgateway.NewGatewayClient(lis.Addr().String(), nil, logger.NewTestLogger())
	if err := client.Connect(t.Context()); err != nil {
		t.Fatalf("connect gateway client: %v", err)
	}
	t.Cleanup(func() { _ = client.Disconnect() })

	mapperSvc, err := NewMapperService(&mapper.Config{Workers: 1, MaxActiveJobs: 1}, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	if err := mapperSvc.publisher.PublishRunReport(t.Context(), &mapper.RunReport{
		JobID:       "job-ack-1",
		DiscoveryID: "disc-ack-1",
		Status:      "error",
		Error:       "all seeds failed",
	}); err != nil {
		t.Fatal(err)
	}

	pl := newTestPushLoop(t, &Server{
		config:        &ServerConfig{AgentID: "agent-1", Partition: "default", HostIP: "192.0.2.10"},
		mapperService: mapperSvc,
	}, client, 30*time.Second, logger.NewTestLogger())
	if err := pl.enrollOnce(t.Context()); err != nil {
		t.Fatalf("enroll: %v", err)
	}

	// Cycle 1: PushStatus fails -> report must stay unacked.
	pl.pushStatus(t.Context())
	if pending := mapperSvc.PeekRunReports(); len(pending) != 1 || pending[0].DiscoveryID != "disc-ack-1" {
		t.Fatalf("report lost after failed PushStatus: %+v", pending)
	}

	// Cycle 2: PushStatus returns Received: false -> report must stay unacked.
	if err := client.Connect(t.Context()); err != nil {
		t.Fatalf("reconnect: %v", err)
	}
	if err := pl.enrollOnce(t.Context()); err != nil {
		t.Fatalf("re-enroll: %v", err)
	}
	gw.mu.Lock()
	gw.failNext = false
	gw.unacked = true
	gw.mu.Unlock()

	pl.pushStatus(t.Context())
	if pending := mapperSvc.PeekRunReports(); len(pending) != 1 || pending[0].DiscoveryID != "disc-ack-1" {
		t.Fatalf("report lost after unacked PushStatus: %+v", pending)
	}

	// Cycle 3: While PushStatus is in flight for disc-ack-1, a newer run disc-ack-2 is published.
	// Acking disc-ack-1 must preserve disc-ack-2.
	gw.mu.Lock()
	gw.unacked = false
	gw.onPush = func(_ *proto.GatewayStatusRequest) {
		_ = mapperSvc.publisher.PublishRunReport(context.Background(), &mapper.RunReport{
			JobID:       "job-ack-1",
			DiscoveryID: "disc-ack-2",
			Status:      "success",
		})
	}
	gw.mu.Unlock()

	pl.pushStatus(t.Context())
	pending := mapperSvc.PeekRunReports()
	if len(pending) != 1 || pending[0].DiscoveryID != "disc-ack-2" {
		t.Fatalf("expected newer disc-ack-2 to survive ack of disc-ack-1, got %+v", pending)
	}

	// Cycle 4: PushStatus delivers disc-ack-2 and acks it.
	gw.mu.Lock()
	gw.onPush = nil
	gw.mu.Unlock()

	pl.pushStatus(t.Context())
	if pending := mapperSvc.PeekRunReports(); len(pending) != 0 {
		t.Fatalf("expected all reports acked after cycle 4, got %+v", pending)
	}
}
