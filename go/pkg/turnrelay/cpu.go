package turnrelay

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"strconv"
	"strings"
)

// cgroupCPUStat is the cgroup v2 file of the container's own cgroup.
const cgroupCPUStat = "/sys/fs/cgroup/cpu.stat"

var errNoCPUUsage = errors.New("cpu.stat has no usage_usec")

// cpuStatus shows whether the CPU limit held the relay back. A throttled relay
// loses packets while its average CPU use looks low. Periods stays 0 without a
// CPU limit.
type cpuStatus struct {
	UsageUsec        uint64 `json:"usage_usec"`
	Periods          uint64 `json:"periods"`
	ThrottledPeriods uint64 `json:"throttled_periods"`
	ThrottledUsec    uint64 `json:"throttled_usec"`
}

func parseCPUStat(contents []byte) (cpuStatus, error) {
	var (
		status cpuStatus
		found  bool
	)

	lines := bufio.NewScanner(bytes.NewReader(contents))
	for lines.Scan() {
		name, value, _ := strings.Cut(lines.Text(), " ")

		var field *uint64

		switch name {
		case "usage_usec":
			field, found = &status.UsageUsec, true
		case "nr_periods":
			field = &status.Periods
		case "nr_throttled":
			field = &status.ThrottledPeriods
		case "throttled_usec":
			field = &status.ThrottledUsec
		default:
			continue
		}

		number, err := strconv.ParseUint(value, 10, 64)
		if err != nil {
			return cpuStatus{}, fmt.Errorf("cpu.stat %s: %w", name, err)
		}

		*field = number
	}

	if err := lines.Err(); err != nil {
		return cpuStatus{}, fmt.Errorf("cpu.stat: %w", err)
	}

	if !found {
		return cpuStatus{}, errNoCPUUsage
	}

	return status, nil
}
