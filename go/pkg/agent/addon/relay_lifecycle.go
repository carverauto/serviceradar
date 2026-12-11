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
	"sync"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
)

// RecordRelayOrigin identifies the add-on instance whose records a record
// relay carries. The agent sets it from the assignment it runs, never from the
// add-on.
type RecordRelayOrigin struct {
	AddonID string
	Version string
	// Instance is the add-on assignment ID on this agent, or AddonID when the
	// add-on has no assignment.
	Instance string
}

// relayLifecycles returns the relays an add-on run gets: one per relay
// capability the add-on advertises and the agent has a runner for.
func (r *runner) relayLifecycles(ctx context.Context, spec Spec, ac coreaddon.Addon, capabilities []string) relayLifecycles {
	var relays relayLifecycles
	if hasCapability(capabilities, coreaddon.CapabilityOtlpRelayV1) && r.cfg.OtlpRelayRunner != nil {
		if client, ok := ac.(coreaddon.OtlpRelayClient); ok {
			relays = append(relays, newRelayLifecycle(ctx, func(ctx context.Context) {
				r.cfg.OtlpRelayRunner(ctx, r.id, client)
			}))
		}
	}
	if hasCapability(capabilities, coreaddon.CapabilityRecordRelayV1) && r.cfg.RecordRelayRunner != nil {
		if client, ok := ac.(coreaddon.RecordRelayClient); ok {
			origin := RecordRelayOrigin{AddonID: r.id, Version: spec.Version, Instance: spec.AssignmentID}
			if origin.Instance == "" {
				origin.Instance = r.id
			}
			relays = append(relays, newRelayLifecycle(ctx, func(ctx context.Context) {
				r.cfg.RecordRelayRunner(ctx, origin, client)
			}))
		}
	}
	return relays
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
	for _, l := range ls {
		l.stop()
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

// stop cancels the relay runner and waits for it to return.
func (l *relayLifecycle) stop() {
	l.mu.Lock()
	cancel, done := l.cancel, l.done
	l.cancel, l.done = nil, nil
	l.mu.Unlock()

	if cancel == nil {
		return
	}
	cancel()
	<-done
}
