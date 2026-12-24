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
	codech264 "github.com/bluenviron/mediacommon/v2/pkg/codecs/h264"
	"github.com/pion/rtp"
)

// A fresh relay joins a camera mid-GOP: non-IDR frames arrive before the first
// keyframe. Its first chunk must still be a keyframe that decodes on its own,
// and every chunk's PTS must lie on one timeline that follows the RTP clock, so
// the recorder never sees time run backwards.
func TestRTSPCameraRelayStartsAtKeyframeOnOneTimeline(t *testing.T) {
	t.Parallel()

	// Invented NAL units; the receiver routes on NAL type, not SPS content.
	sps := []byte{0x67, 0x42, 0xc0, 0x1e, 0xda, 0x02}
	pps := []byte{0x68, 0xce, 0x3c, 0x80}
	idr := []byte{0x65, 0x88, 0x84, 0x21, 0xa0}
	nonIDR := func(n byte) [][]byte { return [][]byte{{0x41, 0x9a, 0x02, n}} }
	wantKeyframe, err := codech264.AnnexB{sps, pps, idr}.Marshal()
	if err != nil {
		t.Fatal(err)
	}

	for _, tc := range []struct {
		name     string
		keyframe [][]byte
	}{
		// Parameter sets already in-band must not be repeated from the SDP.
		{name: "in-band parameter sets", keyframe: [][]byte{sps, pps, idr}},
		// A camera that announces them only in the SDP gets them prepended.
		{name: "parameter sets only in SDP", keyframe: [][]byte{idr}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			units := [][][]byte{nonIDR(1), nonIDR(2), tc.keyframe, nonIDR(3), nonIDR(4), nonIDR(5)}
			const firstKeyframe = 2
			chunks := relaySyntheticH264(t, sps, pps, units, len(units)-firstKeyframe)

			if !chunks[0].Keyframe || !bytes.Equal(chunks[0].Payload, wantKeyframe) {
				t.Fatalf("first chunk: keyframe=%t payload=%x, want keyframe %x", chunks[0].Keyframe, chunks[0].Payload, wantKeyframe)
			}
			for i, chunk := range chunks {
				if got, want := chunk.PTS-chunks[0].PTS, int64(i*syntheticFrameTicks); got != want || chunk.DTS != chunk.PTS {
					t.Fatalf("chunk %d: pts offset %d dts %d, want offset %d on the RTP timeline", i, got, chunk.DTS, want)
				}
			}
		})
	}
}

// syntheticFrameTicks is one frame at 30 fps on the 90 kHz H264 RTP clock.
const syntheticFrameTicks = 3_000

// relaySyntheticH264 serves units, one access unit per syntheticFrameTicks of
// RTP time, from a loopback RTSP camera that announces sps/pps in its SDP, and
// returns the first n chunks the production receiver emits.
func relaySyntheticH264(t *testing.T, sps, pps []byte, units [][][]byte, n int) []*cameraRelayChunk {
	t.Helper()

	receiver, write := startSyntheticH264Relay(t, sps, pps)
	encoder := &rtph264.Encoder{PayloadType: 96, PacketizationMode: 1}
	if err := encoder.Init(); err != nil {
		t.Fatal(err)
	}
	for i, unit := range units {
		packets, err := encoder.Encode(unit)
		if err != nil {
			t.Fatal(err)
		}
		for _, packet := range packets {
			packet.Timestamp = 90_000 + uint32(i)*syntheticFrameTicks
		}
		write(packets)
	}

	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	chunks := make([]*cameraRelayChunk, 0, n)
	for len(chunks) < n {
		chunk, err := receiver.Recv(ctx)
		if err != nil {
			t.Fatalf("chunk %d: %v", len(chunks), err)
		}
		chunks = append(chunks, chunk)
	}
	return chunks
}

// startSyntheticH264Relay runs the production receiver against a loopback RTSP
// camera that announces sps/pps in its SDP and sends the packets given to write.
func startSyntheticH264Relay(t *testing.T, sps, pps []byte) (cameraRelayChunkStream, func([]*rtp.Packet)) {
	t.Helper()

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

	receiver, err := newRTSPCameraRelayStream(cameraRelaySessionSpec{SourceURL: url, RTSPTransport: "tcp"}, createTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = receiver.Close() })

	return receiver, func(packets []*rtp.Packet) {
		t.Helper()
		for _, packet := range packets {
			if err := stream.WritePacketRTP(media, packet); err != nil {
				t.Fatal(err)
			}
		}
	}
}

// Cameras such as AXIS GStreamer RTSP servers announce SPS/PPS only in SDP and
// omit them on subsequent IDRs. Every relayed IDR must still carry SPS/PPS so
// NVR block boundaries and mid-stream WebRTC viewers can acquire on any GOP,
// and updated in-band parameter sets must refresh the cached ones.
func TestRTSPCameraRelayPrependsParameterSetsOnSubsequentIDRs(t *testing.T) {
	t.Parallel()

	sps1 := []byte{0x67, 0x42, 0xc0, 0x1e, 0xda, 0x02}
	pps1 := []byte{0x68, 0xce, 0x3c, 0x80}
	sps2 := []byte{0x67, 0x42, 0xc0, 0x28, 0xda, 0x05}
	pps2 := []byte{0x68, 0xce, 0x06, 0xe2}
	idr1 := []byte{0x65, 0x88, 0x84, 0x21, 0xa0}
	idr2 := []byte{0x65, 0x88, 0x84, 0x22, 0xb0}
	idr3 := []byte{0x65, 0x88, 0x84, 0x23, 0xc0}
	nonIDR := []byte{0x41, 0x9a, 0x02, 0x01}

	wantIDR1, err := codech264.AnnexB{sps1, pps1, idr1}.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	wantIDR2, err := codech264.AnnexB{sps1, pps1, idr2}.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	wantIDR3, err := codech264.AnnexB{sps2, pps2, idr3}.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	wantNonIDR, err := codech264.AnnexB{nonIDR}.Marshal()
	if err != nil {
		t.Fatal(err)
	}

	units := [][][]byte{
		{idr1},
		{nonIDR},
		{idr2},             // second IDR without in-band SPS/PPS must get sps1/pps1
		{sps2, pps2, idr3}, // camera refreshes parameter sets in-band
		{nonIDR},
		{idr3}, // subsequent IDR without in-band SPS/PPS must use refreshed sps2/pps2
	}

	chunks := relaySyntheticH264(t, sps1, pps1, units, len(units))

	if !chunks[0].Keyframe || !bytes.Equal(chunks[0].Payload, wantIDR1) {
		t.Fatalf("first IDR: keyframe=%t payload=%x, want %x", chunks[0].Keyframe, chunks[0].Payload, wantIDR1)
	}
	if chunks[1].Keyframe || !bytes.Equal(chunks[1].Payload, wantNonIDR) {
		t.Fatalf("non-IDR: keyframe=%t payload=%x, want %x", chunks[1].Keyframe, chunks[1].Payload, wantNonIDR)
	}
	if !chunks[2].Keyframe || !bytes.Equal(chunks[2].Payload, wantIDR2) {
		t.Fatalf("second IDR missing cached SDP parameter sets: keyframe=%t payload=%x, want %x", chunks[2].Keyframe, chunks[2].Payload, wantIDR2)
	}
	if !chunks[3].Keyframe || !bytes.Equal(chunks[3].Payload, wantIDR3) {
		t.Fatalf("refreshed in-band IDR: keyframe=%t payload=%x, want %x", chunks[3].Keyframe, chunks[3].Payload, wantIDR3)
	}
	if !chunks[5].Keyframe || !bytes.Equal(chunks[5].Payload, wantIDR3) {
		t.Fatalf("post-refresh IDR did not use updated parameter sets: keyframe=%t payload=%x, want %x", chunks[5].Keyframe, chunks[5].Payload, wantIDR3)
	}
}

// A transient RTP packet drop mid-FU-A (for example from replayer clip wrap
// or brief congestion) must not tear down the relay session. The receiver must
// discard the damaged frame and trailing non-starting FU-A fragments, skip
// dependent non-IDR frames, and cleanly resume at the next IDR with SPS/PPS.
func TestRTSPCameraRelayRecoversFromDroppedFUAFrame(t *testing.T) {
	t.Parallel()

	sps := []byte{0x67, 0x42, 0xc0, 0x1e, 0xda, 0x02}
	pps := []byte{0x68, 0xce, 0x3c, 0x80}
	idr1 := []byte{0x65, 0x88, 0x84, 0x21, 0xa0}
	idr2 := []byte{0x65, 0x88, 0x84, 0x22, 0xb0}
	nonIDR1 := []byte{0x41, 0x9a, 0x02, 0x01}
	nonIDRSkipped := []byte{0x41, 0x9a, 0x02, 0x02}
	nonIDRResumed := []byte{0x41, 0x9a, 0x02, 0x03}

	// Oversized P-frame (> 3x MTU) so rtph264.Encoder fragments it into 4+ FU-A packets.
	bigNonIDR := make([]byte, 5000)
	bigNonIDR[0] = 0x41
	for i := 1; i < len(bigNonIDR); i++ {
		bigNonIDR[i] = byte(i)
	}

	wantIDR1, err := codech264.AnnexB{sps, pps, idr1}.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	wantNonIDR1, err := codech264.AnnexB{nonIDR1}.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	wantIDR2, err := codech264.AnnexB{sps, pps, idr2}.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	wantNonIDRResumed, err := codech264.AnnexB{nonIDRResumed}.Marshal()
	if err != nil {
		t.Fatal(err)
	}

	server, handler, url := startSyntheticCameraRTSP(t, false)
	media := &description.Media{
		Type:    description.MediaTypeVideo,
		Formats: []format.Format{&format.H264{PayloadTyp: 96, PacketizationMode: 1, SPS: sps, PPS: pps}},
	}
	stream := &gortsplib.ServerStream{Server: server, Desc: &description.Session{Medias: []*description.Media{media}}}
	if err := stream.Initialize(); err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	handler.mu.Lock()
	handler.stream = stream
	handler.mu.Unlock()

	receiver, err := newRTSPCameraRelayStream(cameraRelaySessionSpec{SourceURL: url, RTSPTransport: "tcp"}, createTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = receiver.Close() }()

	encoder := &rtph264.Encoder{PayloadType: 96, PacketizationMode: 1}
	if err := encoder.Init(); err != nil {
		t.Fatal(err)
	}

	writeUnit := func(idx int, unit [][]byte, dropPacketIdx int) {
		packets, encErr := encoder.Encode(unit)
		if encErr != nil {
			t.Fatal(encErr)
		}
		if dropPacketIdx >= 0 && len(packets) < dropPacketIdx+2 {
			t.Fatalf("expected fragmented frame with >%d packets, got %d", dropPacketIdx+1, len(packets))
		}
		for pIdx, packet := range packets {
			if pIdx == dropPacketIdx {
				continue
			}
			packet.Timestamp = 90_000 + uint32(idx)*syntheticFrameTicks
			if err := stream.WritePacketRTP(media, packet); err != nil {
				t.Fatal(err)
			}
		}
	}

	writeUnit(0, [][]byte{idr1}, -1)
	writeUnit(1, [][]byte{nonIDR1}, -1)
	writeUnit(2, [][]byte{bigNonIDR}, 1) // drop 2nd FU-A fragment; 3rd & 4th still arrive
	writeUnit(3, [][]byte{nonIDRSkipped}, -1)
	writeUnit(4, [][]byte{idr2}, -1)
	writeUnit(5, [][]byte{nonIDRResumed}, -1)

	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	var chunks []*cameraRelayChunk
	for len(chunks) < 4 {
		chunk, recvErr := receiver.Recv(ctx)
		if recvErr != nil {
			t.Fatalf("chunk %d: %v", len(chunks), recvErr)
		}
		chunks = append(chunks, chunk)
	}

	if !chunks[0].Keyframe || !bytes.Equal(chunks[0].Payload, wantIDR1) {
		t.Fatalf("chunk 0: keyframe=%t payload=%x, want %x", chunks[0].Keyframe, chunks[0].Payload, wantIDR1)
	}
	if chunks[1].Keyframe || !bytes.Equal(chunks[1].Payload, wantNonIDR1) {
		t.Fatalf("chunk 1: keyframe=%t payload=%x, want %x", chunks[1].Keyframe, chunks[1].Payload, wantNonIDR1)
	}
	if !chunks[2].Keyframe || !bytes.Equal(chunks[2].Payload, wantIDR2) {
		t.Fatalf("chunk 2 (post-loss resync): keyframe=%t payload=%x, want %x", chunks[2].Keyframe, chunks[2].Payload, wantIDR2)
	}
	if chunks[3].Keyframe || !bytes.Equal(chunks[3].Payload, wantNonIDRResumed) {
		t.Fatalf("chunk 3: keyframe=%t payload=%x, want %x", chunks[3].Keyframe, chunks[3].Payload, wantNonIDRResumed)
	}
}

// A fatal media decode error triggered inside gortsplib's OnPacketRTP callback
// must never self-deadlock stream.Close(). The failed session must finish
// tearing down and unregister its source so a subsequent relay open for the
// same (camera_source_id, stream_profile_id) succeeds cleanly.
func TestRTSPCameraRelayDecodeFailureUnregistersSourceWithoutDeadlock(t *testing.T) {
	t.Parallel()

	sps := []byte{0x67, 0x42, 0xc0, 0x1e, 0xda, 0x02}
	pps := []byte{0x68, 0xce, 0x3c, 0x80}
	idr := []byte{0x65, 0x88, 0x84, 0x21, 0xa0}

	server, handler, url := startSyntheticCameraRTSP(t, false)
	media := &description.Media{
		Type:    description.MediaTypeVideo,
		Formats: []format.Format{&format.H264{PayloadTyp: 96, PacketizationMode: 1, SPS: sps, PPS: pps}},
	}
	stream := &gortsplib.ServerStream{Server: server, Desc: &description.Session{Medias: []*description.Media{media}}}
	if err := stream.Initialize(); err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	handler.mu.Lock()
	handler.stream = stream
	handler.mu.Unlock()

	gateway := newFakeCameraRelayGateway()
	manager := newCameraRelayManager(gateway, createTestLogger())

	spec1 := cameraRelaySessionSpec{
		RelaySessionID:  "relay-deadlock-1",
		AgentID:         "agent-1",
		CameraSourceID:  "camera-1",
		StreamProfileID: "sub",
		LeaseToken:      "lease-1",
		SourceURL:       url,
		RTSPTransport:   "tcp",
	}
	if _, err := manager.Start(context.Background(), spec1); err != nil {
		t.Fatalf("start first relay: %v", err)
	}

	encoder := &rtph264.Encoder{PayloadType: 96, PacketizationMode: 1}
	if err := encoder.Init(); err != nil {
		t.Fatal(err)
	}
	packets, err := encoder.Encode([][]byte{idr})
	if err != nil {
		t.Fatal(err)
	}
	var seq uint16
	for _, p := range packets {
		p.Timestamp = 90_000
		seq = p.SequenceNumber
		if err := stream.WritePacketRTP(media, p); err != nil {
			t.Fatal(err)
		}
	}

	// Send a malformed STAP-A packet (type 24 with truncated length) to force a
	// non-recoverable decode error synchronously inside OnPacketRTP.
	badPacket := &rtp.Packet{
		Header: rtp.Header{
			Version:        2,
			PayloadType:    96,
			SequenceNumber: seq + 1,
			Timestamp:      90_000 + syntheticFrameTicks,
			SSRC:           packets[0].SSRC,
		},
		Payload: []byte{byte(codech264.NALUTypeSTAPA), 0x00},
	}
	if err := stream.WritePacketRTP(media, badPacket); err != nil {
		t.Fatal(err)
	}

	select {
	case <-gateway.closeNotifyCh:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for failed relay close")
	}

	// Wait briefly for runSession's defer unregisterSession to complete after
	// closeUpstream; if fail() deadlocked client.Close(), Start below would
	// fail forever with errCameraRelaySourceActive.
	deadline := time.Now().Add(5 * time.Second)
	for {
		manager.mu.Lock()
		_, stillActive := manager.sources[cameraRelaySourceKey{cameraSourceID: "camera-1", streamProfileID: "sub"}]
		manager.mu.Unlock()
		if !stillActive {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("source registration leaked after media decode failure (Close deadlocked)")
		}
		time.Sleep(10 * time.Millisecond)
	}

	spec2 := spec1
	spec2.RelaySessionID = "relay-deadlock-2"
	spec2.LeaseToken = "lease-2"
	if _, err := manager.Start(context.Background(), spec2); err != nil {
		t.Fatalf("restart relay after media decode failure: %v", err)
	}
	if err := manager.Stop(context.Background(), cameraRelayStopPayload{RelaySessionID: spec2.RelaySessionID, Reason: "test done"}); err != nil {
		t.Fatalf("stop restarted relay: %v", err)
	}
}
