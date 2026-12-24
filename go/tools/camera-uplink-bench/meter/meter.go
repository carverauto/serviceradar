// Package meter counts loss and delay per camera and serves the counts, in the
// same JSON the core and gateway bench nodes serve.
package meter

import (
	"cmp"
	"slices"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
)

// BucketCount is the number of delay buckets, the last one without a bound.
const BucketCount = 23

// BucketBounds are the upper bounds of the delay buckets. A delay equal to a bound
// belongs to that bucket. UplinkBench.Histogram in node_stats.exs has the same
// list, and every reading carries it so that a run with different lists fails.
func BucketBounds() [BucketCount - 1]time.Duration {
	return [...]time.Duration{
		1 * time.Millisecond, 2 * time.Millisecond, 3 * time.Millisecond, 5 * time.Millisecond, 7 * time.Millisecond,
		10 * time.Millisecond, 15 * time.Millisecond, 20 * time.Millisecond, 30 * time.Millisecond, 50 * time.Millisecond,
		75 * time.Millisecond, 100 * time.Millisecond, 150 * time.Millisecond, 200 * time.Millisecond, 250 * time.Millisecond,
		350 * time.Millisecond, 500 * time.Millisecond, 750 * time.Millisecond, 1000 * time.Millisecond, 1500 * time.Millisecond,
		2000 * time.Millisecond, 5000 * time.Millisecond,
	}
}

func bucket(delay time.Duration) int {
	bounds := BucketBounds()
	index, _ := slices.BinarySearch(bounds[:], delay)
	return index
}

// Camera is what one component saw of one camera since it started.
type Camera struct {
	Camera  uint32 `json:"camera"`
	Blocked bool   `json:"blocked"`
	// Received counts frames, Repeated those that were not newer than an earlier one.
	Received uint64 `json:"received"`
	Repeated uint64 `json:"repeated"`
	// First is the first frame number and Next the one after the highest.
	First uint64   `json:"first"`
	Next  uint64   `json:"next"`
	Bytes uint64   `json:"bytes"`
	Delay []uint64 `json:"delay"`
}

// Meter counts the frames of many cameras.
type Meter struct {
	mu      sync.RWMutex
	cameras map[uint32]*cameraMeter
}

type cameraMeter struct {
	mu   sync.Mutex
	seen Camera
}

// New returns an empty meter.
func New() *Meter { return &Meter{cameras: make(map[uint32]*cameraMeter)} }

// Record counts one frame that was there at now.
func (m *Meter) Record(tag synth.Tag, size int, blocked bool, now time.Time) {
	camera := m.camera(tag.Camera, blocked)
	camera.mu.Lock()
	defer camera.mu.Unlock()
	seen := &camera.seen
	switch {
	case seen.Received == 0:
		seen.First, seen.Next = tag.Number, tag.Number+1
	case tag.Number >= seen.Next:
		seen.Next = tag.Number + 1
	default:
		seen.Repeated++
	}
	seen.Received++
	seen.Bytes += uint64(size)
	seen.Delay[bucket(now.Sub(tag.Due))]++
}

func (m *Meter) camera(id uint32, blocked bool) *cameraMeter {
	m.mu.RLock()
	camera := m.cameras[id]
	m.mu.RUnlock()
	if camera != nil {
		return camera
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.cameras[id] == nil {
		m.cameras[id] = &cameraMeter{seen: Camera{Camera: id, Blocked: blocked, Delay: make([]uint64, BucketCount)}}
	}
	return m.cameras[id]
}

// Snapshot copies the counts, ordered by camera.
func (m *Meter) Snapshot() []Camera {
	m.mu.RLock()
	defer m.mu.RUnlock()
	cameras := make([]Camera, 0, len(m.cameras))
	for _, camera := range m.cameras {
		camera.mu.Lock()
		seen := camera.seen
		seen.Delay = slices.Clone(seen.Delay)
		camera.mu.Unlock()
		cameras = append(cameras, seen)
	}
	slices.SortFunc(cameras, func(a, b Camera) int { return cmp.Compare(a.Camera, b.Camera) })
	return cameras
}
