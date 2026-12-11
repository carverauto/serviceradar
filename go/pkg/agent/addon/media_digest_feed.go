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
	"sync"
	"sync/atomic"
	"time"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	"github.com/rs/zerolog"
)

const (
	// defaultMediaDigestQueueDepth bounds the digest entries waiting for one
	// add-on. Past it, entries are dropped and later reported as GAP entries.
	defaultMediaDigestQueueDepth = 4096
	// mediaDigestMaxEntriesPerFrame bounds the entries batched into one frame.
	mediaDigestMaxEntriesPerFrame = 256
	// mediaDigestMaxInFlightFrames bounds the frames sent but not yet acked.
	mediaDigestMaxInFlightFrames = 16
	// mediaDigestMaxDropStreams bounds the streams with a pending per-stream
	// drop count. Drops for further streams add to one feed-wide overflow
	// count, reported as a GAP entry with empty stream identifiers.
	mediaDigestMaxDropStreams = 256
)

// mediaDigestHub fans relay digest entries out to the media-digest-feed:v1
// add-ons that are running. The relay checks active() on every access unit, so
// it computes no digest while no add-on subscribes.
type mediaDigestHub struct {
	count atomic.Int32
	mu    sync.RWMutex
	feeds map[*mediaDigestFeed]struct{}
}

func newMediaDigestHub() *mediaDigestHub {
	return &mediaDigestHub{feeds: make(map[*mediaDigestFeed]struct{})}
}

func (h *mediaDigestHub) active() bool {
	return h != nil && h.count.Load() > 0
}

func (h *mediaDigestHub) subscribe(feed *mediaDigestFeed) {
	h.mu.Lock()
	h.feeds[feed] = struct{}{}
	h.count.Store(int32(len(h.feeds)))
	h.mu.Unlock()
}

func (h *mediaDigestHub) unsubscribe(feed *mediaDigestFeed) {
	h.mu.Lock()
	delete(h.feeds, feed)
	h.count.Store(int32(len(h.feeds)))
	h.mu.Unlock()
}

// publish offers entry to every subscribed feed without blocking.
func (h *mediaDigestHub) publish(entry *addonpb.MediaDigestEntry) {
	h.mu.RLock()
	defer h.mu.RUnlock()
	for feed := range h.feeds {
		feed.publish(entry)
	}
}

type mediaDigestStreamKey struct {
	cameraSourceID  string
	streamProfileID string
	relaySessionID  string
}

func mediaDigestKey(entry *addonpb.MediaDigestEntry) mediaDigestStreamKey {
	return mediaDigestStreamKey{
		cameraSourceID:  entry.GetCameraSourceId(),
		streamProfileID: entry.GetStreamProfileId(),
		relaySessionID:  entry.GetRelaySessionId(),
	}
}

func (k mediaDigestStreamKey) gap(dropped uint64) *addonpb.MediaDigestEntry {
	return &addonpb.MediaDigestEntry{
		Kind:            addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP,
		CameraSourceId:  k.cameraSourceID,
		StreamProfileId: k.streamProfileID,
		RelaySessionId:  k.relaySessionID,
		DroppedCount:    dropped,
	}
}

// mediaDigestFeed is one add-on's bounded digest queue and the pump that sends
// it over StreamMediaDigests. A full queue drops entries and counts them per
// stream; the count goes out as a GAP entry ahead of that stream's next entry,
// or as soon as the pump frees room, so a drop is never silent. A GAP entry
// published into the feed adds its count to the same pending drop count.
//
// Publishing, GAP admission and the pump taking a batch each run as one
// operation under mu, so no publisher can claim room owed to a pending GAP.
type mediaDigestFeed struct {
	addonID                 string
	client                  coreaddon.MediaDigestClient
	logger                  zerolog.Logger
	initialReconnectBackoff time.Duration
	maxReconnectBackoff     time.Duration
	depth                   int
	// wake tells the pump the queue has entries; it holds at most one signal.
	wake chan struct{}

	mu       sync.Mutex
	queue    []*addonpb.MediaDigestEntry
	dropped  map[mediaDigestStreamKey]uint64
	overflow uint64
}

func newMediaDigestFeed(
	addonID string,
	client coreaddon.MediaDigestClient,
	logger zerolog.Logger,
	initialReconnectBackoff, maxReconnectBackoff time.Duration,
	queueDepth int,
) *mediaDigestFeed {
	return &mediaDigestFeed{
		addonID:                 addonID,
		client:                  client,
		logger:                  logger,
		initialReconnectBackoff: initialReconnectBackoff,
		maxReconnectBackoff:     maxReconnectBackoff,
		depth:                   queueDepth,
		wake:                    make(chan struct{}, 1),
		queue:                   make([]*addonpb.MediaDigestEntry, 0, queueDepth),
		dropped:                 make(map[mediaDigestStreamKey]uint64),
	}
}

func (f *mediaDigestFeed) publish(entry *addonpb.MediaDigestEntry) {
	key := mediaDigestKey(entry)

	f.mu.Lock()
	defer f.mu.Unlock()

	if entry.GetKind() == addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP {
		f.dropLocked(key, entry.GetDroppedCount())
		f.flushGapsLocked()
		return
	}
	if !f.enqueueLocked(entry) {
		f.dropLocked(key, 1)
	}
}

func (f *mediaDigestFeed) enqueueLocked(entry *addonpb.MediaDigestEntry) bool {
	if len(f.queue) >= f.depth {
		return false
	}
	f.queue = append(f.queue, entry)
	select {
	case f.wake <- struct{}{}:
	default:
	}
	return true
}

// dropLocked counts n dropped entries against key, or against the feed-wide
// overflow for the anonymous key or once mediaDigestMaxDropStreams other
// streams have pending drops.
func (f *mediaDigestFeed) dropLocked(key mediaDigestStreamKey, n uint64) {
	if key == (mediaDigestStreamKey{}) {
		f.overflow += n
		return
	}
	if _, ok := f.dropped[key]; ok || len(f.dropped) < mediaDigestMaxDropStreams {
		f.dropped[key] += n
		return
	}
	f.overflow += n
}

// flushGapsLocked queues the overflow GAP, then a GAP entry for every stream
// with uncounted drops, as far as the queue has room. Drops happen only while
// the queue is full, and every batch the pump takes refills the room it frees
// here first, so a pending GAP is always queued before that stream's next
// entry.
func (f *mediaDigestFeed) flushGapsLocked() {
	if f.overflow > 0 {
		if !f.enqueueLocked((mediaDigestStreamKey{}).gap(f.overflow)) {
			return
		}
		f.overflow = 0
	}
	for key, pending := range f.dropped {
		if !f.enqueueLocked(key.gap(pending)) {
			return
		}
		delete(f.dropped, key)
	}
}

// takeBatch removes up to one frame of entries from the queue and moves
// pending GAPs into the room it freed, or returns nil when the queue is empty.
func (f *mediaDigestFeed) takeBatch() []*addonpb.MediaDigestEntry {
	f.mu.Lock()
	defer f.mu.Unlock()

	n := min(len(f.queue), mediaDigestMaxEntriesPerFrame)
	if n == 0 {
		return nil
	}
	batch := append([]*addonpb.MediaDigestEntry(nil), f.queue[:n]...)
	rest := copy(f.queue, f.queue[n:])
	clear(f.queue[rest:])
	f.queue = f.queue[:rest]
	f.flushGapsLocked()
	return batch
}

func (f *mediaDigestFeed) run(ctx context.Context) {
	reconnectStreamLoop(
		ctx,
		f.initialReconnectBackoff,
		f.maxReconnectBackoff,
		func(ctx context.Context) (mediaDigestStream, error) {
			frames, acks, err := f.client.StreamMediaDigests(ctx)
			return mediaDigestStream{frames: frames, acks: acks}, err
		},
		func(ctx context.Context, stream mediaDigestStream) bool {
			madeProgress := f.runStream(ctx, stream)
			close(stream.frames)
			return madeProgress
		},
		func(err error, delay time.Duration) {
			f.logger.Warn().Err(err).Str("addon", f.addonID).Dur("retry_after", delay).
				Msg("addon media digest feed failed to open")
		},
		func(delay time.Duration) {
			f.logger.Warn().Str("addon", f.addonID).Dur("retry_after", delay).
				Msg("addon media digest feed closed; reconnecting")
		},
	)
}

type mediaDigestStream struct {
	frames chan<- *addonpb.MediaDigestFrame
	acks   <-chan uint64
}

// mediaDigestInFlight is a frame the add-on has taken but not acked, reduced
// to the entries it carried per stream (a GAP counts as its dropped count).
type mediaDigestInFlight struct {
	frameID uint64
	entries map[mediaDigestStreamKey]uint64
}

func newMediaDigestInFlight(frameID uint64, batch []*addonpb.MediaDigestEntry) mediaDigestInFlight {
	entries := make(map[mediaDigestStreamKey]uint64)
	for _, entry := range batch {
		n := uint64(1)
		if entry.GetKind() == addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP {
			n = entry.GetDroppedCount()
		}
		entries[mediaDigestKey(entry)] += n
	}
	return mediaDigestInFlight{frameID: frameID, entries: entries}
}

// runStream sends frames and receives acks in one loop. sent counts frames
// the add-on has taken; acks are cumulative, so an ack is accepted only when
// it is above the last accepted one and no higher than sent. When the stream
// ends, requeue reports the unacked frames as GAPs and puts the batch not yet
// taken back at the head of the queue.
func (f *mediaDigestFeed) runStream(ctx context.Context, stream mediaDigestStream) bool {
	var sent, acked uint64
	var unsent []*addonpb.MediaDigestEntry
	var inFlight []mediaDigestInFlight
	madeProgress := false
	defer func() { f.requeue(inFlight, unsent) }()
	for {
		if unsent == nil {
			unsent = f.takeBatch()
		}
		var frames chan<- *addonpb.MediaDigestFrame
		var frame *addonpb.MediaDigestFrame
		if unsent != nil && sent-acked < mediaDigestMaxInFlightFrames {
			frames = stream.frames
			frame = &addonpb.MediaDigestFrame{FrameId: sent + 1, Entries: unsent}
		}

		select {
		case <-ctx.Done():
			return madeProgress
		case ack, ok := <-stream.acks:
			if !ok {
				return madeProgress
			}
			if ack > acked && ack <= sent {
				acked = ack
				for len(inFlight) > 0 && inFlight[0].frameID <= acked {
					inFlight = inFlight[1:]
				}
				madeProgress = true
			}
		case <-f.wake:
		case frames <- frame:
			sent = frame.GetFrameId()
			inFlight = append(inFlight, newMediaDigestInFlight(sent, unsent))
			unsent = nil
			madeProgress = true
		}
	}
}

// requeue puts, at the head of the queue, one GAP per stream for the entries
// of unacked frames, then the batch never handed off. A frame the add-on
// received but did not ack before the stream ended is reported as lost, so a
// GAP may over-count but never under-counts. Named GAPs follow the same
// mediaDigestMaxDropStreams bound as queue drops; the rest share one
// anonymous overflow GAP.
func (f *mediaDigestFeed) requeue(inFlight []mediaDigestInFlight, unsent []*addonpb.MediaDigestEntry) {
	lost := make(map[mediaDigestStreamKey]uint64)
	for _, frame := range inFlight {
		for key, n := range frame.entries {
			lost[key] += n
		}
	}
	var head []*addonpb.MediaDigestEntry
	var overflow uint64
	for key, n := range lost {
		if key == (mediaDigestStreamKey{}) || len(head) >= mediaDigestMaxDropStreams {
			overflow += n
			continue
		}
		head = append(head, key.gap(n))
	}
	if overflow > 0 {
		head = append([]*addonpb.MediaDigestEntry{(mediaDigestStreamKey{}).gap(overflow)}, head...)
	}
	head = append(head, unsent...)
	if len(head) == 0 {
		return
	}

	f.mu.Lock()
	defer f.mu.Unlock()
	f.queue = append(head, f.queue...)
	select {
	case f.wake <- struct{}{}:
	default:
	}
}

// startMediaDigestFeed opens the digest feed for a media-digest-feed:v1 add-on
// and subscribes it to the hub until the returned stop func runs.
func (r *runner) startMediaDigestFeed(ctx context.Context, client coreaddon.MediaDigestClient) func() {
	if r.digestHub == nil {
		return func() {}
	}
	feed := newMediaDigestFeed(r.id, client, r.cfg.Logger,
		r.cfg.RestartBackoffInitial, r.cfg.RestartBackoffMax, defaultMediaDigestQueueDepth)

	feedCtx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	r.digestHub.subscribe(feed)
	go func() {
		defer close(done)
		feed.run(feedCtx)
	}()

	return func() {
		r.digestHub.unsubscribe(feed)
		cancel()
		<-done
	}
}

// MediaDigestSubscribed reports whether any running add-on consumes the media
// digest feed. The camera relay computes digests only while it is true.
func (m *Manager) MediaDigestSubscribed() bool {
	return m != nil && m.digestHub.active()
}

// PublishMediaDigest offers one digest feed entry to every running
// media-digest-feed:v1 add-on. It never blocks.
func (m *Manager) PublishMediaDigest(entry *addonpb.MediaDigestEntry) {
	if m == nil {
		return
	}
	m.digestHub.publish(entry)
}
