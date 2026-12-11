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

package addon

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
)

type recordRelayingAddon struct {
	*probeScriptAddon
}

func (recordRelayingAddon) RelayRecords(ctx context.Context) (<-chan *coreaddon.AddonRecordFrame, chan<- uint64, error) {
	return nil, nil, ctx.Err()
}

func recordRelayApproval() []string {
	return []string{coreaddon.CapabilityRecordRelayV1}
}

// The record relay runs only for an add-on whose assignment approves
// record-relay:v1 and whose process advertises it, and it carries the identity of the instance the agent runs: its assignment,
// or the add-on itself when there is no assignment.
func TestRecordRelayRunsUnderTheAssignmentItServes(t *testing.T) {
	cases := map[string]struct {
		spec         Spec
		capabilities []string
		want         *RecordRelayOrigin
	}{
		"assigned": {
			spec:         Spec{ID: "ref-addon", Version: "1.4.0", RecordInstance: "asg-1", Capabilities: recordRelayApproval()},
			capabilities: []string{coreaddon.CapabilityRecordRelayV1},
			want:         &RecordRelayOrigin{AddonID: "ref-addon", Version: "1.4.0", Instance: "asg-1"},
		},
		"no assignment": {
			spec:         Spec{ID: "ref-addon", Version: "1.4.0", Capabilities: recordRelayApproval()},
			capabilities: []string{coreaddon.CapabilityRecordRelayV1},
			want:         &RecordRelayOrigin{AddonID: "ref-addon", Version: "1.4.0", Instance: "ref-addon"},
		},
		"capability not advertised": {
			spec:         Spec{ID: "ref-addon", Version: "1.4.0", RecordInstance: "asg-1", Capabilities: recordRelayApproval()},
			capabilities: []string{coreaddon.CapabilityOtlpRelayV1},
		},
		"capability not approved": {
			spec:         Spec{ID: "ref-addon", Version: "1.4.0", RecordInstance: "asg-1", Capabilities: []string{coreaddon.CapabilityOtlpRelayV1}},
			capabilities: []string{coreaddon.CapabilityRecordRelayV1},
		},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			origins := make(chan RecordRelayOrigin, 1)
			cfg := testConfig(t)
			cfg.RecordRelayRunner = func(_ context.Context, origin RecordRelayOrigin, _ coreaddon.RecordRelayClient) {
				origins <- origin
			}
			r := newRunner(tc.spec, cfg)

			relays := r.relayLifecycles(t.Context(), tc.spec, recordRelayingAddon{&probeScriptAddon{}}, tc.capabilities, tc.capabilities)
			relays.start()
			defer relays.stop()

			if tc.want == nil {
				if len(relays) != 0 {
					t.Fatalf("got %d relays for an add-on without record-relay:v1", len(relays))
				}
				return
			}
			select {
			case got := <-origins:
				if got != *tc.want {
					t.Fatalf("origin = %+v, want %+v", got, *tc.want)
				}
			case <-time.After(5 * time.Second):
				t.Fatal("record relay runner never ran")
			}
		})
	}
}

// A record relay whose identity no record can carry, such as a local-only
// add-on delivered without a version, is not started: its records stay in the
// add-on's own spool instead of being held as if the grant were too small, and
// the reason is reported in the add-on's status.
func TestRecordRelayIsNotStartedForAnIdentityNoRecordCanCarry(t *testing.T) {
	cfg := testConfig(t)
	cfg.RecordRelayRunner = func(context.Context, RecordRelayOrigin, coreaddon.RecordRelayClient) {
		t.Error("record relay started for an invalid identity")
	}
	spec := Spec{ID: "ref-addon", BinaryPath: "/opt/ref-addon/bin/ref-addon", Capabilities: recordRelayApproval()}
	r := newRunner(spec, cfg)

	relays := r.relayLifecycles(t.Context(), spec, recordRelayingAddon{&probeScriptAddon{}}, []string{coreaddon.CapabilityRecordRelayV1}, []string{coreaddon.CapabilityRecordRelayV1})
	if len(relays) != 0 {
		t.Fatalf("got %d relays for an add-on without a version", len(relays))
	}
	statuses := ToProtoStatuses([]Status{r.snapshot()})
	if len(statuses) != 1 || !strings.Contains(statuses[0].GetLastError(), "record relay not started") {
		t.Fatalf("status does not report the unstarted record relay: %+v", statuses)
	}

	spec.Version = "1.4.0"
	r.update(spec)
	if relays := r.relayLifecycles(t.Context(), spec, recordRelayingAddon{&probeScriptAddon{}}, []string{coreaddon.CapabilityRecordRelayV1}, []string{coreaddon.CapabilityRecordRelayV1}); len(relays) != 1 {
		t.Fatalf("got %d relays once the add-on has a version", len(relays))
	}
	if got := ToProtoStatuses([]Status{r.snapshot()})[0].GetLastError(); got != "" {
		t.Fatalf("status still reports %q after the identity became valid", got)
	}
}

// The unstarted record relay is reported even when the add-on already has
// another error to report, such as limits the host would not enforce, so
// neither diagnostic hides the other.
func TestRecordRelayDiagnosticIsReportedAlongsideOtherErrors(t *testing.T) {
	cfg := testConfig(t)
	cfg.RecordRelayRunner = func(context.Context, RecordRelayOrigin, coreaddon.RecordRelayClient) {}
	spec := Spec{ID: "ref-addon", BinaryPath: "/opt/ref-addon/bin/ref-addon", Capabilities: recordRelayApproval()}
	r := newRunner(spec, cfg)
	r.setResourceLimits("", "resource limits not enforced: cgroup unavailable")
	r.relayLifecycles(t.Context(), spec, recordRelayingAddon{&probeScriptAddon{}}, []string{coreaddon.CapabilityRecordRelayV1}, []string{coreaddon.CapabilityRecordRelayV1})

	got := ToProtoStatuses([]Status{r.snapshot()})[0].GetLastError()
	for _, want := range []string{"resource limits not enforced", "record relay not started"} {
		if !strings.Contains(got, want) {
			t.Fatalf("last_error %q does not report %q", got, want)
		}
	}
}

// The unstarted-relay diagnostic describes the current run only: once the
// add-on no longer advertises record-relay:v1, nothing reports a relay it
// would not start.
func TestRecordRelayDiagnosticClearsWhenTheCapabilityIsGone(t *testing.T) {
	cfg := testConfig(t)
	cfg.RecordRelayRunner = func(context.Context, RecordRelayOrigin, coreaddon.RecordRelayClient) {}
	spec := Spec{ID: "ref-addon", BinaryPath: "/opt/ref-addon/bin/ref-addon", Capabilities: recordRelayApproval()}
	r := newRunner(spec, cfg)

	r.relayLifecycles(t.Context(), spec, recordRelayingAddon{&probeScriptAddon{}}, []string{coreaddon.CapabilityRecordRelayV1}, []string{coreaddon.CapabilityRecordRelayV1})
	if got := ToProtoStatuses([]Status{r.snapshot()})[0].GetLastError(); !strings.Contains(got, "record relay not started") {
		t.Fatalf("last_error %q does not report the unstarted record relay", got)
	}

	r.relayLifecycles(t.Context(), spec, recordRelayingAddon{&probeScriptAddon{}}, []string{coreaddon.CapabilityOtlpRelayV1}, []string{coreaddon.CapabilityOtlpRelayV1})
	if got := ToProtoStatuses([]Status{r.snapshot()})[0].GetLastError(); got != "" {
		t.Fatalf("last_error %q still reports a record relay the add-on no longer advertises", got)
	}
}

func TestStoppingRelaysCancelsEveryRelayBeforeWaitingForAny(t *testing.T) {
	release := make(chan struct{})
	releaseOnce := sync.OnceFunc(func() { close(release) })
	t.Cleanup(releaseOnce)

	const relayCount = 2
	cancelled := make([]<-chan struct{}, 0, relayCount)
	relays := make(relayLifecycles, 0, relayCount)
	for range relayCount {
		started := make(chan (<-chan struct{}), 1)
		relays = append(relays, newRelayLifecycle(context.Background(), func(ctx context.Context) {
			started <- ctx.Done()
			<-release
		}))
		relays[len(relays)-1].start()
		cancelled = append(cancelled, <-started)
	}

	stopped := make(chan struct{})
	go func() {
		relays.stop()
		close(stopped)
	}()

	for i, done := range cancelled {
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatalf("relay %d was not cancelled while another relay had not yet returned", i)
		}
	}
	select {
	case <-stopped:
		t.Fatal("stop returned before its relays did")
	default:
	}

	releaseOnce()
	select {
	case <-stopped:
	case <-time.After(5 * time.Second):
		t.Fatal("stop did not return after its relays did")
	}
}

func TestApplyCancelsEveryRetiringRunnerBeforeWaitingForAny(t *testing.T) {
	mgr := NewManager(testConfig(t))
	t.Cleanup(func() { stopManager(t, mgr) })
	release := make(chan struct{})
	releaseOnce := sync.OnceFunc(func() { close(release) })
	t.Cleanup(releaseOnce)

	retiring := func(spec Spec, advertised []string) <-chan struct{} {
		r := newRunner(spec, mgr.cfg)
		r.setRunning(4242, spec.Version, advertised, advertised)
		ctx, cancel := context.WithCancel(context.Background())
		r.cancel = cancel
		go func() {
			<-release
			close(r.done)
		}()
		mgr.runners[spec.ID] = r
		return ctx.Done()
	}

	relaySpec := Spec{ID: "ref-addon", Version: "1.4.0", BinaryPath: "/bin/false", Capabilities: recordRelayApproval()}
	cancelled := map[string]<-chan struct{}{
		"approval withdrawn": retiring(relaySpec, recordRelayApproval()),
		"removed":            retiring(Spec{ID: "other-addon", Version: "1.0.0", BinaryPath: "/bin/false"}, nil),
	}

	withdrawn := relaySpec
	withdrawn.Capabilities = nil
	applied := make(chan error, 1)
	go func() { applied <- mgr.Apply(context.Background(), []Spec{withdrawn}) }()

	for name, done := range cancelled {
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatalf("%s runner was not cancelled while another retiring runner had not yet exited", name)
		}
	}

	releaseOnce()
	select {
	case err := <-applied:
		if err != nil {
			t.Fatalf("apply: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("apply did not return after its retiring runners exited")
	}
}
