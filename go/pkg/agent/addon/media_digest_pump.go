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
	"time"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

func (f *mediaDigestFeed) run(ctx context.Context, client coreaddon.MediaDigestClient) {
	reconnectStreamLoop(
		ctx,
		f.initialReconnectBackoff,
		f.maxReconnectBackoff,
		func(ctx context.Context) (mediaDigestStream, error) {
			frames, acks, err := client.StreamMediaDigests(ctx)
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

// mediaDigestInFlight is a frame handed to the SDK transport but not acked, reduced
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
// handed to the SDK transport. Acks are cumulative, so an ack is accepted only when
// it is above the last accepted one and no higher than sent. When the stream
// ends, requeue records the unacked frames and the batch not yet taken.
func (f *mediaDigestFeed) runStream(ctx context.Context, stream mediaDigestStream) bool {
	var sent, acked uint64
	var unsent []*addonpb.MediaDigestEntry
	var unsentLossGaps int
	var inFlight []mediaDigestInFlight
	madeProgress := false
	defer func() { f.requeue(inFlight, unsent, unsentLossGaps) }()
	for {
		if unsent == nil {
			unsent, unsentLossGaps = f.takeBatch()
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
			unsent, unsentLossGaps = nil, 0
		}
	}
}

// pumpMediaDigestFeed runs the runner's digest feed against the current
// add-on process, creating and subscribing the feed on first use. The
// returned stop func ends the pump but leaves the feed subscribed, so drops
// while the runner restarts the process are still counted and reported to
// the replacement.
func (r *runner) pumpMediaDigestFeed(ctx context.Context, client coreaddon.MediaDigestClient) func() {
	if r.digestHub == nil {
		return func() {}
	}
	if r.digestFeed == nil {
		r.digestFeed = newMediaDigestFeed(r.id, r.cfg.Logger,
			r.cfg.RestartBackoffInitial, r.cfg.RestartBackoffMax, defaultMediaDigestQueueDepth)
		r.digestHub.subscribe(r.digestFeed)
	}
	feed := r.digestFeed

	pumpCtx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() {
		defer close(done)
		feed.run(pumpCtx, client)
	}()
	return func() {
		cancel()
		<-done
	}
}

// discardMediaDigestFeed unsubscribes and drops the runner's digest feed. The
// runner calls it when it stops, or when a replacement process does not
// advertise media-digest-feed:v1.
func (r *runner) discardMediaDigestFeed() {
	if r.digestFeed == nil {
		return
	}
	r.digestHub.unsubscribe(r.digestFeed)
	r.digestFeed = nil
}

// MediaDigestSubscribed reports whether any add-on runner consumes the media
// digest feed. The camera relay computes digests only while it is true.
func (m *Manager) MediaDigestSubscribed() bool {
	return m != nil && m.digestHub.active()
}

// PublishMediaDigest offers one digest feed entry to every subscribed
// media-digest-feed:v1 feed without waiting for queue space or an ack.
func (m *Manager) PublishMediaDigest(entry *addonpb.MediaDigestEntry) {
	if m == nil {
		return
	}
	m.digestHub.publish(entry)
}
