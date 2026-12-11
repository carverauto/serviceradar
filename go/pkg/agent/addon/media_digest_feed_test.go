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
		client.acks <- frame.GetFrameId()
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

	if hub.active() || hub.publish(accessUnit("camera-01", 1)) != 0 {
		t.Fatal("hub accepted entries with no subscriber")
	}
	hub.subscribe(feed)
	if !hub.active() || hub.publish(accessUnit("camera-01", 1)) != 1 {
		t.Fatal("hub did not deliver to its subscriber")
	}
	hub.unsubscribe(feed)
	if hub.active() {
		t.Fatalf("hub still active after the last feed left (count %d)", hub.count.Load())
	}
}
