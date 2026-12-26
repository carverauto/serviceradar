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

package main

import (
	"context"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

// edgeRecordRequestSpacing is the shortest time between the end of a requested
// drain and the start of the next one, so a camera that reports many events a
// second costs the gateway at most one requested drain a second.
const edgeRecordRequestSpacing = time.Second

// edgeRecordPoll is when a worker delivers: at every interval, and on request.
type edgeRecordPoll struct {
	interval time.Duration
	// requested yields when records should be delivered before the next poll;
	// nil when the worker only polls.
	requested <-chan struct{}
	spacing   time.Duration
}

func pollEdgeRecordSenders(ctx context.Context, senders []*edgeLaneSender, interval time.Duration, log logger.Logger) {
	var workers sync.WaitGroup
	if len(senders) > 0 && senders[0].coordinator != nil {
		workers.Add(1)
		go func() { defer workers.Done(); pollEdgeRecovery(ctx, senders[0].coordinator, log) }()
	}

	for _, sender := range senders {
		workers.Add(1)
		go func(s *edgeLaneSender) {
			defer workers.Done()
			pollEdgeRecordSender(ctx, s, edgeRecordPoll{
				interval:  interval,
				requested: s.store.DeliveryRequested(s.lane),
				spacing:   edgeRecordRequestSpacing,
			}, log)
		}(sender)
	}
	workers.Wait()
}

// pollEdgeRecordSender drains s on each poll interval and on each request until
// ctx ends. A run that makes forward progress immediately starts another so a
// multi-window backlog clears without waiting for the next poll; an empty lane,
// a failed run, or a run with no forward progress waits for the next poll or
// request. A request made during a drain or during the spacing after one is
// kept, so its records go out with the next drain.
func pollEdgeRecordSender(ctx context.Context, s edgeRecordRunner, poll edgeRecordPoll, log logger.Logger) {
	ticker := time.NewTicker(poll.interval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			drainEdgeRecordSender(ctx, s, log)
		case <-poll.requested:
			drainEdgeRecordSender(ctx, s, log)
			select {
			case <-ctx.Done():
				return
			case <-time.After(poll.spacing):
			}
		}
	}
}

// drainEdgeRecordSender runs consecutive delivery sessions until the lane is
// empty, a session fails or makes no forward progress, or ctx ends. It does not
// require a full credit window to continue, because a generation's final window
// is often partial while a newer generation in the same lane still has records.
func drainEdgeRecordSender(ctx context.Context, s edgeRecordRunner, log logger.Logger) {
	for ctx.Err() == nil && runEdgeRecordSenderOnce(ctx, s, log) {
	}
}
