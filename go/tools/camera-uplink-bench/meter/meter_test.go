package meter_test

import (
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
)

func TestMeterCountsLossRepeatsAndDelayPerCamera(t *testing.T) {
	due := time.UnixMicro(1_000_000)
	m := meter.New()
	record := func(camera uint32, number uint64, delay time.Duration) {
		m.Record(synth.Tag{Camera: camera, Number: number, Due: due}, 100, false, due.Add(delay))
	}
	record(7, 10, 0)
	record(7, 11, 250*time.Millisecond)
	record(7, 14, 250*time.Millisecond+time.Microsecond)
	record(7, 11, time.Minute)
	record(3, 0, 0)

	cameras := m.Snapshot()
	require.Len(t, cameras, 2)
	require.Equal(t, uint32(3), cameras[0].Camera)

	seen := cameras[1]
	require.Equal(t, uint64(4), seen.Received)
	require.Equal(t, uint64(1), seen.Repeated)
	require.Equal(t, uint64(10), seen.First)
	require.Equal(t, uint64(15), seen.Next)
	require.Equal(t, uint64(400), seen.Bytes)

	bounds := meter.BucketBounds()
	inLimit := 0
	for index, count := range seen.Delay[:len(bounds)] {
		if bounds[index] <= 250*time.Millisecond {
			inLimit += int(count)
		}
	}
	// Exactly the limit is inside it, a microsecond more is not.
	require.Equal(t, 2, inLimit)
	require.Equal(t, uint64(1), seen.Delay[meter.BucketCount-1])
}
