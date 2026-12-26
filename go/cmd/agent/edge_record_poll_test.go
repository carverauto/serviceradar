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
	"errors"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"

	edgesender "github.com/carverauto/serviceradar/go/pkg/edge/sender"
	"github.com/carverauto/serviceradar/go/pkg/logger"
)

var errSyntheticStreamFailure = errors.New("synthetic stream failure")

// timedRunner records when each delivery run started, on the bubble's clock.
type timedRunner struct {
	start time.Time
	runs  []time.Duration
	onRun func()
}

func (r *timedRunner) RunOnce(context.Context) (edgesender.Result, error) {
	r.runs = append(r.runs, time.Since(r.start))
	if r.onRun != nil {
		r.onRun()
	}
	return edgesender.Result{}, edgesender.ErrNoUnresolvedRecords
}

func TestRequestedDeliveryDoesNotWaitForThePollAndIsSpaced(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		requested := make(chan struct{}, 1)
		runner := &timedRunner{start: time.Now()}
		// A record stored while a run is under way asks again; that request must
		// survive the run and the spacing after it.
		runner.onRun = func() {
			if len(runner.runs) == 1 {
				requested <- struct{}{}
			}
		}
		ctx, cancel := context.WithCancel(t.Context())
		done := make(chan struct{})
		go func() {
			defer close(done)
			pollEdgeRecordSender(ctx, runner, edgeRecordPoll{
				interval: 30 * time.Second, requested: requested, spacing: time.Second,
			}, logger.NewTestLogger())
		}()

		time.Sleep(5 * time.Second)
		requested <- struct{}{}
		time.Sleep(26 * time.Second)
		synctest.Wait()
		cancel()
		<-done

		require.Equal(t, []time.Duration{5 * time.Second, 6 * time.Second, 30 * time.Second}, runner.runs,
			"a request runs at once, the next one a second later, and the poll keeps its interval")
	})
}

type scriptedOutcome struct {
	result edgesender.Result
	err    error
}

type scriptedRunner struct {
	start    time.Time
	runs     []time.Duration
	outcomes []scriptedOutcome
	onRun    func(run int)
}

func (r *scriptedRunner) RunOnce(context.Context) (edgesender.Result, error) {
	idx := len(r.runs)
	r.runs = append(r.runs, time.Since(r.start))
	if r.onRun != nil {
		r.onRun(idx)
	}
	if idx >= len(r.outcomes) {
		return edgesender.Result{}, edgesender.ErrNoUnresolvedRecords
	}
	return r.outcomes[idx].result, r.outcomes[idx].err
}

func seqRange(from, to uint64) []uint64 {
	out := make([]uint64, 0, to-from+1)
	for seq := from; seq <= to; seq++ {
		out = append(out, seq)
	}
	return out
}

func TestPollEdgeRecordSenderDrainConditions(t *testing.T) {
	t.Run("drains multiple windows including a partial final window on one poll", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			runner := &scriptedRunner{
				start: time.Now(),
				outcomes: []scriptedOutcome{
					{result: edgesender.Result{Sent: seqRange(1, 64), RemoteResolvedThrough: 64}},
					{result: edgesender.Result{Sent: seqRange(65, 76), RemoteResolvedThrough: 76}},
					{result: edgesender.Result{Sent: seqRange(1, 30), RemoteResolvedThrough: 30}},
					{err: edgesender.ErrNoUnresolvedRecords},
				},
			}
			ctx, cancel := context.WithCancel(t.Context())
			done := make(chan struct{})
			go func() {
				defer close(done)
				pollEdgeRecordSender(ctx, runner, edgeRecordPoll{interval: 30 * time.Second}, logger.NewTestLogger())
			}()

			time.Sleep(35 * time.Second)
			synctest.Wait()
			cancel()
			<-done

			require.Equal(t, []time.Duration{
				30 * time.Second, 30 * time.Second, 30 * time.Second, 30 * time.Second,
			}, runner.runs)
		})
	})

	t.Run("stops draining after a failure and waits for the next poll", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			runner := &scriptedRunner{
				start: time.Now(),
				outcomes: []scriptedOutcome{
					{result: edgesender.Result{Sent: seqRange(1, 64), RemoteResolvedThrough: 64}},
					{
						result: edgesender.Result{Sent: seqRange(65, 66), RemoteResolvedThrough: 66},
						err:    errSyntheticStreamFailure,
					},
					{result: edgesender.Result{Sent: seqRange(67, 70), RemoteResolvedThrough: 70}},
					{err: edgesender.ErrNoUnresolvedRecords},
				},
			}
			ctx, cancel := context.WithCancel(t.Context())
			done := make(chan struct{})
			go func() {
				defer close(done)
				pollEdgeRecordSender(ctx, runner, edgeRecordPoll{interval: 30 * time.Second}, logger.NewTestLogger())
			}()

			time.Sleep(65 * time.Second)
			synctest.Wait()
			cancel()
			<-done

			require.Equal(t, []time.Duration{
				30 * time.Second, 30 * time.Second, 60 * time.Second, 60 * time.Second,
			}, runner.runs)
		})
	})

	for _, tc := range []struct {
		name   string
		result edgesender.Result
	}{
		{name: "sent without resolving", result: edgesender.Result{Sent: seqRange(1, 2), RemoteResolvedThrough: 0}},
		{name: "empty sent with prior watermark", result: edgesender.Result{RemoteResolvedThrough: 5}},
	} {
		t.Run("stops draining on zero progress: "+tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				runner := &scriptedRunner{
					start: time.Now(),
					outcomes: []scriptedOutcome{
						{result: tc.result},
						{err: edgesender.ErrNoUnresolvedRecords},
					},
				}
				ctx, cancel := context.WithCancel(t.Context())
				done := make(chan struct{})
				go func() {
					defer close(done)
					pollEdgeRecordSender(ctx, runner, edgeRecordPoll{interval: 30 * time.Second}, logger.NewTestLogger())
				}()

				time.Sleep(65 * time.Second)
				synctest.Wait()
				cancel()
				<-done

				require.Equal(t, []time.Duration{30 * time.Second, 60 * time.Second}, runner.runs)
			})
		})
	}

	t.Run("stops draining immediately when context is canceled mid-drain", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			runner := &scriptedRunner{
				start: time.Now(),
				outcomes: []scriptedOutcome{
					{result: edgesender.Result{Sent: seqRange(1, 64), RemoteResolvedThrough: 64}},
					{result: edgesender.Result{Sent: seqRange(65, 128), RemoteResolvedThrough: 128}},
				},
				onRun: func(run int) {
					if run == 0 {
						cancel()
					}
				},
			}
			done := make(chan struct{})
			go func() {
				defer close(done)
				pollEdgeRecordSender(ctx, runner, edgeRecordPoll{interval: 30 * time.Second}, logger.NewTestLogger())
			}()

			time.Sleep(35 * time.Second)
			synctest.Wait()
			<-done

			require.Equal(t, []time.Duration{30 * time.Second}, runner.runs)
		})
	})
}
