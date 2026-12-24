// Package synth makes the bench's camera streams: H.264 that no camera ever
// recorded, in which every frame says which camera and frame it is and when it was
// due.
package synth

import (
	"bytes"
	"encoding/hex"
	"errors"
	"slices"
	"strconv"
	"time"
)

const (
	// FramesPerSecond and FramesPerGOP give a keyframe every two seconds.
	FramesPerSecond = 25
	FramesPerGOP    = 50
	FrameInterval   = time.Second / FramesPerSecond

	// ClockRate is H.264's RTP clock.
	ClockRate = 90_000

	// A keyframe is this many times the size of any other frame.
	keyframeWeight = 10

	tagMagic = "SRUPLINK1"
	// The tag follows the parameter sets and the SEI header. Readers look no further.
	tagScope = 256
	tagSize  = len(tagMagic) + 8 + 16 + 16

	seiUserDataUnregistered = 5
	seiUUID                 = "sr-uplink-bench1"
)

// ErrNoTag means that a payload is not a frame of this generator.
var ErrNoTag = errors.New("payload carries no generator tag")

// Tag identifies one generated frame.
type Tag struct {
	Camera uint32
	Number uint64
	// Due is when the schedule wanted the frame sent. A sender that falls behind
	// does not move it, so its lateness counts as delay.
	Due time.Time
}

// Frame is one Annex B access unit.
type Frame struct {
	Payload  []byte
	Keyframe bool
}

// Encoder writes the frames of one camera.
type Encoder struct {
	camera       uint32
	keyframeSize int
	frameSize    int
	filler       []byte
}

// NewEncoder makes frames that add up to kbps over each GOP.
func NewEncoder(camera uint32, kbps int) *Encoder {
	gopBytes := kbps * 1000 / 8 * FramesPerGOP / FramesPerSecond
	frameSize := gopBytes / (FramesPerGOP - 1 + keyframeWeight)
	keyframeSize := gopBytes - frameSize*(FramesPerGOP-1)

	// Never zero, so the filler holds no start code, and not a constant byte.
	filler := make([]byte, keyframeSize)
	state := camera*2654435761 + 1
	for i := range filler {
		state = state*1664525 + 1013904223
		filler[i] = byte(state>>24) | 1
	}
	return &Encoder{camera: camera, keyframeSize: keyframeSize, frameSize: frameSize, filler: filler}
}

// Encode returns frame number, which is a keyframe at the start of each GOP.
func (e *Encoder) Encode(number uint64, due time.Time) Frame {
	inGOP := number % FramesPerGOP
	keyframe := inGOP == 0
	size := e.frameSize
	if keyframe {
		size = e.keyframeSize
	}

	payload := make([]byte, 0, size)
	if keyframe {
		payload = appendNALU(payload, sps())
		payload = appendNALU(payload, pps())
	}
	payload = appendNALU(payload, tagSEI(Tag{Camera: e.camera, Number: number, Due: due}))
	payload = appendNALU(payload, sliceHeader(keyframe, uint(inGOP)))
	payload = append(payload, e.filler[:size-len(payload)]...)
	return Frame{Payload: payload, Keyframe: keyframe}
}

func appendNALU(dst, nalu []byte) []byte {
	return append(append(dst, 0, 0, 0, 1), nalu...)
}

func tagSEI(tag Tag) []byte {
	sei := []byte{0x06, seiUserDataUnregistered, byte(len(seiUUID) + tagSize)}
	sei = append(sei, seiUUID...)
	sei = append(sei, tagMagic...)
	sei = appendHex(sei, uint64(tag.Camera), 8)
	sei = appendHex(sei, tag.Number, 16)
	sei = appendHex(sei, uint64(tag.Due.UnixMicro()), 16)
	return append(sei, 0x80)
}

func appendHex(dst []byte, value uint64, digits int) []byte {
	var raw [8]byte
	for i := range raw {
		raw[i] = byte(value >> (56 - 8*i))
	}
	return hex.AppendEncode(dst, raw[8-digits/2:])
}

// ParseTag reads the tag of a generated frame.
func ParseTag(payload []byte) (Tag, error) {
	scope := payload[:min(len(payload), tagScope)]
	start := bytes.Index(scope, []byte(tagMagic))
	if start < 0 || len(scope) < start+tagSize {
		return Tag{}, ErrNoTag
	}
	fields := string(scope[start+len(tagMagic) : start+tagSize])
	camera, cameraErr := strconv.ParseUint(fields[:8], 16, 32)
	number, numberErr := strconv.ParseUint(fields[8:24], 16, 64)
	due, dueErr := strconv.ParseUint(fields[24:], 16, 63)
	if err := errors.Join(cameraErr, numberErr, dueErr); err != nil {
		return Tag{}, errors.Join(ErrNoTag, err)
	}
	return Tag{Camera: uint32(camera), Number: number, Due: time.UnixMicro(int64(due))}, nil
}

// SplitNALUs returns the NAL units of a generated frame without start codes.
func SplitNALUs(payload []byte) [][]byte {
	parts := bytes.Split(payload, []byte{0, 0, 0, 1})
	return slices.DeleteFunc(parts, func(nalu []byte) bool { return len(nalu) == 0 })
}
