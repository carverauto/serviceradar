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
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/nats-io/nats.go"
	"github.com/nats-io/nats.go/jetstream"
)

// ensureCutoverMarker opens the scale-alert-evaluation-pipeline cutover KV
// gate so serviceradar-telemetry-writer binds alert-feeding streams including
// TELEMETRY_EDGE_RECORD_V1_BULK. CoreEnvConfig keeps Oban disabled, so core's
// Rollout.admission_ready/0 does not write the marker on its own.
func (h *harness) ensureCutoverMarker(t *testing.T) {
	t.Helper()
	nc, err := nats.Connect(h.nats.URL, nats.UserCredentials(h.nats.CredsPath))
	if err != nil {
		t.Fatalf("connect nats for cutover marker: %v", err)
	}
	defer nc.Close()

	js, err := jetstream.New(nc)
	if err != nil {
		t.Fatalf("jetstream context for cutover marker: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
	defer cancel()

	kv, err := js.CreateOrUpdateKeyValue(ctx, jetstream.KeyValueConfig{
		Bucket:   "serviceradar_cutover",
		Storage:  jetstream.FileStorage,
		MaxBytes: 1 << 20,
		Replicas: 1,
		History:  1,
	})
	if err != nil {
		t.Fatalf("create cutover KV bucket: %v", err)
	}
	if _, err := kv.Put(ctx, "scale-alert-evaluation-pipeline", []byte("open")); err != nil {
		t.Fatalf("put cutover marker: %v", err)
	}
}

// waitTelemetryWriterSnapshot polls serviceradar-telemetry-writer's /readyz
// report until snapshot name has loaded at least version.
func (h *harness) waitTelemetryWriterSnapshot(t *testing.T, name string, version uint64) {
	t.Helper()
	waitCtx, cancel := context.WithTimeout(t.Context(), pollTimeout)
	defer cancel()
	client := &http.Client{Timeout: 2 * time.Second}
	var lastVersion uint64
	for waitCtx.Err() == nil {
		resp, err := getHealth(waitCtx, client, h.twProc.HealthURL)
		if err == nil {
			var report struct {
				Snapshots []struct {
					Name    string `json:"name"`
					Ready   bool   `json:"ready"`
					Version uint64 `json:"version"`
				} `json:"snapshots"`
			}
			decErr := json.NewDecoder(resp.Body).Decode(&report)
			_ = resp.Body.Close()
			if decErr == nil {
				for _, s := range report.Snapshots {
					if s.Name == name {
						lastVersion = s.Version
						if s.Ready && s.Version >= version {
							return
						}
					}
				}
			}
		}
		timer := time.NewTimer(pollInterval)
		select {
		case <-waitCtx.Done():
			timer.Stop()
		case <-timer.C:
		}
	}
	t.Fatalf("telemetry-writer snapshot %q never reached version %d within %s (last=%d)", name, version, pollTimeout, lastVersion)
}

func (h *harness) openStream(t *testing.T, streamName string) (jetstream.Stream, error) {
	t.Helper()
	nc, err := nats.Connect(h.nats.URL, nats.UserCredentials(h.nats.CredsPath))
	if err != nil {
		return nil, fmt.Errorf("connect to nats: %w", err)
	}
	t.Cleanup(nc.Close)

	js, err := jetstream.New(nc)
	if err != nil {
		return nil, fmt.Errorf("jetstream context: %w", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
	defer cancel()
	stream, err := js.Stream(ctx, streamName)
	if err != nil {
		return nil, fmt.Errorf("open stream %s: %w", streamName, err)
	}
	return stream, nil
}

// edgeRecordStream opens the edge-record stream over a fresh NATS connection
// authenticated with the same .creds file the releases use. The connection
// closes when t ends.
func (h *harness) edgeRecordStream(t *testing.T) (jetstream.Stream, error) {
	t.Helper()
	return h.openStream(t, edgeRecordStreamName)
}

func (h *harness) stateStream(t *testing.T) (jetstream.Stream, error) {
	t.Helper()
	return h.openStream(t, stateStreamName)
}

// extractEdgeRecordPayload extracts EdgeRecordLedgerInput.decoded_payload
// (field 8) from a serialized StateInput's edge_record_ledger_input (field 27).
func extractEdgeRecordPayload(stateInput []byte) ([]byte, bool) {
	ledger, ok := findLengthDelimitedField(stateInput, 27)
	if !ok {
		return nil, false
	}
	return findLengthDelimitedField(ledger, 8)
}

func findLengthDelimitedField(buf []byte, wantField uint64) ([]byte, bool) {
	for len(buf) > 0 {
		tag, n := binary.Uvarint(buf)
		if n <= 0 {
			return nil, false
		}
		buf = buf[n:]
		fieldNum, wireType := tag>>3, tag&0x7
		switch wireType {
		case 0: // varint
			_, vn := binary.Uvarint(buf)
			if vn <= 0 {
				return nil, false
			}
			buf = buf[vn:]
		case 1: // 64-bit
			if len(buf) < 8 {
				return nil, false
			}
			buf = buf[8:]
		case 2: // length-delimited
			ln, lnN := binary.Uvarint(buf)
			if lnN <= 0 || uint64(len(buf[lnN:])) < ln {
				return nil, false
			}
			val := buf[lnN : lnN+int(ln)]
			buf = buf[lnN+int(ln):]
			if fieldNum == wantField {
				return val, true
			}
		case 5: // 32-bit
			if len(buf) < 4 {
				return nil, false
			}
			buf = buf[4:]
		default:
			return nil, false
		}
	}
	return nil, false
}

// storedStateEdgeMessagesCarrying returns the STATE_V1 sequence of every
// stored edge_record_ledger message whose decoded_payload equals recordBytes.
func (h *harness) storedStateEdgeMessagesCarrying(t *testing.T, recordBytes []byte) []uint64 {
	t.Helper()
	stream, err := h.stateStream(t)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
	defer cancel()

	info, err := stream.Info(ctx)
	if err != nil {
		t.Fatalf("state stream info: %v", err)
	}
	if info.State.Msgs == 0 {
		return nil
	}

	var seqs []uint64
	for seq := info.State.FirstSeq; seq <= info.State.LastSeq; seq++ {
		msg, err := stream.GetMsg(ctx, seq)
		if errors.Is(err, jetstream.ErrMsgNotFound) {
			continue
		}
		if err != nil {
			t.Fatalf("get stored STATE_V1 message %d: %v", seq, err)
		}
		if !strings.HasPrefix(msg.Subject, stateEdgeLedgerSubjectPrefix) {
			continue
		}
		if payload, ok := extractEdgeRecordPayload(msg.Data); ok && bytes.Equal(payload, recordBytes) {
			seqs = append(seqs, seq)
		}
	}
	return seqs
}

func (h *harness) requireOneStoredStateEdgePayload(t *testing.T, recordBytes []byte) uint64 {
	t.Helper()
	seqs := h.storedStateEdgeMessagesCarrying(t, recordBytes)
	if len(seqs) != 1 {
		t.Fatalf("stream %s stores %d edge_record_ledger messages carrying this fixture's bytes (sequences %v), want exactly 1",
			stateStreamName, len(seqs), seqs)
	}
	return seqs[0]
}

func (h *harness) onlyStoredStateEdgePayload(t *testing.T) []byte {
	t.Helper()
	stream, err := h.stateStream(t)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
	defer cancel()

	info, err := stream.Info(ctx)
	if err != nil {
		t.Fatalf("state stream info: %v", err)
	}
	var payloads [][]byte
	for seq := info.State.FirstSeq; info.State.Msgs > 0 && seq <= info.State.LastSeq; seq++ {
		msg, err := stream.GetMsg(ctx, seq)
		if errors.Is(err, jetstream.ErrMsgNotFound) {
			continue
		}
		if err != nil {
			t.Fatalf("get stored STATE_V1 message %d: %v", seq, err)
		}
		if !strings.HasPrefix(msg.Subject, stateEdgeLedgerSubjectPrefix) {
			continue
		}
		payload, ok := extractEdgeRecordPayload(msg.Data)
		if !ok {
			t.Fatalf("STATE_V1 message %d on %s is missing EdgeRecordLedgerInput.decoded_payload", seq, msg.Subject)
		}
		payloads = append(payloads, payload)
	}
	if len(payloads) != 1 {
		t.Fatalf("stream %s stores %d edge_record_ledger messages, want exactly the held record", stateStreamName, len(payloads))
	}
	return payloads[0]
}

// storedMessagesCarrying returns the stream sequence of every message stored
// in the edge-record stream whose body is exactly recordBytes.
func (h *harness) storedMessagesCarrying(t *testing.T, recordBytes []byte) []uint64 {
	t.Helper()
	stream, err := h.edgeRecordStream(t)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
	defer cancel()

	info, err := stream.Info(ctx)
	if err != nil {
		t.Fatalf("stream info: %v", err)
	}
	if info.State.Msgs == 0 {
		return nil
	}

	var seqs []uint64
	for seq := info.State.FirstSeq; seq <= info.State.LastSeq; seq++ {
		msg, err := stream.GetMsg(ctx, seq)
		if errors.Is(err, jetstream.ErrMsgNotFound) {
			continue
		}
		if err != nil {
			t.Fatalf("get stored message %d: %v", seq, err)
		}
		if bytes.Equal(msg.Data, recordBytes) {
			seqs = append(seqs, seq)
		}
	}
	return seqs
}

// edgeRecordLastSeq returns the edge-record stream's last assigned sequence.
// It counts every stored publication, including ones the WorkQueue retention
// already removed after the writer acknowledged them.
func (h *harness) edgeRecordLastSeq(t *testing.T) uint64 {
	t.Helper()
	stream, err := h.edgeRecordStream(t)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
	defer cancel()

	info, err := stream.Info(ctx)
	if err != nil {
		t.Fatalf("stream info: %v", err)
	}
	return info.State.LastSeq
}

// requireConsumedWithoutRepublish waits until Core's STATE_V1 edge-record
// durable has acknowledged storedSeq and the WorkQueue stream has removed it,
// then fails t if any publication was stored after it.
func (h *harness) requireConsumedWithoutRepublish(t *testing.T, storedSeq uint64) {
	t.Helper()
	stream, err := h.stateStream(t)
	if err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(pollTimeout)
	for {
		floor := h.edgeRecordAckFloor(t)
		ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
		_, getErr := stream.GetMsg(ctx, storedSeq)
		cancel()
		if getErr != nil && !errors.Is(getErr, jetstream.ErrMsgNotFound) {
			t.Fatalf("get stored STATE_V1 message %d: %v", storedSeq, getErr)
		}
		removed := errors.Is(getErr, jetstream.ErrMsgNotFound)
		if floor >= storedSeq && removed {
			break
		}
		if !time.Now().Before(deadline) {
			t.Fatalf("STATE_V1 sequence %d was not acknowledged and removed within %s (durable ack floor %d, still stored %t)",
				storedSeq, pollTimeout, floor, !removed)
		}
		time.Sleep(pollInterval)
	}

	ctx, cancel := context.WithTimeout(context.Background(), rpcTimeout)
	defer cancel()
	info, err := stream.Info(ctx)
	if err != nil {
		t.Fatalf("state stream info: %v", err)
	}
	if info.State.LastSeq != storedSeq {
		t.Errorf("stream %s last sequence is %d, want %d: a publication was stored after the redelivered record",
			stateStreamName, info.State.LastSeq, storedSeq)
	}
}
