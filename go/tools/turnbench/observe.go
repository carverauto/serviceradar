package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strconv"
	"strings"
)

var errStatus = errors.New("relay status not available")

// relayStatus is the part of the relay's status document the benchmark uses.
type relayStatus struct {
	ClientUDP struct {
		ReceiveDrops uint64 `json:"receive_drops"`
	} `json:"client_udp"`
	RelayUDP struct {
		ReceiveDrops  uint64 `json:"receive_drops"`
		ReceiveBuffer struct {
			Granted int `json:"granted_bytes"`
		} `json:"receive_buffer"`
	} `json:"relay_udp"`
	CPU struct {
		UsageUsec        uint64 `json:"usage_usec"`
		ThrottledPeriods uint64 `json:"throttled_periods"`
	} `json:"cpu"`
}

// observation is everything read at the start and the end of a step.
type observation struct {
	relay             relayStatus
	loaderDrops       uint64
	busy, steal, node float64
}

func observe(ctx context.Context, statusURL string) (observation, error) {
	var seen observation

	if statusURL != "" {
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, statusURL, http.NoBody)
		if err != nil {
			return seen, err
		}

		response, err := http.DefaultClient.Do(request)
		if err != nil {
			return seen, err
		}
		defer func() { _ = response.Body.Close() }()

		if response.StatusCode != http.StatusOK {
			return seen, fmt.Errorf("%w: %s", errStatus, response.Status)
		}

		if err := json.NewDecoder(response.Body).Decode(&seen.relay); err != nil {
			return seen, err
		}
	}

	if table, err := os.ReadFile("/proc/net/udp"); err == nil {
		seen.loaderDrops = sumDrops(string(table))
	}

	if stat, err := os.ReadFile("/proc/stat"); err == nil {
		seen.busy, seen.steal, seen.node = nodeCPU(string(stat))
	}

	return seen, nil
}

// sumDrops adds the last column of /proc/net/udp. Every socket of the loader's
// pod belongs to the loader.
func sumDrops(table string) uint64 {
	var total uint64

	for line := range strings.Lines(table) {
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}

		if drops, err := strconv.ParseUint(fields[len(fields)-1], 10, 64); err == nil {
			total += drops
		}
	}

	return total
}

// nodeCPU reads the first line of /proc/stat, which covers the whole node even
// inside a container: user nice system idle iowait irq softirq steal.
func nodeCPU(stat string) (busy, steal, total float64) {
	const (
		idle, iowait, stealField, fieldCount = 3, 4, 7, 8
	)

	line, _, _ := strings.Cut(stat, "\n")

	for i, field := range strings.Fields(strings.TrimPrefix(line, "cpu")) {
		if i == fieldCount {
			break
		}

		ticks, _ := strconv.ParseFloat(field, 64)
		total += ticks

		if i != idle && i != iowait {
			busy += ticks
		}

		if i == stealField {
			steal = ticks
		}
	}

	return busy, steal, total
}
