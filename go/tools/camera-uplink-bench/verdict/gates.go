package verdict

import (
	"fmt"
	"time"
)

// gates reports every number of the stop gate. Those the run cannot answer keep
// their value and say why they are not judged.
func (w *window) gates(traffic Verdict) []Number {
	streams := float64(w.Run.Cameras)
	numbers := []Number{{Name: "media_rate", Value: w.gigabits(), Unit: "Gb/s", Verdict: NotJudged}}
	if w.Run.Agent {
		numbers = append(numbers, w.g4()...)
	}
	if w.Run.Path != PathGateway {
		return numbers
	}

	perStream := millicores(w.Before.Gateway, w.After.Gateway) / streams
	memory := (float64(w.GatewayMemoryMax) - float64(w.Idle.Gateway.MemoryBytes)) / streams / mebibyte
	growth := Number{Name: "G2_gateway_cpu_growth", Unit: "%"}
	if w.Run.ReferenceMillicores > 0 {
		growth.Value = (perStream/w.Run.ReferenceMillicores - 1) * 100
		growth.Verdict = band(growth.Value, 20, 50)
	} else {
		growth.Verdict, growth.Reason = Inconclusive, "no reference from a run with 100 streams"
	}
	return append(numbers,
		w.shaped(Number{Name: "G1_gateway_cpu_per_stream", Value: perStream, Unit: "millicores", Verdict: band(perStream, 11, 25)}, minimumWindow),
		w.shaped(growth, minimumWindow),
		w.shaped(Number{Name: "G3_gateway_memory_per_stream", Value: memory, Unit: "MiB", Verdict: band(memory, 4, 8)}, minimumWindow),
		w.g5(),
		w.g6(traffic),
		Number{Name: "core_pipeline_queue_max", Value: float64(w.After.Receiver.PipelineQueueMax), Unit: "messages", Verdict: NotJudged},
	)
}

// shaped keeps a verdict only for the run its gate describes.
func (w *window) shaped(number Number, minimum time.Duration) Number {
	switch {
	case w.Run.UploadMedia:
		number.Verdict, number.Reason = NotJudged, "UploadMedia is for comparison only"
	case w.blocked > 0:
		number.Verdict, number.Reason = NotJudged, "blocked streams are for G6 only"
	case w.Run.Cameras == referenceStreams:
		number.Verdict, number.Reason = NotJudged, "100 streams are the reference for G2"
	case w.Run.Cameras != gateStreams:
		number.Verdict, number.Reason = NotJudged, fmt.Sprintf("the gate asks for %d streams", gateStreams)
	case w.length < minimum:
		number.Verdict, number.Reason = Inconclusive, fmt.Sprintf("the window must be at least %s", minimum)
	}
	return number
}

func (w *window) g4() []Number {
	cpu := millicores(w.Before.Driver, w.After.Driver) / 1000
	memory := float64(w.DriverMemoryMax) / gibibyte
	return []Number{
		w.shaped(Number{Name: "G4_agent_cpu", Value: cpu, Unit: "CPU", Verdict: band(cpu, 4, 6)}, minimumWindow),
		w.shaped(Number{Name: "G4_agent_memory", Value: memory, Unit: "GiB", Verdict: band(memory, 2, 4)}, minimumWindow),
	}
}

func (w *window) g5() Number {
	trips := difference(w.Before.Gateway.RoundTrip, w.After.Gateway.RoundTrip)
	p99 := quantile(trips, 0.99)
	number := Number{Name: "G5_cluster_round_trip_p99", Value: milliseconds(p99), Unit: "ms", Verdict: passIf(within(p99, roundTripLimit))}

	var answered uint64
	for _, count := range trips {
		answered += count
	}
	if want := completeShare * float64(w.length/roundTripInterval); float64(answered) < want {
		number.Verdict, number.Reason = Stop, fmt.Sprintf("only %d of about %.0f messages were answered", answered, want/completeShare)
	}
	if rate := w.gigabits(); rate < completeShare {
		number.Verdict, number.Reason = Stop, fmt.Sprintf("the rate reached %.2f Gb/s of 1 Gb/s", rate)
	}
	return w.shaped(number, minimumG5Window)
}

func (w *window) g6(traffic Verdict) Number {
	number := Number{Name: "G6_healthy_beside_blocked", Value: float64(w.blocked), Unit: "blocked cameras", Verdict: traffic}
	switch {
	case w.blocked == 0:
		number.Verdict, number.Reason = NotJudged, "no stream was blocked"
	case w.blockedAdvance > 0:
		number.Verdict, number.Reason = Inconclusive, "blocked cameras still delivered frames in the window"
	case w.blocked*10 != w.Run.Cameras || w.Run.Cameras != gateStreams:
		number.Verdict, number.Reason = NotJudged, fmt.Sprintf("the gate asks for 10%% of %d streams", gateStreams)
	case w.length < minimumWindow:
		number.Verdict, number.Reason = Inconclusive, fmt.Sprintf("the window must be at least %s", minimumWindow)
	}
	return number
}
