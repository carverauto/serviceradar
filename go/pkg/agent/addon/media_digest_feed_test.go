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
	if !hub.active() || len(feed.queue) != 1 {
		t.Fatalf("hub did not deliver to its subscriber (active %v, queued %d)", hub.active(), len(feed.queue))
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
	takeQueued(t, feed, "camera-fill pts 1")

	var total, overflow uint64
	perStream := map[string]uint64{}
	for {
		feed.flushGaps()
		var entry *addonpb.MediaDigestEntry
		select {
		case entry = <-feed.queue:
		default:
		}
		if entry == nil {
			break
		}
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

// TestMediaDigestFeedKeepsUnsentEntriesAcrossReconnect fills the unacked window,
// lets the pump take more entries from its queue, then drops the stream. The
// entries the add-on never received must arrive first on the next stream, in
// order, since none was dropped and so no GAP may cover them.
func TestMediaDigestFeedKeepsUnsentEntriesAcrossReconnect(t *testing.T) {
	const (
		window = 16
		extra  = 4
	)
	client := &reconnectingDigestClient{streams: make(chan *stallableDigestClient)}
	feed := newMediaDigestFeed("example-addon", client, zerolog.Nop(), time.Millisecond, time.Millisecond, 64)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	go feed.run(ctx)

	first := nextDigestStream(ctx, t, client, "first stream")
	for pts := int64(1); pts <= window; pts++ {
		feed.publish(accessUnit("camera-01", pts))
		select {
		case <-first.frames:
		case <-ctx.Done():
			t.Fatalf("frame %d never sent", pts)
		}
	}
	for pts := int64(window + 1); pts <= window+extra; pts++ {
		feed.publish(accessUnit("camera-01", pts))
	}
	for len(feed.queue) == extra {
		select {
		case <-ctx.Done():
			t.Fatal("pump never took entries past the full window")
		case <-time.After(time.Millisecond):
		}
	}
	close(first.acks)

	second := nextDigestStream(ctx, t, client, "stream after reconnect")
	want := int64(window + 1)
	for want <= window+extra {
		var frame *addonpb.MediaDigestFrame
		select {
		case frame = <-second.frames:
		case <-ctx.Done():
			t.Fatalf("pts %d never arrived after reconnect", want)
		}
		for _, entry := range frame.GetEntries() {
			if entry.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT || entry.GetPts() != want {
				t.Fatalf("got %v pts %d after reconnect, want access unit pts %d", entry.GetKind(), entry.GetPts(), want)
			}
			want++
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

// TestMediaDigestFeedQueuesOverflowGapBeforeLaterEntries drops an entry for a
// stream past the 256-stream bound, then publishes that stream's next entry
// once the queue has room. The drop sits in the anonymous overflow count, and
// its GAP must reach the add-on before the later entry, or the consumer would
// see the stream continue with no sign of the loss.
func TestMediaDigestFeedQueuesOverflowGapBeforeLaterEntries(t *testing.T) {
	feed := newMediaDigestFeed("example-addon", nil, zerolog.Nop(), time.Millisecond, time.Millisecond, 2)
	feed.publish(accessUnit("camera-fill", 1))
	feed.publish(accessUnit("camera-fill", 2))
	for i := range 256 {
		feed.publish(accessUnit(fmt.Sprintf("camera-%03d", i), 1))
	}
	feed.publish(accessUnit("camera-late", 1))
	takeQueued(t, feed, "camera-fill pts 1")
	takeQueued(t, feed, "camera-fill pts 2")

	feed.publish(accessUnit("camera-late", 2))
	if len(feed.queue) != 2 {
		t.Fatalf("queued %d entries after room opened, want the GAP and the entry", len(feed.queue))
	}
	first := takeQueued(t, feed, "the overflow GAP")
	if first.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP ||
		first.GetCameraSourceId() != "" || first.GetDroppedCount() != 1 {
		t.Fatalf("first entry after the overflow drop = %v, want an anonymous GAP of 1", first)
	}
	if next := takeQueued(t, feed, "camera-late pts 2"); next.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT ||
		next.GetCameraSourceId() != "camera-late" || next.GetPts() != 2 {
		t.Fatalf("entry after the GAP = %v, want camera-late pts 2", next)
	}
}

// TestMediaDigestFeedFlushGivesTheOverflowGapTheFirstFreeSlot leaves 256
// named drop counts and one overflow drop pending, frees a single queue slot,
// and lets the idle flush fill it. The overflow GAP must take that slot: a
// named GAP queued first would let later entries overtake the overflow loss.
func TestMediaDigestFeedFlushGivesTheOverflowGapTheFirstFreeSlot(t *testing.T) {
	feed := newMediaDigestFeed("example-addon", nil, zerolog.Nop(), time.Millisecond, time.Millisecond, 1)
	feed.publish(accessUnit("camera-fill", 1))
	for i := range 256 {
		feed.publish(accessUnit(fmt.Sprintf("camera-%03d", i), 1))
	}
	feed.publish(accessUnit("camera-late", 1))
	takeQueued(t, feed, "camera-fill pts 1")

	feed.flushGaps()
	gap := takeQueued(t, feed, "the GAP queued by the flush")
	if gap.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP ||
		gap.GetCameraSourceId() != "" || gap.GetDroppedCount() != 1 {
		t.Fatalf("flush filled the free slot with %v, want the anonymous overflow GAP of 1", gap)
	}
}

// takeQueued receives the next queued entry without blocking: publication is
// synchronous, so a missing entry is a failure, not something to wait for.
func takeQueued(t *testing.T, feed *mediaDigestFeed, what string) *addonpb.MediaDigestEntry {
	t.Helper()
	select {
	case entry := <-feed.queue:
		return entry
	default:
		t.Fatalf("queue is empty; expected %s", what)
		return nil
	}
}

// TestMediaDigestFeedReportsAStoppedStreamsLossWhileOthersKeepPublishing drops
// camera A's SESSION_STOP into a full queue, so A has no later entry to carry
// its GAP, while camera B publishes without pause. A's loss must still reach
// the add-on once the add-on drains the queue ("or as soon as there is room").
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

	for {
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
