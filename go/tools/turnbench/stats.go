package main

import (
	"math"
	"sync/atomic"
	"time"
)

const (
	bucketsPerDoubling = 50 // each bucket is 1.4% wide
	buckets            = 2000
)

// histogram counts delays in logarithmic buckets from one microsecond.
type histogram [buckets]atomic.Uint64

func (h *histogram) add(d time.Duration) {
	micros := max(1, float64(d)/float64(time.Microsecond))
	h[min(buckets-1, int(bucketsPerDoubling*math.Log2(micros)))].Add(1)
}

// quantile returns milliseconds, or 0 for an empty histogram.
func (h *histogram) quantile(q float64) float64 {
	var total, seen uint64
	for i := range h {
		total += h[i].Load()
	}

	for i := range h {
		seen += h[i].Load()
		if seen > 0 && float64(seen) >= q*float64(total) {
			return round(math.Pow(2, float64(i)/bucketsPerDoubling)/1000, 2)
		}
	}

	return 0
}

// counters belong to one step. Packets carry the step they were sent in, so a
// late packet counts for its own step.
type counters struct {
	sent, received, sendErrors atomic.Uint64
	delay                      histogram
}

func (c *counters) lossPercent() float64 {
	sent := float64(c.sent.Load())
	if sent == 0 {
		return 0
	}

	return round(100*(1-float64(c.received.Load())/sent), 3)
}

func round(value float64, digits int) float64 {
	scale := math.Pow10(digits)
	return math.Round(value*scale) / scale
}

// result is one line of output.
type result struct {
	Label            string  `json:"label"`
	Viewers          int     `json:"viewers"`
	Paced            bool    `json:"paced"`
	ViewersPerCamera int     `json:"viewers_per_camera"`
	PacketsPerSecond float64 `json:"packets_per_second"`
	MegabitPerSecond float64 `json:"megabit_per_second"`
	LossPercent      float64 `json:"loss_percent"`
	DelayP50         float64 `json:"delay_p50_ms"`
	DelayP99         float64 `json:"delay_p99_ms"`
	SendErrors       uint64  `json:"send_errors"`
	// Where packets were lost: in the relay's two socket classes or here.
	ClientDrops uint64 `json:"relay_client_drops"`
	RelayDrops  uint64 `json:"relay_relay_drops"`
	LoaderDrops uint64 `json:"loader_drops"`
	// What the relay used, and how busy the node was with everything on it.
	RelayCPUs        float64 `json:"relay_cpus"`
	ThrottledPeriods uint64  `json:"relay_throttled_periods"`
	ReceiveBuffer    int     `json:"relay_receive_buffer_bytes"`
	NodeBusyPercent  float64 `json:"node_busy_percent"`
	NodeStealPercent float64 `json:"node_steal_percent"`
}
