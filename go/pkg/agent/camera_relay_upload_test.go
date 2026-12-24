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

var (
	errSyntheticSourceDrop    = errors.New("synthetic source drop")
	errSyntheticUploadFailed  = errors.New("synthetic upload failed")
	errSyntheticUploadFailure = errors.New("synthetic upload failure")
)

// liveCameraRelayStream delivers a frame only when the test sends one.
type liveCameraRelayStream struct {
	frames chan *cameraRelayChunk
}

func (s *liveCameraRelayStream) Recv(ctx context.Context) (*cameraRelayChunk, error) {
	select {
	case chunk := <-s.frames:
		return chunk, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (s *liveCameraRelayStream) Close() error { return nil }

// send returns once the relay has taken the frame, which also means it has
// queued the frame before.
func (s *liveCameraRelayStream) send(t *testing.T, sequence uint64) {
	t.Helper()
	select {
	case s.frames <- &cameraRelayChunk{TrackID: "video", Payload: []byte("invented-frame"), Sequence: sequence}:
	case <-time.After(5 * time.Second):
		t.Fatalf("relay did not take frame %d", sequence)
	}
}

// steppedUploadGateway announces each upload and holds it until released.
type steppedUploadGateway struct {
	*fakeCameraRelayGateway

	started chan []uint64
	release chan struct{}
}

func (g *steppedUploadGateway) UploadMedia(ctx context.Context, chunks []*proto.MediaChunk) (*proto.UploadMediaResponse, error) {
	sequences := make([]uint64, 0, len(chunks))
	for _, chunk := range chunks {
		sequences = append(sequences, chunk.GetSequence())
	}
	select {
	case g.started <- sequences:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	select {
	case <-g.release:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	return g.fakeCameraRelayGateway.UploadMedia(ctx, chunks)
}

func (g *steppedUploadGateway) nextUpload(t *testing.T) []uint64 {
	t.Helper()
	select {
	case sequences := <-g.started:
		return sequences
	case <-time.After(5 * time.Second):
		t.Fatal("no upload started")
		return nil
	}
}

func startLiveRelay(t *testing.T) (*liveCameraRelayStream, *steppedUploadGateway) {
	t.Helper()

	stream := &liveCameraRelayStream{frames: make(chan *cameraRelayChunk)}
	gateway := &steppedUploadGateway{
		fakeCameraRelayGateway: newFakeCameraRelayGateway(),
		started:                make(chan []uint64),
		release:                make(chan struct{}),
	}
	manager := newCameraRelayManager(gateway, createTestLogger())
	manager.sourceFactory = func(cameraRelaySessionSpec) (cameraRelayChunkStream, error) { return stream, nil }

	const relaySessionID = "relay-live"
	if _, err := manager.Start(context.Background(), cameraRelaySessionSpec{
		RelaySessionID:  relaySessionID,
		AgentID:         "agent-1",
		CameraSourceID:  "camera-1",
		StreamProfileID: "main",
		LeaseToken:      "lease-1",
	}); err != nil {
		t.Fatalf("Start returned error: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := manager.Stop(ctx, cameraRelayStopPayload{RelaySessionID: relaySessionID, Reason: "test ended"}); err != nil {
			t.Errorf("Stop returned error: %v", err)
		}
	})
	return stream, gateway
}

// Each frame is sent only after the previous upload has finished, so a relay
// that waits for more frames never uploads it.
func TestCameraRelayUploadsEachFrameWithoutWaitingForTheNext(t *testing.T) {
	t.Parallel()
	stream, gateway := startLiveRelay(t)

	for sequence := uint64(1); sequence <= 3; sequence++ {
		stream.send(t, sequence)
		if got := gateway.nextUpload(t); !slices.Equal(got, []uint64{sequence}) {
			t.Fatalf("upload = %v, want only frame %d", got, sequence)
		}
		gateway.release <- struct{}{}
	}
}

func TestCameraRelayFramesThatArriveDuringAnUploadShareTheNextOne(t *testing.T) {
	t.Parallel()
	stream, gateway := startLiveRelay(t)

	stream.send(t, 1)
	gateway.nextUpload(t)
	const last = cameraRelayMaxUploadChunks + 2
	for sequence := uint64(2); sequence <= last; sequence++ {
		stream.send(t, sequence)
	}
	gateway.release <- struct{}{}

	if got, want := gateway.nextUpload(t), []uint64{2, 3, 4, 5, 6, 7, 8, 9}; !slices.Equal(got, want) {
		t.Fatalf("second upload = %v, want %v", got, want)
	}
}

// bufferedCameraRelayStream always has a frame ready, as a source does that
// keeps returning what it buffered after the relay has been cancelled. When
// cancelOnRecv is set, the relay is cancelled while the frame is being read.
type bufferedCameraRelayStream struct {
	cancelOnRecv context.CancelFunc
	recvs        int
}

func (s *bufferedCameraRelayStream) Recv(context.Context) (*cameraRelayChunk, error) {
	s.recvs++
	if s.cancelOnRecv != nil {
		s.cancelOnRecv()
	}
	return &cameraRelayChunk{TrackID: "video", Payload: []byte{0, 0, 1, 0x65, 0x88}, Codec: "h264", PayloadFormat: "rtp"}, nil
}

func (s *bufferedCameraRelayStream) Close() error { return nil }

// A cancelled relay must not take or digest frames it will never upload, even
// when the source would still hand them over.
func TestCameraRelayReceiverTakesNoFrameAfterCancellation(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name      string
		cancelled func(context.CancelFunc) *bufferedCameraRelayStream
		wantRecvs int
	}{
		{
			name: "cancelled before the read",
			cancelled: func(cancel context.CancelFunc) *bufferedCameraRelayStream {
				cancel()
				return &bufferedCameraRelayStream{}
			},
			wantRecvs: 0,
		},
		{
			name: "cancelled during the read",
			cancelled: func(cancel context.CancelFunc) *bufferedCameraRelayStream {
				return &bufferedCameraRelayStream{cancelOnRecv: cancel}
			},
			wantRecvs: 1,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			sink := &recordingDigestSink{subscribed: true}
			manager := newCameraRelayManager(newFakeCameraRelayGateway(), createTestLogger())
			manager.digests = sink

			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			stream := tc.cancelled(cancel)

			media := manager.receiveMedia(ctx, cameraRelaySessionSpec{RelaySessionID: "relay-cancelled"}, stream)
			batch, open := media.next()

			if open || len(batch) != 0 {
				t.Fatalf("next = %d chunks, open %v; want none from a closed source", len(batch), open)
			}
			if !errors.Is(media.err, context.Canceled) {
				t.Fatalf("source error = %v, want context.Canceled", media.err)
			}
			if stream.recvs != tc.wantRecvs {
				t.Fatalf("source read %d times, want %d", stream.recvs, tc.wantRecvs)
			}
			sink.mu.Lock()
			defer sink.mu.Unlock()
			if len(sink.entries) != 0 {
				t.Fatalf("published %d digests after cancellation, want none", len(sink.entries))
			}
		})
	}
}

// TestCameraRelayCoalescesCappedAtEightAndDrainsExcess verifies that while one
// upload is held open, frames fill the 8-chunk buffer, no second upload runs
// concurrently, the next upload carries at most 8 chunks, and excess frames
// follow in order without loss.
func TestCameraRelayCoalescesCappedAtEightAndDrainsExcess(t *testing.T) {
	t.Parallel()
	stream, gateway := startLiveRelay(t)

	stream.send(t, 1)
	if got := gateway.nextUpload(t); !slices.Equal(got, []uint64{1}) {
		t.Fatalf("first upload = %v, want [1]", got)
	}

	const total = cameraRelayMaxUploadChunks + 2
	for sequence := uint64(2); sequence <= total; sequence++ {
		stream.send(t, sequence)
	}

	// Upload 1 is still in flight; no second upload may start concurrently.
	select {
	case extra := <-gateway.started:
		t.Fatalf("second upload %v started while first upload was still in flight", extra)
	default:
	}

	gateway.release <- struct{}{}
	if got, want := gateway.nextUpload(t), []uint64{2, 3, 4, 5, 6, 7, 8, 9}; !slices.Equal(got, want) {
		t.Fatalf("second upload = %v, want %v", got, want)
	}

	// Frame 10 was held behind the full 8-slot channel; sending frame 11 now
	// proves the reader unblocked once the channel drained.
	stream.send(t, total+1)
	gateway.release <- struct{}{}

	var tail []uint64
	for len(tail) < 2 {
		batch := gateway.nextUpload(t)
		tail = append(tail, batch...)
		gateway.release <- struct{}{}
	}
	if want := []uint64{10, 11}; !slices.Equal(tail, want) {
		t.Fatalf("remaining uploads = %v, want %v", tail, want)
	}
}

type failingAfterChunksStream struct {
	chunks       []*cameraRelayChunk
	err          error
	index        int
	allowTail    chan struct{}
	errorEmitted chan struct{}
}

func (s *failingAfterChunksStream) Recv(ctx context.Context) (*cameraRelayChunk, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if s.index == 1 && s.allowTail != nil {
		select {
		case <-s.allowTail:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	if s.index < len(s.chunks) {
		chunk := s.chunks[s.index]
		s.index++
		return chunk, nil
	}
	if s.errorEmitted != nil {
		select {
		case <-s.errorEmitted:
		default:
			close(s.errorEmitted)
		}
	}
	return nil, s.err
}

func (s *failingAfterChunksStream) Close() error { return nil }

// When the source fails mid-stream after delivering fewer than 8 chunks, those
// already-received chunks must still be uploaded before the session closes
// with the source failure.
func TestCameraRelayUploadsReceivedChunksBeforeSourceFailure(t *testing.T) {
	t.Parallel()

	stream := &failingAfterChunksStream{
		chunks: []*cameraRelayChunk{
			{TrackID: "video", Payload: []byte("invented-1"), Sequence: 1, Codec: "h264", PayloadFormat: "annexb"},
			{TrackID: "video", Payload: []byte("invented-2"), Sequence: 2, Codec: "h264", PayloadFormat: "annexb"},
			{TrackID: "video", Payload: []byte("invented-3"), Sequence: 3, Codec: "h264", PayloadFormat: "annexb"},
		},
		err:          errSyntheticSourceDrop,
		allowTail:    make(chan struct{}),
		errorEmitted: make(chan struct{}),
	}
	gateway := &steppedUploadGateway{
		fakeCameraRelayGateway: newFakeCameraRelayGateway(),
		started:                make(chan []uint64, 4),
		release:                make(chan struct{}, 4),
	}
	manager := newCameraRelayManager(gateway, createTestLogger())
	manager.sourceFactory = func(cameraRelaySessionSpec) (cameraRelayChunkStream, error) { return stream, nil }

	if _, err := manager.Start(context.Background(), cameraRelaySessionSpec{
		RelaySessionID:  "relay-partial-flush",
		AgentID:         "agent-1",
		CameraSourceID:  "camera-1",
		StreamProfileID: "main",
		LeaseToken:      "lease-1",
	}); err != nil {
		t.Fatalf("Start: %v", err)
	}

	first := gateway.nextUpload(t)
	if !slices.Equal(first, []uint64{1}) {
		t.Fatalf("first upload = %v, want [1]", first)
	}
	// Let the reader take frames 2 and 3 and observe the source failure while
	// upload 1 is still in flight, then release uploads.
	close(stream.allowTail)
	select {
	case <-stream.errorEmitted:
	case <-time.After(5 * time.Second):
		t.Fatal("reader did not reach source failure")
	}
	gateway.release <- struct{}{}

	second := gateway.nextUpload(t)
	if !slices.Equal(second, []uint64{2, 3}) {
		t.Fatalf("partial flush upload = %v, want [2 3]", second)
	}
	gateway.release <- struct{}{}

	select {
	case <-gateway.closeNotifyCh:
	case <-time.After(5 * time.Second):
		t.Fatal("relay did not close after source failure")
	}

	gateway.mu.Lock()
	defer gateway.mu.Unlock()
	if got, want := gateway.uploadedSequences(), []uint64{1, 2, 3}; !slices.Equal(got, want) {
		t.Fatalf("uploaded sequences = %v, want %v", got, want)
	}
	if len(gateway.closeRequests) != 1 {
		t.Fatalf("expected 1 close request, got %d", len(gateway.closeRequests))
	}
	if got := gateway.closeRequests[0].GetReason(); got != cameraRelayReasonSourceFailed {
		t.Fatalf("close reason = %q, want %q", got, cameraRelayReasonSourceFailed)
	}
	if got := gateway.closeRequests[0].GetFailureReason(); got == "" {
		t.Fatal("expected non-empty failure_reason for source failure")
	}
}

// trackedCloseCameraRelayStream gates Recv exit after cancellation so a test
// can assert Close is never invoked until the reader goroutine has exited.
type trackedCloseCameraRelayStream struct {
	sentFirst         atomic.Bool
	inRecv            atomic.Int32
	enteredWaitRecv   chan struct{}
	recvSawCancel     chan struct{}
	allowRecvReturn   chan struct{}
	closeCalled       atomic.Bool
	closedWhileInRecv atomic.Bool
	closeNotify       chan struct{}
}

func (s *trackedCloseCameraRelayStream) Recv(ctx context.Context) (*cameraRelayChunk, error) {
	s.inRecv.Add(1)
	defer s.inRecv.Add(-1)

	if s.sentFirst.CompareAndSwap(false, true) {
		return &cameraRelayChunk{
			TrackID: "video", Payload: []byte("invented-1"), Sequence: 1, Codec: "h264", PayloadFormat: "annexb",
		}, nil
	}
	close(s.enteredWaitRecv)
	<-ctx.Done()
	close(s.recvSawCancel)
	<-s.allowRecvReturn
	return nil, ctx.Err()
}

func (s *trackedCloseCameraRelayStream) Close() error {
	if s.inRecv.Load() != 0 {
		s.closedWhileInRecv.Store(true)
	}
	s.closeCalled.Store(true)
	close(s.closeNotify)
	return nil
}

type waitBeforeUploadReturnGateway struct {
	*fakeCameraRelayGateway
	waitCh <-chan struct{}
}

func (g *waitBeforeUploadReturnGateway) UploadMedia(ctx context.Context, chunks []*proto.MediaChunk) (*proto.UploadMediaResponse, error) {
	if g.waitCh != nil {
		select {
		case <-g.waitCh:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	return g.fakeCameraRelayGateway.UploadMedia(ctx, chunks)
}

// The relay must wait for its background reader goroutine to exit before
// closing the source across upload failure, gateway drain, and operator Stop.
func TestCameraRelayWaitsForReaderBeforeClosingSource(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name          string
		uploadErr     error
		uploadMessage string
		operatorStop  bool
	}{
		{name: "upload failure", uploadErr: errSyntheticUploadFailed},
		{name: "gateway drain", uploadMessage: "media chunks accepted during relay drain"},
		{name: "operator stop", operatorStop: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			stream := &trackedCloseCameraRelayStream{
				enteredWaitRecv: make(chan struct{}),
				recvSawCancel:   make(chan struct{}),
				allowRecvReturn: make(chan struct{}),
				closeNotify:     make(chan struct{}),
			}
			baseGateway := newFakeCameraRelayGateway()
			baseGateway.uploadErr = tc.uploadErr
			baseGateway.uploadMessage = tc.uploadMessage
			var gateway cameraRelayGateway = baseGateway
			if !tc.operatorStop {
				gateway = &waitBeforeUploadReturnGateway{
					fakeCameraRelayGateway: baseGateway,
					waitCh:                 stream.enteredWaitRecv,
				}
			}
			manager := newCameraRelayManager(gateway, createTestLogger())
			manager.sourceFactory = func(cameraRelaySessionSpec) (cameraRelayChunkStream, error) { return stream, nil }

			sessionID := "relay-wait-reader-" + tc.name
			if _, err := manager.Start(context.Background(), cameraRelaySessionSpec{
				RelaySessionID:  sessionID,
				AgentID:         "agent-1",
				CameraSourceID:  "camera-1",
				StreamProfileID: "main",
				LeaseToken:      "lease-1",
			}); err != nil {
				t.Fatalf("Start: %v", err)
			}

			var stopDone chan error
			if tc.operatorStop {
				select {
				case <-stream.enteredWaitRecv:
				case <-time.After(5 * time.Second):
					t.Fatal("reader did not enter blocking Recv before Stop")
				}
				stopDone = make(chan error, 1)
				go func() {
					stopCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
					defer cancel()
					stopDone <- manager.Stop(stopCtx, cameraRelayStopPayload{RelaySessionID: sessionID, Reason: "operator stop"})
				}()
			}

			select {
			case <-stream.recvSawCancel:
			case <-time.After(5 * time.Second):
				t.Fatal("reader never observed cancellation")
			}

			if stream.closeCalled.Load() {
				t.Fatal("source Close was called while reader Recv was still running")
			}
			close(stream.allowRecvReturn)

			select {
			case <-stream.closeNotify:
			case <-time.After(5 * time.Second):
				t.Fatal("source Close was not called after reader exited")
			}
			if stream.closedWhileInRecv.Load() {
				t.Fatal("source Close overlapped with an active Recv call")
			}
			if stopDone != nil {
				if err := <-stopDone; err != nil {
					t.Fatalf("Stop: %v", err)
				}
			}
		})
	}
}

// infiniteBufferedCameraRelayStream models a source like rtspCameraRelayStream
// whose Recv immediately hands out buffered frames even after cancellation.
type infiniteBufferedCameraRelayStream struct {
	mu              sync.Mutex
	seq             uint64
	cancelledSeqs   []uint64
	closed          atomic.Bool
	recvsAfterClose atomic.Int32
	closeNotify     chan struct{}
	payload         []byte
}

func (s *infiniteBufferedCameraRelayStream) Recv(ctx context.Context) (*cameraRelayChunk, error) {
	if s.closed.Load() {
		s.recvsAfterClose.Add(1)
	}
	s.mu.Lock()
	s.seq++
	seq := s.seq
	cancelled := ctx.Err() != nil
	if cancelled {
		s.cancelledSeqs = append(s.cancelledSeqs, seq)
	}
	s.mu.Unlock()
	return &cameraRelayChunk{
		TrackID:       "video",
		Payload:       s.payload,
		Sequence:      seq,
		PTS:           int64(seq) * syntheticFrameTicks,
		PTSClockRate:  90_000,
		Keyframe:      seq == 1,
		Codec:         "h264",
		PayloadFormat: "annexb",
	}, nil
}

func (s *infiniteBufferedCameraRelayStream) Close() error {
	s.closed.Store(true)
	close(s.closeNotify)
	return nil
}

// Adversarial regression check for the post-cancellation reader guard across
// the full manager -> relayMedia -> media.close() drain path.
func TestCameraRelayUploadFailureStopsBufferedReaderAndDigests(t *testing.T) {
	t.Parallel()

	payload, err := codech264.AnnexB{{0x65, 0x88, 0x84, 0x21, 0xa0}}.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	stream := &infiniteBufferedCameraRelayStream{
		closeNotify: make(chan struct{}),
		payload:     payload,
	}
	gateway := newFakeCameraRelayGateway()
	gateway.uploadErr = errSyntheticUploadFailure
	sink := &recordingDigestSink{subscribed: true}

	manager := newCameraRelayManager(gateway, createTestLogger())
	manager.digests = sink
	manager.sourceFactory = func(cameraRelaySessionSpec) (cameraRelayChunkStream, error) { return stream, nil }

	if _, err := manager.Start(context.Background(), cameraRelaySessionSpec{
		RelaySessionID:  "relay-buffered-cancel",
		AgentID:         "agent-1",
		CameraSourceID:  "camera-1",
		StreamProfileID: "main",
		LeaseToken:      "lease-1",
	}); err != nil {
		t.Fatalf("Start: %v", err)
	}

	select {
	case <-stream.closeNotify:
	case <-time.After(5 * time.Second):
		t.Fatal("buffered source was not closed after upload failure")
	}

	if got := stream.recvsAfterClose.Load(); got != 0 {
		t.Fatalf("source Recv called %d times after Close", got)
	}

	stream.mu.Lock()
	cancelledSeqs := append([]uint64(nil), stream.cancelledSeqs...)
	totalRecvs := stream.seq
	stream.mu.Unlock()

	if len(cancelledSeqs) > 1 {
		t.Fatalf("reader kept calling Recv after cancellation (%d times: seqs %v)", len(cancelledSeqs), cancelledSeqs)
	}
	// At most 1 in-flight upload + 8 channel slots + 1 read racing cancellation.
	if maxAllowed := uint64(cameraRelayMaxUploadChunks + 2); totalRecvs > maxAllowed {
		t.Fatalf("reader read %d buffered frames before stopping, want <= %d", totalRecvs, maxAllowed)
	}

	sink.mu.Lock()
	defer sink.mu.Unlock()
	for _, entry := range sink.entries {
		if entry.GetKind() != addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT {
			continue
		}
		for _, seq := range cancelledSeqs {
			if entry.GetPts() == int64(seq)*syntheticFrameTicks {
				t.Fatalf("published ACCESS_UNIT digest for post-cancellation frame seq %d", seq)
			}
		}
	}
}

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

	server, handler, rtspURL := startSyntheticCameraRTSP(t, false)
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
