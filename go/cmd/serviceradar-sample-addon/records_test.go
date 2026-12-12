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
	"encoding/json"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

// The contracts below are the SDK's (go/pkg/addon/records.go): a relay source
// re-sends every unacked record with its original seq on a new RelayRecords
// call; a return sink acks a return_id only once it has durably accepted it;
// a digest sink acks frames by cumulative frame_id.

const waitFor = 2 * time.Second

func receive[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case value, ok := <-ch:
		if !ok {
			t.Fatal("channel closed")
		}
		return value
	case <-time.After(waitFor):
		t.Fatal("timed out waiting for a value")
	}
	var zero T
	return zero
}

func decode(t *testing.T, frame *addon.AddonRecordFrame) map[string]any {
	t.Helper()
	var record map[string]any
	if err := json.Unmarshal(frame.GetPayload(), &record); err != nil {
		t.Fatalf("record payload is not JSON: %v", err)
	}
	const wantSchema = "serviceradar.sample_addon_record.v1"
	if record["schema"] != wantSchema {
		t.Fatalf("schema = %v, want %s", record["schema"], wantSchema)
	}
	return record
}

func TestRelayResendsUnackedRecordsWithTheirSeqOnANewCall(t *testing.T) {
	sample := &sampleAddon{records: newSpool(100)}
	for _, message := range []string{"a", "b", "c"} {
		sample.records.append(map[string]any{"kind": "heartbeat", "message": message})
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	acks := make(chan uint64)
	frames, err := sample.RelayRecords(ctx, acks)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []uint64{100, 101, 102} {
		if got := receive(t, frames).GetSeq(); got != want {
			t.Fatalf("seq = %d, want %d", got, want)
		}
	}
	acks <- 100
	deadline := time.After(waitFor)
	for {
		pending, _ := sample.records.after(0)
		if len(pending) == 0 || pending[0].GetSeq() > 100 {
			break
		}
		select {
		case <-deadline:
			t.Fatal("seq 100 still pending after acknowledgment")
		case <-time.After(time.Millisecond):
		}
	}
	// The stream drops before 101 and 102 are acked.
	cancel()

	acks = make(chan uint64)
	frames, err = sample.RelayRecords(t.Context(), acks)
	if err != nil {
		t.Fatal(err)
	}
	first := receive(t, frames)
	if first.GetSeq() != 101 || decode(t, first)["message"] != "b" {
		t.Fatalf("first frame after reconnect = seq %d %s, want seq 101 message b", first.GetSeq(), first.GetPayload())
	}
	if got := receive(t, frames).GetSeq(); got != 102 {
		t.Fatalf("second frame after reconnect = seq %d, want 102", got)
	}

	// A record appended now follows on the same stream.
	sample.records.append(map[string]any{"kind": "heartbeat", "message": "d"})
	if got := receive(t, frames).GetSeq(); got != 103 {
		t.Fatalf("new record seq = %d, want 103", got)
	}
}

func TestReturnIsAckedOnlyOnceRecorded(t *testing.T) {
	sample := &sampleAddon{records: newSpool(1)}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	frames := make(chan *addon.RecordReturnFrame)
	acks, err := sample.StreamRecordReturns(ctx, frames)
	if err != nil {
		t.Fatal(err)
	}

	frames <- &addon.RecordReturnFrame{ReturnId: "example-consumer:7", Instance: "instance-a", Payload: []byte("ok")}
	if got := receive(t, acks); got != "example-consumer:7" {
		t.Fatalf("ack = %q, want example-consumer:7", got)
	}
	pending, _ := sample.records.after(0)
	if len(pending) != 1 {
		t.Fatalf("records = %d, want 1", len(pending))
	}
	record := decode(t, pending[0])
	if record["kind"] != "return" || record["return_id"] != "example-consumer:7" || record["bytes"] != float64(2) {
		t.Fatalf("record = %v", record)
	}

	// With the spool full, the next return is not acked: core keeps it.
	for len(pending) < spoolLimit {
		sample.records.append(map[string]any{"kind": "heartbeat"})
		pending, _ = sample.records.after(0)
	}
	frames <- &addon.RecordReturnFrame{ReturnId: "example-consumer:8"}
	select {
	case got := <-acks:
		t.Fatalf("acked %q while the spool was full", got)
	case <-time.After(100 * time.Millisecond):
	}
}

func TestDigestFrameIsSummarisedAndAcked(t *testing.T) {
	sample := &sampleAddon{records: newSpool(1)}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	frames := make(chan *addon.MediaDigestFrame)
	acks, err := sample.StreamMediaDigests(ctx, frames)
	if err != nil {
		t.Fatal(err)
	}

	frames <- &addon.MediaDigestFrame{FrameId: 5, Entries: []*addon.MediaDigestEntry{
		{Kind: addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_START},
		{Kind: addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT, Digest: make([]byte, 32)},
		{Kind: addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT, Digest: make([]byte, 32)},
		{Kind: addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP, DroppedCount: 9},
	}}
	if got := receive(t, acks); got != 5 {
		t.Fatalf("ack = %d, want 5", got)
	}

	pending, _ := sample.records.after(0)
	if len(pending) != 1 {
		t.Fatalf("records = %d, want 1", len(pending))
	}
	record := decode(t, pending[0])
	want := map[string]any{
		"kind": "media_digests", "frame_id": float64(5), "access_units": float64(2),
		"gaps": float64(1), "dropped": float64(9), "session_starts": float64(1), "session_stops": float64(0),
	}
	for key, value := range want {
		if record[key] != value {
			t.Fatalf("record[%s] = %v, want %v (record %v)", key, record[key], value, record)
		}
	}
}
