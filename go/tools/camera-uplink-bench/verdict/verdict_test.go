package verdict_test

import (
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/verdict"
)

const (
	fps = synth.FramesPerSecond
	mib = 1 << 20
)

// buckets puts counts at delays.
func buckets(counts map[time.Duration]uint64) []uint64 {
	result := make([]uint64, meter.BucketCount)
	for index, bound := range meter.BucketBounds() {
		result[index] = counts[bound]
	}
	result[meter.BucketCount-1] = counts[-1]
	return result
}

// run is a good run of the given size: 4 Mb/s per camera, 10 millicores and 3 MiB
// per stream, round trips of 10 ms.
func run(cameras int, window time.Duration) *verdict.Evidence {
	seconds := uint64(window.Seconds())
	reading := func(at time.Duration, memory uint64) verdict.Sample {
		frames := uint64(at.Seconds()) * fps
		sample := verdict.Sample{
			Driver: meter.Snapshot{Component: "generator", TimeUs: at.Microseconds(), CPUUs: at.Microseconds() * 3},
			Gateway: meter.Snapshot{
				Component: "gateway", TimeUs: at.Microseconds(), MemoryBytes: memory,
				CPUUs:     at.Microseconds() / 100 * int64(cameras),
				RoundTrip: buckets(map[time.Duration]uint64{10 * time.Millisecond: uint64(at / (100 * time.Millisecond))}),
			},
			Receiver: meter.Snapshot{Component: "core", TimeUs: at.Microseconds()},
		}
		for id := range uint32(cameras) {
			if frames == 0 {
				break
			}
			sample.Receiver.Cameras = append(sample.Receiver.Cameras, meter.Camera{
				Camera: id, Received: frames, Next: frames, Bytes: frames * 20_000,
				Delay: buckets(map[time.Duration]uint64{20 * time.Millisecond: frames}),
			})
		}
		return sample
	}
	const warmup = time.Minute
	loaded := uint64(200*mib) + uint64(cameras)*3*mib
	return &verdict.Evidence{
		Run:              verdict.Run{Path: verdict.PathGateway, Profile: synth.ProfileUniform, Cameras: cameras, ReferenceMillicores: 10},
		Idle:             reading(0, 200*mib),
		Before:           reading(warmup, loaded),
		After:            reading(warmup+time.Duration(seconds)*time.Second, loaded),
		GatewayMemoryMax: loaded,
		ClockError:       time.Millisecond,
	}
}

func number(t *testing.T, summary *verdict.Summary, name string) verdict.Number {
	t.Helper()
	for _, candidate := range summary.Numbers {
		if candidate.Name == name {
			return candidate
		}
	}
	require.Failf(t, "number is missing", "%s", name)
	return verdict.Number{}
}

func TestGoodRunPassesEveryGateItCanAnswer(t *testing.T) {
	summary := verdict.Judge(run(250, 30*time.Minute))
	require.Equal(t, verdict.Pass, summary.Verdict)
	for name, value := range map[string]float64{
		"media_rate":                   1,
		"G1_gateway_cpu_per_stream":    10,
		"G2_gateway_cpu_growth":        0,
		"G3_gateway_memory_per_stream": 3,
		"G5_cluster_round_trip_p99":    10,
		"delay_p99":                    20,
		"slowest_camera":               fps,
	} {
		require.InDelta(t, value, number(t, &summary, name).Value, 0.001, name)
	}
	require.Len(t, summary.Cameras, 250)
	require.Equal(t, []string{
		"G1_gateway_cpu_per_stream", "G2_gateway_cpu_growth", "G3_gateway_memory_per_stream", "G5_cluster_round_trip_p99",
	}, summary.Judged)
}

func TestVerdictOfEachNumber(t *testing.T) {
	const long = 30 * time.Minute
	for name, test := range map[string]struct {
		cameras int
		window  time.Duration
		change  func(*verdict.Evidence)
		number  string
		want    verdict.Verdict
	}{
		"one frame lost": {250, long, func(e *verdict.Evidence) { e.After.Receiver.Cameras[7].Received-- }, "frames_lost", verdict.Stop},
		"a camera never arrived": {250, long, func(e *verdict.Evidence) {
			e.Before.Receiver.Cameras, e.After.Receiver.Cameras = e.Before.Receiver.Cameras[1:], e.After.Receiver.Cameras[1:]
		}, "cameras_received", verdict.Stop},
		"a camera stalled without a gap": {250, long, func(e *verdict.Evidence) {
			e.After.Receiver.Cameras[7] = e.Before.Receiver.Cameras[7]
		}, "slowest_camera", verdict.Stop},
		"one frame later than a second": {250, long, func(e *verdict.Evidence) { e.After.Receiver.Cameras[7].Delay[meter.BucketCount-1]++ }, "delay_max", verdict.Stop},
		"clocks too far apart":          {250, long, func(e *verdict.Evidence) { e.ClockError = 26 * time.Millisecond }, "delay_p99", verdict.Inconclusive},
		"G1 middle":                     {250, long, func(e *verdict.Evidence) { e.After.Gateway.CPUUs = e.After.Gateway.CPUUs * 2 }, "G1_gateway_cpu_per_stream", verdict.Middle},
		"G1 stop":                       {250, long, func(e *verdict.Evidence) { e.After.Gateway.CPUUs = e.After.Gateway.CPUUs * 3 }, "G1_gateway_cpu_per_stream", verdict.Stop},
		"G1 at another size":            {200, long, func(*verdict.Evidence) {}, "G1_gateway_cpu_per_stream", verdict.NotJudged},
		"G1 too short":                  {250, time.Minute, func(*verdict.Evidence) {}, "G1_gateway_cpu_per_stream", verdict.Inconclusive},
		"G1 of UploadMedia":             {250, long, func(e *verdict.Evidence) { e.Run.UploadMedia = true }, "G1_gateway_cpu_per_stream", verdict.NotJudged},
		"G2 without a reference":        {250, long, func(e *verdict.Evidence) { e.Run.ReferenceMillicores = 0 }, "G2_gateway_cpu_growth", verdict.Inconclusive},
		"G2 middle":                     {250, long, func(e *verdict.Evidence) { e.Run.ReferenceMillicores = 7.5 }, "G2_gateway_cpu_growth", verdict.Middle},
		"G3 stop":                       {250, long, func(e *verdict.Evidence) { e.GatewayMemoryMax += 250 * 6 * mib }, "G3_gateway_memory_per_stream", verdict.Stop},
		"G5 too short":                  {250, 20 * time.Minute, func(*verdict.Evidence) {}, "G5_cluster_round_trip_p99", verdict.Inconclusive},
		"G5 rate not reached": {250, long, func(e *verdict.Evidence) {
			for i := range e.After.Receiver.Cameras {
				e.After.Receiver.Cameras[i].Bytes /= 2
			}
		}, "G5_cluster_round_trip_p99", verdict.Stop},
		"G5 messages unanswered": {250, long, func(e *verdict.Evidence) {
			e.After.Gateway.RoundTrip = buckets(map[time.Duration]uint64{10 * time.Millisecond: 700})
		}, "G5_cluster_round_trip_p99", verdict.Stop},
		"G5 two percent slow": {250, long, func(e *verdict.Evidence) {
			e.After.Gateway.RoundTrip = buckets(map[time.Duration]uint64{10 * time.Millisecond: 18_200, 150 * time.Millisecond: 400})
		}, "G5_cluster_round_trip_p99", verdict.Stop},
	} {
		t.Run(name, func(t *testing.T) {
			evidence := run(test.cameras, test.window)
			test.change(evidence)
			summary := verdict.Judge(evidence)
			require.Equal(t, test.want, number(t, &summary, test.number).Verdict)
		})
	}
}

func TestAgentGate(t *testing.T) {
	evidence := run(250, 30*time.Minute)
	evidence.Run.Agent = true
	evidence.DriverMemoryMax = 3 << 30
	summary := verdict.Judge(evidence)
	require.InDelta(t, 3, number(t, &summary, "G4_agent_cpu").Value, 0.001)
	require.Equal(t, verdict.Pass, number(t, &summary, "G4_agent_cpu").Verdict)
	require.Equal(t, verdict.Middle, number(t, &summary, "G4_agent_memory").Verdict)
	require.Equal(t, verdict.Middle, summary.Verdict)
}

func TestBlockedStreams(t *testing.T) {
	blocked := func() *verdict.Evidence {
		evidence := run(250, 30*time.Minute)
		for id := 9; id < 250; id += 10 {
			evidence.Before.Receiver.Cameras[id].Blocked = true
			evidence.After.Receiver.Cameras[id] = evidence.Before.Receiver.Cameras[id]
		}
		return evidence
	}

	healthy := verdict.Judge(blocked())
	require.Equal(t, verdict.Pass, number(t, &healthy, "G6_healthy_beside_blocked").Verdict)
	require.Equal(t, verdict.NotJudged, number(t, &healthy, "G1_gateway_cpu_per_stream").Verdict)

	stalled := blocked()
	stalled.After.Receiver.Cameras[0] = stalled.Before.Receiver.Cameras[0]
	summary := verdict.Judge(stalled)
	require.Equal(t, verdict.Stop, number(t, &summary, "G6_healthy_beside_blocked").Verdict)

	leaking := blocked()
	leaking.After.Receiver.Cameras[9].Received++
	leaking.After.Receiver.Cameras[9].Next++
	summary = verdict.Judge(leaking)
	require.Equal(t, verdict.Inconclusive, number(t, &summary, "G6_healthy_beside_blocked").Verdict)
}
