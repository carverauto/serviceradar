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
	"fmt"
	"slices"
	"sync"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
)

// RecordRelayOrigin identifies the add-on instance whose records a record
// relay carries. The agent sets it from the assignment it runs, never from the
// add-on.
type RecordRelayOrigin struct {
	AddonID string
	Version string
	// Instance is the add-on assignment ID on this agent (Spec.RecordInstance),
	// or AddonID when the add-on has no assignment.
	Instance string
}

// relayLifecycles returns the relays an add-on run gets: one per relay
// capability the add-on advertises and the agent has a runner for. The record
// relay needs the assignment to approve record-relay:v1 and the process itself
// to advertise it in advertised, never the assignment's list standing in for a
// failed or empty Info.
func (r *runner) relayLifecycles(ctx context.Context, spec Spec, ac coreaddon.Addon, capabilities, advertised []string) relayLifecycles {
	var relays relayLifecycles
	if hasCapability(capabilities, coreaddon.CapabilityOtlpRelayV1) && r.cfg.OtlpRelayRunner != nil {
		if client, ok := ac.(coreaddon.OtlpRelayClient); ok {
			relays = append(relays, newRelayLifecycle(ctx, func(ctx context.Context) {
				r.cfg.OtlpRelayRunner(ctx, r.id, client)
			}))
		}
	}
	var identityErr error
	if recordRelayPermitted(spec.Capabilities, advertised) && r.cfg.RecordRelayRunner != nil {
		if client, ok := ac.(coreaddon.RecordRelayClient); ok {
			origin := RecordRelayOrigin{AddonID: r.id, Version: spec.Version, Instance: spec.RecordInstance}
			if origin.Instance == "" {
				origin.Instance = r.id
			}
			identityErr = edgerecord.ValidateAddonRecordIdentity(origin.AddonID, origin.Version, origin.Instance)
			if identityErr == nil {
				relays = append(relays, newRelayLifecycle(ctx, func(ctx context.Context) {
					r.cfg.RecordRelayRunner(ctx, origin, client)
				}))
			}
		}
	}
	r.reportRecordRelayIdentity(identityErr)
	return relays
}

// recordRelayPermitted reports whether an add-on may relay records: its
// assignment approves record-relay:v1 and the running process advertises it.
func recordRelayPermitted(approved, advertised []string) bool {
	return hasCapability(approved, coreaddon.CapabilityRecordRelayV1) &&
		hasCapability(advertised, coreaddon.CapabilityRecordRelayV1)
}

// LimitRecordRelay returns a copy of capabilities without record-relay:v1
// unless allowed also lists it. A list that stands in for what a process
// advertised, or for what an assignment approves, never grants the record
// relay on its own.
func LimitRecordRelay(capabilities, allowed []string) []string {
	limited := slices.Clone(capabilities)
	if hasCapability(allowed, coreaddon.CapabilityRecordRelayV1) {
		return limited
	}
	return slices.DeleteFunc(limited, func(capability string) bool {
		return capability == coreaddon.CapabilityRecordRelayV1
	})
}

// reportRecordRelayIdentity records in the add-on's status (and logs once)
// why this run's record relay was not started: an identity no record can
// carry leaves the relay unstarted, so the records stay in the add-on's own
// spool rather than being held as if the grant were too small. A run without
// that refusal clears it.
func (r *runner) reportRecordRelayIdentity(err error) {
	relayErr := ""
	if err != nil {
		relayErr = fmt.Sprintf("record relay not started: %v", err)
	}

	r.mu.Lock()
	changed := r.status.RecordRelayErr != relayErr
	r.status.RecordRelayErr = relayErr
	r.mu.Unlock()

	if err != nil && changed {
		r.cfg.Logger.Warn().Err(err).Str("addon", r.id).
			Msg("Add-on record relay identity is invalid; not relaying its records")
	}
}

// relayLifecycles ties an add-on's relay runner goroutines to its health
// transitions: they run while the add-on is running and healthy, stop when it
// degrades or turns unhealthy, and restart when it recovers. The add-on
// resumes from its durable ack watermark on every restart, so the stop/start
// cycle is lossless.
type relayLifecycles []*relayLifecycle

func (ls relayLifecycles) start() {
	for _, l := range ls {
		l.start()
	}
}

func (ls relayLifecycles) stop() {
	var running []<-chan struct{}
	for _, l := range ls {
		if done := l.cancelRun(); done != nil {
			running = append(running, done)
		}
	}
	for _, done := range running {
		<-done
	}
}

// relayLifecycle runs one relay runner goroutine at a time.
type relayLifecycle struct {
	parent context.Context
	run    func(ctx context.Context)

	mu     sync.Mutex
	cancel context.CancelFunc
	done   chan struct{}
}

func newRelayLifecycle(parent context.Context, run func(ctx context.Context)) *relayLifecycle {
	return &relayLifecycle{parent: parent, run: run}
}

// start launches the relay runner goroutine if it is not already running.
func (l *relayLifecycle) start() {
	l.mu.Lock()
	defer l.mu.Unlock()

	if l.cancel != nil || l.parent.Err() != nil {
		return
	}

	ctx, cancel := context.WithCancel(l.parent)
	done := make(chan struct{})
	l.cancel = cancel
	l.done = done

	go func() {
		defer close(done)
		l.run(ctx)
	}()
}

// cancelRun cancels the relay runner and returns the channel closed when it
// returns, or nil when none is running.
func (l *relayLifecycle) cancelRun() <-chan struct{} {
	l.mu.Lock()
	cancel, done := l.cancel, l.done
	l.cancel, l.done = nil, nil
	l.mu.Unlock()

	if cancel == nil {
		return nil
	}
	cancel()
	return done
}
