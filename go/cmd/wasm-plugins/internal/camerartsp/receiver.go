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
	if r.seen && seq == r.packet {
		return empty, nil
	}
	// A new connection can join in the middle of a picture. Treat it like
	// a discontinuity, but do not skip a number before the first frame.
	// Unsigned addition wraps at the RTP sequence boundary.
	if !r.seen || seq != r.packet+1 {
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
	if r.damaged {
		// After joining part way through a picture or losing a packet,
		// don't start again on a trailing fragment or a second slice.
		if !newTime || !startsPicture(payload) {
			return empty, nil
		}
		r.damaged = false
	}

	// The SDK reconstructs NAL units but doesn't reject continuation
	// fragments after a different NAL, or an unfinished FU-A at the marker.
	if payload[0]&0x1f == 28 {
		if len(payload) < 3 {
			r.discard()
			return empty, nil
		}
		start, end := payload[1]&0x80 != 0, payload[1]&0x40 != 0
		nalHeader := (payload[0] & 0xe0) | (payload[1] & 0x1f)
		nalType := nalHeader & 0x1f
		if start == r.fragmented || (start && end) || (marker && !end) ||
			nalType == 0 || nalType > 23 || (!start && nalHeader != r.fragmentNAL) {
			r.discard()
			return empty, nil
		}
		if start {
			r.fragmented, r.fragmentNAL = true, nalHeader
		} else if end {
			r.fragmented, r.fragmentNAL = false, 0
		}
	} else if r.fragmented {
		r.discard()
		return empty, nil
	}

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

// After loss, require the first slice of a picture or a leading parameter
// set, delimiter or SEI. Check the first NAL in an aggregate or a FU-A start.
func startsPicture(payload []byte) bool {
	nal := payload
	switch payload[0] & 0x1f {
	case 24: // STAP-A
		if len(payload) < 3 {
			return false
		}
		size := int(binary.BigEndian.Uint16(payload[1:3]))
		if size > len(payload)-3 {
			return false
		}
		nal = payload[3 : 3+size]
	case 28: // FU-A
		if len(payload) < 2 || payload[1]&0x80 == 0 {
			return false
		}
		nal = payload[1:]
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
