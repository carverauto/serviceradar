// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package sysmon

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"unicode/utf8"
)

const (
	maxCgroupDirectories = 1024
	// Allow for kernel controller files in addition to child directories.
	maxEntriesPerCgroup = 2048
)

var (
	errCgroupTraversal = errors.New("cgroup discovery limit reached")
	cgroupContainer    = regexp.MustCompile(`^(?:(?:docker|cri-containerd|crio|libpod)-)?([a-f0-9]{64})(?:\.scope)?$`)
	cgroupPod          = regexp.MustCompile(`^(?:kubepods-(?:[a-z]+-)?)?pod([a-f0-9]{8}(?:[-_][a-f0-9]{4}){3}[-_][a-f0-9]{12})(?:\.slice)?$`)
)

func collectCgroups(ctx context.Context, config *ParsedConfig) ([]CgroupMetric, error) {
	boot, _ := os.ReadFile("/proc/sys/kernel/random/boot_id")
	return readCgroups(ctx, config, cgroupMount, strings.TrimSpace(string(boot)))
}

func readCgroups(ctx context.Context, config *ParsedConfig, mount, bootID string) ([]CgroupMetric, error) {
	root, err := os.OpenRoot(mount)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", errUnsupportedCgroups, err)
	}
	defer func() { _ = root.Close() }()

	if _, err := root.Stat("cgroup.controllers"); err != nil {
		return nil, fmt.Errorf("%w: %w", errUnsupportedCgroups, err)
	}

	walk := cgroupWalk{config: config, seen: make(map[string]bool)}
	if len(config.CgroupRoots) == 0 {
		walk.enqueue("/")
	}
	for _, name := range config.CgroupRoots {
		walk.enqueue(path.Join("/", strings.TrimPrefix(name, cgroupMount)))
	}

	groups := make([]CgroupMetric, 0, config.CgroupLimit)
	for len(walk.queue) > 0 && len(groups) < config.CgroupLimit {
		if err := ctx.Err(); err != nil {
			return groups, err
		}
		name := walk.queue[0]
		walk.queue = walk.queue[1:]
		group, err := walk.visit(root, name, bootID)
		if err != nil && walk.err == nil {
			walk.err = fmt.Errorf("reading cgroup %q: %w", name, err)
		}
		if len(group.Counters)+len(group.Gauges) > 0 {
			groups = append(groups, group)
		}
	}

	return groups, walk.err
}

// Bound discovery independently of the output limit. A filter can reject
// every group in a large hierarchy. Overlapping roots must not double-count.
type cgroupWalk struct {
	config *ParsedConfig
	seen   map[string]bool
	queue  []string
	err    error
}

func (w *cgroupWalk) enqueue(name string) {
	if w.seen[name] {
		return
	}
	w.seen[name] = true
	if !utf8.ValidString(name) || len(name) > MaxCgroupPathBytes {
		return
	}
	// Also check ancestors so explicitly configured nested roots cannot
	// bypass a subtree exclusion.
	for ancestor := name; ; ancestor = path.Dir(ancestor) {
		if matchesCgroup(ancestor, w.config.CgroupExclude) {
			return
		}
		if ancestor == "/" {
			break
		}
	}
	w.queue = append(w.queue, name)
}

func matchesCgroup(name string, patterns []string) bool {
	for _, pattern := range patterns {
		if ok, _ := path.Match(pattern, name); ok {
			return true
		}
	}
	return false
}

func (w *cgroupWalk) visit(root *os.Root, name, bootID string) (CgroupMetric, error) {
	// Pin this instance while reading its counters. Reopening by path
	// between files can join measurements from a replacement cgroup.
	dir, err := root.OpenRoot(path.Join(".", strings.TrimPrefix(name, "/")))
	if err != nil {
		return CgroupMetric{}, err
	}
	defer func() { _ = dir.Close() }()

	var group CgroupMetric
	if len(w.config.CgroupInclude) == 0 || matchesCgroup(name, w.config.CgroupInclude) {
		group, err = readCgroupStats(dir, name, bootID)
	}
	if len(w.config.CgroupRoots) != 0 {
		err = errors.Join(err, w.discover(dir, name))
	}
	return group, err
}

func (w *cgroupWalk) discover(dir *os.Root, name string) error {
	file, err := dir.Open(".")
	if err != nil {
		return err
	}
	defer func() { _ = file.Close() }()

	start := len(w.queue)
	defer func() { slices.Sort(w.queue[start:]) }()
	for left := maxEntriesPerCgroup; left > 0; {
		entries, err := file.ReadDir(min(left, 128))
		left -= len(entries)
		for _, entry := range entries {
			if !entry.IsDir() {
				continue
			}
			if len(w.seen) >= maxCgroupDirectories {
				return errCgroupTraversal
			}
			w.enqueue(path.Join(name, entry.Name()))
		}
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
	}
	return errCgroupTraversal
}

func cgroupIdentity(dir *os.Root, name, bootID string) (CgroupMetric, error) {
	info, err := dir.Stat(".")
	if err != nil {
		return CgroupMetric{}, err
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return CgroupMetric{}, fs.ErrInvalid
	}

	// The kernfs inode identifies the instance within a boot. Directory
	// ctime can change when children start, so use it only as a fallback
	// when the kernel boot ID is hidden.
	if bootID == "" {
		bootID = fmt.Sprintf("ctime-%d", stat.Ctim.Nano())
	}
	group := CgroupMetric{
		Path: name, ResetAnchor: fmt.Sprintf("%s:%d:%d", bootID, stat.Dev, stat.Ino),
		Counters: make(map[string]uint64), Gauges: make(map[string]uint64),
	}
	for part := range strings.SplitSeq(name, "/") {
		if strings.HasSuffix(part, ".slice") {
			group.Slice = part
		}
		if m := cgroupPod.FindStringSubmatch(part); m != nil {
			group.PodUID = strings.ReplaceAll(m[1], "_", "-")
		}
		if m := cgroupContainer.FindStringSubmatch(part); m != nil {
			group.ContainerID = m[1]
		}
	}
	return group, nil
}
