// Package verdict turns the counts of a run into numbers and a verdict for each,
// with the limits of openspec/changes/scale-camera-media-uplink/qualification.md.
package verdict

import (
	"slices"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
)

// Verdict is the judgement of one number.
type Verdict string

const (
	Pass   Verdict = "pass"
	Middle Verdict = "middle"
	Stop   Verdict = "stop"
	// Inconclusive means that the run should have answered this and did not.
	Inconclusive Verdict = "inconclusive"
	// NotJudged means that the run does not have the shape this gate asks for.
	NotJudged Verdict = "not_judged"
)

const (
	gateStreams      = 250
	referenceStreams = 100
	minimumWindow    = 10 * time.Minute
	minimumG5Window  = 30 * time.Minute

	delayP99Limit = 250 * time.Millisecond
	delayMaxLimit = time.Second
	// Delay compares the clocks of two nodes. Beyond this the comparison is worthless.
	clockErrorLimit = 25 * time.Millisecond

	roundTripLimit    = 100 * time.Millisecond
	roundTripInterval = 100 * time.Millisecond
	// The share of the planned rate, or of the round trips, that must be there.
	completeShare = 0.99

	mebibyte = 1 << 20
	gibibyte = 1 << 30
)

// Path is what the media went through.
type Path string

const (
	// PathGateway is generator or agent, gateway and core.
	PathGateway Path = "gateway"
	// PathDirect is generator and receiver without the product in between.
	PathDirect Path = "direct"
)

// Run is what was asked for.
type Run struct {
	Path        Path          `json:"path"`
	Profile     synth.Profile `json:"profile"`
	Cameras     int           `json:"cameras"`
	Agent       bool          `json:"agent"`
	UploadMedia bool          `json:"upload_media"`
	// ReferenceMillicores is the gateway CPU per stream of the 100-stream run; 0
	// when there is none.
	ReferenceMillicores float64 `json:"reference_millicores_per_stream"`
}

// Sample is one reading of every component. Gateway is empty on the direct path.
type Sample struct {
	Driver   meter.Snapshot
	Gateway  meter.Snapshot
	Receiver meter.Snapshot
}

// Evidence is what a run measured. Idle was read before the load started, Before
// and After at the ends of the measuring window.
type Evidence struct {
	Run                 Run
	Idle, Before, After Sample
	// ClockError bounds the difference between the clocks delay compares.
	ClockError time.Duration
	// The highest memory readings within the window.
	GatewayMemoryMax, DriverMemoryMax uint64
}

// Number is one measured value.
type Number struct {
	Name    string  `json:"name"`
	Value   float64 `json:"value"`
	Unit    string  `json:"unit"`
	Verdict Verdict `json:"verdict"`
	Reason  string  `json:"reason,omitempty"`
}

// Host records what a component ran on.
type Host struct {
	Component  string `json:"component"`
	CPUModel   string `json:"cpu_model"`
	Schedulers int    `json:"schedulers"`
}

// Summary is the machine-readable result of a run.
type Summary struct {
	// Verdict covers the traffic and the gates in Judged, no other gate.
	Verdict       Verdict  `json:"verdict"`
	Judged        []string `json:"gates_judged"`
	Run           Run      `json:"run"`
	WindowSeconds float64  `json:"window_seconds"`
	Numbers       []Number `json:"numbers"`
	Hosts         []Host   `json:"hosts"`
	// Cameras lists each camera's window: loss and delay per camera.
	Cameras []CameraResult `json:"cameras"`
}

// CameraResult is one camera's window. Delays are the upper bounds of the bucket
// they fell in; -1 stands for more than the last bound.
type CameraResult struct {
	Camera     uint32 `json:"camera"`
	Blocked    bool   `json:"blocked"`
	Received   uint64 `json:"received"`
	Lost       int64  `json:"lost"`
	Repeated   uint64 `json:"repeated"`
	DelayP99Ms int64  `json:"delay_p99_ms"`
	DelayMaxMs int64  `json:"delay_max_ms"`
}

// Judge computes every number of the run.
func Judge(e *Evidence) Summary {
	w := newWindow(e)
	traffic := w.traffic()
	summary := Summary{
		Run:           e.Run,
		WindowSeconds: w.length.Seconds(),
		Numbers:       append(traffic, w.gates(worst(traffic))...),
		Cameras:       w.cameras,
	}
	for _, component := range []meter.Snapshot{e.After.Driver, e.After.Gateway, e.After.Receiver} {
		if component.Component != "" {
			summary.Hosts = append(summary.Hosts, Host{component.Component, component.CPUModel, component.Schedulers})
		}
	}
	summary.Verdict = worst(summary.Numbers)
	for _, number := range summary.Numbers {
		if strings.HasPrefix(number.Name, "G") && number.Verdict != NotJudged {
			summary.Judged = append(summary.Judged, number.Name)
		}
	}
	return summary
}

func worst(numbers []Number) Verdict {
	for _, verdict := range []Verdict{Stop, Inconclusive, Middle} {
		if slices.ContainsFunc(numbers, func(n Number) bool { return n.Verdict == verdict }) {
			return verdict
		}
	}
	return Pass
}

func passIf(ok bool) Verdict {
	if ok {
		return Pass
	}
	return Stop
}

func band(value, pass, middle float64) Verdict {
	switch {
	case value <= pass:
		return Pass
	case value <= middle:
		return Middle
	default:
		return Stop
	}
}

// quantile is the upper bound of the bucket that holds the given share, or -1 ms
// for the unbounded one. It is 0 when nothing was counted.
func quantile(buckets []uint64, share float64) time.Duration {
	var total uint64
	for _, count := range buckets {
		total += count
	}
	if total == 0 {
		return 0
	}
	bounds := meter.BucketBounds()
	var seen uint64
	for index, count := range buckets[:min(len(buckets), len(bounds))] {
		seen += count
		if float64(seen) >= share*float64(total) {
			return bounds[index]
		}
	}
	return -time.Millisecond
}

func within(delay, limit time.Duration) bool { return delay >= 0 && delay <= limit }

func milliseconds(delay time.Duration) float64 { return float64(delay.Milliseconds()) }
