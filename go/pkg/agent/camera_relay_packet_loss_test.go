package agent

import (
	"bytes"
	"context"
	"testing"
	"time"

	"github.com/bluenviron/gortsplib/v5/pkg/format/rtph264"
	"github.com/pion/rtp"
)

// The recorder finds missing video only through a skipped chunk number, and
// takes the ends of the gap from the PTS on either side of it. So numbers must
// be consecutive between neighboring frames, and only there.
func TestRTSPCameraRelaySkipsANumberWhereverVideoIsMissing(t *testing.T) {
	t.Parallel()

	const keyframe, small, large = byte(0x65), byte(0x41), byte(0x61)
	drop := func(index int) func([]*rtp.Packet) []*rtp.Packet {
		return func(packets []*rtp.Packet) []*rtp.Packet {
			return append(packets[:index:index], packets[index+1:]...)
		}
	}
	repeat := func(index int) func([]*rtp.Packet) []*rtp.Packet {
		return func(packets []*rtp.Packet) []*rtp.Packet {
			return append(packets[:index+1:index+1], packets[index:]...)
		}
	}

	for _, tc := range []struct {
		name      string
		frames    []byte
		damaged   int
		damage    func([]*rtp.Packet) []*rtp.Packet
		unmarked  bool
		delivered []int
	}{
		{
			name:      "first fragment lost",
			frames:    []byte{keyframe, small, large, small, keyframe, small},
			damaged:   2,
			damage:    drop(0),
			delivered: []int{0, 1, 4, 5},
		},
		{
			name:      "middle fragment lost",
			frames:    []byte{keyframe, small, large, small, keyframe, small},
			damaged:   2,
			damage:    drop(1),
			delivered: []int{0, 1, 4, 5},
		},
		{
			name:      "last fragment lost",
			frames:    []byte{keyframe, small, large, large, keyframe, small},
			damaged:   2,
			damage:    drop(3),
			delivered: []int{0, 1, 3, 4, 5},
		},
		{
			name:      "whole frame lost",
			frames:    []byte{keyframe, small, small, small, keyframe, small},
			damaged:   2,
			damage:    drop(0),
			delivered: []int{0, 1, 3, 4, 5},
		},
		{
			name:      "last fragment repeated",
			frames:    []byte{keyframe, small, large, small, small},
			damaged:   2,
			damage:    repeat(3),
			delivered: []int{0, 1, 2, 3, 4},
		},
		{
			name:      "last fragment repeated without markers",
			frames:    []byte{keyframe, small, large, small, small},
			damaged:   2,
			damage:    repeat(3),
			unmarked:  true,
			delivered: []int{0, 1, 2, 3},
		},
		{
			name:      "middle fragment repeated",
			frames:    []byte{keyframe, small, large, small, small},
			damaged:   2,
			damage:    repeat(1),
			delivered: []int{0, 1, 2, 3, 4},
		},
		{
			name:      "single-packet frame repeated",
			frames:    []byte{keyframe, small, small, small},
			damaged:   1,
			damage:    repeat(0),
			delivered: []int{0, 1, 2, 3},
		},
		{
			name:      "single-packet frame repeated without markers",
			frames:    []byte{keyframe, small, small, small},
			damaged:   1,
			damage:    repeat(0),
			unmarked:  true,
			delivered: []int{0, 1, 2},
		},
		{
			// Without markers a frame is complete only once the next one starts,
			// so the loss makes the end of the keyframe before it unknown.
			name:      "frame lost after a keyframe without markers",
			frames:    []byte{keyframe, small, keyframe, small, small, keyframe, small, small},
			damaged:   3,
			damage:    drop(0),
			unmarked:  true,
			delivered: []int{0, 1, 4, 5, 6},
		},
		{
			name:      "loss before the first keyframe is not a gap",
			frames:    []byte{large, small, keyframe, small},
			damaged:   0,
			damage:    drop(1),
			delivered: []int{2, 3},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			// Invented NAL units; the receiver routes on NAL type, not content.
			sps, pps := []byte{0x67, 0x42, 0xc0, 0x1e, 0xda, 0x02}, []byte{0x68, 0xce, 0x3c, 0x80}
			receiver, write := startSyntheticH264Relay(t, sps, pps)
			encoder := &rtph264.Encoder{PayloadType: 96, PacketizationMode: 1}
			if err := encoder.Init(); err != nil {
				t.Fatal(err)
			}
			sent := make([][]byte, len(tc.frames))
			for index, header := range tc.frames {
				sent[index] = syntheticNumberedNALU(header, index, header == large)
				packets, err := encoder.Encode([][]byte{sent[index]})
				if err != nil {
					t.Fatal(err)
				}
				for _, packet := range packets {
					packet.Timestamp = 90_000 + uint32(index)*syntheticFrameTicks
					packet.Marker = packet.Marker && !tc.unmarked
				}
				if index == tc.damaged {
					packets = tc.damage(packets)
				}
				write(packets)
			}

			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			var previous *cameraRelayChunk
			for i, want := range tc.delivered {
				chunk, err := receiver.Recv(ctx)
				if err != nil {
					t.Fatalf("frame %d: %v", want, err)
				}
				// Annex B start codes; a keyframe carries the SDP parameter sets.
				units := [][]byte{nil, sent[want]}
				if tc.frames[want] == keyframe {
					units = [][]byte{nil, sps, pps, sent[want]}
				}
				wantPayload := bytes.Join(units, []byte{0x00, 0x00, 0x00, 0x01})
				if !bytes.Equal(chunk.Payload, wantPayload) {
					t.Fatalf("chunk %d is not exactly frame %d: %d bytes, want %d", i, want, len(chunk.Payload), len(wantPayload))
				}
				if previous == nil {
					if chunk.Sequence != 1 {
						t.Fatalf("first chunk is number %d, want 1", chunk.Sequence)
					}
					previous = chunk
					continue
				}
				frames := want - tc.delivered[i-1]
				if got := chunk.PTS - previous.PTS; got != int64(frames*syntheticFrameTicks) {
					t.Fatalf("frame %d: pts step %d, want %d frames", want, got, frames)
				}
				if step := chunk.Sequence - previous.Sequence; chunk.Sequence <= previous.Sequence || (step == 1) != (frames == 1) {
					t.Fatalf("frame %d follows frame %d but number %d follows %d",
						want, tc.delivered[i-1], chunk.Sequence, previous.Sequence)
				}
				previous = chunk
			}
		})
	}
}

// syntheticNumberedNALU ends in index+1, which identifies the frame. A
// fragmented one takes four packets at the encoder's default size.
func syntheticNumberedNALU(header byte, index int, fragmented bool) []byte {
	size := 5
	if fragmented {
		size = 5_000
	}
	nalu := make([]byte, size)
	for i := range nalu {
		nalu[i] = 0x9a
	}
	nalu[0], nalu[size-1] = header, byte(index+1)
	return nalu
}
