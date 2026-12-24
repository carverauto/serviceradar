package agent

import (
	"slices"
	"testing"
)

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
