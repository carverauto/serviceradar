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
	"sync"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

// recordSchema names the JSON records this add-on relays, so a consumer of
// addons.records.sample.v1 can tell them from any other payload.
const recordSchema = "serviceradar.sample_addon_record.v1"

// spoolLimit bounds the records waiting for the agent's ack.
const spoolLimit = 1024

// spool holds the records the agent has not acked yet, in seq order. A real
// add-on keeps it, and its next seq, on disk so that records survive a restart;
// this sample keeps them in memory and seeds seq from the clock. See
// addons/sample-addon/README.md for the restart trade-off.
type spool struct {
	mu      sync.Mutex
	nextSeq uint64
	pending []*addon.AddonRecordFrame
	wake    chan struct{}
}

func newSpool(firstSeq uint64) *spool {
	return &spool{nextSeq: firstSeq, wake: make(chan struct{})}
}

// append adds a record and reports false when the spool is full.
func (s *spool) append(record map[string]any) bool {
	record["schema"] = recordSchema
	payload, err := json.Marshal(record)
	if err != nil {
		return false
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.pending) >= spoolLimit {
		return false
	}
	s.pending = append(s.pending, &addon.AddonRecordFrame{Seq: s.nextSeq, Payload: payload})
	s.nextSeq++
	close(s.wake)
	s.wake = make(chan struct{})
	return true
}

// ack releases every record with seq <= watermark.
func (s *spool) ack(watermark uint64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	kept := s.pending[:0]
	for _, frame := range s.pending {
		if frame.GetSeq() > watermark {
			kept = append(kept, frame)
		}
	}
	s.pending = kept
}

// after returns the unacked records with seq > sent, and a channel closed by
// the next append.
func (s *spool) after(sent uint64) ([]*addon.AddonRecordFrame, <-chan struct{}) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var frames []*addon.AddonRecordFrame
	for _, frame := range s.pending {
		if frame.GetSeq() > sent {
			frames = append(frames, frame)
		}
	}
	return frames, s.wake
}

// The SDK detects these optional capabilities by type assertion, so a signature
// that drifted would silently turn one off.
var (
	_ addon.RecordRelaySource = (*sampleAddon)(nil)
	_ addon.MediaDigestSink   = (*sampleAddon)(nil)
	_ addon.RecordReturnSink  = (*sampleAddon)(nil)
)

// RelayRecords implements addon.RecordRelaySource. Each call starts by
// re-sending every record the agent has not acked, with its original seq.
func (a *sampleAddon) RelayRecords(ctx context.Context, acks <-chan uint64) (<-chan *addon.AddonRecordFrame, error) {
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case watermark, ok := <-acks:
				if !ok {
					return
				}
				a.records.ack(watermark)
			}
		}
	}()

	out := make(chan *addon.AddonRecordFrame)
	go func() {
		defer close(out)
		var sent uint64
		for {
			frames, wake := a.records.after(sent)
			for _, frame := range frames {
				select {
				case out <- frame:
					sent = frame.GetSeq()
				case <-ctx.Done():
					return
				}
			}
			select {
			case <-wake:
			case <-ctx.Done():
				return
			}
		}
	}()
	return out, nil
}

// StreamMediaDigests implements addon.MediaDigestSink. It relays one record
// per frame summarising it, and acks the frame. The feed is lossy by contract,
// so a frame the full spool cannot record is acked anyway.
func (a *sampleAddon) StreamMediaDigests(ctx context.Context, frames <-chan *addon.MediaDigestFrame) (<-chan uint64, error) {
	acks := make(chan uint64)
	go func() {
		defer close(acks)
		for {
			var frame *addon.MediaDigestFrame
			select {
			case <-ctx.Done():
				return
			case f, ok := <-frames:
				if !ok {
					return
				}
				frame = f
			}

			a.records.append(digestRecord(frame))
			select {
			case acks <- frame.GetFrameId():
			case <-ctx.Done():
				return
			}
		}
	}()
	return acks, nil
}

func digestRecord(frame *addon.MediaDigestFrame) map[string]any {
	counts := map[addonpb.MediaDigestEntryKind]int{}
	var dropped uint64
	for _, entry := range frame.GetEntries() {
		counts[entry.GetKind()]++
		dropped += entry.GetDroppedCount()
	}
	return map[string]any{
		"kind":           "media_digests",
		"frame_id":       frame.GetFrameId(),
		"access_units":   counts[addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT],
		"gaps":           counts[addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP],
		"dropped":        dropped,
		"session_starts": counts[addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_START],
		"session_stops":  counts[addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_STOP],
	}
}

// StreamRecordReturns implements addon.RecordReturnSink. It answers each
// return with a record naming its return_id, and acks the return only once
// that record is in the spool. A return it cannot record stays unacked, so
// core keeps it and offers it again.
func (a *sampleAddon) StreamRecordReturns(ctx context.Context, frames <-chan *addon.RecordReturnFrame) (<-chan string, error) {
	acks := make(chan string)
	go func() {
		defer close(acks)
		for {
			var frame *addon.RecordReturnFrame
			select {
			case <-ctx.Done():
				return
			case f, ok := <-frames:
				if !ok {
					return
				}
				frame = f
			}

			recorded := a.records.append(map[string]any{
				"kind":      "return",
				"return_id": frame.GetReturnId(),
				"instance":  frame.GetInstance(),
				"bytes":     len(frame.GetPayload()),
			})
			if !recorded {
				continue
			}
			select {
			case acks <- frame.GetReturnId():
			case <-ctx.Done():
				return
			}
		}
	}()
	return acks, nil
}
