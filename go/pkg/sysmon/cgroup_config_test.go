// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package sysmon

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
)

func TestCgroupConfigScope(t *testing.T) {
	if DefaultConfig().CollectCgroups {
		t.Fatal("workload collection must be opt-in")
	}

	var cfg Config
	err := json.Unmarshal([]byte(`{
		"collect_cgroups":true,
		"cgroup_roots":["/sys/fs/cgroup/system.slice"],
		"cgroup_include":["/system.slice/*.service"],
		"cgroup_exclude":["/system.slice/example.service"]
	}`), &cfg)
	if err != nil {
		t.Fatal(err)
	}

	merged := cfg.MergeWithDefaults()
	parsed, err := merged.Parse()
	if err != nil {
		t.Fatal(err)
	}

	// Reusing either input's backing arrays for the next configuration
	// must not change what an active sample is allowed to read.
	cfg.CgroupRoots[0] = "/sys/fs/cgroup"
	merged.CgroupInclude[0] = "/*"
	merged.CgroupExclude[0] = "/*"
	if !parsed.CollectCgroups || parsed.CgroupLimit != 32 ||
		!slices.Equal(parsed.CgroupRoots, []string{"/sys/fs/cgroup/system.slice"}) ||
		!slices.Equal(parsed.CgroupInclude, []string{"/system.slice/*.service"}) ||
		!slices.Equal(parsed.CgroupExclude, []string{"/system.slice/example.service"}) {
		t.Fatalf("lost collection scope: %+v", parsed)
	}
}

func TestCgroupConfigRejectsUnboundedScopes(t *testing.T) {
	for _, cfg := range []Config{
		{CgroupLimit: -1}, {CgroupLimit: 129},
		{CgroupRoots: []string{"/sys/fs/cgroup2/example"}},
		{CgroupRoots: []string{"/sys/fs/cgroup/../example"}},
		{CgroupRoots: []string{"system.slice"}},
		{CgroupInclude: []string{"/system.slice/["}},
		{CgroupExclude: []string{"relative/*"}},
		{CgroupInclude: []string{"/" + strings.Repeat("x", 512)}},
		{CgroupExclude: slices.Repeat([]string{"/example"}, 33)},
	} {
		cfg.CollectCgroups = true
		if _, err := cfg.Parse(); err == nil {
			t.Errorf("accepted invalid configuration: %+v", cfg)
		}
	}
}

func TestCgroupUnavailableKeepsHostMetrics(t *testing.T) {
	cfg := Config{Enabled: true, CollectMemory: true}
	parsed, err := cfg.Parse()
	if err != nil {
		t.Fatal(err)
	}
	collector, err := NewCollector(parsed)
	if err != nil {
		t.Fatal(err)
	}

	parsed.CollectCgroups = true
	parsed.CgroupRoots = []string{"/sys/fs/cgroup/nonexistent-example.slice"}
	if err := collector.Reconfigure(parsed); err != nil {
		t.Fatal(err)
	}
	parsed.CgroupRoots[0] = "/sys/fs/cgroup"
	parsed.CgroupLimit = -1
	if err := collector.Reconfigure(parsed); err == nil {
		t.Fatal("reconfiguration accepted an invalid limit")
	}

	sample, err := collector.Collect(t.Context())
	if err != nil || sample == nil || sample.Memory.TotalBytes == 0 || len(sample.Cgroups) > 0 {
		t.Fatalf("cgroup failure interfered with host sample: %v", err)
	}
}
