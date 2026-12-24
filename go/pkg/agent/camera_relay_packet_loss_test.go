package agent

import (
	"bytes"
	"context"
	"testing"
	"time"

	"github.com/bluenviron/gortsplib/v5"
	"github.com/bluenviron/gortsplib/v5/pkg/description"
	"github.com/bluenviron/gortsplib/v5/pkg/format"
	"github.com/bluenviron/gortsplib/v5/pkg/format/rtph264"
	"github.com/pion/rtp"

	"github.com/carverauto/serviceradar/proto"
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
		startSeq  uint16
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
		{
			name:      "unmarked first fragment lost",
			frames:    []byte{keyframe, small, large, small, keyframe, small},
			damaged:   2,
			damage:    drop(0),
			unmarked:  true,
			delivered: []int{0, 4},
		},
		{
			name:      "rtp sequence wraparound is not a gap",
			frames:    []byte{keyframe, small, small, small},
			damaged:   -1,
			startSeq:  65534,
			delivered: []int{0, 1, 2, 3},
		},
		{
			name:      "whole frame lost across rtp sequence wraparound",
			frames:    []byte{keyframe, small, small, small, keyframe, small},
			damaged:   2,
			damage:    drop(0),
			startSeq:  65534,
			delivered: []int{0, 1, 3, 4, 5},
		},
		{
			name:      "repeat at rtp sequence wraparound is not a gap",
			frames:    []byte{keyframe, small, small, small},
			damaged:   1,
			damage:    repeat(0),
			startSeq:  65534,
			delivered: []int{0, 1, 2, 3},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			// Invented NAL units; the receiver routes on NAL type, not content.
			sps, pps := []byte{0x67, 0x42, 0xc0, 0x1e, 0xda, 0x02}, []byte{0x68, 0xce, 0x3c, 0x80}
			receiver, write := startSyntheticH264Relay(t, sps, pps)
			encoder := &rtph264.Encoder{PayloadType: 96, PacketizationMode: 1}
			if tc.startSeq != 0 {
				seq := tc.startSeq
				encoder.InitialSequenceNumber = &seq
			}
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

type uploadNotifyGateway struct {
	*fakeCameraRelayGateway
	uploaded chan *proto.MediaChunk
}

func (g *uploadNotifyGateway) UploadMedia(ctx context.Context, chunks []*proto.MediaChunk) (*proto.UploadMediaResponse, error) {
	resp, err := g.fakeCameraRelayGateway.UploadMedia(ctx, chunks)
	if err != nil {
		return nil, err
	}
	for _, chunk := range chunks {
		g.uploaded <- chunk
	}
	return resp, nil
}

// End-to-end agent relay manager test: multiple independent RTP losses in one
// session (whole-frame loss followed by mid-FU-A loss) must each surface as a
// skipped proto.MediaChunk.Sequence uploaded to the gateway, while adjacent
// healthy frames remain consecutive.
func TestRTSPCameraRelayManagerUploadsMultipleLossGaps(t *testing.T) {
	t.Parallel()

	const keyframe, small, large = byte(0x65), byte(0x41), byte(0x61)
	sps, pps := []byte{0x67, 0x42, 0xc0, 0x1e, 0xda, 0x02}, []byte{0x68, 0xce, 0x3c, 0x80}

	server, handler, url := startSyntheticCameraRTSP(t, false)
	media := &description.Media{
		Type:    description.MediaTypeVideo,
		Formats: []format.Format{&format.H264{PayloadTyp: 96, PacketizationMode: 1, SPS: sps, PPS: pps}},
	}
	stream := &gortsplib.ServerStream{Server: server, Desc: &description.Session{Medias: []*description.Media{media}}}
	if err := stream.Initialize(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(stream.Close)
	handler.mu.Lock()
	handler.stream = stream
	handler.mu.Unlock()

	gw := &uploadNotifyGateway{
		fakeCameraRelayGateway: newFakeCameraRelayGateway(),
		uploaded:               make(chan *proto.MediaChunk, 16),
	}
	manager := newCameraRelayManager(gw, createTestLogger())
	manager.uploadBatchSize = 1

	spec := cameraRelaySessionSpec{
		RelaySessionID:  "relay-multi-loss-1",
		AgentID:         "agent-1",
		CameraSourceID:  "camera-1",
		StreamProfileID: "main",
		LeaseToken:      "lease-1",
		SourceURL:       url,
		RTSPTransport:   "tcp",
	}
	if _, err := manager.Start(context.Background(), spec); err != nil {
		t.Fatalf("start relay: %v", err)
	}
	stopped := false
	t.Cleanup(func() {
		if !stopped {
			_ = manager.Stop(context.Background(), cameraRelayStopPayload{
				RelaySessionID: spec.RelaySessionID,
				Reason:         "test cleanup",
			})
		}
	})

	encoder := &rtph264.Encoder{PayloadType: 96, PacketizationMode: 1}
	if err := encoder.Init(); err != nil {
		t.Fatal(err)
	}

	frames := []byte{keyframe, small, small, small, large, small, keyframe, small}
	sent := make([][]byte, len(frames))
	for index, header := range frames {
		sent[index] = syntheticNumberedNALU(header, index, header == large)
		packets, err := encoder.Encode([][]byte{sent[index]})
		if err != nil {
			t.Fatal(err)
		}
		for _, packet := range packets {
			packet.Timestamp = 90_000 + uint32(index)*syntheticFrameTicks
		}
		switch index {
		case 2:
			packets = nil // whole-frame loss; live view keeps flowing on frame 3
		case 4:
			packets = append(packets[:1:1], packets[2:]...) // mid-FU-A loss; gate drops frame 5 until IDR 6
		}
		for _, packet := range packets {
			if err := stream.WritePacketRTP(media, packet); err != nil {
				t.Fatal(err)
			}
		}
	}

	wantFrames := []int{0, 1, 3, 6, 7}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	var previous *proto.MediaChunk
	for i, want := range wantFrames {
		var chunk *proto.MediaChunk
		select {
		case chunk = <-gw.uploaded:
		case <-ctx.Done():
			t.Fatalf("uploaded chunk %d (frame %d): %v", i, want, ctx.Err())
		}
		units := [][]byte{nil, sent[want]}
		wantKey := frames[want] == keyframe
		if wantKey {
			units = [][]byte{nil, sps, pps, sent[want]}
		}
		wantPayload := bytes.Join(units, []byte{0x00, 0x00, 0x00, 0x01})
		if !bytes.Equal(chunk.GetPayload(), wantPayload) {
			t.Fatalf("uploaded chunk %d is not frame %d: %d bytes, want %d", i, want, len(chunk.GetPayload()), len(wantPayload))
		}
		if chunk.GetKeyframe() != wantKey {
			t.Fatalf("frame %d: keyframe=%t, want %t", want, chunk.GetKeyframe(), wantKey)
		}
		t.Logf("uploaded frame=%d sequence=%d pts=%d keyframe=%t bytes=%d", want, chunk.GetSequence(), chunk.GetPts(), chunk.GetKeyframe(), len(chunk.GetPayload()))
		if previous == nil {
			if chunk.GetSequence() != 1 {
				t.Fatalf("first uploaded chunk sequence=%d, want 1", chunk.GetSequence())
			}
			previous = chunk
			continue
		}
		frameStep := want - wantFrames[i-1]
		if got := chunk.GetPts() - previous.GetPts(); got != int64(frameStep*syntheticFrameTicks) {
			t.Fatalf("frame %d: pts step %d, want %d frames", want, got, frameStep)
		}
		if seqStep := chunk.GetSequence() - previous.GetSequence(); chunk.GetSequence() <= previous.GetSequence() || (seqStep == 1) != (frameStep == 1) {
			t.Fatalf("frame %d follows frame %d but uploaded sequence %d follows %d",
				want, wantFrames[i-1], chunk.GetSequence(), previous.GetSequence())
		}
		previous = chunk
	}

	if err := manager.Stop(context.Background(), cameraRelayStopPayload{
		RelaySessionID: spec.RelaySessionID,
		Reason:         "test done",
	}); err != nil {
		t.Fatalf("stop relay: %v", err)
	}
	stopped = true
}
