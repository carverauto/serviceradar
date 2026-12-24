package agent

import (
	"context"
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
