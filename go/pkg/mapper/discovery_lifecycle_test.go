package mapper

import (
	"context"
	"errors"
	"slices"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	proto "github.com/carverauto/serviceradar/proto/discovery"
)

var errTestLifecycleTimeout = errors.New("timeout")

// Exercise the real queue without opening a socket, starting a scheduler or
// relying on a wall-clock sleep to win a race against a worker.
func exampleEngine() *DiscoveryEngine {
	return &DiscoveryEngine{
		config:        &Config{},
		activeJobs:    make(map[string]*DiscoveryJob),
		completedJobs: make(map[string]*DiscoveryResults),
		jobChan:       make(chan *DiscoveryJob, 1),
		done:          make(chan struct{}),
		logger:        logger.NewTestLogger(),
	}
}

func queuedExample(t *testing.T) (*DiscoveryEngine, string) {
	t.Helper()
	engine := exampleEngine()
	id, err := engine.StartDiscovery(t.Context(), &DiscoveryParams{
		Type: DiscoveryTypeBasic, Mode: "api_only", Seeds: []string{"192.0.2.242"},
	})
	if err != nil {
		t.Fatal(err)
	}
	return engine, id
}

func drainExample(t *testing.T, engine *DiscoveryEngine) {
	t.Helper()
	close(engine.jobChan)
	engine.wg.Add(1)
	engine.worker(t.Context(), 0)
}

func TestLifecycleCanceledBeforeClaim(t *testing.T) {
	engine, id := queuedExample(t)
	if err := engine.CancelDiscovery(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	before, err := engine.GetDiscoveryStatus(t.Context(), id)
	if err != nil || before.Status != DiscoverStatusCanceled {
		t.Fatalf("cancel status %v, err %v", before, err)
	}
	drainExample(t, engine)
	result, err := engine.GetDiscoveryResults(t.Context(), id, true)
	if err != nil {
		t.Fatal(err)
	}
	if *result.Status != *before || len(result.Contract.StageTransitions) != 0 {
		t.Fatalf("queued cancellation changed from %v to %v with %d stage transitions", before, result.Status, len(result.Contract.StageTransitions))
	}
	if err := engine.CancelDiscovery(t.Context(), id); err != nil {
		t.Fatal(err)
	}
}

func TestLifecycleCompletedJobStaysCompleted(t *testing.T) {
	engine, id := queuedExample(t)
	drainExample(t, engine)
	result, err := engine.GetDiscoveryResults(t.Context(), id, true)
	if err != nil {
		t.Fatal(err)
	}
	if result.Status.Status != DiscoveryStatusCompleted || result.Status.EndTime.IsZero() ||
		!stageCompleted(result.Contract.StageTransitions, DiscoveryStageFinalize) {
		t.Fatalf("incomplete result %+v", result.Status)
	}
	if err := engine.CancelDiscovery(t.Context(), id); !errors.Is(err, ErrDiscoveryJobNotActive) {
		t.Fatalf("completed job cancellation: %v", err)
	}
}

func TestLifecycleFailedStageIsTerminal(t *testing.T) {
	engine, id := queuedExample(t)
	job := engine.activeJobs[id]
	job.Status.Status = DiscoveryStatusRunning
	publisher := &recordingInterfacePublisher{}
	engine.publisher = publisher
	job.Results.Interfaces = []*DiscoveredInterface{{DeviceID: "example", IfIndex: 13, IfName: "port13"}}
	recordStageTransition(job, DiscoveryStageTopology, DiscoveryStageStatusFailed, "stage failure")
	engine.finalizeJobStatus(job)
	if job.Status.Status != DiscoveryStatusFailed || job.Status.Error != "stage failure" {
		t.Fatalf("failed stage finalized as %+v", job.Status)
	}
	if job.interfacesPublished || len(publisher.interfaces) != 0 {
		t.Fatal("failed job published interface inventory")
	}
}

func TestLifecycleInvalidTargetsFailBeforeFinalization(t *testing.T) {
	engine := exampleEngine()
	id, err := engine.StartDiscovery(t.Context(), &DiscoveryParams{
		Type: DiscoveryTypeBasic, Mode: "api_only", Seeds: []string{"192.0.2.0/99"},
	})
	if err != nil {
		t.Fatal(err)
	}
	drainExample(t, engine)
	result, err := engine.GetDiscoveryResults(t.Context(), id, true)
	if err != nil {
		t.Fatal(err)
	}
	if result.Status.Status != DiscoveryStatusFailed || result.Status.EndTime.IsZero() {
		t.Fatalf("invalid target job did not end in failure: %v", result.Status)
	}
	for _, transition := range result.Contract.StageTransitions {
		if transition.Stage == DiscoveryStageFinalize {
			t.Fatalf("invalid target job entered finalization: %+v", transition)
		}
	}
}

func TestLifecycleLateProgressIsIgnored(t *testing.T) {
	engine, id := queuedExample(t)
	job := engine.activeJobs[id]
	if err := engine.CancelDiscovery(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	before := *job.Status
	progress := make(chan bool, 1)
	progress <- true
	close(progress)
	engine.trackJobProgress(job, progress, 2, 0, 50)
	if *job.Status != before {
		t.Fatalf("late progress changed %v to %v", before, *job.Status)
	}
}

func TestLifecycleDrainTimedOutPhase(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		engine, id := queuedExample(t)
		job := engine.activeJobs[id]
		queue := make(chan string, 1)
		queue <- "example"
		close(queue)
		progress := make(chan bool, 1)
		var wg sync.WaitGroup
		finished := make(chan struct{})
		engine.startWorkers(job, &wg, queue, progress, 1, func(_ context.Context, _ *DiscoveryJob, _ string) {
			time.Sleep(3 * time.Minute)
			close(finished)
		})
		wg.Wait()
		select {
		case <-finished:
		default:
			t.Error("phase reported done with a live result writer")
			<-finished
		}
		if successful := <-progress; successful {
			t.Fatal("timeout counted as success")
		}
	})
}

type lifecycleProbe struct {
	once    sync.Once
	started chan struct{}
	release chan struct{}
}

func (p *lifecycleProbe) Probe(ctx context.Context, _ string) error {
	p.once.Do(func() { close(p.started) })
	<-ctx.Done()
	<-p.release
	return ctx.Err()
}

func (*lifecycleProbe) Close() error { return nil }

func TestLifecycleRunningCancellationDrainsWriters(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		engine, id := queuedExample(t)
		probe := &lifecycleProbe{started: make(chan struct{}), release: make(chan struct{})}
		engine.hostProber = probe
		job := engine.activeJobs[id]
		job.Params.Mode = "snmp_only"
		publisher := &recordingInterfacePublisher{}
		engine.publisher = publisher
		job.Results.Interfaces = []*DiscoveredInterface{{DeviceID: "example", IfIndex: 12, IfName: "port12"}}
		close(engine.jobChan)
		engine.wg.Add(1)
		go engine.worker(t.Context(), 0)
		<-probe.started
		for range 2 {
			if err := engine.CancelDiscovery(t.Context(), id); err != nil {
				t.Errorf("cancel in progress: %v", err)
			}
		}
		before, err := engine.GetDiscoveryStatus(t.Context(), id)
		if err != nil || before.Status != DiscoverStatusCanceled || before.EndTime.IsZero() {
			t.Errorf("cancel status %v, err %v", before, err)
		}
		if _, err := engine.GetDiscoveryResults(t.Context(), id, true); !errors.Is(err, ErrDiscoveryJobStillActive) {
			t.Errorf("partial results visible before the probe drained: %v", err)
		}
		close(probe.release)
		engine.wg.Wait()
		result, err := engine.GetDiscoveryResults(t.Context(), id, true)
		if err != nil {
			t.Fatal(err)
		}
		if before == nil || *result.Status != *before || result.Contract.ProbeSummary.Attempts != 1 ||
			result.Contract.ProbeSummary.Failures != 1 || job.identityReconciled || len(publisher.interfaces) != 0 || len(result.Interfaces) != 1 {
			t.Fatalf("unexpected partial result: %+v, probes %+v, reconciled %t",
				result.Status, result.Contract.ProbeSummary, job.identityReconciled)
		}
		if err := engine.CancelDiscovery(t.Context(), id); err != nil {
			t.Fatal(err)
		}
	})
}

func TestLifecycleStopRetiresQueuedJob(t *testing.T) {
	engine, id := queuedExample(t)
	if err := engine.Stop(t.Context()); err != nil {
		t.Fatal(err)
	}
	result, err := engine.GetDiscoveryResults(t.Context(), id, true)
	if err != nil || result.Status.Status != DiscoverStatusCanceled || len(result.Contract.StageTransitions) != 0 {
		t.Fatalf("unexpected shutdown result %v, err %v", result, err)
	}
	if _, err := engine.StartDiscovery(t.Context(), &DiscoveryParams{Seeds: []string{"192.0.2.243"}}); !errors.Is(err, ErrDiscoveryEngineStopped) {
		t.Fatalf("enqueue after shutdown: %v", err)
	}
}

func TestLifecycleGRPCJobOutlivesAcceptedRequest(t *testing.T) {
	engine := exampleEngine()
	service := NewGRPCDiscoveryService(engine, engine.logger)
	ctx, cancel := context.WithCancel(t.Context())
	request := &proto.DiscoveryRequest{Seeds: []string{"192.0.2.247"}, Type: proto.DiscoveryRequest_BASIC}
	response, err := service.StartDiscovery(ctx, request)
	cancel()
	if err != nil {
		t.Fatal(err)
	}
	if !response.Success || response.DiscoveryId == "" {
		t.Fatalf("discovery was not accepted: %v", response)
	}
	if _, err := service.StartDiscovery(ctx, request); !errors.Is(err, context.Canceled) {
		t.Fatalf("already-canceled request: %v", err)
	}
	// Use the offline discovery mode before the worker consumes the request.
	engine.activeJobs[response.DiscoveryId].Params.Mode = "api_only"
	drainExample(t, engine)
	result, err := service.GetDiscoveryResults(t.Context(), &proto.ResultsRequest{
		DiscoveryId: response.DiscoveryId,
	})
	if err != nil {
		t.Fatal(err)
	}
	if result.DiscoveryId != response.DiscoveryId || result.Status != proto.DiscoveryStatus_COMPLETED {
		t.Fatalf("accepted job did not complete after its RPC ended: %v", result)
	}
}

func TestLifecycleClaimAtMostOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		engine, id := queuedExample(t)
		job := engine.activeJobs[id]
		job.Params.Mode = "snmp_only"
		probe := &lifecycleProbe{started: make(chan struct{}), release: make(chan struct{})}
		engine.hostProber = probe
		engine.wg.Add(1)
		go engine.worker(t.Context(), 0)
		<-probe.started

		// Deliver the same entry to another worker while the first owns it.
		engine.jobChan <- job
		close(engine.jobChan)
		engine.wg.Add(1)
		go engine.worker(t.Context(), 1)
		synctest.Wait()
		if err := engine.CancelDiscovery(t.Context(), id); err != nil {
			t.Error(err)
		}
		close(probe.release)
		engine.wg.Wait()

		result, err := engine.GetDiscoveryResults(t.Context(), id, true)
		if err != nil {
			t.Fatal(err)
		}
		if result.Contract.ProbeSummary.Attempts != 1 || result.Status.Status != DiscoverStatusCanceled {
			t.Fatalf("duplicate queue entry changed the result: %v, probes %+v", result.Status, result.Contract.ProbeSummary)
		}
	})
}

type recordingLifecycleProbe struct {
	targets []string
}

func (p *recordingLifecycleProbe) Probe(_ context.Context, target string) error {
	p.targets = append(p.targets, target)
	return nil
}

func (*recordingLifecycleProbe) Close() error { return nil }

func TestLifecycleScopedRecursiveDiscovery(t *testing.T) {
	const seed, neighbor = "192.0.2.10", "192.0.2.11"
	for _, enabled := range []string{"true", "false"} {
		t.Run("recursion="+enabled, func(t *testing.T) {
			engine := exampleEngine()
			probe := &recordingLifecycleProbe{}
			engine.hostProber = probe
			id, err := engine.StartDiscovery(t.Context(), &DiscoveryParams{
				Type: DiscoveryTypeTopology, Mode: "snmp_only", Seeds: []string{seed},
				// An unsupported SNMP version stops each target before dialing.
				Credentials: &SNMPCredentials{}, Concurrency: 1,
				AgentID: "example-agent", GatewayID: "example-gateway",
				Options: map[string]string{"recursive_snmp_targets_enabled": enabled},
			})
			if err != nil {
				t.Fatal(err)
			}
			engine.activeJobs[id].Results.TopologyLinks = []*TopologyLink{
				{Protocol: "LLDP", NeighborMgmtAddr: neighbor, Metadata: map[string]string{"source": "lldp"}},
				{Protocol: "LLDP", NeighborMgmtAddr: seed, Metadata: map[string]string{"source": "lldp"}},
			}
			drainExample(t, engine)
			result, err := engine.GetDiscoveryResults(t.Context(), id, true)
			if err != nil {
				t.Fatal(err)
			}
			if result.Status.Status != DiscoveryStatusCompleted ||
				result.Contract.AgentID != "example-agent" || result.Contract.GatewayID != "example-gateway" {
				t.Fatalf("unexpected result status or scope: %v, %q/%q", result.Status, result.Contract.AgentID, result.Contract.GatewayID)
			}
			want := []string{seed, seed}
			if enabled == stringTrueValue {
				want = append(want, neighbor)
			}
			if !slices.Equal(probe.targets, want) {
				t.Fatalf("polled %v, want %v", probe.targets, want)
			}
		})
	}
}

func manualAndQueryJobs(community string) *Config {
	job := func(name string, enabled bool, seeds []string) *ScheduledJob {
		return &ScheduledJob{
			Name: name, Interval: "10m", Enabled: enabled, Seeds: seeds, Type: "interfaces", DiscoveryMode: "snmp",
			Credentials: SNMPCredentials{
				Version: SNMPVersion2c, Community: "example-base",
				TargetSpecific: map[string]*SNMPCredentials{
					"192.0.2.31": {Version: SNMPVersion2c, Community: community},
				},
			},
		}
	}

	return &Config{
		Workers: 1, MaxActiveJobs: 8,
		ScheduledJobs: []*ScheduledJob{
			job("manual", true, []string{"192.0.2.31"}),
			job("query", false, nil),
		},
	}
}

func targetCommunity(job *DiscoveryJob) string {
	return job.Params.Credentials.TargetSpecific["192.0.2.31"].Community
}

func TestTargetCredentialRefreshKeepsManualTimerAndQueuedRun(t *testing.T) {
	t.Parallel()

	synctest.Test(t, func(t *testing.T) {
		engine := exampleEngine()
		engine.config = manualAndQueryJobs("example-old")
		engine.jobChan = make(chan *DiscoveryJob, 8)
		engine.schedulers = make(map[string]*time.Ticker)
		if err := validateConfig(engine.config); err != nil {
			t.Fatal(err)
		}

		ctx, cancel := context.WithCancel(t.Context())
		engine.scheduleJobs(ctx)
		queued := <-engine.jobChan

		time.Sleep(6 * time.Minute)
		if !engine.RefreshTargetCredentials(manualAndQueryJobs("example-new")) {
			t.Fatal("a target credential change must apply in place")
		}
		if got := targetCommunity(queued); got != "example-old" {
			t.Fatalf("refresh changed a queued run's credentials to %q", got)
		}

		if _, err := engine.RunScheduledJobWithSeeds(ctx, "query", []string{"192.0.2.31"}); err != nil {
			t.Fatal(err)
		}
		if got := targetCommunity(<-engine.jobChan); got != "example-new" {
			t.Fatalf("command run used %q", got)
		}

		time.Sleep(4*time.Minute - time.Second)
		synctest.Wait()
		if len(engine.jobChan) != 0 {
			t.Fatal("refresh started the manual job before its interval elapsed")
		}

		time.Sleep(time.Second)
		synctest.Wait()
		if len(engine.jobChan) != 1 {
			t.Fatalf("manual timer produced %d runs at its original deadline, want 1", len(engine.jobChan))
		}
		if got := targetCommunity(<-engine.jobChan); got != "example-new" {
			t.Fatalf("timed run used %q", got)
		}

		cancel()
		engine.wg.Wait()
	})
}

func TestTargetCredentialRefreshRefusesOtherChanges(t *testing.T) {
	t.Parallel()

	changes := map[string]func(*Config){
		"seeds":           func(c *Config) { c.ScheduledJobs[0].Seeds = []string{"198.51.100.4"} },
		"interval":        func(c *Config) { c.ScheduledJobs[0].Interval = "5m" },
		"base credential": func(c *Config) { c.ScheduledJobs[0].Credentials.Community = "example-other" },
		"removed job":     func(c *Config) { c.ScheduledJobs = c.ScheduledJobs[:1] },
		"workers":         func(c *Config) { c.Workers = 2 },
		"invalid job":     func(c *Config) { c.ScheduledJobs[0].Seeds = nil },
	}

	for name, change := range changes {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			engine := exampleEngine()
			engine.config = manualAndQueryJobs("example-old")
			if err := validateConfig(engine.config); err != nil {
				t.Fatal(err)
			}

			next := manualAndQueryJobs("example-new")
			change(next)
			if engine.RefreshTargetCredentials(next) {
				t.Fatal("refresh must leave this change to a restart")
			}

			id, err := engine.RunScheduledJob(t.Context(), "manual")
			if err != nil {
				t.Fatal(err)
			}
			if got := targetCommunity(engine.activeJobs[id]); got != "example-old" {
				t.Fatalf("a refused refresh changed the credentials to %q", got)
			}
		})
	}
}

func TestTargetCredentialRefreshIsSafeDuringRuns(t *testing.T) {
	t.Parallel()

	engine := exampleEngine()
	engine.config = manualAndQueryJobs("example-0")
	engine.jobChan = make(chan *DiscoveryJob, 64)
	if err := validateConfig(engine.config); err != nil {
		t.Fatal(err)
	}

	var wg sync.WaitGroup
	wg.Go(func() {
		for range 32 {
			if !engine.RefreshTargetCredentials(manualAndQueryJobs("example-1")) {
				t.Error("refresh refused")
			}
		}
	})
	for range 32 {
		wg.Go(func() {
			if _, err := engine.RunScheduledJob(t.Context(), "manual"); err != nil {
				t.Error(err)
			}
			if got := targetCommunity(<-engine.jobChan); got != "example-0" && got != "example-1" {
				t.Errorf("run saw a mixed configuration: %q", got)
			}
		})
	}
	wg.Wait()
}

type recordingRunReportPublisher struct {
	mu         sync.Mutex
	devices    []*DiscoveredDevice
	interfaces []*DiscoveredInterface
	links      []*TopologyLink
	reports    []*RunReport
}

func (p *recordingRunReportPublisher) PublishDevice(_ context.Context, d *DiscoveredDevice) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.devices = append(p.devices, d)
	return nil
}

func (p *recordingRunReportPublisher) PublishInterface(_ context.Context, iface *DiscoveredInterface) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.interfaces = append(p.interfaces, iface)
	return nil
}

func (p *recordingRunReportPublisher) PublishTopologyLink(_ context.Context, link *TopologyLink) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.links = append(p.links, link)
	return nil
}

func (p *recordingRunReportPublisher) PublishRunReport(_ context.Context, report *RunReport) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.reports = append(p.reports, report)
	return nil
}

func TestLifecycleRunReportEmittedOnceAcrossFailureAndRepeatedFinalize(t *testing.T) {
	t.Parallel()

	engine := exampleEngine()
	publisher := &recordingRunReportPublisher{}
	engine.publisher = publisher

	id, err := engine.StartDiscovery(t.Context(), &DiscoveryParams{
		Type:  DiscoveryTypeBasic,
		Mode:  "api_only",
		Seeds: []string{"192.0.2.242"},
		Options: map[string]string{
			"mapper_job_id":   "job-uuid-1",
			"mapper_job_name": "core-discovery",
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	job := engine.activeJobs[id]
	job.Status.Status = DiscoveryStatusRunning
	recordStageTransition(job, DiscoveryStageIdentity, DiscoveryStageStatusFailed, "identity stage boom")

	engine.finalizeJobStatus(job)
	// Repeated finalize calls must not emit duplicate run reports.
	engine.finalizeJobStatus(job)

	if len(publisher.reports) != 1 {
		t.Fatalf("published %d run reports, want 1", len(publisher.reports))
	}
	report := publisher.reports[0]
	if report.JobID != "job-uuid-1" || report.JobName != "core-discovery" || report.DiscoveryID != id {
		t.Fatalf("unexpected run report identity: %+v", report)
	}
	if report.Status != runReportStatusError || report.Error != "identity stage boom" {
		t.Fatalf("unexpected run report status/error: %+v", report)
	}
}

func TestLifecycleRunReportEmptyTargetListEmitsErrorOnce(t *testing.T) {
	t.Parallel()

	engine := exampleEngine()
	publisher := &recordingRunReportPublisher{}
	engine.publisher = publisher

	id, err := engine.StartDiscovery(t.Context(), &DiscoveryParams{
		Type:  DiscoveryTypeBasic,
		Mode:  "snmp_only",
		Seeds: []string{"192.0.2.0/99"},
		Options: map[string]string{
			"mapper_job_id": "job-empty-targets",
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	drainExample(t, engine)

	if len(publisher.reports) != 1 {
		t.Fatalf("published %d run reports, want 1", len(publisher.reports))
	}
	report := publisher.reports[0]
	if report.DiscoveryID != id || report.JobID != "job-empty-targets" || report.Status != runReportStatusError {
		t.Fatalf("unexpected run report: %+v", report)
	}
	if report.Error == "" {
		t.Fatalf("expected non-empty error message on empty target list report: %+v", report)
	}
}

func TestLifecycleRunReportSkippedOnCanceledJob(t *testing.T) {
	t.Parallel()

	engine, id := queuedExample(t)
	publisher := &recordingRunReportPublisher{}
	engine.publisher = publisher

	job := engine.activeJobs[id]
	job.Status.Status = DiscoverStatusCanceled
	engine.finalizeJobStatus(job)

	if len(publisher.reports) != 0 {
		t.Fatalf("canceled job emitted %d run reports, want 0", len(publisher.reports))
	}
}

func TestLifecycleRunScheduledJobWithOptionsClonesOptions(t *testing.T) {
	t.Parallel()

	engine := exampleEngine()
	engine.jobChan = make(chan *DiscoveryJob, 4)
	engine.config = &Config{
		Workers:       1,
		MaxActiveJobs: 4,
		ScheduledJobs: []*ScheduledJob{
			{
				Name:          "sweep-target-job",
				Interval:      "10m",
				Enabled:       false,
				Seeds:         []string{"192.0.2.1"},
				Type:          "basic",
				DiscoveryMode: "api",
				Options: map[string]string{
					"mapper_job_id": "job-clone-1",
				},
			},
		},
	}

	firstID, err := engine.RunScheduledJobWithOptions(
		t.Context(),
		"sweep-target-job",
		[]string{"192.0.2.50"},
		map[string]string{"trigger_source": "sweep"},
	)
	if err != nil {
		t.Fatal(err)
	}
	secondID, err := engine.RunScheduledJob(t.Context(), "sweep-target-job")
	if err != nil {
		t.Fatal(err)
	}

	firstJob := engine.activeJobs[firstID]
	secondJob := engine.activeJobs[secondID]

	if got := firstJob.Params.Options["trigger_source"]; got != "sweep" {
		t.Fatalf("first run trigger_source = %q, want sweep", got)
	}
	if _, exists := secondJob.Params.Options["trigger_source"]; exists {
		t.Fatalf("second run inherited mutated trigger_source: %+v", secondJob.Params.Options)
	}
	if _, exists := engine.config.ScheduledJobs[0].Options["trigger_source"]; exists {
		t.Fatalf("scheduled job config options mutated: %+v", engine.config.ScheduledJobs[0].Options)
	}
}

func TestLifecycleFinalizeStampsRunErrorAndCountOnPartialInterfaces(t *testing.T) {
	t.Parallel()

	engine := exampleEngine()
	publisher := &recordingRunReportPublisher{}
	engine.publisher = publisher

	id, err := engine.StartDiscovery(t.Context(), &DiscoveryParams{
		Type:  DiscoveryTypeInterfaces,
		Mode:  "snmp",
		Seeds: []string{"192.0.2.10", "192.0.2.11"},
		Options: map[string]string{
			"mapper_job_id":  "job-partial-1",
			"trigger_source": "manual",
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	job := engine.activeJobs[id]
	job.Status.Status = DiscoveryStatusRunning
	engine.recordSNMPTargetSysInfoSuccess(job, "192.0.2.10")
	engine.recordSNMPTargetInterfaceSuccess(job, "192.0.2.10")
	engine.recordSNMPTargetFailure(job, "192.0.2.11", snmpPollingModeIdentity, errTestLifecycleTimeout)
	job.Results.Devices = []*DiscoveredDevice{{DeviceID: "mac-001122334455", IP: "192.0.2.10"}}
	job.Results.Interfaces = []*DiscoveredInterface{
		{DeviceID: "mac-001122334455", DeviceIP: "192.0.2.10", IfIndex: 1, IfName: "eth0"},
		{DeviceID: "mac-001122334455", DeviceIP: "192.0.2.10", IfIndex: 2, IfName: "eth1"},
	}

	engine.finalizeJobStatus(job)

	if len(publisher.interfaces) != 2 {
		t.Fatalf("published %d interfaces, want 2", len(publisher.interfaces))
	}
	for i, iface := range publisher.interfaces {
		if got := iface.Metadata["mapper_run_interface_count"]; got != "2" {
			t.Fatalf("iface %d mapper_run_interface_count = %q, want 2", i, got)
		}
		if got := iface.Metadata["mapper_run_error"]; got == "" {
			t.Fatalf("iface %d missing mapper_run_error on partial failure", i)
		}
	}

	if len(publisher.reports) != 1 {
		t.Fatalf("published %d reports, want 1", len(publisher.reports))
	}
	report := publisher.reports[0]
	if report.Status != runReportStatusError || report.InterfaceCount != 2 || report.TotalSeeds != 2 || report.FailedSeeds != 1 {
		t.Fatalf("unexpected partial failure report: %+v", report)
	}
	if report.TriggerSource != "manual" {
		t.Fatalf("trigger_source = %q, want manual", report.TriggerSource)
	}
}
