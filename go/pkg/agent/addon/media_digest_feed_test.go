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
	"testing"
	"time"

	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	"github.com/rs/zerolog"
)

// stallableDigestClient is an add-on's end of StreamMediaDigests: the test
// decides when frames are read and acked, so it can stall the add-on.
type stallableDigestClient struct {
	frames chan *addonpb.MediaDigestFrame
	acks   chan uint64
}

func (c *stallableDigestClient) StreamMediaDigests(context.Context) (chan<- *addonpb.MediaDigestFrame, <-chan uint64, error) {
	return c.frames, c.acks, nil
}

func accessUnit(stream string, pts int64) *addonpb.MediaDigestEntry {
	return &addonpb.MediaDigestEntry{
		Kind:            addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT,
		CameraSourceId:  stream,
		StreamProfileId: "main",
		RelaySessionId:  "session-" + stream,
		Pts:             pts,
		Codec:           "h264",
		Digest:          make([]byte, 32),
	}
}

// TestMediaDigestFeedReportsEveryDropAsAnInOrderGap stalls the add-on while two
// streams publish far more entries than the feed holds. Publishing must never
// block; after the add-on resumes, every published entry must be accounted for
// either as a delivered entry or inside a GAP count placed where the entries
// went missing.
func TestMediaDigestFeedReportsEveryDropAsAnInOrderGap(t *testing.T) {
	const (
		queueDepth = 8
		perStream  = 500
	)
	client := &stallableDigestClient{frames: make(chan *addonpb.MediaDigestFrame), acks: make(chan uint64)}
	feed := newMediaDigestFeed("example-addon", client, zerolog.Nop(), time.Millisecond, time.Millisecond, queueDepth)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	go feed.run(ctx)

	streams := []string{"camera-01", "camera-02"}
	publishDone := make(chan struct{})
	go func() {
		defer close(publishDone)
		for pts := int64(1); pts <= perStream; pts++ {
			for _, stream := range streams {
				feed.publish(accessUnit(stream, pts))
			}
		}
	}()
	select {
	case <-publishDone:
	case <-time.After(5 * time.Second):
		t.Fatal("publishing blocked while the add-on was stalled")
	}

	// Resume: read and ack frames until every entry is accounted for.
	lastPTS := map[string]int64{}
	accounted := map[string]int64{}
	gaps := 0
	for accounted[streams[0]] < perStream || accounted[streams[1]] < perStream {
		var frame *addonpb.MediaDigestFrame
		select {
		case frame = <-client.frames:
		case <-ctx.Done():
			t.Fatalf("add-on saw %v of %d entries per stream", accounted, perStream)
		}
		for _, entry := range frame.GetEntries() {
			stream := entry.GetCameraSourceId()
			switch entry.GetKind() {
			case addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP:
				gaps++
				lastPTS[stream] += int64(entry.GetDroppedCount())
				accounted[stream] += int64(entry.GetDroppedCount())
			case addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT:
				if want := lastPTS[stream] + 1; entry.GetPts() != want {
					t.Fatalf("%s: entry pts %d arrived where pts %d was due; a drop went unreported",
						stream, entry.GetPts(), want)
				}
				lastPTS[stream] = entry.GetPts()
				accounted[stream]++
			case addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_UNSPECIFIED,
				addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_START,
				addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_STOP:
				t.Fatalf("unexpected entry kind %v", entry.GetKind())
			}
		}
		select {
		case client.acks <- frame.GetFrameId():
		case <-ctx.Done():
			t.Fatalf("ack of frame %d was never read", frame.GetFrameId())
		}
	}
	if gaps == 0 {
		t.Fatal("no GAP entry although the stalled feed dropped entries")
	}
	for _, stream := range streams {
		if accounted[stream] != perStream {
			t.Errorf("%s: accounted %d entries, published %d", stream, accounted[stream], perStream)
		}
	}
}

func TestMediaDigestHubIsActiveOnlyWhileAFeedIsSubscribed(t *testing.T) {
	hub := newMediaDigestHub()
	feed := newMediaDigestFeed("example-addon", nil, zerolog.Nop(), time.Millisecond, time.Millisecond, 4)

	if hub.active() {
		t.Fatal("hub active with no subscriber")
	}
	hub.subscribe(feed)
	hub.publish(accessUnit("camera-01", 1))
	if !hub.active() || queuedLen(feed) != 1 {
		t.Fatalf("hub did not deliver to its subscriber (active %v, queued %d)", hub.active(), queuedLen(feed))
	}
	hub.unsubscribe(feed)
	if hub.active() {
		t.Fatalf("hub still active after the last feed left (count %d)", hub.count.Load())
	}
}

// TestMediaDigestFeedBoundsDropCountsAndKeepsTheTotalExact drops one entry for
// each of more streams than the feed keeps per-stream counts for. Every drop
// must still be reported: per stream up to the documented 256-stream bound,
// and the rest in one GAP entry with empty stream identifiers.
func TestMediaDigestFeedBoundsDropCountsAndKeepsTheTotalExact(t *testing.T) {
	const streams = 300
	feed := newMediaDigestFeed("example-addon", nil, zerolog.Nop(), time.Millisecond, time.Millisecond, 1)
	feed.publish(accessUnit("camera-fill", 1))
	for i := range streams {
		feed.publish(accessUnit(fmt.Sprintf("camera-%03d", i), 1))
	}
	if got := len(feed.dropped); got > 256 {
		t.Fatalf("feed holds %d per-stream drop counts, want at most 256", got)
	}
	if fill := takeOne(t, feed, "camera-fill pts 1"); fill.GetCameraSourceId() != "camera-fill" {
		t.Fatalf("first entry = %v, want camera-fill", fill)
	}

	var total, overflow uint64
	perStream := map[string]uint64{}
	for batch := feed.takeBatch(); batch != nil; batch = feed.takeBatch() {
		for _, entry := range batch {
			if entry.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP {
				t.Fatalf("unexpected entry kind %v", entry.GetKind())
			}
			total += entry.GetDroppedCount()
			if entry.GetCameraSourceId() == "" && entry.GetRelaySessionId() == "" && entry.GetStreamProfileId() == "" {
				overflow += entry.GetDroppedCount()
				continue
			}
			perStream[entry.GetCameraSourceId()] += entry.GetDroppedCount()
		}
	}
	if total != streams {
		t.Fatalf("GAP entries account for %d drops, want %d", total, streams)
	}
	if len(perStream) != 256 || overflow != streams-256 {
		t.Fatalf("got %d per-stream GAPs and overflow %d, want 256 and %d", len(perStream), overflow, streams-256)
	}
}

// reconnectingDigestClient hands out a new stream on every StreamMediaDigests
// call, so a test can close one stream's acks and watch the feed reconnect.
type reconnectingDigestClient struct {
	streams chan *stallableDigestClient
}

func (c *reconnectingDigestClient) StreamMediaDigests(ctx context.Context) (chan<- *addonpb.MediaDigestFrame, <-chan uint64, error) {
	stream := &stallableDigestClient{frames: make(chan *addonpb.MediaDigestFrame), acks: make(chan uint64)}
	select {
	case c.streams <- stream:
	case <-ctx.Done():
		return nil, nil, ctx.Err()
	}
	return stream.frames, stream.acks, nil
}

// TestMediaDigestFeedReportsUnackedFramesAndKeepsUnsentEntriesAcrossReconnect
// hands the add-on 26 one-entry frames, acks the first 10, lets the pump take
// four more entries it cannot send past the full 16-frame window, then breaks
// the stream. Frames 11-26 were handed off but never acked, so the next stream
// must start with a GAP of exactly 16 for that camera (not 26: acked frames
// are delivered), followed by the four entries never handed off, in order.
func TestMediaDigestFeedReportsUnackedFramesAndKeepsUnsentEntriesAcrossReconnect(t *testing.T) {
	const (
		handedOff = 26
		ackedUpTo = 10
		extra     = 4
	)
	client := &reconnectingDigestClient{streams: make(chan *stallableDigestClient)}
	feed := newMediaDigestFeed("example-addon", client, zerolog.Nop(), time.Millisecond, time.Millisecond, 64)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	go feed.run(ctx)

	first := nextDigestStream(ctx, t, client, "first stream")
	for pts := int64(1); pts <= handedOff; pts++ {
		feed.publish(accessUnit("camera-01", pts))
		select {
		case <-first.frames:
		case <-ctx.Done():
			t.Fatalf("frame %d never sent", pts)
		}
		if pts == ackedUpTo {
			select {
			case first.acks <- ackedUpTo:
			case <-ctx.Done():
				t.Fatalf("ack %d was never read", ackedUpTo)
			}
		}
	}
	for pts := int64(handedOff + 1); pts <= handedOff+extra; pts++ {
		feed.publish(accessUnit("camera-01", pts))
	}
	for queuedLen(feed) == extra {
		select {
		case <-ctx.Done():
			t.Fatal("pump never took entries past the full window")
		case <-time.After(time.Millisecond):
		}
	}
	close(first.acks)

	second := nextDigestStream(ctx, t, client, "stream after reconnect")
	want := int64(ackedUpTo + 1)
	for want <= handedOff+extra {
		var frame *addonpb.MediaDigestFrame
		select {
		case frame = <-second.frames:
		case <-ctx.Done():
			t.Fatalf("pts %d never accounted for after reconnect", want)
		}
		for _, entry := range frame.GetEntries() {
			switch {
			case want == ackedUpTo+1:
				if entry.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP ||
					entry.GetCameraSourceId() != "camera-01" || entry.GetDroppedCount() != handedOff-ackedUpTo {
					t.Fatalf("first entry after reconnect = %v, want a camera-01 GAP of %d", entry, handedOff-ackedUpTo)
				}
				want += int64(entry.GetDroppedCount())
			case entry.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT || entry.GetPts() != want:
				t.Fatalf("got %v pts %d after reconnect, want access unit pts %d", entry.GetKind(), entry.GetPts(), want)
			default:
				want++
			}
		}
		select {
		case second.acks <- frame.GetFrameId():
		case <-ctx.Done():
			t.Fatalf("ack of frame %d after reconnect was never read", frame.GetFrameId())
		}
	}
}

func nextDigestStream(ctx context.Context, t *testing.T, client *reconnectingDigestClient, what string) *stallableDigestClient {
	t.Helper()
	select {
	case stream := <-client.streams:
		return stream
	case <-ctx.Done():
		t.Fatalf("%s was never opened", what)
		return nil
	}
}

// TestMediaDigestFeedGivesTheOverflowGapTheFirstFreeSlot leaves 256 named
// drop counts and one overflow drop pending, then lets the pump free a single
// queue slot. The overflow GAP must take that slot, and a later publish for the
// overflowed stream must not get ahead of it: otherwise the consumer would see
// the stream continue with no sign of the loss.
func TestMediaDigestFeedGivesTheOverflowGapTheFirstFreeSlot(t *testing.T) {
	feed := newMediaDigestFeed("example-addon", nil, zerolog.Nop(), time.Millisecond, time.Millisecond, 1)
	feed.publish(accessUnit("camera-fill", 1))
	for i := range 256 {
		feed.publish(accessUnit(fmt.Sprintf("camera-%03d", i), 1))
	}
	feed.publish(accessUnit("camera-late", 1))
	takeOne(t, feed, "camera-fill pts 1")
	feed.publish(accessUnit("camera-late", 2))

	gap := takeOne(t, feed, "the GAP queued into the freed slot")
	if gap.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP ||
		gap.GetCameraSourceId() != "" || gap.GetDroppedCount() != 1 {
		t.Fatalf("freed slot went to %v, want the anonymous overflow GAP of 1", gap)
	}
}

// takeOne takes the pump's next batch without blocking and requires it to hold
// exactly one entry: publication is synchronous and these tests use a queue
// of depth 1, so anything else is a failure, not something to wait for.
func takeOne(t *testing.T, feed *mediaDigestFeed, what string) *addonpb.MediaDigestEntry {
	t.Helper()
	batch := feed.takeBatch()
	if len(batch) != 1 {
		t.Fatalf("took %d entries; expected only %s", len(batch), what)
	}
	return batch[0]
}

func queuedLen(feed *mediaDigestFeed) int {
	feed.mu.Lock()
	defer feed.mu.Unlock()
	return len(feed.queue)
}

// TestMediaDigestFeedReportsAStoppedStreamsLossWhileOthersKeepPublishing drops
// camera A's SESSION_STOP into a full queue, so A has no later entry to carry
// its GAP, while camera B publishes without pause. The first room the pump
// frees belongs to A's GAP ("or as soon as there is room"), so the GAP must be
// in the second frame, before B can claim that room.
func TestMediaDigestFeedReportsAStoppedStreamsLossWhileOthersKeepPublishing(t *testing.T) {
	const queueDepth = 4
	client := &stallableDigestClient{frames: make(chan *addonpb.MediaDigestFrame), acks: make(chan uint64)}
	feed := newMediaDigestFeed("example-addon", client, zerolog.Nop(), time.Millisecond, time.Millisecond, queueDepth)
	for pts := int64(1); pts <= queueDepth; pts++ {
		feed.publish(accessUnit("camera-b", pts))
	}
	stop := accessUnit("camera-a", 0)
	stop.Kind = addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_STOP
	stop.Digest = nil
	feed.publish(stop)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	publisherDone := make(chan struct{})
	go func() {
		defer close(publisherDone)
		for pts := int64(queueDepth + 1); ctx.Err() == nil; pts++ {
			feed.publish(accessUnit("camera-b", pts))
		}
	}()
	go feed.run(ctx)

	for frames := 1; ; frames++ {
		if frames > 2 {
			t.Fatal("camera-a's GAP was not in the second frame; camera-b took the room it was owed")
		}
		var frame *addonpb.MediaDigestFrame
		select {
		case frame = <-client.frames:
		case <-ctx.Done():
			t.Fatal("camera-a's dropped SESSION_STOP never reached the add-on as a GAP")
		}
		for _, entry := range frame.GetEntries() {
			if entry.GetKind() == addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP &&
				entry.GetCameraSourceId() == "camera-a" {
				if entry.GetDroppedCount() != 1 {
					t.Fatalf("camera-a GAP counts %d drops, want 1", entry.GetDroppedCount())
				}
				cancel()
				<-publisherDone
				return
			}
		}
		select {
		case client.acks <- frame.GetFrameId():
		case <-ctx.Done():
			t.Fatalf("ack of frame %d was never read", frame.GetFrameId())
		}
	}
}

// TestMediaDigestFeedIgnoresStaleAndUnsentAcks fills the 16-frame unacked
// window, acks it, fills it again and acks that, then sends an ack for a frame
// never sent and a stale lower ack. Acks are cumulative, so neither may shrink
// the window: frame 33 must still be delivered.
func TestMediaDigestFeedIgnoresStaleAndUnsentAcks(t *testing.T) {
	client := &stallableDigestClient{frames: make(chan *addonpb.MediaDigestFrame), acks: make(chan uint64)}
	feed := newMediaDigestFeed("example-addon", client, zerolog.Nop(), time.Millisecond, time.Millisecond, 64)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	go feed.run(ctx)

	ack := func(id uint64) {
		t.Helper()
		select {
		case client.acks <- id:
		case <-ctx.Done():
			t.Fatalf("ack %d was never read", id)
		}
	}
	nextFrame := func(want uint64) {
		t.Helper()
		select {
		case frame := <-client.frames:
			if frame.GetFrameId() != want {
				t.Fatalf("got frame %d, want %d", frame.GetFrameId(), want)
			}
		case <-ctx.Done():
			t.Fatalf("frame %d was never sent", want)
		}
	}

	pts := int64(0)
	for _, through := range []uint64{16, 32} {
		for id := through - 15; id <= through; id++ {
			pts++
			feed.publish(accessUnit("camera-01", pts))
			nextFrame(id)
		}
		ack(through)
	}
	ack(1000)
	ack(16)
	ack(16)

	feed.publish(accessUnit("camera-01", pts+1))
	nextFrame(33)
}

// TestMediaDigestFeedIgnoresAnAckForAFrameStillBeingHandedOff waits until the
// pump has taken frame 1's entry and is blocked offering it to the add-on's
// stalled reader, then sends ACK 1. Frame 1 has not been
// handed off, so the ack is invalid: after the add-on takes frames 1-16 the
// window is full and frame 17 must wait for a real ack.
func TestMediaDigestFeedIgnoresAnAckForAFrameStillBeingHandedOff(t *testing.T) {
	client := &stallableDigestClient{frames: make(chan *addonpb.MediaDigestFrame), acks: make(chan uint64)}
	feed := newMediaDigestFeed("example-addon", client, zerolog.Nop(), time.Millisecond, time.Millisecond, 64)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	go feed.run(ctx)

	ack := func(id uint64) {
		t.Helper()
		select {
		case client.acks <- id:
		case <-ctx.Done():
			t.Fatalf("ack %d was never read", id)
		}
	}
	feed.publish(accessUnit("camera-01", 1))
	for queuedLen(feed) != 0 {
		select {
		case <-ctx.Done():
			t.Fatal("pump never took frame 1's entry")
		case <-time.After(time.Millisecond):
		}
	}
	ack(1)
	ack(1)
	for id := uint64(1); id <= 16; id++ {
		select {
		case frame := <-client.frames:
			if frame.GetFrameId() != id {
				t.Fatalf("got frame %d, want %d", frame.GetFrameId(), id)
			}
		case <-ctx.Done():
			t.Fatalf("frame %d was never sent", id)
		}
		feed.publish(accessUnit("camera-01", int64(id+1)))
	}

	select {
	case frame := <-client.frames:
		t.Fatalf("frame %d sent with 16 frames unacked", frame.GetFrameId())
	case <-time.After(100 * time.Millisecond):
	}
	ack(16)
	select {
	case frame := <-client.frames:
		if frame.GetFrameId() != 17 {
			t.Fatalf("got frame %d after ack 16, want 17", frame.GetFrameId())
		}
	case <-ctx.Done():
		t.Fatal("frame 17 was never sent after ack 16")
	}
}
