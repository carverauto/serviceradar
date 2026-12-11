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
	mediaDigestPollInterval   = 10 * time.Millisecond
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
// or as soon as the queue drains, so a drop is never silent. A GAP entry
// published into the feed adds its count to the same pending drop count.
type mediaDigestFeed struct {
	addonID                 string
	client                  coreaddon.MediaDigestClient
	logger                  zerolog.Logger
	initialReconnectBackoff time.Duration
	maxReconnectBackoff     time.Duration

	queue chan *addonpb.MediaDigestEntry
	// unsent is the batch taken from queue but not yet handed to the add-on.
	// It survives reconnects and is owned by the run goroutine.
	unsent []*addonpb.MediaDigestEntry

	mu       sync.Mutex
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
		queue:                   make(chan *addonpb.MediaDigestEntry, queueDepth),
		dropped:                 make(map[mediaDigestStreamKey]uint64),
	}
}

func (f *mediaDigestFeed) publish(entry *addonpb.MediaDigestEntry) {
	key := mediaDigestKey(entry)

	f.mu.Lock()
	defer f.mu.Unlock()

	if entry.GetKind() == addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP {
		f.dropLocked(key, entry.GetDroppedCount())
		return
	}
	if !f.queueOverflowLocked() {
		f.dropLocked(key, 1)
		return
	}
	if pending := f.dropped[key]; pending > 0 {
		select {
		case f.queue <- key.gap(pending):
			delete(f.dropped, key)
		default:
			f.dropLocked(key, 1)
			return
		}
	}
	select {
	case f.queue <- entry:
	default:
		f.dropLocked(key, 1)
	}
}

// dropLocked counts n dropped entries against key, or against the feed-wide
// overflow once mediaDigestMaxDropStreams other streams have pending drops.
func (f *mediaDigestFeed) dropLocked(key mediaDigestStreamKey, n uint64) {
	if _, ok := f.dropped[key]; ok || len(f.dropped) < mediaDigestMaxDropStreams {
		f.dropped[key] += n
		return
	}
	f.overflow += n
}

// queueOverflowLocked queues the pending overflow GAP, if any, and reports
// whether nothing overflowed is left pending. Every enqueue goes through it
// first, so the overflow GAP is queued ahead of any later entry.
func (f *mediaDigestFeed) queueOverflowLocked() bool {
	if f.overflow == 0 {
		return true
	}
	select {
	case f.queue <- (mediaDigestStreamKey{}).gap(f.overflow):
		f.overflow = 0
		return true
	default:
		return false
	}
}

// flushGaps queues the overflow GAP, then a GAP entry for every stream with
// uncounted drops, as far as the queue has room. The pump calls it when the
// queue is idle, and after every batch it takes, so drops are reported even
// when their stream sends nothing more and other streams keep the queue full.
func (f *mediaDigestFeed) flushGaps() {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.flushGapsLocked()
}

func (f *mediaDigestFeed) flushGapsLocked() {
	if !f.queueOverflowLocked() {
		return
	}
	for key, pending := range f.dropped {
		select {
		case f.queue <- key.gap(pending):
			delete(f.dropped, key)
		default:
			return
		}
	}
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

func (f *mediaDigestFeed) runStream(ctx context.Context, stream mediaDigestStream) bool {
	var madeProgress atomic.Bool
	var acked, sent atomic.Uint64
	ackDone := make(chan struct{})
	go func() {
		defer close(ackDone)
		for {
			select {
			case <-ctx.Done():
				return
			case ack, ok := <-stream.acks:
				if !ok {
					return
				}
				if ack > acked.Load() && ack <= sent.Load() {
					acked.Store(ack)
				}
				madeProgress.Store(true)
			}
		}
	}()

	idle := time.NewTicker(mediaDigestPollInterval)
	defer idle.Stop()

	var frameID uint64
	for {
		if f.unsent == nil {
			select {
			case <-ctx.Done():
				return madeProgress.Load()
			case <-ackDone:
				return madeProgress.Load()
			case first := <-f.queue:
				f.unsent = f.drainBatch(first)
			case <-idle.C:
				f.flushGaps()
				continue
			}
		}

		for frameID+1-acked.Load() > mediaDigestMaxInFlightFrames {
			select {
			case <-ctx.Done():
				return madeProgress.Load()
			case <-ackDone:
				return madeProgress.Load()
			case <-time.After(mediaDigestPollInterval):
			}
		}

		frame := &addonpb.MediaDigestFrame{FrameId: frameID + 1, Entries: f.unsent}
		sent.Store(frame.GetFrameId())
		select {
		case <-ctx.Done():
			return madeProgress.Load()
		case <-ackDone:
			return madeProgress.Load()
		case stream.frames <- frame:
			frameID = frame.GetFrameId()
			f.unsent = nil
			madeProgress.Store(true)
		}
	}
}

// drainBatch takes up to one frame of entries and, before publishers can
// refill the capacity it freed, moves pending GAPs into it.
func (f *mediaDigestFeed) drainBatch(first *addonpb.MediaDigestEntry) []*addonpb.MediaDigestEntry {
	f.mu.Lock()
	defer f.mu.Unlock()
	defer f.flushGapsLocked()

	entries := []*addonpb.MediaDigestEntry{first}
	for len(entries) < mediaDigestMaxEntriesPerFrame {
		select {
		case entry := <-f.queue:
			entries = append(entries, entry)
		default:
			return entries
		}
	}
	return entries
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
