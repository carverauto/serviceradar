package mapper

import (
	"context"
	"errors"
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
	started chan struct{}
	release chan struct{}
}

func (p *lifecycleProbe) Probe(ctx context.Context, _ string) error {
	close(p.started)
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
	job := engine.activeJobs[response.DiscoveryId]
	if job == nil || job.ctx.Err() != nil {
		t.Fatal("accepted job lost when the RPC ended")
	}
	if _, err := service.StartDiscovery(ctx, request); !errors.Is(err, context.Canceled) {
		t.Fatalf("already-canceled request: %v", err)
	}
	if err := engine.CancelDiscovery(t.Context(), response.DiscoveryId); err != nil || !errors.Is(job.ctx.Err(), context.Canceled) {
		t.Fatalf("explicit cancellation did not reach job: %v", err)
	}
}

func TestLifecycleClaimAtMostOnce(t *testing.T) {
	engine, id := queuedExample(t)
	job := engine.activeJobs[id]
	if !engine.claimJob(job) || engine.claimJob(job) {
		t.Fatal("expected exactly one successful claim")
	}
	if err := engine.CancelDiscovery(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	engine.finishJob(job)
	if engine.claimJob(job) {
		t.Fatal("reclaimed retired job")
	}
}
