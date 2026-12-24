package synth_test

import (
	"testing"
	"time"

	"github.com/bluenviron/mediacommon/v2/pkg/codecs/h264"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
)

func TestStreamIsParseableH264AtTheRequestedRate(t *testing.T) {
	due := time.UnixMicro(1_700_000_000_123_456)
	encoder := synth.NewEncoder(42, 4000)
	var gopBytes int
	for number := range uint64(synth.FramesPerGOP) {
		frame := encoder.Encode(number, due)
		gopBytes += len(frame.Payload)

		var units h264.AnnexB
		require.NoError(t, units.Unmarshal(frame.Payload))
		require.Equal(t, [][]byte(units), synth.SplitNALUs(frame.Payload))
		require.Equal(t, number == 0, frame.Keyframe)
		require.Equal(t, frame.Keyframe, h264.IsRandomAccess(units))

		tag, err := synth.ParseTag(frame.Payload)
		require.NoError(t, err)
		require.Equal(t, uint32(42), tag.Camera)
		require.Equal(t, number, tag.Number)
		require.True(t, tag.Due.Equal(due))

		if frame.Keyframe {
			var parameters h264.SPS
			require.NoError(t, parameters.Unmarshal(units[0]))
			require.Equal(t, 1920, parameters.Width())
			require.Equal(t, 1080, parameters.Height())
			require.Equal(t, h264.NALUTypePPS, h264.NALUType(units[1][0]&0x1f))
		}
	}
	// Two seconds at 4 Mb/s.
	require.Equal(t, 1_000_000, gopBytes)

	keyframe := len(encoder.Encode(0, due).Payload)
	other := len(encoder.Encode(1, due).Payload)
	require.InDelta(t, 10, float64(keyframe)/float64(other), 0.01)
}

func TestParseTagRejectsForeignPayloads(t *testing.T) {
	frame := synth.NewEncoder(1, 1000).Encode(1, time.UnixMicro(1)).Payload
	for name, payload := range map[string][]byte{
		"empty":     nil,
		"no tag":    {0, 0, 0, 1, 0x41, 1, 2, 3},
		"truncated": frame[:60],
	} {
		t.Run(name, func(t *testing.T) {
			_, err := synth.ParseTag(payload)
			require.ErrorIs(t, err, synth.ErrNoTag)
		})
	}
}

func TestPlans(t *testing.T) {
	start := time.UnixMicro(1)
	firstDue := func(plan synth.Plan, camera uint32) time.Duration {
		_, tag, err := plan.Camera(camera, start).Next(t.Context())
		require.NoError(t, err)
		return tag.Due.Sub(start)
	}

	uniform := synth.Plan{Profile: synth.ProfileUniform, Cameras: 100}
	require.Equal(t, time.Duration(0), firstDue(uniform, 0))
	require.Equal(t, time.Second, firstDue(uniform, 50))

	aligned := synth.Plan{Profile: synth.ProfileAligned, Cameras: 100}
	require.Equal(t, firstDue(aligned, 0), firstDue(aligned, 50))

	mixed := synth.Plan{Profile: synth.ProfileMixed, Cameras: 100}
	total, lowest, highest := 0, mixed.Kbps(0), mixed.Kbps(0)
	for camera := range uint32(100) {
		rate := mixed.Kbps(camera)
		total += rate
		lowest, highest = min(lowest, rate), max(highest, rate)
	}
	require.Equal(t, []int{4000, 1000, 12000}, []int{total / 100, lowest, highest})

	require.Error(t, synth.Plan{Profile: "steady"}.Validate())
}

func TestTenPercentBlocked(t *testing.T) {
	plan := synth.Plan{Profile: synth.ProfileUniform, Cameras: 250, BlockedEvery: 10}
	blocked := 0
	for camera := range uint32(250) {
		if synth.Blocked(plan.SessionID(camera)) {
			blocked++
		}
	}
	require.Equal(t, 25, blocked)
}
