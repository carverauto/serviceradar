package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/mapper"
	"github.com/carverauto/serviceradar/proto"
)

const networkOpsContact = "Network Operations"

func TestBuildMapperDeviceMetadataAddsSysOwnerAlias(t *testing.T) {
	device := &mapper.DiscoveredDevice{
		DeviceID:    "sr:test-device",
		SysContact:  networkOpsContact,
		SysDescr:    "Ubiquiti UniFi UDM-Pro",
		SysLocation: "Rack A",
	}

	metadata := buildMapperDeviceMetadata(device)

	if got := metadata["sys_contact"]; got != networkOpsContact {
		t.Fatalf("expected sys_contact to be populated, got %q", got)
	}

	if got := metadata["sys_owner"]; got != networkOpsContact {
		t.Fatalf("expected sys_owner alias to be populated, got %q", got)
	}

	if got := metadata["sys_descr"]; got != "Ubiquiti UniFi UDM-Pro" {
		t.Fatalf("expected sys_descr to be populated, got %q", got)
	}
	if got := metadata["snmp_description"]; got != "Ubiquiti UniFi UDM-Pro" {
		t.Fatalf("expected snmp_description to be populated, got %q", got)
	}

	if got := metadata["sys_location"]; got != "Rack A" {
		t.Fatalf("expected sys_location to be populated, got %q", got)
	}
	if got := metadata["snmp_location"]; got != "Rack A" {
		t.Fatalf("expected snmp_location to be populated, got %q", got)
	}
	if got := metadata["snmp_owner"]; got != networkOpsContact {
		t.Fatalf("expected snmp_owner alias to be populated, got %q", got)
	}
}

func TestPublishDeviceIncludesSNMPFingerprint(t *testing.T) {
	publisher := NewMapperResultPublisher()
	device := &mapper.DiscoveredDevice{
		DeviceID: "sr:test-device",
		IP:       "192.168.1.1",
		SNMPFingerprint: &mapper.SNMPFingerprint{
			System: &mapper.SNMPSystemFingerprint{
				SysName:      "farm01",
				SysDescr:     "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324",
				SysObjectID:  ".1.3.6.1.4.1.8072.3.2.10",
				SysContact:   "ops",
				SysLocation:  "lab",
				IPForwarding: 1,
			},
			Bridge: &mapper.SNMPBridgeFingerprint{
				BridgeBaseMAC:          "F4:92:BF:75:C7:2B",
				BridgePortCount:        8,
				STPForwardingPortCount: 6,
			},
		},
	}

	if err := publisher.PublishDevice(context.Background(), device); err != nil {
		t.Fatalf("expected PublishDevice to succeed, got error: %v", err)
	}

	updates, ok := publisher.Drain(1)
	if !ok || len(updates) != 1 {
		t.Fatalf("expected one published device update")
	}

	fp, ok := updates[0]["snmp_fingerprint"].(map[string]interface{})
	if !ok {
		t.Fatalf("expected snmp_fingerprint map in update")
	}

	system, ok := fp["system"].(map[string]interface{})
	if !ok {
		t.Fatalf("expected snmp_fingerprint.system map in update")
	}

	if got := system["sys_name"]; got != "farm01" {
		t.Fatalf("expected sys_name=farm01, got %v", got)
	}

	if got := system["ip_forwarding"]; got != int32(1) {
		t.Fatalf("expected ip_forwarding=1, got %v", got)
	}
}

func TestBuildMapperInterfacePayloadDoesNotSynthesizeDeviceID(t *testing.T) {
	updates := []map[string]interface{}{
		{
			"device_ip": "192.168.10.154",
			"if_index":  7,
			"if_name":   "eth0",
		},
	}

	payload, err := buildMapperInterfacePayload(updates, "agent-1", "default")
	if err != nil {
		t.Fatalf("expected payload build to succeed, got error: %v", err)
	}

	var got []map[string]interface{}
	if err := json.Unmarshal(payload, &got); err != nil {
		t.Fatalf("expected valid JSON payload, got error: %v", err)
	}

	if len(got) != 1 {
		t.Fatalf("expected one record, got %d", len(got))
	}

	if _, exists := got[0]["device_id"]; exists {
		t.Fatalf("expected device_id to remain unset when missing at source, got %v", got[0]["device_id"])
	}
}

func TestBuildMapperTopologyPayloadDoesNotSynthesizeEndpointIDs(t *testing.T) {
	updates := []map[string]interface{}{
		{
			"protocol":           "lldp",
			"local_device_ip":    "192.168.10.1",
			"neighbor_mgmt_addr": "192.168.10.154",
			"local_if_index":     11,
		},
	}

	payload, err := buildMapperTopologyPayload(updates, "agent-1", "default")
	if err != nil {
		t.Fatalf("expected payload build to succeed, got error: %v", err)
	}

	var got []map[string]interface{}
	if err := json.Unmarshal(payload, &got); err != nil {
		t.Fatalf("expected valid JSON payload, got error: %v", err)
	}

	if len(got) != 1 {
		t.Fatalf("expected one record, got %d", len(got))
	}

	if _, exists := got[0]["local_device_id"]; exists {
		t.Fatalf(
			"expected local_device_id to remain unset when missing at source, got %v",
			got[0]["local_device_id"],
		)
	}

	if _, exists := got[0]["neighbor_device_id"]; exists {
		t.Fatalf(
			"expected neighbor_device_id to remain unset when missing at source, got %v",
			got[0]["neighbor_device_id"],
		)
	}
}

func TestPublishTopologyLinkSkipsCandidateOnlyLinks(t *testing.T) {
	publisher := NewMapperResultPublisher()

	err := publisher.PublishTopologyLink(context.Background(), &mapper.TopologyLink{
		LocalDeviceIP: "192.168.1.16",
		LocalIfIndex:  5,
		Metadata: map[string]string{
			"candidate_only": "true",
			"source":         "snmp-arp-only",
		},
	})
	if err != nil {
		t.Fatalf("expected PublishTopologyLink to succeed, got error: %v", err)
	}

	updates, ok := publisher.DrainTopology(10)
	if ok || len(updates) != 0 {
		t.Fatalf("expected candidate-only topology link to be dropped, got %+v", updates)
	}
}

func TestBuildMapperTopologyPayloadSkipsCandidateOnlyLinks(t *testing.T) {
	updates := []map[string]interface{}{
		{
			"protocol":           "lldp",
			"local_device_ip":    "192.168.10.1",
			"neighbor_mgmt_addr": "192.168.10.154",
			"local_if_index":     11,
		},
		{
			"protocol":           "snmp-l2",
			"local_device_ip":    "192.168.1.16",
			"neighbor_mgmt_addr": "192.168.1.1",
			"local_if_index":     5,
			"metadata": map[string]string{
				"candidate_only": "true",
				"source":         "snmp-arp-only",
			},
		},
	}

	payload, err := buildMapperTopologyPayload(updates, "agent-1", "default")
	if err != nil {
		t.Fatalf("expected payload build to succeed, got error: %v", err)
	}

	var got []map[string]interface{}
	if err := json.Unmarshal(payload, &got); err != nil {
		t.Fatalf("expected valid JSON payload, got error: %v", err)
	}

	if len(got) != 1 {
		t.Fatalf("expected one non-candidate record, got %d", len(got))
	}

	if got[0]["local_device_ip"] != "192.168.10.1" {
		t.Fatalf("expected non-candidate topology link to remain, got %v", got[0]["local_device_ip"])
	}
}

func mapperServiceConfig(t *testing.T, seed, community string) *mapper.Config {
	t.Helper()

	raw := fmt.Sprintf(`{"mapper":{"workers":1,"scheduled_jobs":[
		{"name":"manual","enabled":true,"interval":"1h","type":"basic","discovery_mode":"api","seeds":[%q],
			"credentials":{"target_specific":{"192.0.2.62":{"version":"v2c","community":%q}}}}
	]}}`, seed, community)
	parsed, err := parseGatewayMapperConfig([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := buildMapperEngineConfig(parsed, &ServerConfig{AgentID: "agent-example"}, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	return cfg
}

func TestMapperServiceKeepsRunsAcrossTargetCredentialChanges(t *testing.T) {
	service, err := NewMapperService(mapperServiceConfig(t, "192.0.2.61", "example-one"), logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = service.Stop(context.Background()) })

	apply := func(hash, seed, community string) {
		t.Helper()
		if err := service.ApplyMapperConfig(mapperServiceConfig(t, seed, community), hash); err != nil {
			t.Fatal(err)
		}
		if got := service.GetConfigHash(); got != hash {
			t.Fatalf("hash = %q, want %q", got, hash)
		}
	}
	apply("one", "192.0.2.61", "example-one")

	id, err := service.RunScheduledJob(t.Context(), "manual")
	if err != nil {
		t.Fatal(err)
	}

	apply("two", "192.0.2.61", "example-two")
	if _, err := service.engine.GetDiscoveryStatus(t.Context(), id); err != nil {
		t.Fatalf("a target credential change discarded an existing run: %v", err)
	}

	apply("three", "192.0.2.63", "example-two")
	if _, err := service.engine.GetDiscoveryStatus(t.Context(), id); err == nil {
		t.Fatal("a seed change must replace the running schedule")
	}
}

func TestMapperServiceRecoversAfterRejectedConfig(t *testing.T) {
	valid := mapperServiceConfig(t, "192.0.2.61", "example-one")
	service, err := NewMapperService(valid, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = service.Stop(context.Background()) })
	if err := service.ApplyMapperConfig(valid, "valid"); err != nil {
		t.Fatal(err)
	}

	invalid := mapperServiceConfig(t, "192.0.2.61", "example-one")
	invalid.ScheduledJobs[0].Seeds = nil
	if err := service.ApplyMapperConfig(invalid, "invalid"); err == nil {
		t.Fatal("an enabled job without seeds must be rejected")
	}

	if err := service.ApplyMapperConfig(mapperServiceConfig(t, "192.0.2.61", "example-one"), "valid"); err != nil {
		t.Fatal(err)
	}
	if _, err := service.RunScheduledJob(t.Context(), "manual"); err != nil {
		t.Fatalf("the service did not recover: %v", err)
	}
}

func mapperGatewayConfig(t *testing.T, hash, community string) []byte {
	t.Helper()

	return []byte(fmt.Sprintf(`{"mapper":{"workers":1,"config_hash":%q,"scheduled_jobs":[
		{"name":"query","enabled":false,"interval":"1h","type":"basic","discovery_mode":"api","seeds":[],
			"credentials":{"target_specific":{"192.0.2.62":{"version":"v2c","community":%q}}}},
		{"name":"manual","enabled":false,"interval":"1h","type":"basic","discovery_mode":"api","seeds":["192.0.2.61"]}
	]}}`, hash, community))
}

func TestMapperCommandRunsOnlyWithItsConfiguration(t *testing.T) {
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{
		logger: logger.NewTestLogger(),
		server: &Server{config: &ServerConfig{AgentID: "agent-example"}},
	}
	t.Cleanup(func() {
		if loop.server.mapperService != nil {
			_ = loop.server.mapperService.Stop(context.Background())
		}
	})

	run := func(id, payload string) *proto.CommandResult {
		t.Helper()
		loop.handleCommand(t.Context(), &proto.CommandRequest{
			CommandId: id, CommandType: commandTypeMapperRun, PayloadJson: []byte(payload),
		}, sender)

		return waitForCommandResult(t, stream, id)
	}
	const first = `{"job_name":"query","seeds":["192.0.2.62"],"config_hash":"first"}`

	loop.applyMapperConfig(mapperGatewayConfig(t, "first", "example-one"))
	if result := run("paired", first); !result.GetSuccess() {
		t.Fatalf("paired run was refused: %s", result.GetMessage())
	}

	loop.applyMapperConfig(mapperGatewayConfig(t, "second", "example-two"))
	if result := run("overtaken", first); result.GetSuccess() || result.GetMessage() != errMapperConfigChanged.Error() {
		t.Fatalf("a run started with another configuration: %v", result)
	}

	for id, payload := range map[string]string{
		"current":  `{"job_name":"query","seeds":["192.0.2.62"],"config_hash":"second"}`,
		"unpinned": `{"job_name":"query","seeds":["192.0.2.62"]}`,
		"manual":   `{"job_name":"manual"}`,
	} {
		if result := run(id, payload); !result.GetSuccess() {
			t.Fatalf("%s run was refused: %s", id, result.GetMessage())
		}
	}
}

// newDeferredMapperLoop returns a loop, a configuration that it can commit, and one
// whose mapper section applies while its Bumblebee section defers the commit.
func newDeferredMapperLoop(t *testing.T) (*PushLoop, *proto.AgentConfigResponse, *proto.AgentConfigResponse) {
	t.Helper()
	dir := t.TempDir()
	loop := newTestPushLoop(t, &Server{config: &ServerConfig{
		AgentID: "agent-example",
		Bumblebee: &BumblebeeStatusConfig{
			CatalogPath: filepath.Join(dir, "catalog", "current"),
			ProfilePath: filepath.Join(dir, "profile", "runtime.json"),
			TmpDir:      filepath.Join(dir, "tmp"),
		},
	}}, nil, 30*time.Second, logger.NewTestLogger())
	t.Cleanup(func() {
		if loop.server.mapperService != nil {
			_ = loop.server.mapperService.Stop(context.Background())
		}
	})

	committed := &proto.AgentConfigResponse{
		ConfigVersion: "config-b", ConfigJson: mapperGatewayConfig(t, "hash-b", "example-b"),
	}
	deferred := &proto.AgentConfigResponse{
		ConfigVersion: "config-a", ConfigJson: mapperGatewayConfig(t, "hash-a", "example-a"),
		BumblebeeConfig: &proto.BumblebeeConfig{
			Enabled: true,
			Catalog: &proto.BumblebeeCatalogAssignment{
				SnapshotRef: "snapshot-1",
				ObjectKey:   "bumblebee/catalogs/snapshot-1/catalog.json",
				Sha256:      strings.Repeat("0", 64),
			},
		},
	}

	return loop, committed, deferred
}

func TestConfigPollRestoresTheCommittedMapperOnlyFromAFullConfig(t *testing.T) {
	loop, committed, deferred := newDeferredMapperLoop(t)
	notModified := &proto.AgentConfigResponse{NotModified: true}
	requests := make(chan string, 1)
	responses := make(chan *proto.AgentConfigResponse, 1)
	attachPollGateway(t, loop, func(req *proto.AgentConfigRequest) *proto.AgentConfigResponse {
		requests <- req.GetConfigVersion()
		return cloneConfig(<-responses)
	})
	connected := loop.gateway

	// A nil answer is a failed fetch.
	for i, step := range []struct {
		answer    *proto.AgentConfigResponse
		requested string
		active    string
	}{
		{committed, "", "hash-b"},
		{notModified, "config-b", "hash-b"},
		{deferred, "config-b", "hash-a"},
		{notModified, "", "hash-a"},
		{nil, "", "hash-a"},
		{deferred, "", "hash-a"},
		{committed, "", "hash-b"},
		{notModified, "config-b", "hash-b"},
	} {
		if step.answer == nil {
			loop.gateway = agentgateway.NewGatewayClient("127.0.0.1:0", nil, logger.NewTestLogger())
			loop.fetchAndApplyConfig(t.Context())
			loop.gateway = connected
		} else {
			responses <- step.answer
			loop.fetchAndApplyConfig(t.Context())
			if got := <-requests; got != step.requested {
				t.Fatalf("step %d requested %q, want %q", i, got, step.requested)
			}
		}
		if got := loop.server.mapperService.GetConfigHash(); got != step.active {
			t.Fatalf("step %d runs %q, want %q", i, got, step.active)
		}
		if got := loop.getConfigVersion(); got != "config-b" {
			t.Fatalf("step %d committed %q, want config-b", i, got)
		}
	}
}

func TestMapperRunsFollowTheCommittedConfigAfterADeferredApply(t *testing.T) {
	loop, committed, deferred := newDeferredMapperLoop(t)
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	commands := 0
	run := func(hash string) *proto.CommandResult {
		t.Helper()
		commands++
		id := fmt.Sprintf("run-%d", commands)
		loop.handleCommand(t.Context(), &proto.CommandRequest{
			CommandId: id, CommandType: commandTypeMapperRun,
			PayloadJson: []byte(fmt.Sprintf(`{"job_name":"query","seeds":["192.0.2.62"],"config_hash":%q}`, hash)),
		}, sender)

		return waitForCommandResult(t, stream, id)
	}

	if !loop.applyConfigResponse(t.Context(), committed, "poll") {
		t.Fatal("the first configuration was not committed")
	}
	engine := loop.server.mapperService.engine

	// A nil configuration is a push that the gateway suppressed.
	for i, step := range []struct {
		config *proto.AgentConfigResponse
		active string
		run    string
	}{
		{deferred, "hash-a", "hash-a"},
		{nil, "hash-a", "hash-b"},
		{deferred, "hash-a", "hash-a"},
		{&proto.AgentConfigResponse{NotModified: true}, "hash-a", "hash-b"},
		{deferred, "hash-a", "hash-a"},
		{committed, "hash-b", "hash-b"},
		{committed, "hash-b", "hash-b"},
	} {
		if step.config != nil {
			loop.applyConfigResponse(t.Context(), step.config, "poll")
		}
		if got := loop.getConfigVersion(); got != "config-b" {
			t.Fatalf("step %d committed %q, want config-b", i, got)
		}
		if got := loop.server.mapperService.GetConfigHash(); got != step.active {
			t.Fatalf("step %d runs %q, want %q", i, got, step.active)
		}
		if result := run(step.run); !result.GetSuccess() {
			t.Fatalf("step %d refused the run for %s: %s", i, step.run, result.GetMessage())
		}
	}

	if result := run("hash-c"); result.GetSuccess() || result.GetMessage() != errMapperConfigChanged.Error() {
		t.Fatalf("a run started with a configuration the agent does not hold: %v", result)
	}
	if loop.server.mapperService.engine != engine {
		t.Fatal("a credential change restarted the mapper engine")
	}
}

func TestMapperCommandStartsBeforeTheNextStreamMessage(t *testing.T) {
	stream := &fakeControlStreamClient{}
	sender := newControlStreamSender(stream)
	loop := &PushLoop{
		logger: logger.NewTestLogger(),
		server: &Server{config: &ServerConfig{AgentID: "agent-example"}},
	}
	t.Cleanup(func() { _ = loop.server.mapperService.Stop(context.Background()) })

	for i := range 20 {
		hash := fmt.Sprintf("hash-%d", i)
		loop.applyMapperConfig(mapperGatewayConfig(t, hash, "example-"+hash))
		loop.handleCommand(t.Context(), &proto.CommandRequest{
			CommandId: hash, CommandType: commandTypeMapperRun,
			PayloadJson: []byte(fmt.Sprintf(`{"job_name":"query","seeds":["192.0.2.62"],"config_hash":%q}`, hash)),
		}, sender)
	}

	for i := range 20 {
		if result := waitForCommandResult(t, stream, fmt.Sprintf("hash-%d", i)); !result.GetSuccess() {
			t.Fatalf("run %d was overtaken by a later configuration: %s", i, result.GetMessage())
		}
	}
}

func TestMapperResultPublisherRunReportPeekAndAck(t *testing.T) {
	t.Parallel()

	publisher := NewMapperResultPublisher()

	// Reports with empty JobID must be ignored.
	if err := publisher.PublishRunReport(t.Context(), &mapper.RunReport{
		JobID:       "   ",
		DiscoveryID: "disc-empty",
		Status:      "error",
	}); err != nil {
		t.Fatalf("PublishRunReport(empty job_id) error = %v", err)
	}
	if reports := publisher.PeekRunReports(); len(reports) != 0 {
		t.Fatalf("expected empty JobID report to be skipped, got %+v", reports)
	}

	if err := publisher.PublishRunReport(t.Context(), &mapper.RunReport{
		JobID:       "job-1",
		DiscoveryID: "disc-1",
		Status:      "error",
		Error:       "seed failed",
	}); err != nil {
		t.Fatalf("PublishRunReport(disc-1) error = %v", err)
	}
	if err := publisher.PublishRunReport(t.Context(), &mapper.RunReport{
		JobID:       "job-2",
		DiscoveryID: "disc-2",
		Status:      "success",
	}); err != nil {
		t.Fatalf("PublishRunReport(disc-2) error = %v", err)
	}

	peeked := publisher.PeekRunReports()
	if len(peeked) != 2 {
		t.Fatalf("peeked %d reports, want 2", len(peeked))
	}

	// Simulate newer run completing for job-1 before ack for disc-1 arrives.
	if err := publisher.PublishRunReport(t.Context(), &mapper.RunReport{
		JobID:       "job-1",
		DiscoveryID: "disc-1b",
		Status:      "success",
	}); err != nil {
		t.Fatalf("PublishRunReport(disc-1b) error = %v", err)
	}

	publisher.AckRunReports([]RunReportAck{
		{JobID: "job-1", DiscoveryID: "disc-1"},
		{JobID: "job-2", DiscoveryID: "disc-2"},
	})

	remaining := publisher.PeekRunReports()
	if len(remaining) != 1 || remaining[0].JobID != "job-1" || remaining[0].DiscoveryID != "disc-1b" {
		t.Fatalf("unexpected remaining reports after ack: %+v", remaining)
	}

	publisher.AckRunReports([]RunReportAck{{JobID: "job-1", DiscoveryID: "disc-1b"}})
	if remaining := publisher.PeekRunReports(); len(remaining) != 0 {
		t.Fatalf("expected all reports acked, got %+v", remaining)
	}
}

func TestMapperResultPublisherSweepRunReportDoesNotClobberPendingScheduledReport(t *testing.T) {
	t.Parallel()

	publisher := NewMapperResultPublisher()

	if err := publisher.PublishRunReport(t.Context(), &mapper.RunReport{
		JobID:         "job-1",
		DiscoveryID:   "disc-scheduled",
		TriggerSource: "scheduled",
		Status:        "error",
		Error:         "192.0.2.10: timeout",
	}); err != nil {
		t.Fatalf("PublishRunReport(scheduled) error = %v", err)
	}
	if err := publisher.PublishRunReport(t.Context(), &mapper.RunReport{
		JobID:         "job-1",
		DiscoveryID:   "disc-sweep",
		TriggerSource: "sweep",
		Status:        "success",
	}); err != nil {
		t.Fatalf("PublishRunReport(sweep) error = %v", err)
	}

	pending := publisher.PeekRunReports()
	if len(pending) != 2 {
		t.Fatalf("expected scheduled and sweep reports pending, got %+v", pending)
	}
	byDiscovery := map[string]*mapper.RunReport{}
	for _, report := range pending {
		byDiscovery[report.DiscoveryID] = report
	}
	if r := byDiscovery["disc-scheduled"]; r == nil || r.Status != "error" || r.Error != "192.0.2.10: timeout" {
		t.Fatalf("scheduled report lost or altered: %+v", pending)
	}
	if byDiscovery["disc-sweep"] == nil {
		t.Fatalf("sweep report missing: %+v", pending)
	}

	publisher.AckRunReports([]RunReportAck{{JobID: "job-1", DiscoveryID: "disc-sweep"}})
	remaining := publisher.PeekRunReports()
	if len(remaining) != 1 || remaining[0].DiscoveryID != "disc-scheduled" {
		t.Fatalf("acking sweep report should leave scheduled report, got %+v", remaining)
	}

	publisher.AckRunReports([]RunReportAck{{JobID: "job-1", DiscoveryID: "disc-scheduled"}})
	if remaining := publisher.PeekRunReports(); len(remaining) != 0 {
		t.Fatalf("expected all reports acked, got %+v", remaining)
	}
}

func TestMapperServiceRunScheduledJobWithTriggerForwardsTriggerSource(t *testing.T) {
	t.Parallel()

	raw := `{"mapper":{"workers":1,"config_hash":"h1","scheduled_jobs":[
		{"name":"job-a","enabled":false,"interval":"1h","type":"basic","discovery_mode":"api","seeds":["192.0.2.10"],
			"options":{"mapper_job_id":"uuid-a"}}
	]}}`
	parsed, err := parseGatewayMapperConfig([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := buildMapperEngineConfig(parsed, &ServerConfig{AgentID: "agent-example"}, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	service, err := NewMapperService(cfg, logger.NewTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	service.configHash = "h1"

	if _, err := service.RunScheduledJobWithTrigger(t.Context(), "job-a", []string{"192.0.2.20"}, "h1", "sweep"); err != nil {
		t.Fatalf("RunScheduledJobWithTrigger(sweep) error = %v", err)
	}

	// Subsequent run without trigger_source must not retain "sweep".
	if _, err := service.RunScheduledJobWithTrigger(t.Context(), "job-a", nil, "h1", ""); err != nil {
		t.Fatalf("RunScheduledJobWithTrigger(empty) error = %v", err)
	}

	if _, exists := service.config.ScheduledJobs[0].Options["trigger_source"]; exists {
		t.Fatalf("scheduled job options mutated: %+v", service.config.ScheduledJobs[0].Options)
	}
}

func TestMapperResultPublisherL2AndRoutingSnapshots(t *testing.T) {
	pub := NewMapperResultPublisher()

	var l2Pub mapper.L2InventoryPublisher = pub
	var routingPub mapper.RoutingSnapshotPublisher = pub

	l2Snap := &mapper.L2InventorySnapshot{
		DeviceUID:  "sr:sw-1",
		TargetIP:   "192.0.2.10",
		Generation: 42,
		Complete:   true,
		VLANs: []mapper.VLANEntry{
			{VLANID: 100, Name: "CORP", Status: "active", TaggedPorts: []string{}, UntaggedPorts: []string{"Ethernet1/1"}},
		},
	}
	if err := l2Pub.PublishL2Inventory(t.Context(), l2Snap); err != nil {
		t.Fatalf("PublishL2Inventory error = %v", err)
	}

	routingSnap := &mapper.RoutingSnapshot{
		DeviceUID: "sr:edge-1",
		TargetIP:  "192.0.2.1",
		BGPPeers: []mapper.BGPPeerSnapshot{
			{VRF: "default", PeerIP: "198.51.100.2", RemoteASN: 64500, State: "established", Source: "snmp"},
		},
	}
	if err := routingPub.PublishRoutingSnapshot(t.Context(), routingSnap); err != nil {
		t.Fatalf("PublishRoutingSnapshot error = %v", err)
	}

	l2Pending := pub.PeekL2Snapshots()
	if len(l2Pending) != 1 || l2Pending[0].DeviceUID != "sr:sw-1" {
		t.Fatalf("unexpected pending L2 snapshots: %+v", l2Pending)
	}
	pub.AckL2Snapshots([]SnapshotAck{{DeviceUID: "sr:sw-1", Generation: 42}})
	if len(pub.PeekL2Snapshots()) != 0 {
		t.Fatalf("expected L2 snapshot queue empty after ack")
	}

	routingPending := pub.PeekRoutingSnapshots()
	if len(routingPending) != 1 || routingPending[0].DeviceUID != "sr:edge-1" {
		t.Fatalf("unexpected pending routing snapshots: %+v", routingPending)
	}
	pub.AckRoutingSnapshots([]SnapshotAck{{DeviceUID: "sr:edge-1", Generation: routingSnap.ObservedAt.UnixNano()}})
	if len(pub.PeekRoutingSnapshots()) != 0 {
		t.Fatalf("expected routing snapshot queue empty after ack")
	}
}

func TestPublishL2InventoryMergesPartialUniFiAndSNMPSnapshots(t *testing.T) {
	t1 := time.Date(2027, 1, 2, 5, 0, 0, 0, time.UTC)
	t2 := t1.Add(30 * time.Second)
	macCount := 7

	makeUniFiSnap := func(gen int64, observed time.Time) *mapper.L2InventorySnapshot {
		return &mapper.L2InventorySnapshot{
			DeviceUID:       "sr:unifi-sw-1",
			TargetIP:        "192.0.2.10",
			Generation:      gen,
			ObservedAt:      observed,
			Complete:        false,
			CompletedTables: []string{},
			VLANs: []mapper.VLANEntry{
				{VLANID: 10, Name: "Corp", Status: "active", TaggedPorts: []string{"Port 1"}, UntaggedPorts: []string{"Port 2"}},
				{VLANID: 20, Name: "Guest", Status: "active", TaggedPorts: []string{"Port 1"}, UntaggedPorts: []string{}},
			},
		}
	}
	makeSNMPSnap := func(gen int64, observed time.Time) *mapper.L2InventorySnapshot {
		return &mapper.L2InventorySnapshot{
			DeviceUID:       "sr:unifi-sw-1",
			TargetIP:        "192.0.2.10",
			Generation:      gen,
			ObservedAt:      observed,
			Complete:        true,
			CompletedTables: []string{"vlans", "stp_ports", "arp_entries", "fdb_entries", "lag_members"},
			VLANs:           []mapper.VLANEntry{},
			ARPEntries: []mapper.ARPEntry{
				{VRF: "default", IPAddress: "192.0.2.50", MACAddress: "02:00:5e:00:00:50", EntryType: "dynamic", IPVersion: 4},
			},
		}
	}

	assertMerged := func(t *testing.T, got *mapper.L2InventorySnapshot) {
		t.Helper()
		if got.DeviceUID != "sr:unifi-sw-1" {
			t.Fatalf("unexpected DeviceUID: %q", got.DeviceUID)
		}
		if got.Generation != 200 {
			t.Fatalf("expected max Generation 200, got %d", got.Generation)
		}
		if !got.ObservedAt.Equal(t2) {
			t.Fatalf("expected newer ObservedAt %v, got %v", t2, got.ObservedAt)
		}
		if got.Complete {
			t.Fatalf("expected merged Complete=false when one snapshot is partial")
		}
		if len(got.VLANs) != 2 || got.VLANs[0].VLANID != 10 || got.VLANs[1].VLANID != 20 {
			t.Fatalf("expected UniFi VLANs [10, 20] preserved, got %+v", got.VLANs)
		}
		if len(got.ARPEntries) != 1 || got.ARPEntries[0].IPAddress != "192.0.2.50" {
			t.Fatalf("expected SNMP ARP entries preserved, got %+v", got.ARPEntries)
		}
		for _, table := range got.CompletedTables {
			if table == "vlans" {
				t.Fatalf("vlans must not be marked completed when empty incoming VLANs preserved existing rows: %+v", got.CompletedTables)
			}
		}
	}

	t.Run("unifi_then_snmp", func(t *testing.T) {
		pub := NewMapperResultPublisher()
		if err := pub.PublishL2Inventory(t.Context(), makeUniFiSnap(100, t1)); err != nil {
			t.Fatalf("publish UniFi snapshot: %v", err)
		}
		if err := pub.PublishL2Inventory(t.Context(), makeSNMPSnap(200, t2)); err != nil {
			t.Fatalf("publish SNMP snapshot: %v", err)
		}
		pending := pub.PeekL2Snapshots()
		if len(pending) != 1 {
			t.Fatalf("expected 1 merged snapshot, got %d", len(pending))
		}
		assertMerged(t, pending[0])
	})

	t.Run("snmp_then_unifi", func(t *testing.T) {
		pub := NewMapperResultPublisher()
		if err := pub.PublishL2Inventory(t.Context(), makeSNMPSnap(100, t1)); err != nil {
			t.Fatalf("publish SNMP snapshot: %v", err)
		}
		if err := pub.PublishL2Inventory(t.Context(), makeUniFiSnap(200, t2)); err != nil {
			t.Fatalf("publish UniFi snapshot: %v", err)
		}
		pending := pub.PeekL2Snapshots()
		if len(pending) != 1 {
			t.Fatalf("expected 1 merged snapshot, got %d", len(pending))
		}
		assertMerged(t, pending[0])
	})

	t.Run("both_have_vlans_merges_by_vlan_id", func(t *testing.T) {
		pub := NewMapperResultPublisher()
		if err := pub.PublishL2Inventory(t.Context(), &mapper.L2InventorySnapshot{
			DeviceUID:  "sr:sw-merge",
			Generation: 10,
			ObservedAt: t1,
			Complete:   true,
			VLANs: []mapper.VLANEntry{
				{VLANID: 10, Name: "", Status: "unknown", UniqueMACs: &macCount},
				{VLANID: 30, Name: "Storage", Status: "active"},
			},
		}); err != nil {
			t.Fatalf("publish first snapshot: %v", err)
		}
		if err := pub.PublishL2Inventory(t.Context(), &mapper.L2InventorySnapshot{
			DeviceUID:  "sr:sw-merge",
			Generation: 20,
			ObservedAt: t2,
			Complete:   false,
			VLANs: []mapper.VLANEntry{
				{VLANID: 10, Name: "Corp", Status: "active", TaggedPorts: []string{"Port 1"}},
				{VLANID: 20, Name: "Guest", Status: "active"},
			},
		}); err != nil {
			t.Fatalf("publish second snapshot: %v", err)
		}
		pending := pub.PeekL2Snapshots()
		if len(pending) != 1 || len(pending[0].VLANs) != 3 {
			t.Fatalf("expected 3 merged VLANs, got %+v", pending)
		}
		v10 := pending[0].VLANs[0]
		if v10.VLANID != 10 || v10.Name != "Corp" || v10.Status != "active" || v10.UniqueMACs == nil || *v10.UniqueMACs != 7 {
			t.Fatalf("unexpected merged VLAN 10: %+v", v10)
		}
	})
}
