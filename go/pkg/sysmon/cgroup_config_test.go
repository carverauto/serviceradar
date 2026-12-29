// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package sysmon

import (
	"encoding/json"
	"math"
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

func TestConfigUnmarshalIsolatesWrongTypedCgroupFields(t *testing.T) {
	cases := []struct {
		name string
		body string
	}{
		{"collect_cgroups", `{"enabled":false,"collect_memory":true,"collect_cgroups":"true"}`},
		{"cgroup_roots", `{"enabled":false,"collect_memory":true,"collect_cgroups":true,"cgroup_roots":"/sys/fs/cgroup"}`},
		{"cgroup_include", `{"enabled":false,"collect_memory":true,"collect_cgroups":true,"cgroup_include":123}`},
		{"cgroup_exclude", `{"enabled":false,"collect_memory":true,"collect_cgroups":true,"cgroup_exclude":{}}`},
		{"cgroup_limit", `{"enabled":false,"collect_memory":true,"collect_cgroups":true,"cgroup_limit":"32"}`},
		{"cgroup_limit", `{"enabled":false,"collect_memory":true,"collect_cgroups":true,"cgroup_limit":123456789012345678901234567890}`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var cfg Config
			if err := json.Unmarshal([]byte(tc.body), &cfg); err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if cfg.Enabled || !cfg.CollectMemory {
				t.Fatalf("host fields lost: %+v", cfg)
			}
			if cfg.CollectCgroups || len(cfg.CgroupRoots) != 0 || len(cfg.CgroupInclude) != 0 || len(cfg.CgroupExclude) != 0 || cfg.CgroupLimit != 0 {
				t.Fatalf("malformed cgroup fields not cleared: %+v", cfg)
			}
			err := cfg.CgroupDecodeError()
			if err == nil || !strings.Contains(err.Error(), tc.name) {
				t.Fatalf("expected a nonfatal diagnostic for %s, got %v", tc.name, err)
			}
			if strings.Contains(err.Error(), "123456789012345678901234567890") {
				t.Fatal("diagnostic includes the raw JSON number")
			}
			if err := json.Unmarshal([]byte(`{"collect_cgroups":true,"cgroup_limit":4}`), &cfg); err != nil {
				t.Fatal(err)
			}
			if cfg.CgroupDecodeError() != nil || !cfg.CollectCgroups || cfg.CgroupLimit != 4 {
				t.Fatalf("valid configuration did not recover after a malformed field: %+v", cfg)
			}
		})
	}

	var badHost Config
	if err := json.Unmarshal([]byte(`{"enabled":"false"}`), &badHost); err == nil {
		t.Fatal("expected error for wrong-typed host field")
	}
}

func TestCgroupMetricUnmarshalOmitsNullsAndPreservesZeroAndUint64(t *testing.T) {
	raw := `{
		"reset_anchor":"anchor-1",
		"counters":{"cpu.usage_usec":null,"io.rbytes":0,"io.wbytes":18446744073709551615},
		"gauges":{"memory.current":null,"pids.current":0,"memory.anon":1152921504606846977}
	}`
	var metric CgroupMetric
	if err := json.Unmarshal([]byte(raw), &metric); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if _, ok := metric.Counters["cpu.usage_usec"]; ok {
		t.Fatal("null counter should be omitted")
	}
	if _, ok := metric.Gauges["memory.current"]; ok {
		t.Fatal("null gauge should be omitted")
	}
	if v, ok := metric.Counters["io.rbytes"]; !ok || v != 0 {
		t.Fatalf("genuine zero counter lost: ok=%v v=%d", ok, v)
	}
	if v, ok := metric.Counters["io.wbytes"]; !ok || v != math.MaxUint64 {
		t.Fatalf("max uint64 counter lost: ok=%v v=%d", ok, v)
	}
	if v, ok := metric.Gauges["pids.current"]; !ok || v != 0 {
		t.Fatalf("genuine zero gauge lost: ok=%v v=%d", ok, v)
	}
	if v, ok := metric.Gauges["memory.anon"]; !ok || v != 1<<60+1 {
		t.Fatalf("exact uint64 gauge lost: ok=%v v=%d", ok, v)
	}

	var negative CgroupMetric
	if err := json.Unmarshal([]byte(`{"counters":{"io.rbytes":-1}}`), &negative); err == nil {
		t.Fatal("expected error for negative counter value")
	}
}

func TestCgroupSelectorNullIsNotOmission(t *testing.T) {
	for _, field := range []string{"collect_cgroups", "cgroup_roots", "cgroup_include", "cgroup_exclude", "cgroup_limit"} {
		t.Run(field, func(t *testing.T) {
			data := map[string]any{"enabled": true, "collect_memory": true, "collect_cgroups": true,
				"cgroup_roots": []string{"/sys/fs/cgroup/example.slice"}}
			data[field] = nil
			b, err := json.Marshal(data)
			if err != nil {
				t.Fatal(err)
			}
			var cfg Config
			if err := json.Unmarshal(b, &cfg); err != nil {
				t.Fatal(err)
			}
			if err := cfg.CgroupDecodeError(); err == nil || !strings.Contains(err.Error(), field) {
				t.Fatalf("explicit null was not diagnosed for %s: %v", field, err)
			}
			parsed, err := cfg.Parse()
			if err != nil || parsed.CollectCgroups || !parsed.Enabled || !parsed.CollectMemory {
				t.Fatalf("expected host-only collection after rejecting %s, got %+v, %v", field, parsed, err)
			}
		})
	}
	var cfg Config
	if err := json.Unmarshal([]byte(`{"enabled":true,"collect_cgroups":true}`), &cfg); err != nil {
		t.Fatal(err)
	}
	parsed, err := cfg.Parse()
	if err != nil || cfg.CgroupDecodeError() != nil || !parsed.CollectCgroups || parsed.CgroupLimit != DefaultCgroupLimit {
		t.Fatalf("missing optional selectors should retain default scope: %+v, %v", parsed, err)
	}
}
