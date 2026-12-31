// Package camerartsp handles interleaved H.264 video for the camera plugins.
package camerartsp

import (
	"encoding/binary"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// RTP numbers packets. CameraMedia numbers complete pictures. Once recording
// has begun, a missing range of video must leave a hole in the second sequence
// even if the missing packet carried an entire picture on its own.
type receiver struct {
	decoder  sdk.RTSPH264Depacketizer
	sequence uint64
	gap      bool

	seen         bool
	packet       uint16
	hasTimestamp bool
	timestamp    uint32
	assembling   bool
	fragmented   bool
	fragmentNAL  byte
	damaged      bool
}

func (r *receiver) discard() {
	r.decoder = sdk.RTSPH264Depacketizer{}
	r.assembling, r.fragmented, r.fragmentNAL = false, false, 0
	r.damaged = true
	r.gap = r.sequence != 0
}

// An empty result means we need more packets. Never pass partial pictures to
// the recorder. It cannot tell a splice inside a NAL unit from an intact one.
func (r *receiver) receive(packet []byte) (sdk.CameraMediaChunkMetadata, []byte) {
	var empty sdk.CameraMediaChunkMetadata
	payload, marker, timestamp, err := sdk.ParseRTPPacket(packet)
	if err != nil || packet[0]>>6 != 2 {
		r.discard()
		return empty, nil
	}
	seq := binary.BigEndian.Uint16(packet[2:4])
	// Compare in the 16-bit sequence space. A late packet must not rewind
	// the receiver or interrupt an in-progress picture, even across wrap.
	delta := seq - r.packet
	if r.seen && (delta == 0 || delta >= 1<<15) {
		return empty, nil
	}
	// A new connection can join in the middle of a picture. Treat it like
	// a discontinuity, but do not skip a number before the first frame.
	if !r.seen || delta != 1 {
		r.discard()
	}
	r.packet, r.seen = seq, true
	if packet[0]&0x20 != 0 {
		padding := int(packet[len(packet)-1])
		if padding == 0 || padding > len(payload) {
			r.timestamp, r.hasTimestamp = timestamp, true
			r.discard()
			return empty, nil
		}
		payload = payload[:len(payload)-padding]
	}
	if len(payload) == 0 {
		return empty, nil
	}
	newTime := !r.hasTimestamp || timestamp != r.timestamp
	if newTime && r.assembling {
		r.discard()
	}
	r.timestamp, r.hasTimestamp = timestamp, true
	if !r.acceptPayload(payload, marker, newTime) {
		r.discard()
		return empty, nil
	}
	r.damaged = false

	data, keyframe, complete, err := r.decoder.Push(payload, marker, timestamp)
	if err != nil || (complete && len(data) == 0) {
		r.discard()
		return empty, nil
	}
	r.assembling = !complete
	if !complete {
		return empty, nil
	}
	if r.gap {
		r.sequence++
		r.gap = false
	}
	r.sequence++
	return sdk.CameraMediaChunkMetadata{
		TrackID: "video", Sequence: r.sequence,
		PTS: int64(timestamp), DTS: int64(timestamp), Keyframe: keyframe,
		Codec: "h264", PayloadFormat: "annexb",
	}, data
}

// Check the entire packet before the SDK appends any of it to the picture.
func (r *receiver) acceptPayload(payload []byte, marker, newTime bool) bool {
	if payload[0]&0x80 != 0 { // forbidden_zero_bit
		return false
	}
	nal := payload
	kind := payload[0] & 0x1f
	switch kind {
	case 24: // STAP-A
		nal = firstSTAPNAL(payload[1:])
		if nal == nil {
			return false
		}
	case 28: // FU-A
		if len(payload) < 3 {
			return false
		}
	default:
		if !validSingleNAL(payload) {
			return false
		}
	}
	if r.damaged && (!newTime || !startsPicture(nal)) {
		return false
	}
	if kind != 28 { // Only FU-A can continue a fragment.
		return !r.fragmented
	}
	start, end := payload[1]&0x80 != 0, payload[1]&0x40 != 0
	nalHeader := (payload[0] & 0xe0) | (payload[1] & 0x1f)
	nalType := nalHeader & 0x1f
	if start == r.fragmented || (start && end) || (marker && !end) ||
		nalType == 0 || nalType > 23 || (!start && nalHeader != r.fragmentNAL) {
		return false
	}
	if start {
		r.fragmented, r.fragmentNAL = true, nalHeader
	} else if end {
		r.fragmented, r.fragmentNAL = false, 0
	}
	return true
}

func validSingleNAL(nal []byte) bool {
	if len(nal) == 0 || nal[0]&0x80 != 0 {
		return false
	}
	kind := nal[0] & 0x1f
	if kind == 0 || kind > 23 {
		return false
	}
	return len(nal) >= 2 || kind == 10 || kind == 11
}

// Return the first NAL for loss recovery only if every length-prefixed
// unit is a single NAL and the aggregate ends on a unit boundary.
func firstSTAPNAL(units []byte) []byte {
	var first []byte
	for len(units) > 0 {
		if len(units) < 3 {
			return nil
		}
		size := int(binary.BigEndian.Uint16(units))
		units = units[2:]
		if size > len(units) || !validSingleNAL(units[:size]) {
			return nil
		}
		if first == nil {
			first = units[:size]
		}
		units = units[size:]
	}
	return first
}

// After loss, require the first slice of a picture or a leading parameter
// set, delimiter or SEI. A FU-A must begin with a start fragment.
func startsPicture(nal []byte) bool {
	if nal[0]&0x1f == 28 {
		if nal[1]&0x80 == 0 {
			return false
		}
		nal = nal[1:]
	}
	if len(nal) < 2 {
		return false
	}
	switch nal[0] & 0x1f {
	case 6, 7, 8, 9:
		return true
	case 1, 2, 5:
		// Exp-Golomb coding of first_mb_in_slice == 0 is one set bit.
		return nal[1]&0x80 != 0
	}
	return false
}
