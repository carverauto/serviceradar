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

package agent

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"sync"
	"testing"
	"time"

	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

type mediaDigestVector struct {
	Name          string  `json:"name"`
	Codec         string  `json:"codec"`
	PayloadFormat string  `json:"payload_format"`
	PayloadHex    string  `json:"payload_hex"`
	DigestHex     *string `json:"digest_hex"`
	PTS           int64   `json:"pts"`
}

// loadMediaDigestVectors reads the published sr-au-v1 golden vectors. They come
// from an independent implementation (testdata/media_digest/generate.py), so
// they are an oracle for the agent's digest, not a copy of it.
func loadMediaDigestVectors(t *testing.T) map[string]mediaDigestVector {
	t.Helper()
	raw, err := os.ReadFile("testdata/media_digest/vectors.json")
	if err != nil {
		t.Fatalf("read vectors: %v", err)
	}
	var published struct {
		Algorithm string              `json:"algorithm"`
		Vectors   []mediaDigestVector `json:"vectors"`
	}
	if err := json.Unmarshal(raw, &published); err != nil {
		t.Fatalf("decode vectors: %v", err)
	}
	if published.Algorithm != mediaDigestDomain || len(published.Vectors) == 0 {
		t.Fatalf("vectors are for %q with %d entries", published.Algorithm, len(published.Vectors))
	}
	byName := make(map[string]mediaDigestVector, len(published.Vectors))
	for _, vector := range published.Vectors {
		byName[vector.Name] = vector
	}
	return byName
}

func (v mediaDigestVector) payload(t *testing.T) []byte {
	t.Helper()
	payload, err := hex.DecodeString(v.PayloadHex)
	if err != nil {
		t.Fatalf("%s: decode payload: %v", v.Name, err)
	}
	return payload
}

func TestMediaAccessUnitDigestMatchesPublishedVectors(t *testing.T) {
	for _, vector := range loadMediaDigestVectors(t) {
		t.Run(vector.Name, func(t *testing.T) {
			digest, codec, ok := mediaAccessUnitDigest(vector.Codec, vector.PayloadFormat, vector.payload(t))
			if vector.DigestHex == nil {
				if ok {
					t.Fatalf("got digest %x for an access unit with no VCL NAL unit", digest)
				}
				return
			}
			if !ok {
				t.Fatal("no digest computed")
			}
			if codec != vector.Codec {
				t.Fatalf("codec = %q, want %q", codec, vector.Codec)
			}
			if got := hex.EncodeToString(digest[:]); got != *vector.DigestHex {
				t.Fatalf("digest = %s, want %s", got, *vector.DigestHex)
			}
		})
	}
}

func TestMediaAccessUnitDigestRefusesUnsplittablePayloads(t *testing.T) {
	cases := map[string]struct {
		codec, format string
		payload       []byte
	}{
		"codec without NAL units": {"mjpeg", "annexb", []byte{0, 0, 1, 0x65, 0x88}},
		"truncated length prefix": {"h264", "avcc", []byte{0, 0, 0, 9, 0x65, 0x88}},
		"annexb without start":    {"h264", "annexb", []byte{0x65, 0x88, 0x84}},
		"unknown payload format":  {"h264", "rtp", []byte{0, 0, 1, 0x65, 0x88}},
	}
	for name, tc := range cases {
		if digest, _, ok := mediaAccessUnitDigest(tc.codec, tc.format, tc.payload); ok {
			t.Errorf("%s: got digest %x, want none", name, digest)
		}
	}
}

type recordingDigestSink struct {
	mu         sync.Mutex
	subscribed bool
	entries    []*addonpb.MediaDigestEntry
}

func (s *recordingDigestSink) MediaDigestSubscribed() bool { return s.subscribed }

func (s *recordingDigestSink) PublishMediaDigest(entry *addonpb.MediaDigestEntry) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.entries = append(s.entries, entry)
	return 1
}

// TestCameraRelaySessionFeedsDigestsOnlyToSubscribers runs a relay session
// through the shared uploader. With a subscriber it must feed a session start,
// one digest per access unit and a session stop, while uploading the media
// unchanged; with none it must feed nothing.
func TestCameraRelaySessionFeedsDigestsOnlyToSubscribers(t *testing.T) {
	vectors := loadMediaDigestVectors(t)
	frames := []mediaDigestVector{vectors["h264-annexb-idr"], vectors["h264-bframes-decode-order-2-P"]}

	for _, subscribed := range []bool{true, false} {
		t.Run(fmt.Sprintf("subscribed=%v", subscribed), func(t *testing.T) {
			gateway := newFakeCameraRelayGateway()
			sink := &recordingDigestSink{subscribed: subscribed}
			manager := newCameraRelayManager(gateway, createTestLogger())
			manager.digests = sink
			manager.sourceFactory = func(cameraRelaySessionSpec) (cameraRelayChunkStream, error) {
				chunks := make([]*cameraRelayChunk, 0, len(frames))
				for i, frame := range frames {
					chunks = append(chunks, &cameraRelayChunk{
						TrackID: "video", Payload: frame.payload(t), Sequence: uint64(i + 1), PTS: frame.PTS,
						Codec: frame.Codec, PayloadFormat: frame.PayloadFormat, IsFinal: i == len(frames)-1,
					})
				}
				return &sliceCameraRelayStream{chunks: chunks}, nil
			}

			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			if _, err := manager.Start(ctx, cameraRelaySessionSpec{
				RelaySessionID: "relay-digest-1", AgentID: "agent-synthetic-1", CameraSourceID: "camera-synthetic-1",
				StreamProfileID: "main", LeaseToken: "lease-synthetic-1",
			}); err != nil {
				t.Fatalf("Start: %v", err)
			}
			select {
			case <-gateway.closeNotifyCh:
			case <-ctx.Done():
				t.Fatal("relay session did not finish")
			}

			gateway.mu.Lock()
			var uploaded [][]byte
			for _, batch := range gateway.uploadBatches {
				for _, chunk := range batch {
					uploaded = append(uploaded, chunk.GetPayload())
				}
			}
			gateway.mu.Unlock()
			if len(uploaded) != len(frames) {
				t.Fatalf("uploaded %d chunks, want %d", len(uploaded), len(frames))
			}
			for i, frame := range frames {
				if !bytes.Equal(uploaded[i], frame.payload(t)) {
					t.Fatalf("chunk %d was altered by the digest hook", i)
				}
			}

			sink.mu.Lock()
			defer sink.mu.Unlock()
			if !subscribed {
				if len(sink.entries) != 0 {
					t.Fatalf("fed %d entries with no subscriber", len(sink.entries))
				}
				return
			}
			kinds := make([]addonpb.MediaDigestEntryKind, 0, len(sink.entries))
			for _, entry := range sink.entries {
				kinds = append(kinds, entry.GetKind())
				if entry.GetRelaySessionId() != "relay-digest-1" || entry.GetCameraSourceId() != "camera-synthetic-1" ||
					entry.GetStreamProfileId() != "main" {
					t.Fatalf("entry carries the wrong stream identifiers: %v", entry)
				}
			}
			want := []addonpb.MediaDigestEntryKind{
				addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_START,
				addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT,
				addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT,
				addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_STOP,
			}
			if fmt.Sprint(kinds) != fmt.Sprint(want) {
				t.Fatalf("entry kinds = %v, want %v", kinds, want)
			}
			for i, frame := range frames {
				entry := sink.entries[i+1]
				if hex.EncodeToString(entry.GetDigest()) != *frame.DigestHex || entry.GetPts() != frame.PTS ||
					entry.GetCodec() != frame.Codec {
					t.Fatalf("access unit %d: got digest %x pts %d codec %q, want %s pts %d codec %q", i,
						entry.GetDigest(), entry.GetPts(), entry.GetCodec(), *frame.DigestHex, frame.PTS, frame.Codec)
				}
			}
		})
	}
}
