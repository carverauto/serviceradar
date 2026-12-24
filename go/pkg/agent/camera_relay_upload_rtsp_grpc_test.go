package agent

import (
	"bytes"
	"context"
	"errors"
	"io"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/bluenviron/gortsplib/v5"
	"github.com/bluenviron/gortsplib/v5/pkg/description"
	"github.com/bluenviron/gortsplib/v5/pkg/format"
	"github.com/bluenviron/gortsplib/v5/pkg/format/rtph264"
	codech264 "github.com/bluenviron/mediacommon/v2/pkg/codecs/h264"
	"github.com/carverauto/serviceradar/proto"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	"google.golang.org/grpc"
)

type digestNotifySink struct {
	mu      sync.Mutex
	auCount int
	notify  chan int
}

func (s *digestNotifySink) MediaDigestSubscribed() bool { return true }

func (s *digestNotifySink) PublishMediaDigest(entry *addonpb.MediaDigestEntry) {
	if entry.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT {
		return
	}
	s.mu.Lock()
	s.auCount++
	count := s.auCount
	s.mu.Unlock()
	s.notify <- count
}

func (s *digestNotifySink) waitForCount(t *testing.T, target int) {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		s.mu.Lock()
		current := s.auCount
		s.mu.Unlock()
		if current >= target {
			return
		}
		select {
		case count := <-s.notify:
			if count >= target {
				return
			}
		case <-deadline:
			t.Fatalf("timed out waiting for %d access units (got %d)", target, current)
		}
	}
}

type pacedCameraMediaGRPCServer struct {
	proto.UnimplementedCameraMediaServiceServer

	holdNext    atomic.Bool
	inFlight    atomic.Int32
	maxInFlight atomic.Int32
	held        chan []uint64
	release     chan struct{}
	uploads     chan []*proto.MediaChunk
	closed      chan *proto.CloseRelaySessionRequest
}

func (s *pacedCameraMediaGRPCServer) OpenRelaySession(_ context.Context, req *proto.OpenRelaySessionRequest) (*proto.OpenRelaySessionResponse, error) {
	return &proto.OpenRelaySessionResponse{
		Accepted:      true,
		MediaIngestId: "media-live-" + req.GetRelaySessionId(),
	}, nil
}

func (s *pacedCameraMediaGRPCServer) UploadMedia(stream grpc.ClientStreamingServer[proto.MediaChunk, proto.UploadMediaResponse]) error {
	cur := s.inFlight.Add(1)
	for {
		prev := s.maxInFlight.Load()
		if cur <= prev || s.maxInFlight.CompareAndSwap(prev, cur) {
			break
		}
	}
	defer s.inFlight.Add(-1)

	var batch []*proto.MediaChunk
	var seq uint64
	for {
		chunk, err := stream.Recv()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
		batch = append(batch, chunk)
		seq = chunk.GetSequence()
	}

	if s.holdNext.CompareAndSwap(true, false) {
		seqs := make([]uint64, 0, len(batch))
		for _, chunk := range batch {
			seqs = append(seqs, chunk.GetSequence())
		}
		select {
		case s.held <- seqs:
		case <-stream.Context().Done():
			return stream.Context().Err()
		}
		select {
		case <-s.release:
		case <-stream.Context().Done():
			return stream.Context().Err()
		}
	}

	select {
	case s.uploads <- batch:
	case <-stream.Context().Done():
		return stream.Context().Err()
	}
	return stream.SendAndClose(&proto.UploadMediaResponse{Received: true, LastSequence: seq})
}

func (s *pacedCameraMediaGRPCServer) Heartbeat(context.Context, *proto.RelayHeartbeat) (*proto.RelayHeartbeatAck, error) {
	return &proto.RelayHeartbeatAck{Accepted: true}, nil
}

func (s *pacedCameraMediaGRPCServer) CloseRelaySession(_ context.Context, req *proto.CloseRelaySessionRequest) (*proto.CloseRelaySessionResponse, error) {
	s.closed <- req
	return &proto.CloseRelaySessionResponse{Closed: true}, nil
}

type liveRTSPToGRPCHarness struct {
	rtspStream *gortsplib.ServerStream
	media      *description.Media
	encoder    *rtph264.Encoder
	rtspConn   *gortsplib.ServerConn
	grpcServer *pacedCameraMediaGRPCServer
	digestSink *digestNotifySink
	frameIndex uint32
}

func startLiveRTSPToGRPCHarness(t *testing.T, sps, pps []byte) *liveRTSPToGRPCHarness {
	t.Helper()

	server, handler, rtspURL := startSyntheticCameraRTSP(t)
	media := &description.Media{
		Type:    description.MediaTypeVideo,
		Formats: []format.Format{&format.H264{PayloadTyp: 96, PacketizationMode: 1, SPS: sps, PPS: pps}},
	}
	rtspStream := &gortsplib.ServerStream{Server: server, Desc: &description.Session{Medias: []*description.Media{media}}}
	if err := rtspStream.Initialize(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(rtspStream.Close)
	handler.mu.Lock()
	handler.stream = rtspStream
	handler.mu.Unlock()

	encoder := &rtph264.Encoder{PayloadType: 96, PacketizationMode: 1}
	if err := encoder.Init(); err != nil {
		t.Fatal(err)
	}

	grpcServer := &pacedCameraMediaGRPCServer{
		held:    make(chan []uint64, 4),
		release: make(chan struct{}, 4),
		uploads: make(chan []*proto.MediaChunk, 64),
		closed:  make(chan *proto.CloseRelaySessionRequest, 2),
	}
	gateway, _, _ := newCameraRelayRPCClient(t, grpcServer)
	digestSink := &digestNotifySink{notify: make(chan int, 64)}
	manager := newCameraRelayManager(gateway, createTestLogger())
	manager.digests = digestSink

	if _, err := manager.Start(context.Background(), cameraRelaySessionSpec{
		RelaySessionID:  "relay-live-rtsp-grpc",
		AgentID:         "agent-synthetic-live",
		CameraSourceID:  "camera-synthetic-live",
		StreamProfileID: "main",
		LeaseToken:      "lease-synthetic-live",
		SourceURL:       rtspURL,
		RTSPTransport:   "tcp",
	}); err != nil {
		t.Fatalf("Start: %v", err)
	}

	var rtspConn *gortsplib.ServerConn
	select {
	case rtspConn = <-handler.connections:
	case <-time.After(5 * time.Second):
		t.Fatal("RTSP camera never saw agent connection")
	}

	return &liveRTSPToGRPCHarness{
		rtspStream: rtspStream,
		media:      media,
		encoder:    encoder,
		rtspConn:   rtspConn,
		grpcServer: grpcServer,
		digestSink: digestSink,
	}
}

func (h *liveRTSPToGRPCHarness) emitFrame(t *testing.T, unit [][]byte) {
	t.Helper()

	packets, encErr := h.encoder.Encode(unit)
	if encErr != nil {
		t.Fatal(encErr)
	}
	ts := 90_000 + h.frameIndex*syntheticFrameTicks
	h.frameIndex++
	for _, packet := range packets {
		packet.Timestamp = ts
		if err := h.rtspStream.WritePacketRTP(h.media, packet); err != nil {
			t.Fatal(err)
		}
	}
}

func (h *liveRTSPToGRPCHarness) nextUpload(t *testing.T) []*proto.MediaChunk {
	t.Helper()

	select {
	case batch := <-h.grpcServer.uploads:
		return batch
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for gRPC UploadMedia RPC")
		return nil
	}
}

func (h *liveRTSPToGRPCHarness) holdFrame(t *testing.T, unit [][]byte, wantSeq uint64) {
	t.Helper()

	h.grpcServer.holdNext.Store(true)
	h.emitFrame(t, unit)
	select {
	case held := <-h.grpcServer.held:
		if !slices.Equal(held, []uint64{wantSeq}) {
			t.Fatalf("held upload = %v, want [%d]", held, wantSeq)
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("gRPC UploadMedia [%d] was not held", wantSeq)
	}
}

func (h *liveRTSPToGRPCHarness) waitCloseAndDrainUploads(t *testing.T) (*proto.CloseRelaySessionRequest, []uint64) {
	t.Helper()

	var closeReq *proto.CloseRelaySessionRequest
	select {
	case closeReq = <-h.grpcServer.closed:
	case <-time.After(5 * time.Second):
		t.Fatal("CloseRelaySession was not sent after RTSP camera disconnect")
	}

	var seqs []uint64
	for draining := true; draining; {
		select {
		case batch := <-h.grpcServer.uploads:
			seqs = append(seqs, mediaBatchSeqs(batch)...)
		default:
			draining = false
		}
	}
	return closeReq, seqs
}

func mediaBatchSeqs(batch []*proto.MediaChunk) []uint64 {
	seqs := make([]uint64, 0, len(batch))
	for _, chunk := range batch {
		seqs = append(seqs, chunk.GetSequence())
	}
	return seqs
}

// TestCameraRelayLiveRTSPToGRPCUploadsPerFrameAndCoalescesUnderBackpressure
// drives the full production RTSP receiver -> cameraRelayManager ->
// agentgateway.GatewayClient -> gRPC CameraMediaService pipeline over loopback
// TCP sockets with invented H264 frames. It proves:
//  1. Fast gateway: keyframe and every subsequent non-keyframe leave in 1-chunk
//     UploadMedia RPCs immediately without waiting for 8 frames.
//  2. Slow gateway: frames arriving during an in-flight RPC coalesce up to 8
//     chunks per RPC with at most 1 RPC in flight, then shrink back to 1-chunk
//     RPCs once caught up.
//  3. Mid-stream RTSP disconnect: partial (<8) buffered frames are still
//     uploaded over gRPC before CloseRelaySession is sent.
func TestCameraRelayLiveRTSPToGRPCUploadsPerFrameAndCoalescesUnderBackpressure(t *testing.T) {
	t.Setenv("SR_ALLOW_INSECURE", "true")

	sps := []byte{0x67, 0x42, 0xc0, 0x1e, 0xda, 0x02}
	pps := []byte{0x68, 0xce, 0x3c, 0x80}
	idr := []byte{0x65, 0x88, 0x84, 0x21, 0xa0}
	wantIDR, err := codech264.AnnexB{sps, pps, idr}.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	nonIDR := func(n byte) [][]byte { return [][]byte{{0x41, 0x9a, 0x02, n}} }

	h := startLiveRTSPToGRPCHarness(t, sps, pps)

	// Phase 1: Fast gateway -- keyframe and 3 consecutive non-keyframes must each
	// arrive in their own 1-chunk UploadMedia RPC before the next frame is sent.
	h.emitFrame(t, [][]byte{idr})
	firstBatch := h.nextUpload(t)
	if got := mediaBatchSeqs(firstBatch); !slices.Equal(got, []uint64{1}) || !firstBatch[0].GetKeyframe() || !bytes.Equal(firstBatch[0].GetPayload(), wantIDR) {
		t.Fatalf("phase 1 keyframe upload = seqs %v keyframe=%v, want [1] keyframe", got, firstBatch[0].GetKeyframe())
	}
	fastBatchSizes := make([]int, 0, 4)
	fastBatchSizes = append(fastBatchSizes, len(firstBatch))
	for seq := uint64(2); seq <= 4; seq++ {
		h.emitFrame(t, nonIDR(byte(seq)))
		batch := h.nextUpload(t)
		if got := mediaBatchSeqs(batch); !slices.Equal(got, []uint64{seq}) || batch[0].GetKeyframe() {
			t.Fatalf("phase 1 non-keyframe %d upload = seqs %v keyframe=%v, want [%d] non-keyframe", seq, got, batch[0].GetKeyframe(), seq)
		}
		fastBatchSizes = append(fastBatchSizes, len(batch))
	}

	// Phase 2: Slow gateway -- hold upload [5] in flight, send 10 RTSP frames
	// (6..15), verify coalescing caps at 8 ([6..13]) with max 1 RPC in flight,
	// drain [14..15], and confirm frame 16 returns to a 1-chunk upload.
	h.holdFrame(t, nonIDR(5), 5)

	for seq := uint64(6); seq <= 15; seq++ {
		h.emitFrame(t, nonIDR(byte(seq)))
	}
	// Digest 14 proves frames 6..13 fill the 8-chunk buffer and frame 14 is queued behind it.
	h.digestSink.waitForCount(t, 14)
	if got := h.grpcServer.inFlight.Load(); got != 1 {
		t.Fatalf("in-flight gRPC uploads during hold = %d, want 1", got)
	}
	h.grpcServer.release <- struct{}{}

	if got := mediaBatchSeqs(h.nextUpload(t)); !slices.Equal(got, []uint64{5}) {
		t.Fatalf("released upload = %v, want [5]", got)
	}
	coalesced := h.nextUpload(t)
	if got, want := mediaBatchSeqs(coalesced), []uint64{6, 7, 8, 9, 10, 11, 12, 13}; !slices.Equal(got, want) {
		t.Fatalf("coalesced upload = %v, want %v", got, want)
	}
	slowBatchSizes := []int{len(coalesced)}
	var remaining []uint64
	for len(remaining) < 2 {
		batch := h.nextUpload(t)
		if len(batch) > cameraRelayMaxUploadChunks {
			t.Fatalf("upload batch exceeded max (%d > %d)", len(batch), cameraRelayMaxUploadChunks)
		}
		slowBatchSizes = append(slowBatchSizes, len(batch))
		remaining = append(remaining, mediaBatchSeqs(batch)...)
	}
	if want := []uint64{14, 15}; !slices.Equal(remaining, want) {
		t.Fatalf("post-coalesce remaining sequences = %v, want %v", remaining, want)
	}

	// Gateway caught up: next frame returns immediately to a 1-chunk upload.
	h.emitFrame(t, nonIDR(16))
	recovered := h.nextUpload(t)
	if got := mediaBatchSeqs(recovered); !slices.Equal(got, []uint64{16}) {
		t.Fatalf("recovered upload = %v, want [16]", got)
	}

	// Phase 3: Mid-stream RTSP disconnect after 2 buffered frames (<8) must
	// upload frames 18 and 19 over gRPC before CloseRelaySession is called.
	h.holdFrame(t, nonIDR(17), 17)
	h.emitFrame(t, nonIDR(18))
	h.emitFrame(t, nonIDR(19))
	h.digestSink.waitForCount(t, 19)

	// Disconnect the live RTSP camera TCP socket mid-stream, then release upload 17.
	h.rtspConn.Close()
	h.grpcServer.release <- struct{}{}

	closeReq, phase3Seqs := h.waitCloseAndDrainUploads(t)
	if want := []uint64{17, 18, 19}; !slices.Equal(phase3Seqs, want) {
		t.Fatalf("phase 3 uploaded sequences before close = %v, want %v", phase3Seqs, want)
	}
	if reason := closeReq.GetReason(); reason != "camera relay source EOF" && reason != cameraRelayReasonSourceFailed {
		t.Fatalf("close reason after RTSP disconnect = %q, want source EOF or source failed", reason)
	}
	if got := h.grpcServer.maxInFlight.Load(); got != 1 {
		t.Fatalf("max concurrent in-flight gRPC UploadMedia RPCs = %d, want 1", got)
	}

	t.Logf("live RTSP->gRPC verified: fast_batches=%v slow_batches=%v recovered_batch=%d phase3_flushed=%v max_in_flight=%d close_reason=%q",
		fastBatchSizes, slowBatchSizes, len(recovered), phase3Seqs, h.grpcServer.maxInFlight.Load(), closeReq.GetReason())
}
