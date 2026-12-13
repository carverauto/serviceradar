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

// TestMediaDigestFeedIgnoresStaleAndUnsentAcks fills the 16-frame unacked
// window, acks it, fills it again and acks that, then sends an ack for a frame
// never sent and a stale lower ack. Acks are cumulative, so neither may shrink
// the window: frame 33 must still be delivered.
func TestMediaDigestFeedIgnoresStaleAndUnsentAcks(t *testing.T) {
	client := &stallableDigestClient{frames: make(chan *addonpb.MediaDigestFrame), acks: make(chan uint64)}
	feed := newMediaDigestFeed("example-addon", zerolog.Nop(), time.Millisecond, time.Millisecond, 64)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	go feed.run(ctx, client)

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
	feed := newMediaDigestFeed("example-addon", zerolog.Nop(), time.Millisecond, time.Millisecond, 64)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	go feed.run(ctx, client)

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

// TestMediaDigestFeedReconnectWithAFullQueueKeepsTheQueueBound fills the
// unacked window with one-entry frames, lets the pump hold one more entry it
// cannot send, fills the 4-entry queue and drops one entry beyond it, then
// breaks the stream. While the replacement stream is held open, before the
// pump can drain anything, the queue must hold at most its 4 entries and the
// retained batch at most one frame. The next stream must then carry, in order: a GAP of 16 for the unacked frames, the
// held entry, the 4 queued entries, then a GAP of 1 for the queue drop.
func TestMediaDigestFeedReconnectWithAFullQueueKeepsTheQueueBound(t *testing.T) {
	const (
		window = 16
		depth  = 4
	)
	client := &reconnectingDigestClient{streams: make(chan *stallableDigestClient), release: make(chan struct{}, 1)}
	feed := newMediaDigestFeed("example-addon", zerolog.Nop(), time.Millisecond, time.Millisecond, depth)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	go feed.run(ctx, client)

	first := nextDigestStream(ctx, t, client, "first stream")
	client.release <- struct{}{}
	for pts := int64(1); pts <= window; pts++ {
		feed.publish(accessUnit("camera-01", pts))
		select {
		case <-first.frames:
		case <-ctx.Done():
			t.Fatalf("frame %d never sent", pts)
		}
	}
	feed.publish(accessUnit("camera-01", window+1))
	for queuedLen(feed) != 0 {
		select {
		case <-ctx.Done():
			t.Fatal("pump never took the entry past the full window")
		case <-time.After(time.Millisecond):
		}
	}
	for pts := int64(window + 2); pts <= window+2+depth; pts++ {
		feed.publish(accessUnit("camera-01", pts))
	}
	close(first.acks)

	second := nextDigestStream(ctx, t, client, "stream after reconnect")
	feed.mu.Lock()
	queued, retained := len(feed.queue), len(feed.prefix)
	feed.mu.Unlock()
	if queued > depth || retained > mediaDigestMaxEntriesPerFrame {
		t.Fatalf("after reconnect the queue holds %d entries (bound %d) and the retained batch %d (bound %d)",
			queued, depth, retained, mediaDigestMaxEntriesPerFrame)
	}
	client.release <- struct{}{}
	type want struct {
		gap     uint64
		pts     int64
		isEntry bool
	}
	wants := []want{{gap: window}, {pts: window + 1, isEntry: true}}
	for pts := int64(window + 2); pts < window+2+depth; pts++ {
		wants = append(wants, want{pts: pts, isEntry: true})
	}
	wants = append(wants, want{gap: 1})
	for len(wants) > 0 {
		var frame *addonpb.MediaDigestFrame
		select {
		case frame = <-second.frames:
		case <-ctx.Done():
			t.Fatalf("%d expected entries never arrived after reconnect", len(wants))
		}
		for _, entry := range frame.GetEntries() {
			if len(wants) == 0 {
				t.Fatalf("unexpected extra entry %v", entry)
			}
			w := wants[0]
			wants = wants[1:]
			isGap := entry.GetKind() == addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP
			if w.isEntry == isGap || (isGap && entry.GetDroppedCount() != w.gap) || (!isGap && entry.GetPts() != w.pts) {
				t.Fatalf("got %v, want %+v", entry, w)
			}
		}
		select {
		case second.acks <- frame.GetFrameId():
		case <-ctx.Done():
			t.Fatalf("ack of frame %d after reconnect was never read", frame.GetFrameId())
		}
	}
}

// TestMediaDigestFeedReportsAPreviousProcessesLostSessionStop hands a
// SESSION_STOP to an add-on process that exits before acking it, publishes
// while the runner restarts the process, then starts a replacement. The feed
// belongs to the runner, so it stays subscribed across the restart, and the
// replacement must first receive a GAP for the lost SESSION_STOP, then the
// entry published during the restart. Discarding the feed unsubscribes it.
func TestMediaDigestFeedReportsAPreviousProcessesLostSessionStop(t *testing.T) {
	r := newRunner(Spec{ID: "example-addon"}, applyDefaults(Config{
		RestartBackoffInitial: time.Millisecond,
		RestartBackoffMax:     time.Millisecond,
		Logger:                zerolog.Nop(),
	}))
	hub := newMediaDigestHub()
	r.digestHub = hub
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	previous := &stallableDigestClient{frames: make(chan *addonpb.MediaDigestFrame), acks: make(chan uint64)}
	stopPrevious := r.pumpMediaDigestFeed(ctx, previous)
	stop := accessUnit("camera-01", 0)
	stop.Kind = addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_STOP
	stop.Digest = nil
	hub.publish(stop)
	select {
	case frame := <-previous.frames:
		if len(frame.GetEntries()) != 1 || frame.GetEntries()[0].GetKind() != stop.GetKind() {
			t.Fatalf("previous process got %v, want the SESSION_STOP", frame.GetEntries())
		}
	case <-ctx.Done():
		t.Fatal("SESSION_STOP never reached the previous process")
	}
	stopPrevious()

	if !hub.active() {
		t.Fatal("feed unsubscribed while the runner restarts the add-on process")
	}
	hub.publish(accessUnit("camera-02", 1))

	replacement := &stallableDigestClient{frames: make(chan *addonpb.MediaDigestFrame), acks: make(chan uint64)}
	stopReplacement := r.pumpMediaDigestFeed(ctx, replacement)
	var frame *addonpb.MediaDigestFrame
	select {
	case frame = <-replacement.frames:
	case <-ctx.Done():
		t.Fatal("replacement process received nothing")
	}
	entries := frame.GetEntries()
	if len(entries) != 2 ||
		entries[0].GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP ||
		entries[0].GetCameraSourceId() != "camera-01" || entries[0].GetDroppedCount() != 1 ||
		entries[1].GetCameraSourceId() != "camera-02" || entries[1].GetPts() != 1 {
		t.Fatalf("replacement got %v, want a camera-01 GAP of 1 then camera-02 pts 1", entries)
	}
	stopReplacement()

	r.discardMediaDigestFeed()
	if hub.active() {
		t.Fatal("feed still subscribed after the runner discarded it")
	}
}

// TestMediaDigestFeedReconnectKeepsTheIdentityOfAnUnsentGap hands the add-on
// one frame covering 256 cameras, with a 257th camera's drop queued behind it
// as a named GAP that the pump takes but cannot hand off, then breaks the
// stream. The 256 unacked cameras fill the loss counters, yet the unsent GAP
// was never part of them: the next stream must deliver it after the 256 loss
// GAPs, still naming its camera, with no anonymous GAP anywhere.
func TestMediaDigestFeedReconnectKeepsTheIdentityOfAnUnsentGap(t *testing.T) {
	const cameras = 256
	client := &reconnectingDigestClient{streams: make(chan *stallableDigestClient)}
	feed := newMediaDigestFeed("example-addon", zerolog.Nop(), time.Millisecond, time.Millisecond, cameras)
	for i := range cameras {
		feed.publish(accessUnit(fmt.Sprintf("camera-%03d", i), 1))
	}
	feed.publish(accessUnit("camera-late", 1))

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	go feed.run(ctx, client)

	first := nextDigestStream(ctx, t, client, "first stream")
	select {
	case frame := <-first.frames:
		if len(frame.GetEntries()) != cameras {
			t.Fatalf("first frame carries %d entries, want %d", len(frame.GetEntries()), cameras)
		}
	case <-ctx.Done():
		t.Fatal("first frame never sent")
	}
	for queuedLen(feed) != 0 {
		select {
		case <-ctx.Done():
			t.Fatal("pump never took camera-late's GAP")
		case <-time.After(time.Millisecond):
		}
	}
	close(first.acks)

	second := nextDigestStream(ctx, t, client, "stream after reconnect")
	lossGaps := 0
	for {
		var frame *addonpb.MediaDigestFrame
		select {
		case frame = <-second.frames:
		case <-ctx.Done():
			t.Fatalf("camera-late's GAP never arrived (%d loss GAPs seen)", lossGaps)
		}
		for _, entry := range frame.GetEntries() {
			if entry.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP ||
				entry.GetCameraSourceId() == "" || entry.GetDroppedCount() != 1 {
				t.Fatalf("got %v, want only named GAPs of 1", entry)
			}
			if entry.GetCameraSourceId() == "camera-late" {
				if lossGaps != cameras {
					t.Fatalf("camera-late's GAP arrived after %d loss GAPs, want %d", lossGaps, cameras)
				}
				return
			}
			lossGaps++
		}
		select {
		case second.acks <- frame.GetFrameId():
		case <-ctx.Done():
			t.Fatalf("ack of frame %d after reconnect was never read", frame.GetFrameId())
		}
	}
}
