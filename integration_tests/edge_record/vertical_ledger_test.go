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

package verticalslice

import (
	"context"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"github.com/nats-io/nats.go/jetstream"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

// ---------------------------------------------------------------------------
// Ledger observation for Groups E and F.
//
// Both groups read the gateway's :bulk lane accountant
// (ServiceRadar.Edge.PublisherPool.ledger/1) through ONE long-running rpc
// watcher inside the gateway node (ledgerwatch.go), and hold a real publish
// request in flight by withholding the broker's bytes at the NATS proxy the
// gateway connects through (natsproxy.go). The claims are then decided over
// the watcher's trace by analyzeRestartOverlap / analyzePostHandoffFencing,
// whose ability to fail is proven in ledgerwatch_selfcheck_test.go.
// ---------------------------------------------------------------------------

const (
	// ledgerWatchDeadline bounds a watcher nothing stops -- a subtest that
	// failed before stopping it. A passing subtest stops it far sooner.
	ledgerWatchDeadline = 120 * time.Second
	// inFlightTimeout bounds a wait on a held request: JetStreamPublisher's
	// 5s receive timeout, plus slack for a loaded executor.
	inFlightTimeout = 15 * time.Second

	groupEReadmittedEvent = "readmitted"
	groupFRetryEvent      = "retry-refused"
)

type ledgerWatcher struct {
	name   string
	dir    string
	result chan ledgerWatchResult
	done   *ledgerWatchResult
}

type ledgerWatchResult struct {
	out string
	err error
}

type frameResult struct {
	msg *edgev1.EdgeRecordServerMessage
	err error
}

// startLedgerWatcher starts a watcher over watched (see
// buildLedgerWatchExpr) and returns once it is sampling.
func (h *harness) startLedgerWatcher(t *testing.T, name string, watched, killWhenActive [][]byte) *ledgerWatcher {
	t.Helper()

	w := &ledgerWatcher{
		name:   name,
		dir:    filepath.Join(h.dir, "ledger-watch-"+name),
		result: make(chan ledgerWatchResult, 1),
	}
	if err := os.MkdirAll(w.dir, 0o700); err != nil {
		t.Fatalf("ledger watcher %s: mkdir: %v", name, err)
	}

	expr := buildLedgerWatchExpr(w.dir, watched, killWhenActive, ledgerWatchDeadline.Milliseconds())
	gw := h.gwProc
	ctx := t.Context()
	go func() {
		out, err := gw.RPC(ctx, expr, ledgerWatchDeadline+rpcTimeout)
		w.result <- ledgerWatchResult{out: out, err: err}
	}()
	// A subtest that fails early must not leave the watcher sampling until
	// its deadline, into the next group.
	t.Cleanup(func() { _ = os.WriteFile(filepath.Join(w.dir, ledgerStopFile), nil, 0o600) })

	if err := w.waitMarker(ledgerMarkerReady, rpcTimeout); err != nil {
		t.Fatalf("ledger watcher %s did not start: %v", name, err)
	}
	return w
}

// waitMarker waits for the watcher to write marker, and fails at once if the
// watcher has already exited without writing it.
func (w *ledgerWatcher) waitMarker(marker string, timeout time.Duration) error {
	path := filepath.Join(w.dir, marker)
	deadline := time.Now().Add(timeout)
	for {
		if _, err := os.Stat(path); err == nil {
			return nil
		}
		if w.done == nil {
			select {
			case r := <-w.result:
				w.done = &r
			default:
			}
		}
		if w.done != nil {
			if _, err := os.Stat(path); err == nil {
				return nil
			}
			if w.done.err != nil {
				return fmt.Errorf("%w %q: %w; output=%s", errLedgerWatchExited, marker, w.done.err, w.done.out)
			}
			return fmt.Errorf("%w %q; output=%s", errLedgerWatchExited, marker, w.done.out)
		}
		if !time.Now().Before(deadline) {
			return fmt.Errorf("%w: %q within %s", errLedgerMarkerWait, marker, timeout)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// record tells the watcher an action has finished and waits until the event
// is in the trace, so anything the test does next is ordered after it.
func (w *ledgerWatcher) record(t *testing.T, event string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(w.dir, ledgerEventPrefix+event), nil, 0o600); err != nil {
		t.Fatalf("ledger watcher %s: signal %s: %v", w.name, event, err)
	}
	if err := w.waitMarker(ledgerMarkerRecorded+event, rpcTimeout); err != nil {
		t.Fatalf("ledger watcher %s never recorded %s: %v", w.name, event, err)
	}
}

// stop ends the watch and returns its trace and raw output.
func (w *ledgerWatcher) stop(t *testing.T) (*ledgerTrace, string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(w.dir, ledgerStopFile), nil, 0o600); err != nil {
		t.Fatalf("ledger watcher %s: stop: %v", w.name, err)
	}
	if w.done == nil {
		select {
		case r := <-w.result:
			w.done = &r
		case <-time.After(rpcTimeout):
			t.Fatalf("ledger watcher %s did not exit within %s of being stopped", w.name, rpcTimeout)
		}
	}
	if w.done.err != nil {
		t.Fatalf("ledger watcher %s failed: %v", w.name, w.done.err)
	}
	tr, err := parseLedgerTrace(w.done.out)
	if err != nil && !errors.Is(err, errLedgerWatchTimeout) {
		t.Fatalf("ledger watcher %s: %v\noutput: %s", w.name, err, w.done.out)
	}
	return tr, w.done.out
}

func ledgerMarker(prefix string, spoolID []byte) string {
	return prefix + hex.EncodeToString(spoolID)
}

// freshPublication is a new fixture on its own fresh spool id: a publication
// no earlier group has touched.
func (h *harness) freshPublication(t *testing.T) (*FixtureRecord, []byte) {
	t.Helper()
	fx, err := BuildSweepFixture([]byte(h.certSet.AgentComponentID))
	if err != nil {
		t.Fatalf("build fixture: %v", err)
	}
	h.prepareFixture(t, fx)
	spoolID, err := edgerecord.NewUUIDv7()
	if err != nil {
		t.Fatalf("spool id: %v", err)
	}
	return fx, spoolID
}

func (h *harness) sendPublication(t *testing.T, tlsCfg *tls.Config, spoolID []byte, fx *FixtureRecord, timeout time.Duration) frameResult {
	t.Helper()
	msg, err := h.sendOneRawFrame(context.Background(), t, tlsCfg, spoolID, 1, fx.RecordBytes, fx.RecordSHA256, timeout)
	return frameResult{msg: msg, err: err}
}

// acceptedAck reports whether msg resolves sequence 1 -- the only sequence
// Groups E and F send, each publication on its own fresh spool id --
// ACCEPTED_AUTHORITATIVE.
func acceptedAck(msg *edgev1.EdgeRecordServerMessage) bool {
	for _, d := range msg.GetAck().GetDispositions() {
		if d.GetSequence() == 1 &&
			d.GetKind() == edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE {
			return true
		}
	}
	return false
}

// sendUntilAccepted re-sends one publication until the gateway accepts it.
// Only outcomes that published nothing are retried: a lane_open refused
// Unavailable while the lane's capability is not ready, and a stream that
// ended with no acknowledgement because the publish did not resolve (for
// example a replacement connection not yet registered). Neither leaves a
// request outstanding, and the broker deduplicates a republish.
func (h *harness) sendUntilAccepted(t *testing.T, tlsCfg *tls.Config, spoolID []byte, fx *FixtureRecord) error {
	t.Helper()
	deadline := time.Now().Add(pollTimeout)
	for {
		r := h.sendPublication(t, tlsCfg, spoolID, fx, 20*time.Second)
		if acceptedAck(r.msg) {
			return nil
		}
		retryable := status.Code(r.err) == codes.Unavailable || (r.msg == nil && errors.Is(r.err, io.EOF))
		if !retryable || !time.Now().Before(deadline) {
			return fmt.Errorf("not accepted within %s: msg=%v err=%w", pollTimeout, r.msg, r.err)
		}
		time.Sleep(pollInterval)
	}
}

var (
	errConsumerInfoNil             = errors.New("consumer info is nil")
	errConsumerDeliveryMismatch    = errors.New("consumer delivered sequence does not match held message")
	errConsumerDeliveryTimeMissing = errors.New("consumer delivery timestamp is missing")
	errConsumerAckWaitInvalid      = errors.New("consumer retry wait must be positive")
)

type ledgerPoll struct {
	count    int
	attempts int
	elapsed  time.Duration
}

func firstRetryEligibility(info *jetstream.ConsumerInfo, storedSeq uint64) (time.Time, time.Time, error) {
	if info == nil {
		return time.Time{}, time.Time{}, errConsumerInfoNil
	}
	if info.Delivered.Stream != storedSeq {
		return time.Time{}, time.Time{}, fmt.Errorf("%w: delivered=%d want=%d", errConsumerDeliveryMismatch, info.Delivered.Stream, storedSeq)
	}
	if info.Delivered.Last == nil || info.Delivered.Last.IsZero() {
		return time.Time{}, time.Time{}, fmt.Errorf("%w: sequence %d", errConsumerDeliveryTimeMissing, storedSeq)
	}
	wait := info.Config.AckWait
	if len(info.Config.BackOff) > 0 {
		wait = info.Config.BackOff[0]
	}
	if wait <= 0 {
		return time.Time{}, time.Time{}, fmt.Errorf("%w: %s", errConsumerAckWaitInvalid, wait)
	}
	deliveredAt := *info.Delivered.Last
	return deliveredAt, deliveredAt.Add(wait), nil
}

// awaitSingleLedgerRow waits for fx's event_ledger row and reports its count.
func (h *harness) awaitSingleLedgerRow(t *testing.T, fx *FixtureRecord) int {
	t.Helper()
	sql := eventLedgerExistsSQL(fx.NetworkScopeID, fx.EventID)
	var obs ledgerPoll
	defer func() {
		if obs.count != 1 {
			t.Logf("ledger count %d for event %x after %d queries (%s):\n%s",
				obs.count, fx.EventID, obs.attempts, obs.elapsed, h.pipelineDiagnostics(t))
		}
	}()
	pollLedgerRow(time.Time{}, &obs, func() int { return h.rpcQueryCount(t, sql) })
	return obs.count
}

// Always query immediately. A fast restart can still be waiting for JetStream's
// first retry. A slow restart must not consume the time for observing the row.
func pollLedgerRow(retryAt time.Time, res *ledgerPoll, count func() int) {
	start := time.Now()
	defer func() {
		res.elapsed = time.Since(start)
	}()
	deadline := start.Add(pollTimeout)
	if !retryAt.IsZero() {
		if retryDeadline := retryAt.Add(pollTimeout); retryDeadline.After(deadline) {
			deadline = retryDeadline
		}
	}
	for {
		res.attempts++
		res.count = count()
		if res.count != 0 {
			return
		}
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return
		}
		time.Sleep(min(pollInterval, remaining))
	}
}
