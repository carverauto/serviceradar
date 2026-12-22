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
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

type mediaDigestVector struct {
	Name            string  `json:"name"`
	Codec           string  `json:"codec"`
	PayloadFormat   string  `json:"payload_format"`
	PayloadHex      string  `json:"payload_hex"`
	BinaryDigestHex *string `json:"binary_codec_digest_hex"`
	DigestHex       *string `json:"digest_hex"`
	PTS             int64   `json:"pts"`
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
			digest, binaryDigest, ok, err := mediaAccessUnitDigest(vector.Codec, vector.PayloadFormat, vector.payload(t))
			if err != nil {
				t.Fatalf("digest: %v", err)
			}
			if vector.DigestHex == nil {
				if ok {
					t.Fatalf("got digest %x for an access unit with no VCL NAL unit", digest)
				}
				return
			}
			if !ok {
				t.Fatal("no digest computed")
			}
			if got := hex.EncodeToString(binaryDigest[:]); vector.BinaryDigestHex == nil || got != *vector.BinaryDigestHex {
				t.Fatalf("unexpected binary codec digest %s", got)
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
		"truncated length prefix":  {"h264", "avcc", []byte{0, 0, 0, 9, 0x65, 0x88}},
		"annexb without start":     {"h264", "annexb", []byte{0x65, 0x88, 0x84}},
		"unknown payload format":   {"h264", "rtp", []byte{0, 0, 1, 0x65, 0x88}},
		"bytes before first start": {"h264", "annexb", []byte{0x41, 0, 0, 1, 0x65, 0x88}},
		"adjacent start codes":     {"h264", "annexb", []byte{0, 0, 1, 0, 0, 1, 0x65, 0x88}},
		"terminal start code":      {"h264", "annexb", []byte{0, 0, 1, 0x65, 0x88, 0, 0, 1}},
		"zero-length unit":         {"h264", "avcc", []byte{0, 0, 0, 2, 0x65, 0x88, 0, 0, 0, 0}},
		"truncated unit":           {"h265", "hvcc", []byte{0, 0, 0, 2, 0x26, 0x01, 0, 0, 0, 5, 0x26}},
		"no payload format":        {"h265", "", []byte{0, 0, 1, 0x26, 0x01, 0xaf}},
	}
	for name, tc := range cases {
		if digest, _, ok, err := mediaAccessUnitDigest(tc.codec, tc.format, tc.payload); ok || err == nil {
			t.Errorf("%s: got digest %x (ok=%v, err=%v), want an unsplittable error", name, digest, ok, err)
		}
	}
	if digest, _, ok, err := mediaAccessUnitDigest("mjpeg", "annexb", []byte{0, 0, 1, 0x65, 0x88}); ok || err != nil {
		t.Errorf("codec without NAL units: got digest %x (ok=%v, err=%v), want no entry owed", digest, ok, err)
	}
}

type recordingDigestSink struct {
	mu         sync.Mutex
	subscribed bool
	entries    []*addonpb.MediaDigestEntry
}

func (s *recordingDigestSink) MediaDigestSubscribed() bool { return s.subscribed }

func (s *recordingDigestSink) PublishMediaDigest(entry *addonpb.MediaDigestEntry) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.entries = append(s.entries, entry)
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
			var opens atomic.Int32
			manager.sourceFactory = func(cameraRelaySessionSpec) (cameraRelayChunkStream, error) {
				opens.Add(1)
				chunks := make([]*cameraRelayChunk, 0, len(frames))
				for i, frame := range frames {
					chunks = append(chunks, &cameraRelayChunk{
						TrackID: "video", Payload: frame.payload(t), Sequence: uint64(i + 1), PTS: frame.PTS, PTSClockRate: 90000, Keyframe: i == 0,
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

			if opens.Load() != 1 {
				t.Fatalf("opened %d camera sources, want one", opens.Load())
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
				if hex.EncodeToString(entry.GetBinaryCodecDigest()) != *frame.BinaryDigestHex {
					t.Fatal("missing binary codec digest")
				}
				if entry.GetKeyframe() != (i == 0) || entry.GetPtsClockRate() != 90000 {
					t.Fatalf("access unit %d lost timing or random access marker: %v", i, entry)
				}
				if hex.EncodeToString(entry.GetDigest()) != *frame.DigestHex || entry.GetPts() != frame.PTS ||
					entry.GetCodec() != frame.Codec {
					t.Fatalf("access unit %d: got digest %x pts %d codec %q, want %s pts %d codec %q", i,
						entry.GetDigest(), entry.GetPts(), entry.GetCodec(), *frame.DigestHex, frame.PTS, frame.Codec)
				}
			}
		})
	}
}

// TestCameraRelayFeedsUnsplittableAccessUnitsAsGaps relays an H.264 chunk whose
// payload format the digest does not define. It owes a digest it cannot
// compute, so the feed must receive it as one dropped entry for its stream.
func TestCameraRelayFeedsUnsplittableAccessUnitsAsGaps(t *testing.T) {
	sink := &recordingDigestSink{subscribed: true}
	manager := newCameraRelayManager(newFakeCameraRelayGateway(), createTestLogger())
	manager.digests = sink
	spec := cameraRelaySessionSpec{
		RelaySessionID: "relay-digest-2", CameraSourceID: "camera-synthetic-2", StreamProfileID: "main",
	}
	manager.publishAccessUnitDigest(spec, buildMediaChunk(spec, &cameraRelayChunk{
		Payload: []byte{0, 0, 1, 0x65, 0x88}, PTS: 3000, Codec: "h264", PayloadFormat: "rtp",
	}), 90000)

	sink.mu.Lock()
	defer sink.mu.Unlock()
	if len(sink.entries) != 1 {
		t.Fatalf("fed %d entries, want one GAP", len(sink.entries))
	}
	entry := sink.entries[0]
	if entry.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP || entry.GetDroppedCount() != 1 ||
		entry.GetRelaySessionId() != "relay-digest-2" || entry.GetCameraSourceId() != "camera-synthetic-2" ||
		len(entry.GetDigest()) != 0 {
		t.Fatalf("got %v, want a GAP of 1 for the relay's stream", entry)
	}
}

func makeSyntheticAnnexBPayload(codec string, bodyBytes int) []byte {
	var header []byte
	if codec == mediaDigestCodecH265 {
		// H.265 IDR_W_RADL (type 19): header = (19 << 1) = 0x26, temporal_id_plus1 = 0x01.
		header = []byte{0x00, 0x00, 0x00, 0x01, 0x26, 0x01}
	} else {
		// H.264 IDR slice (type 5): header = 0x65.
		header = []byte{0x00, 0x00, 0x00, 0x01, 0x65}
	}
	payload := make([]byte, len(header)+bodyBytes)
	copy(payload, header)
	for i := len(header); i < len(payload); i++ {
		// Non-zero pattern avoids accidental Annex B start codes or trailing zero trimming.
		payload[i] = byte((i % 251) + 1)
	}
	return payload
}

func makeSyntheticLengthPrefixedPayload(codec string, bodyBytes int) []byte {
	annexB := makeSyntheticAnnexBPayload(codec, bodyBytes)
	nal := annexB[4:]
	payload := make([]byte, 4+len(nal))
	binary.BigEndian.PutUint32(payload[:4], uint32(len(nal)))
	copy(payload[4:], nal)
	return payload
}

func BenchmarkMediaAccessUnitDigest(b *testing.B) {
	cases := []struct {
		name          string
		codec         string
		payloadFormat string
		payload       []byte
	}{
		{"h264_annexb_4k", mediaDigestCodecH264, "annexb", makeSyntheticAnnexBPayload(mediaDigestCodecH264, 4*1024)},
		{"h264_annexb_16k", mediaDigestCodecH264, "annexb", makeSyntheticAnnexBPayload(mediaDigestCodecH264, 16*1024)},
		{"h264_annexb_64k", mediaDigestCodecH264, "annexb", makeSyntheticAnnexBPayload(mediaDigestCodecH264, 64*1024)},
		{"h264_avcc_16k", mediaDigestCodecH264, "avcc", makeSyntheticLengthPrefixedPayload(mediaDigestCodecH264, 16*1024)},
		{"h265_annexb_16k", mediaDigestCodecH265, "annexb", makeSyntheticAnnexBPayload(mediaDigestCodecH265, 16*1024)},
		{"h265_hvcc_16k", mediaDigestCodecH265, "hvcc", makeSyntheticLengthPrefixedPayload(mediaDigestCodecH265, 16*1024)},
	}

	for _, tc := range cases {
		b.Run(tc.name, func(b *testing.B) {
			b.ReportAllocs()
			b.SetBytes(int64(len(tc.payload)))
			for b.Loop() {
				d, bd, ok, err := mediaAccessUnitDigest(tc.codec, tc.payloadFormat, tc.payload)
				if err != nil || !ok || d == [32]byte{} || bd == [32]byte{} {
					b.Fatalf("unexpected digest result: ok=%v err=%v", ok, err)
				}
			}
		})
	}
}

func BenchmarkPublishAccessUnitDigest_Unsubscribed(b *testing.B) {
	sink := &recordingDigestSink{subscribed: false}
	manager := newCameraRelayManager(newFakeCameraRelayGateway(), createTestLogger())
	manager.digests = sink
	spec := cameraRelaySessionSpec{
		RelaySessionID: "relay-bench-unsub", CameraSourceID: "camera-bench", StreamProfileID: "main",
	}
	chunk := buildMediaChunk(spec, &cameraRelayChunk{
		Payload:       makeSyntheticAnnexBPayload(mediaDigestCodecH264, 16*1024),
		PTS:           90_000,
		Codec:         mediaDigestCodecH264,
		PayloadFormat: "annexb",
	})
	b.ReportAllocs()
	for b.Loop() {
		manager.publishAccessUnitDigest(spec, chunk, 90_000)
	}
}
