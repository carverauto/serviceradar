package verdict

import (
	"fmt"
	"time"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
)

// window is the difference between the two readings.
type window struct {
	*Evidence
	length  time.Duration
	cameras []CameraResult

	healthy, blocked int
	received, bytes  uint64
	lost             int64
	repeated         uint64
	// slowest is the fewest frames that a healthy camera delivered.
	slowest        uint64
	blockedAdvance uint64
	delay          []uint64
}

func newWindow(e *Evidence) *window {
	w := &window{
		Evidence: e,
		length:   time.Duration(e.After.Receiver.TimeUs-e.Before.Receiver.TimeUs) * time.Microsecond,
		delay:    make([]uint64, meter.BucketCount),
	}
	before := make(map[uint32]meter.Camera, len(e.Before.Receiver.Cameras))
	for _, camera := range e.Before.Receiver.Cameras {
		before[camera.Camera] = camera
	}
	for _, camera := range e.After.Receiver.Cameras {
		w.add(before[camera.Camera], camera)
	}
	return w
}

func (w *window) add(before, after meter.Camera) {
	if before.Received == 0 {
		// Not there when the window opened: count it from its first frame.
		before.Next = after.First
	}
	received := after.Received - before.Received
	repeated := after.Repeated - before.Repeated
	lost := int64(after.Next-before.Next) - int64(received-repeated)
	delay := difference(before.Delay, after.Delay)
	w.cameras = append(w.cameras, CameraResult{
		Camera: after.Camera, Blocked: after.Blocked, Received: received, Lost: lost, Repeated: repeated,
		DelayP99Ms: quantile(delay, 0.99).Milliseconds(), DelayMaxMs: quantile(delay, 1).Milliseconds(),
	})

	if after.Blocked {
		w.blocked++
		w.blockedAdvance += received
		return
	}
	if w.healthy == 0 || received < w.slowest {
		w.slowest = received
	}
	w.healthy++
	w.received += received
	w.bytes += after.Bytes - before.Bytes
	w.lost += lost
	w.repeated += repeated
	for index, count := range delay {
		w.delay[index] += count
	}
}

func difference(before, after []uint64) []uint64 {
	result := make([]uint64, len(after))
	copy(result, after)
	for index, count := range before {
		result[index] -= count
	}
	return result
}

// traffic judges the media itself. Every run must answer these.
func (w *window) traffic() []Number {
	// Up to a second of frames can be on the way at either end of the window.
	due := max(0, w.length.Seconds()*synth.FramesPerSecond-synth.FramesPerSecond)
	p99, highest := quantile(w.delay, 0.99), quantile(w.delay, 1)
	delayP99 := Number{Name: "delay_p99", Value: milliseconds(p99), Unit: "ms", Verdict: passIf(within(p99, delayP99Limit))}
	delayMax := Number{Name: "delay_max", Value: milliseconds(highest), Unit: "ms", Verdict: passIf(within(highest, delayMaxLimit))}
	if w.ClockError > clockErrorLimit {
		reason := fmt.Sprintf("the clocks of sender and receiver may differ by %s", w.ClockError)
		delayP99.Verdict, delayP99.Reason = Inconclusive, reason
		delayMax.Verdict, delayMax.Reason = Inconclusive, reason
	}
	return []Number{
		{Name: "cameras_received", Value: float64(w.healthy + w.blocked), Unit: "cameras", Verdict: passIf(w.healthy+w.blocked == w.Run.Cameras && w.healthy > 0)},
		{Name: "frames_lost", Value: float64(w.lost), Unit: "frames", Verdict: passIf(w.lost == 0 && w.healthy > 0)},
		{Name: "frames_repeated", Value: float64(w.repeated), Unit: "frames", Verdict: passIf(w.repeated == 0)},
		{
			Name: "slowest_camera", Value: float64(w.slowest) / w.length.Seconds(), Unit: "frames/s",
			Verdict: passIf(w.slowest > 0 && float64(w.slowest) >= due),
		},
		delayP99,
		delayMax,
	}
}

func (w *window) gigabits() float64 { return float64(w.bytes) * 8 / w.length.Seconds() / 1e9 }

func millicores(before, after meter.Snapshot) float64 {
	elapsed := after.TimeUs - before.TimeUs
	if elapsed <= 0 {
		return 0
	}
	return float64(after.CPUUs-before.CPUUs) / float64(elapsed) * 1000
}
