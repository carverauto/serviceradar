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
	"strings"

	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

// sr-au-v1 is the access-unit digest the media digest feed carries:
//
//	digest = SHA-256("sr-au-v1" || codec || n || len_1 || nal_1 || ...)
//
// codec is the four ASCII bytes "h264" or "h265"; n and every len_i are 32-bit
// big-endian; nal_i are the access unit's VCL NAL units in payload order, as
// received (emulation-prevention bytes kept), without start codes or length
// prefixes. Parameter sets, SEI, AUD and filler data are excluded because
// recorders may rewrite them. The published golden vectors live in
// testdata/media_digest.
const mediaDigestDomain = "sr-au-v1"

// cameraRelayDigestSink is the media digest feed as the relay sees it: one
// atomic check per access unit, and a publish that never blocks.
type cameraRelayDigestSink interface {
	MediaDigestSubscribed() bool
	PublishMediaDigest(entry *addonpb.MediaDigestEntry) int
}

func (m *cameraRelayManager) digestSubscribed() bool {
	return m != nil && m.digests != nil && m.digests.MediaDigestSubscribed()
}

// publishAccessUnitDigest hashes chunk and feeds the digest to subscribed
// add-ons. With no subscriber it returns before computing anything; the chunk
// itself is never modified or delayed beyond the hash.
func (m *cameraRelayManager) publishAccessUnitDigest(spec cameraRelaySessionSpec, chunk *cameraRelayChunk) {
	if !m.digestSubscribed() || chunk == nil {
		return
	}
	codec := chunk.Codec
	if strings.TrimSpace(codec) == "" {
		codec = spec.CodecHint
	}
	digest, digestCodec, ok := mediaAccessUnitDigest(codec, chunk.PayloadFormat, chunk.Payload)
	if !ok {
		return
	}
	m.digests.PublishMediaDigest(&addonpb.MediaDigestEntry{
		Kind:            addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT,
		CameraSourceId:  spec.CameraSourceID,
		StreamProfileId: spec.StreamProfileID,
		RelaySessionId:  spec.RelaySessionID,
		Pts:             chunk.PTS,
		Codec:           digestCodec,
		Digest:          digest[:],
	})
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

// mediaDigestCodec maps a relay codec name to its sr-au-v1 name, or "" when
// the codec carries no NAL units the digest covers.
func mediaDigestCodec(codec string) string {
	switch strings.ToLower(strings.TrimSpace(codec)) {
	case "h264", "avc", "avc1":
		return mediaDigestCodecH264
	case "h265", "hevc", "hvc1", "hev1":
		return mediaDigestCodecH265
	default:
		return ""
	}
}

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
// unit. It returns ok=false when the codec is not covered, the payload cannot
// be split, or the access unit has no VCL NAL unit; such chunks produce no
// digest entry. It hashes slices of payload and never copies media bytes.
func mediaAccessUnitDigest(codec, payloadFormat string, payload []byte) (digest [32]byte, digestCodec string, ok bool) {
	digestCodec = mediaDigestCodec(codec)
	if digestCodec == "" || len(payload) == 0 {
		return digest, "", false
	}

	nals, ok := splitNALUnits(payloadFormat, payload)
	if !ok {
		return digest, "", false
	}

	vcl := nals[:0]
	for _, nal := range nals {
		if isVCLNALUnit(digestCodec, nal) {
			vcl = append(vcl, nal)
		}
	}
	if len(vcl) == 0 {
		return digest, "", false
	}

	hash := sha256.New()
	var word [4]byte
	hash.Write([]byte(mediaDigestDomain))
	hash.Write([]byte(digestCodec))
	binary.BigEndian.PutUint32(word[:], uint32(len(vcl)))
	hash.Write(word[:])
	for _, nal := range vcl {
		binary.BigEndian.PutUint32(word[:], uint32(len(nal)))
		hash.Write(word[:])
		hash.Write(nal)
	}
	copy(digest[:], hash.Sum(nil))
	return digest, digestCodec, true
}

// splitNALUnits splits an Annex B or 4-byte length-prefixed payload into NAL
// units. An empty payload format is detected from a leading start code.
func splitNALUnits(payloadFormat string, payload []byte) ([][]byte, bool) {
	switch strings.ToLower(strings.TrimSpace(payloadFormat)) {
	case "annexb", "annex-b", "annex_b":
		return splitAnnexB(payload)
	case "avcc", "hvcc", "length-prefixed", "length_prefixed":
		return splitLengthPrefixed(payload)
	case "":
		if bytes.HasPrefix(payload, []byte{0, 0, 1}) || bytes.HasPrefix(payload, []byte{0, 0, 0, 1}) {
			return splitAnnexB(payload)
		}
		return splitLengthPrefixed(payload)
	default:
		return nil, false
	}
}

// splitAnnexB returns the NAL units between 0x000001 start codes. Zero bytes
// that end a unit are trailing_zero_8bits or the leading byte of a 4-byte start
// code, never NAL unit data: a NAL unit's last byte is never 0x00.
func splitAnnexB(payload []byte) ([][]byte, bool) {
	startCode := []byte{0, 0, 1}
	first := bytes.Index(payload, startCode)
	if first < 0 {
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
		if unit = bytes.TrimRight(unit, "\x00"); len(unit) > 0 {
			nals = append(nals, unit)
		}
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
		if size > len(payload) {
			return nil, false
		}
		if size > 0 {
			nals = append(nals, payload[:size])
		}
		payload = payload[size:]
	}
	return nals, true
}
