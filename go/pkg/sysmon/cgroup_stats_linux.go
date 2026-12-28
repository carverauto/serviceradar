// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package sysmon

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"os"
	"strconv"
	"strings"
)

const maxCgroupFileBytes = 64 << 10

var errInvalidCgroupData = errors.New("invalid cgroup statistics")

func readCgroupStats(dir *os.Root, name, bootID string) (CgroupMetric, error) {
	group, err := cgroupIdentity(dir, name, bootID)
	if err != nil {
		return group, err
	}

	var firstErr error
	for _, file := range []string{"cpu.stat", "memory.current", "memory.stat", "pids.current", "io.stat"} {
		err := readCgroupFile(dir, file, group)
		// Optional controllers may be absent, especially in the root cgroup.
		if err != nil && !errors.Is(err, fs.ErrNotExist) && firstErr == nil {
			firstErr = fmt.Errorf("%s: %w", file, err)
		}
	}
	return group, firstErr
}

func readCgroupFile(dir *os.Root, file string, group CgroupMetric) error {
	f, err := dir.Open(file)
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()

	data, err := io.ReadAll(io.LimitReader(f, maxCgroupFileBytes+1))
	if err != nil {
		return err
	}
	if len(data) > maxCgroupFileBytes {
		return errInvalidCgroupData
	}
	text := strings.TrimSpace(string(data))
	switch file {
	case "cpu.stat", "memory.stat":
		return readCgroupKeys(strings.TrimSuffix(file, ".stat"), text, group)
	case "io.stat":
		return readCgroupIO(text, group.Counters)
	default:
		value, err := strconv.ParseUint(text, 10, 64)
		if err == nil {
			group.Gauges[file] = value
		}
		return err
	}
}

func readCgroupKeys(controller, text string, group CgroupMetric) error {
	var invalid error
	for line := range strings.SplitSeq(text, "\n") {
		fields := strings.Fields(line)
		if len(fields) != 2 {
			invalid = errInvalidCgroupData
			continue
		}
		key := controller + "." + fields[0]
		var values map[string]uint64
		switch key {
		case "cpu.usage_usec", "cpu.user_usec", "cpu.system_usec", "memory.pgfault", "memory.pgmajfault":
			values = group.Counters
		case "memory.anon", "memory.file":
			values = group.Gauges
		default:
			continue
		}
		value, err := strconv.ParseUint(fields[1], 10, 64)
		if err != nil {
			invalid = errInvalidCgroupData
			continue
		}
		values[key] = value
	}
	return invalid
}

// Sum per-device counters at the workload boundary. Never publish a partial
// aggregate on a parse failure, and distinguish no IO records from zero IO.
func readCgroupIO(text string, counters map[string]uint64) error {
	totals := make(map[string]uint64)
	for line := range strings.SplitSeq(text, "\n") {
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		major, minor, _ := strings.Cut(fields[0], ":")
		if _, err := strconv.ParseUint(major, 10, 32); err != nil {
			return errInvalidCgroupData
		}
		if _, err := strconv.ParseUint(minor, 10, 32); err != nil {
			return errInvalidCgroupData
		}
		for _, pair := range fields[1:] {
			key, raw, _ := strings.Cut(pair, "=")
			switch key {
			case "rbytes", "wbytes", "rios", "wios":
				n, err := strconv.ParseUint(raw, 10, 64)
				if err != nil || n > math.MaxUint64-totals[key] {
					return errInvalidCgroupData
				}
				totals[key] += n
			}
		}
	}
	for key, value := range totals {
		counters["io."+key] = value
	}
	return nil
}
