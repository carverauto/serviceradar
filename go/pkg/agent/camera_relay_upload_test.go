package agent

import (
	"context"
	"errors"
	"slices"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/proto"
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
