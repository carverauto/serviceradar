// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package sysmon

import (
	"testing"
	"time"
)

func TestCollectionAcrossSourceChangeCannotPublishStaleCgroups(t *testing.T) {
	for _, next := range []ParsedConfig{{Enabled: false}, {Enabled: true, CollectMemory: true, SampleInterval: time.Second}} {
		c, err := NewCollector(&ParsedConfig{Enabled: true, CollectCgroups: true, SampleInterval: time.Minute})
		if err != nil {
			t.Fatal(err)
		}
		// Hold the configuration captured at the start of a CPU sampling cycle.
		before := c.config
		if err := c.Reconfigure(&next); err != nil {
			t.Fatal(err)
		}
		if !next.Enabled && c.config.SampleInterval != time.Minute {
			t.Fatal("disabled configuration replaced the running timer interval")
		}
		late := &MetricSample{Cgroups: []CgroupMetric{{Path: "/example.slice"}}}
		if c.storeSample(before, late) != nil || c.Latest() != nil || len(c.Drain()) != 0 {
			t.Fatalf("in-flight cycle leaked after reconfiguration to %+v", next)
		}
		if next.Enabled {
			current := &MetricSample{HostID: "host.example.com"}
			if c.storeSample(c.config, current) != current || c.Latest() != current || len(c.Drain()) != 1 {
				t.Fatal("current host metrics lost after the source switch")
			}
		}
	}
}
