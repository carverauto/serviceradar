// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package sysmon

import (
	"context"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func writeCgroup(t *testing.T, dir string, files map[string]string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "cgroup.controllers"), []byte("cpu io memory pids\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for name, content := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestCgroupWorkloadSnapshot(t *testing.T) {
	mount := t.TempDir()
	writeCgroup(t, mount, map[string]string{"cpu.stat": "usage_usec 55\n"})
	leaf := "/example.slice/read.service"
	writeCgroup(t, mount+leaf, map[string]string{
		"cpu.stat":       "usage_usec 3123456\nuser_usec 3000000\nsystem_usec 123456\nnr_throttled 123\n",
		"memory.current": "4096\n",
		"memory.stat":    "anon 100\nfile 40\npgfault 30\npgmajfault 0\nother 7\n",
		"pids.current":   "4\n",
		"io.stat":        "7:31 wbytes=5 rbytes=7 wios=0 rios=1 dios=0\n8:5 rios=1 rbytes=20 wbytes=25 wios=0\n",
	})
	for _, other := range []string{"/other.slice/read.service", "/example.slice/ignored.scope", "/example.slice/skip.service", "/example.slice/blocked/sub.service"} {
		writeCgroup(t, mount+other, map[string]string{"cpu.stat": "usage_usec 777\n"})
	}

	cfg := Config{
		CollectCgroups: true,
		CgroupRoots:    []string{"/sys/fs/cgroup/example.slice", "/sys/fs/cgroup" + leaf, "/sys/fs/cgroup/example.slice/blocked/sub.service"},
		CgroupInclude:  []string{"/*/*.service", "/*/*/*.service"},
		CgroupExclude:  []string{"/*/skip.service", "/example.slice/blocked"},
	}
	parsed, err := cfg.Parse()
	if err != nil {
		t.Fatal(err)
	}
	got, err := readCgroups(t.Context(), parsed, mount, "first-boot")
	if err != nil || len(got) != 1 {
		t.Fatalf("scoped result: %+v, err: %v", got, err)
	}
	g := got[0]
	if g.Path != leaf || g.Slice != "example.slice" || g.ResetAnchor == "" {
		t.Fatalf("wrong workload identity: %+v", g)
	}
	wantCounters := map[string]uint64{
		"cpu.usage_usec": 3123456, "cpu.user_usec": 3000000, "cpu.system_usec": 123456,
		"memory.pgfault": 30, "memory.pgmajfault": 0,
		"io.rbytes": 27, "io.wbytes": 30, "io.rios": 2, "io.wios": 0,
	}
	wantGauges := map[string]uint64{"memory.current": 4096, "memory.anon": 100, "memory.file": 40, "pids.current": 4}
	if !maps.Equal(g.Counters, wantCounters) || !maps.Equal(g.Gauges, wantGauges) {
		t.Fatalf("wrong cumulative counters or current gauges: %+v", g)
	}
}

func TestCgroupRootOnlyAndMissingIO(t *testing.T) {
	mount := t.TempDir()
	writeCgroup(t, mount, map[string]string{"cpu.stat": "usage_usec 42\n", "io.stat": ""})
	writeCgroup(t, mount+"/other", map[string]string{"memory.current": "9\n"})

	cfg := Config{CollectCgroups: true}
	parsed, err := cfg.Parse()
	if err != nil {
		t.Fatal(err)
	}
	groups, err := readCgroups(t.Context(), parsed, mount, "")
	if err != nil || len(groups) != 1 || groups[0].Path != "/" || groups[0].ResetAnchor == "" ||
		!maps.Equal(groups[0].Counters, map[string]uint64{"cpu.usage_usec": 42}) || len(groups[0].Gauges) != 0 {
		t.Fatalf("root-only selection or absent data misreported: %+v, err: %v", groups, err)
	}
}

func TestCgroupResetOnReplacementAndBoot(t *testing.T) {
	mount := t.TempDir()
	writeCgroup(t, mount, nil)
	dir := mount + "/unit.slice"
	writeCgroup(t, dir, map[string]string{"cpu.stat": "usage_usec 60\n"})
	cfg := &ParsedConfig{CollectCgroups: true, CgroupRoots: []string{"/sys/fs/cgroup/unit.slice"}, CgroupLimit: 1}
	anchor := func(boot string) string {
		t.Helper()
		groups, err := readCgroups(t.Context(), cfg, mount, boot)
		if err != nil || len(groups) != 1 || groups[0].ResetAnchor == "" {
			t.Fatalf("read: %+v, %v", groups, err)
		}
		return groups[0].ResetAnchor
	}
	original := anchor("boot-a")
	writeCgroup(t, dir+"/child", map[string]string{"cpu.stat": "usage_usec 2\n"})
	if anchor("boot-a") != original {
		t.Fatal("child creation reset a continuing parent")
	}
	if anchor("boot-b") == original {
		t.Fatal("reboot did not reset counters")
	}
	// Keep the old inode allocated while replacing the group at the same path.
	if err := os.Rename(dir, mount+"/previous.slice"); err != nil {
		t.Fatal(err)
	}
	writeCgroup(t, dir, map[string]string{"cpu.stat": "usage_usec 3\n"})
	if anchor("boot-a") == original {
		t.Fatal("recreated cgroup inherited the old counter baseline")
	}
}

func TestCgroupContainerLabelsAndLimit(t *testing.T) {
	mount := t.TempDir()
	pod := "/kubepods.slice/kubepods-burstable-pod12345678_1234_5678_abcd_123456789abc.slice"
	cid := strings.Repeat("1b", 32)
	writeCgroup(t, mount, nil)
	writeCgroup(t, mount+pod+"/cri-containerd-"+cid+".scope", map[string]string{"pids.current": "1"})
	writeCgroup(t, mount+pod+"/z.service", map[string]string{"pids.current": "10"})
	cfg := &ParsedConfig{CollectCgroups: true, CgroupLimit: 1, CgroupRoots: []string{"/sys/fs/cgroup" + pod}}
	groups, err := readCgroups(t.Context(), cfg, mount, "boot-one")
	if err != nil || len(groups) != 1 || groups[0].ContainerID != cid || groups[0].PodUID != "12345678-1234-5678-abcd-123456789abc" {
		t.Fatalf("unexpected selection or metadata: %+v, %v", groups, err)
	}
}

func TestCgroupPartialAndUnsupportedReads(t *testing.T) {
	mount := t.TempDir()
	cfg := &ParsedConfig{CollectCgroups: true, CgroupLimit: 8}
	if got, err := readCgroups(t.Context(), cfg, mount, ""); !errors.Is(err, errUnsupportedCgroups) || len(got) != 0 {
		t.Fatalf("non-v2 hierarchy produced %+v, %v", got, err)
	}
	writeCgroup(t, mount, map[string]string{
		"cpu.stat": "usage_usec 0\n",
		"io.stat":  "7:1 rbytes=9000\n8:2 rbytes=invalid\n",
	})
	// A directory fails a file read even on test runners with elevated access.
	if err := os.Mkdir(mount+"/pids.current", 0o700); err != nil {
		t.Fatal(err)
	}
	groups, err := readCgroups(t.Context(), cfg, mount, "boot")
	if err == nil || len(groups) != 1 || len(groups[0].Gauges) != 0 ||
		!maps.Equal(groups[0].Counters, map[string]uint64{"cpu.usage_usec": 0}) {
		t.Fatalf("expected usable CPU only, no partial IO or fake PIDs: %+v, %v", groups, err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if got, err := readCgroups(ctx, cfg, mount, "boot"); !errors.Is(err, context.Canceled) || len(got) != 0 {
		t.Fatalf("collection ignored cancellation: %+v, %v", got, err)
	}
}

func TestCgroupDiscoveryBoundForExcludedChildren(t *testing.T) {
	mount := t.TempDir()
	writeCgroup(t, mount, map[string]string{"cpu.stat": "usage_usec 8"})
	for i := range 1025 {
		if err := os.Mkdir(filepath.Join(mount, "skip-"+strconv.Itoa(i)), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	cfg := &ParsedConfig{CollectCgroups: true, CgroupLimit: 2, CgroupRoots: []string{"/sys/fs/cgroup"}, CgroupExclude: []string{"/skip-*"}}
	groups, err := readCgroups(t.Context(), cfg, mount, "boot")
	if !errors.Is(err, errCgroupTraversal) || len(groups) != 1 || groups[0].Path != "/" {
		t.Fatalf("expected bounded partial result, got %+v, %v", groups, err)
	}
}
