package meter

import (
	"errors"
	"fmt"
	"os"
	"regexp"
	"strconv"
	"syscall"
	"time"
)

const (
	// AccountingEnv chooses what CPU and memory are read from.
	AccountingEnv = "UPLINK_ACCOUNTING"
	// AccountingCgroup reads the container's cgroup, which its limits apply to.
	AccountingCgroup = "cgroup"
	// AccountingProcess reads this process, for components that share a cgroup.
	AccountingProcess = "process"
)

var errFieldMissing = errors.New("field missing")

func usage() (cpu time.Duration, memoryBytes uint64, err error) {
	if os.Getenv(AccountingEnv) == AccountingCgroup {
		return cgroupUsage()
	}
	return processUsage()
}

func cgroupUsage() (time.Duration, uint64, error) {
	cpu, cpuErr := readField("/sys/fs/cgroup/cpu.stat", `(?m)^usage_usec (\d+)$`)
	current, currentErr := readField("/sys/fs/cgroup/memory.current", `^(\d+)`)
	inactive, inactiveErr := readField("/sys/fs/cgroup/memory.stat", `(?m)^inactive_file (\d+)$`)
	return time.Duration(cpu) * time.Microsecond, current - inactive, errors.Join(cpuErr, currentErr, inactiveErr)
}

func processUsage() (time.Duration, uint64, error) {
	var times syscall.Rusage
	timesErr := syscall.Getrusage(syscall.RUSAGE_SELF, &times)
	kib, memoryErr := readField("/proc/self/status", `(?m)^VmRSS:\s+(\d+) kB$`)
	return time.Duration(times.Utime.Nano() + times.Stime.Nano()), kib * 1024, errors.Join(timesErr, memoryErr)
}

func readField(path, pattern string) (uint64, error) {
	text, err := readText(path, pattern)
	if err != nil {
		return 0, err
	}
	return strconv.ParseUint(text, 10, 64)
}

func readText(path, pattern string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	match := regexp.MustCompile(pattern).FindSubmatch(data)
	if match == nil {
		return "", fmt.Errorf("%s: %w: %s", path, errFieldMissing, pattern)
	}
	return string(match[1]), nil
}
