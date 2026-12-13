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
