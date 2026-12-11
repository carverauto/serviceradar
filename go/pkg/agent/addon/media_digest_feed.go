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
	"sync"
	"sync/atomic"
	"time"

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

// mediaDigestFeed is one add-on runner's bounded digest queue. A full queue
// drops entries and counts them per stream; the count goes out as a GAP entry
// ahead of that stream's next entry, or as soon as the pump frees room, so a
// drop is never silent. A GAP entry published into the feed adds its count to
// the same pending drop count.
//
// The feed outlives the pump: when a stream or the add-on process ends, the
// entries of unacked frames become loss counts and the batch never handed off
// becomes the prefix, both sent ahead of the queue on the next stream.
//
// Publishing, GAP admission, requeueing and the pump taking a batch each run
// as one operation under mu, so no publisher can claim room owed to a GAP.
type mediaDigestFeed struct {
	addonID                 string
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
	// lost and lostOverflow count entries of frames a stream or process ended
	// without acking; prefix is the batch it never handed off (at most one
	// frame). Both are sent before the queue.
	lost         map[mediaDigestStreamKey]uint64
	lostOverflow uint64
	prefix       []*addonpb.MediaDigestEntry
}

func newMediaDigestFeed(
	addonID string,
	logger zerolog.Logger,
	initialReconnectBackoff, maxReconnectBackoff time.Duration,
	queueDepth int,
) *mediaDigestFeed {
	return &mediaDigestFeed{
		addonID:                 addonID,
		logger:                  logger,
		initialReconnectBackoff: initialReconnectBackoff,
		maxReconnectBackoff:     maxReconnectBackoff,
		depth:                   queueDepth,
		wake:                    make(chan struct{}, 1),
		queue:                   make([]*addonpb.MediaDigestEntry, 0, queueDepth),
		dropped:                 make(map[mediaDigestStreamKey]uint64),
		lost:                    make(map[mediaDigestStreamKey]uint64),
	}
}

func (f *mediaDigestFeed) publish(entry *addonpb.MediaDigestEntry) {
	key := mediaDigestKey(entry)

	f.mu.Lock()
	defer f.mu.Unlock()

	if entry.GetKind() == addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP {
		countDrop(f.dropped, &f.overflow, key, entry.GetDroppedCount())
		f.flushGapsLocked()
		return
	}
	if !f.enqueueLocked(entry) {
		countDrop(f.dropped, &f.overflow, key, 1)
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

// countDrop counts n dropped entries against key in counts, or against
// overflow for the anonymous key or once mediaDigestMaxDropStreams other
// streams have pending counts.
func countDrop(counts map[mediaDigestStreamKey]uint64, overflow *uint64, key mediaDigestStreamKey, n uint64) {
	if key == (mediaDigestStreamKey{}) {
		*overflow += n
		return
	}
	if _, ok := counts[key]; ok || len(counts) < mediaDigestMaxDropStreams {
		counts[key] += n
		return
	}
	*overflow += n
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

// takeBatch removes up to one frame of entries: loss GAPs first, then the
// prefix, then the queue. It moves pending GAPs into the queue room it freed,
// and returns nil when there is nothing to send.
func (f *mediaDigestFeed) takeBatch() []*addonpb.MediaDigestEntry {
	f.mu.Lock()
	defer f.mu.Unlock()

	var batch []*addonpb.MediaDigestEntry
	if f.lostOverflow > 0 {
		batch = append(batch, (mediaDigestStreamKey{}).gap(f.lostOverflow))
		f.lostOverflow = 0
	}
	for key, n := range f.lost {
		if len(batch) >= mediaDigestMaxEntriesPerFrame {
			return batch
		}
		batch = append(batch, key.gap(n))
		delete(f.lost, key)
	}

	n := min(len(f.prefix), mediaDigestMaxEntriesPerFrame-len(batch))
	batch = append(batch, f.prefix[:n]...)
	clear(f.prefix[:n])
	f.prefix = f.prefix[n:]

	n = min(len(f.queue), mediaDigestMaxEntriesPerFrame-len(batch))
	batch = append(batch, f.queue[:n]...)
	rest := copy(f.queue, f.queue[n:])
	clear(f.queue[rest:])
	f.queue = f.queue[:rest]
	f.flushGapsLocked()
	return batch
}

// requeue records what a stream or process ended without delivering: the
// entries of every unacked frame become loss counts, and so do the leading
// GAPs of the batch never handed off, which takeBatch would send first anyway.
// The rest of that batch goes back to the head of the prefix. A frame the
// add-on received but did not ack is reported as lost, so a GAP may
// over-count but never under-counts. Since the prefix only grows from a batch
// that drained it, it never holds more than one frame.
func (f *mediaDigestFeed) requeue(inFlight []mediaDigestInFlight, unsent []*addonpb.MediaDigestEntry) {
	f.mu.Lock()
	defer f.mu.Unlock()

	for _, frame := range inFlight {
		for key, n := range frame.entries {
			countDrop(f.lost, &f.lostOverflow, key, n)
		}
	}
	for len(unsent) > 0 && unsent[0].GetKind() == addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP {
		countDrop(f.lost, &f.lostOverflow, mediaDigestKey(unsent[0]), unsent[0].GetDroppedCount())
		unsent = unsent[1:]
	}
	if len(unsent) > 0 {
		f.prefix = append(append([]*addonpb.MediaDigestEntry(nil), unsent...), f.prefix...)
	}
}
