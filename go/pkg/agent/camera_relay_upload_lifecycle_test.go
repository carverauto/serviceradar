package agent

import (
	"context"
	"errors"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	codech264 "github.com/bluenviron/mediacommon/v2/pkg/codecs/h264"
	"github.com/carverauto/serviceradar/proto"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

var (
	errSyntheticSourceDrop   = errors.New("synthetic source drop")
	errSyntheticUploadFailed = errors.New("synthetic upload failed")
)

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
	gateway.uploadErr = errSyntheticUploadFailed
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
	// At most cameraRelayMaxUploadChunks drained by media.next() into the
	// failing upload + cameraRelayMaxUploadChunks refilled channel slots +
	// 1 read in hand racing cancellation.
	if maxAllowed := uint64(2*cameraRelayMaxUploadChunks + 1); totalRecvs > maxAllowed {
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
