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
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"sync"
	"testing"
	"time"
)

// ---------------------------------------------------------------------------
// Group E: restart overlap.
//
// Task 0.12: "While one publish request is in flight, restart the lane
// publisher/pool and prove replacement state does not reopen capacity still
// occupied by that request. After that request's termination is observed,
// the replacement SHALL admit work within the original grant."
//
// The lane's restart unit is its TRANSPORT generation: LaneSupervisor keeps
// the accountant stable and replaces the transport (:rest_for_one, accountant
// first), so killing ServiceRadar.Edge.LaneTransportRuntime.via(:bulk) is the
// restart. The accountant being replaced instead would show up as a changed
// pool pid, which the analyzer rejects.
//
//  1. Three publications are sent with the broker's PubAcks withheld, so all
//     three requests stay outstanding. The watcher kills the transport once
//     all three attempts have been active for ledgerKillDwell, giving each
//     owner time to issue its request rather than catching it between
//     admission and request.
//  2. The watcher trace must then show a REPLACEMENT generation accepting
//     while all three request owners are still alive, with the SAME
//     accountant still charging all three reservations -- their bytes still
//     outstanding -- and none of those attempts on the replacement.
//  3. Each owner's exit (termination) is observed with its charge still held.
//  4. With the replacement proven able to publish, PubAcks are withheld
//     again while one terminated publication is re-sent and new work is
//     sent beside it. The ledger must show the retry as a NEW attempt on the
//     SAME reservation (never released in between, so no second credit) and
//     the new work admitted, with every earlier charge still counted and the
//     grant unchanged. Both are then accepted.
//  5. Every publication settles and lands in CNPG exactly once.
//
// ---------------------------------------------------------------------------
func (h *harness) testGroupE(t *testing.T) {
	h.requireJetStream(t)

	tlsCfg, err := h.certSet.AgentTLSConfig(h.gatewayServerName)
	if err != nil {
		t.Fatalf("agent tls config: %v", err)
	}

	const inFlight = 3
	fxs := make([]*FixtureRecord, inFlight)
	spools := make([][]byte, inFlight)
	for i := range fxs {
		fxs[i], spools[i] = h.freshPublication(t)
	}
	newWork, newWorkSpool := h.freshPublication(t)
	probe, probeSpool := h.freshPublication(t)

	w := h.startLedgerWatcher(t, "group-e", append(append([][]byte{}, spools...), newWorkSpool), spools)

	stalled := false
	stall := func() {
		if n := h.gwNATS.StallServerToClient(); n == 0 {
			t.Fatal("the gateway holds no NATS connection through the proxy; nothing can be held in flight")
		}
		stalled = true
	}
	resume := func() {
		if stalled {
			h.gwNATS.Resume()
			stalled = false
		}
	}
	defer resume()

	// (1) Hold three requests in flight; the watcher kills the transport.
	stall()
	results := make([]frameResult, inFlight)
	var wg sync.WaitGroup
	for i := range fxs {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			results[i] = h.sendPublication(t, tlsCfg, spools[i], fxs[i], 30*time.Second)
		}(i)
	}

	// (2, 3) Replacement accepting, then every owner's termination.
	waits := make([]string, 0, 2+len(spools))
	waits = append(waits, ledgerMarkerKilled, ledgerMarkerReplacementAccepted)
	for _, s := range spools {
		waits = append(waits, ledgerMarker(ledgerMarkerOwnerExited, s))
	}
	for _, m := range waits {
		if err := w.waitMarker(m, inFlightTimeout); err != nil {
			t.Fatalf("restart overlap: %v", err)
		}
	}
	wg.Wait()
	for i, r := range results {
		if acceptedAck(r.msg) {
			t.Errorf("in-flight request %d was accepted although its PubAck was withheld; nothing was held across the restart", i)
		}
	}
	resume()

	if err := w.waitMarker(ledgerMarkerConnectionReplaced, pollTimeout); err != nil {
		t.Fatalf("the killed transport's lane connection was never replaced: %v", err)
	}
	// The replacement carries a publish end to end before it is stalled, so
	// step 4 cannot catch its connection mid-handshake.
	if err := h.sendUntilAccepted(t, tlsCfg, probeSpool, probe); err != nil {
		t.Fatalf("the replacement transport never carried a publish: %v", err)
	}

	// (4) Re-admission of a terminated publication beside new work, both
	// held so the ledger is read while they are outstanding.
	stall()
	readmitted := make(chan frameResult, 1)
	fresh := make(chan frameResult, 1)
	go func() { readmitted <- h.sendPublication(t, tlsCfg, spools[0], fxs[0], 30*time.Second) }()
	go func() { fresh <- h.sendPublication(t, tlsCfg, newWorkSpool, newWork, 30*time.Second) }()
	for _, m := range []string{ledgerMarker(ledgerMarkerReactivated, spools[0]), ledgerMarker(ledgerMarkerActive, newWorkSpool)} {
		if err := w.waitMarker(m, inFlightTimeout); err != nil {
			t.Fatalf("re-admission on the replacement: %v", err)
		}
	}
	w.record(t, groupEReadmittedEvent)
	resume()
	if r := <-readmitted; !acceptedAck(r.msg) {
		t.Errorf("the re-admitted publication was not accepted once its PubAck was released: msg=%v err=%v", r.msg, r.err)
	}
	if r := <-fresh; !acceptedAck(r.msg) {
		t.Errorf("new work on the replacement was not accepted once its PubAck was released: msg=%v err=%v", r.msg, r.err)
	}

	// (5) Settle the other two held publications on their original charges.
	for i := 1; i < inFlight; i++ {
		if err := h.sendUntilAccepted(t, tlsCfg, spools[i], fxs[i]); err != nil {
			t.Errorf("held publication %d was not accepted after the restart: %v", i, err)
		}
	}
	for _, s := range append(append([][]byte{}, spools...), newWorkSpool) {
		if err := w.waitMarker(ledgerMarker(ledgerMarkerReleased, s), pollTimeout); err != nil {
			t.Errorf("settlement: %v", err)
		}
	}

	tr, raw := w.stop(t)
	violations := analyzeRestartOverlap(tr, restartOverlapPlan{
		InFlight:        []string{hex.EncodeToString(spools[0]), hex.EncodeToString(spools[1]), hex.EncodeToString(spools[2])},
		Readmitted:      hex.EncodeToString(spools[0]),
		NewWork:         hex.EncodeToString(newWorkSpool),
		ReadmittedEvent: groupEReadmittedEvent,
	})
	for _, v := range violations {
		t.Errorf("restart overlap: %s", v)
	}
	if len(violations) > 0 {
		t.Logf("ledger trace: %s", raw)
	}

	if err := probeHealth(t.Context(), fmt.Sprintf("http://127.0.0.1:%d/health", h.gatewayEnv.MetricsPort), 10*time.Second); err != nil {
		t.Errorf("gateway health check failed after the lane transport restart: %v", err)
	}
	for i, fx := range append(append([]*FixtureRecord{}, fxs...), newWork, probe) {
		if n := h.awaitSingleLedgerRow(t, fx); n != 1 {
			t.Errorf("publication %d has %d event_ledger rows after the restart, want exactly 1", i, n)
		}
	}
}

// probeHealth is a single bounded HTTP health check, used post-chaos to
// confirm the release did not crash.
func probeHealth(ctx context.Context, url string, timeout time.Duration) error {
	probeCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	client := &http.Client{Timeout: 2 * time.Second}
	var lastErr error
	for probeCtx.Err() == nil {
		resp, err := getHealth(probeCtx, client, url)
		if err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				return nil
			}
			lastErr = fmt.Errorf("%w: status %d", errUnhealthy, resp.StatusCode)
		} else {
			lastErr = err
		}
		timer := time.NewTimer(200 * time.Millisecond)
		select {
		case <-probeCtx.Done():
			timer.Stop()
		case <-timer.C:
		}
	}
	if lastErr == nil {
		return probeCtx.Err()
	}
	return lastErr
}

var errUnhealthy = errors.New("release health check failed")

func getHealth(ctx context.Context, client *http.Client, url string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	return client.Do(req)
}
