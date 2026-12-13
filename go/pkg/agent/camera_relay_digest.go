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
	"crypto/sha256"
	"encoding/binary"
	"errors"

	"github.com/carverauto/serviceradar/proto"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

// The sr-au-v1 byte layout is defined in D1 of
// openspec/changes/archive/2026-12-13-add-addon-media-digest-and-record-relay/design.md.
const mediaDigestDomain = "sr-au-v1"

// cameraRelayDigestSink is the media digest feed as the relay sees it: one
// subscription check per access unit and publication without transport backpressure.
type cameraRelayDigestSink interface {
	MediaDigestSubscribed() bool
	PublishMediaDigest(entry *addonpb.MediaDigestEntry)
}

func (m *cameraRelayManager) digestSubscribed() bool {
	return m != nil && m.digests != nil && m.digests.MediaDigestSubscribed()
}

// publishAccessUnitDigest hashes chunk and feeds the digest to subscribed
// add-ons. With no subscriber it returns before computing anything; the chunk
// itself is never modified. A covered access unit
// whose payload cannot be split is fed as one dropped entry, so it surfaces as
// a GAP.
func (m *cameraRelayManager) publishAccessUnitDigest(spec cameraRelaySessionSpec, chunk *proto.MediaChunk, clockRate uint32) {
	if !m.digestSubscribed() {
		return
	}
	entry := &addonpb.MediaDigestEntry{
		Kind:            addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT,
		CameraSourceId:  spec.CameraSourceID,
		StreamProfileId: spec.StreamProfileID,
		RelaySessionId:  spec.RelaySessionID,
	}
	digest, binaryDigest, ok, err := mediaAccessUnitDigest(chunk.GetCodec(), chunk.GetPayloadFormat(), chunk.GetPayload())
	switch {
	case err != nil:
		entry.Kind = addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP
		entry.DroppedCount = 1
	case ok:
		entry.Pts = chunk.GetPts()
		entry.Keyframe = chunk.GetKeyframe()
		entry.PtsClockRate = clockRate
		entry.Codec = chunk.GetCodec()
		entry.Digest = digest[:]
		entry.BinaryCodecDigest = binaryDigest[:]
	default:
		return
	}
	m.digests.PublishMediaDigest(entry)
}

func (m *cameraRelayManager) publishRelaySessionDigest(spec cameraRelaySessionSpec, kind addonpb.MediaDigestEntryKind) {
	if !m.digestSubscribed() {
		return
	}
	m.digests.PublishMediaDigest(&addonpb.MediaDigestEntry{
		Kind:            kind,
		CameraSourceId:  spec.CameraSourceID,
		StreamProfileId: spec.StreamProfileID,
		RelaySessionId:  spec.RelaySessionID,
	})
}

const (
	mediaDigestCodecH264 = "h264"
	mediaDigestCodecH265 = "h265"
	// lengthPrefixBytes is the NAL length-prefix size of AVCC/HVCC payloads.
	lengthPrefixBytes = 4
)

var errMediaDigestUnsplittable = errors.New("access unit payload cannot be split into NAL units")

// isVCLNALUnit reports whether nal is a video coding layer NAL unit: H.264
// types 1-5 or H.265 types 0-31.
func isVCLNALUnit(codec string, nal []byte) bool {
	if len(nal) == 0 {
		return false
	}
	switch codec {
	case mediaDigestCodecH264:
		nalType := nal[0] & 0x1f
		return nalType >= 1 && nalType <= 5
	case mediaDigestCodecH265:
		return (nal[0]>>1)&0x3f <= 31
	default:
		return false
	}
}

// mediaAccessUnitDigest computes the sr-au-v1 digest of one relayed access
// unit. It returns ok=false and no error when the codec is not h264 or h265,
// the payload is empty, or the access unit has no VCL NAL unit; such chunks
// owe no digest entry. It returns errMediaDigestUnsplittable when a covered
// payload's format is not annexb, avcc or hvcc, or its framing is malformed.
// It hashes slices of payload and never copies media bytes.
func mediaAccessUnitDigest(codec, payloadFormat string, payload []byte) (digest, binaryDigest [32]byte, ok bool, err error) {
	if (codec != mediaDigestCodecH264 && codec != mediaDigestCodecH265) || len(payload) == 0 {
		return digest, binaryDigest, false, nil
	}

	nals, split := splitNALUnits(payloadFormat, payload)
	if !split {
		return digest, binaryDigest, false, errMediaDigestUnsplittable
	}

	vcl := nals[:0]
	for _, nal := range nals {
		if isVCLNALUnit(codec, nal) {
			vcl = append(vcl, nal)
		}
	}
	if len(vcl) == 0 {
		return digest, binaryDigest, false, nil
	}

	tag := byte(1)
	if codec == mediaDigestCodecH265 {
		tag = 2
	}
	return hashVCL([]byte(codec), vcl), hashVCL([]byte{tag}, vcl), true, nil
}

func hashVCL(codec []byte, vcl [][]byte) (digest [32]byte) {
	hash := sha256.New()
	var word [4]byte
	hash.Write([]byte(mediaDigestDomain))
	hash.Write(codec)
	binary.BigEndian.PutUint32(word[:], uint32(len(vcl)))
	hash.Write(word[:])
	for _, nal := range vcl {
		binary.BigEndian.PutUint32(word[:], uint32(len(nal)))
		hash.Write(word[:])
		hash.Write(nal)
	}
	copy(digest[:], hash.Sum(nil))
	return digest
}

// splitNALUnits splits an Annex B or 4-byte length-prefixed (avcc, hvcc)
// payload into NAL units. Any other payload format cannot be split.
func splitNALUnits(payloadFormat string, payload []byte) ([][]byte, bool) {
	switch payloadFormat {
	case "annexb":
		return splitAnnexB(payload)
	case "avcc", "hvcc":
		return splitLengthPrefixed(payload)
	default:
		return nil, false
	}
}

// splitAnnexB returns the NAL units between 0x000001 start codes. Zero bytes
// that end a unit are trailing_zero_8bits or the leading byte of a 4-byte start
// code, never NAL unit data: a NAL unit's last byte is never 0x00. Non-zero
// bytes before the first start code, or a unit left empty, are malformed
// framing and fail the split.
func splitAnnexB(payload []byte) ([][]byte, bool) {
	startCode := []byte{0, 0, 1}
	first := bytes.Index(payload, startCode)
	if first < 0 || len(bytes.TrimLeft(payload[:first], "\x00")) > 0 {
		return nil, false
	}

	var nals [][]byte
	rest := payload[first+len(startCode):]
	for {
		end := bytes.Index(rest, startCode)
		unit := rest
		if end >= 0 {
			unit = rest[:end]
		}
		if unit = bytes.TrimRight(unit, "\x00"); len(unit) == 0 {
			return nil, false
		}
		nals = append(nals, unit)
		if end < 0 {
			return nals, true
		}
		rest = rest[end+len(startCode):]
	}
}

func splitLengthPrefixed(payload []byte) ([][]byte, bool) {
	var nals [][]byte
	for len(payload) > 0 {
		if len(payload) < lengthPrefixBytes {
			return nil, false
		}
		size := int(binary.BigEndian.Uint32(payload))
		payload = payload[lengthPrefixBytes:]
		if size == 0 || size > len(payload) {
			return nil, false
		}
		nals = append(nals, payload[:size])
		payload = payload[size:]
	}
	return nals, true
}
