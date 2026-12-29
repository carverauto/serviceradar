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
	"io"
	"testing"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

// ---------------------------------------------------------------------------
// Group F: post-handoff fencing.
//
// Task 0.12: "After a reservation is handed to its request owner, attempt a
// retry of that publication and observe refusal until the previous request
// is fenced by observable owner/start/termination state. After that fence,
// the same publication SHALL be admitted once and proceed."
//
//  1. One publication is sent with its PubAck withheld. The watcher sees the
//     hand-off: an ACTIVE attempt (the start) with token T1 and its owner, the
//     gateway publish worker that issues the request. The stream that offered
//     it is then dropped: the worker, not the stream, owns the attempt, so the
//     request stays outstanding while the stream's lane is released.
//  2. The identical publication is re-sent on a second stream. A retry that
//     reaches the gateway before the dropped stream is gone is refused
//     AlreadyExists at lane bind, before anything is offered, and is sent
//     again. The retry that binds the lane must end with no acknowledgement,
//     and the first sample after that answer must still show T1 active under
//     the same, living owner with a transport accepting -- so the refusal was
//     the in-flight attempt, not missing transport, and the retry displaced
//     nothing.
//  3. The fence: the first request's owner reports its termination, leaving
//     the reservation charged with no attempt, and exits.
//  4. Re-sent once more, the publication is accepted, is admitted at most once
//     (one new token), settles, and lands in CNPG exactly once.
//
// The refusal is decided by attempt state, never by the PubAck deadline: the
// retry is answered well inside the first attempt's deadline, and admission
// waits for the owner's termination. That a passed deadline authorises
// nothing is PublishWindow's own unit-tested contract.
// ---------------------------------------------------------------------------
func (h *harness) testGroupF(t *testing.T) {
	h.requireJetStream(t)

	tlsCfg, err := h.certSet.AgentTLSConfig(h.gatewayServerName)
	if err != nil {
		t.Fatalf("agent tls config: %v", err)
	}
	fx, spoolID := h.freshPublication(t)
	w := h.startLedgerWatcher(t, "group-f", [][]byte{spoolID}, nil)

	if n := h.gwNATS.StallServerToClient(); n == 0 {
		t.Fatal("the gateway holds no NATS connection through the proxy; nothing can be held in flight")
	}
	stalled := true
	defer func() {
		if stalled {
			h.gwNATS.Resume()
		}
	}()

	// (1) Hand the publication to its request owner, then drop the stream
	// that offered it.
	firstCtx, dropFirst := context.WithCancel(context.Background())
	defer dropFirst()
	first := make(chan frameResult, 1)
	go func() {
		msg, err := h.sendOneRawFrame(firstCtx, t, tlsCfg, spoolID, 1, fx.RecordBytes, fx.RecordSHA256, 30*time.Second)
		first <- frameResult{msg: msg, err: err}
	}()
	if err := w.waitMarker(ledgerMarker(ledgerMarkerActive, spoolID), inFlightTimeout); err != nil {
		t.Fatalf("the publication was never handed to a request owner: %v", err)
	}
	dropFirst()
	select {
	case r := <-first:
		if acceptedAck(r.msg) {
			t.Errorf("the first request was accepted although its PubAck was withheld; nothing was held for the retry to meet")
		}
	case <-time.After(inFlightTimeout):
		t.Fatal("the first stream did not end after it was dropped")
	}

	// (2) The retry, while that request is outstanding. Until the gateway has
	// seen the dropped stream go, its lane is still bound and the retry is
	// refused AlreadyExists before anything is offered.
	retry := h.sendPublication(t, tlsCfg, spoolID, fx, inFlightTimeout)
	for deadline := time.Now().Add(inFlightTimeout); status.Code(retry.err) == codes.AlreadyExists && time.Now().Before(deadline); {
		time.Sleep(pollInterval)
		retry = h.sendPublication(t, tlsCfg, spoolID, fx, inFlightTimeout)
	}
	w.record(t, groupFRetryEvent)
	if retry.msg != nil {
		t.Errorf("a retry offered while the first request was outstanding got %v, want its stream to end with no acknowledgement", retry.msg)
	}
	if !errors.Is(retry.err, io.EOF) {
		t.Errorf("a retry offered while the first request was outstanding ended with %v, want a clean end of stream (refused before any I/O)", retry.err)
	}

	// (3) The fence: charged with no attempt, and the owner gone.
	for _, m := range []string{ledgerMarker(ledgerMarkerIdle, spoolID), ledgerMarker(ledgerMarkerOwnerExited, spoolID)} {
		if err := w.waitMarker(m, inFlightTimeout); err != nil {
			t.Fatalf("the first request was never fenced: %v", err)
		}
	}
	h.gwNATS.Resume()
	stalled = false

	// (4) Admitted once after the fence.
	if r := h.sendPublication(t, tlsCfg, spoolID, fx, 20*time.Second); !acceptedAck(r.msg) {
		t.Fatalf("the publication was not accepted after its previous request was fenced: msg=%v err=%v", r.msg, r.err)
	}
	if err := w.waitMarker(ledgerMarker(ledgerMarkerReleased, spoolID), pollTimeout); err != nil {
		t.Errorf("settlement: %v", err)
	}

	tr, raw := w.stop(t)
	violations := analyzePostHandoffFencing(tr, hex.EncodeToString(spoolID), groupFRetryEvent)
	for _, v := range violations {
		t.Errorf("post-handoff fencing: %s", v)
	}
	if len(violations) > 0 {
		t.Logf("ledger trace: %s", raw)
	}

	if n := h.awaitSingleLedgerRow(t, fx); n != 1 {
		t.Errorf("the fenced-then-admitted publication has %d event_ledger rows, want exactly 1", n)
	}
}
