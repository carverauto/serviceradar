// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//go:build !linux

package addon

import (
	"context"
	"strings"
	"testing"
	"time"
)

// An add-on with limits this system cannot apply never starts and is not
// retried until the limits change. The same add-on runs once it declares none.
func TestManagerRefusesAddonWithUnenforceableLimits(t *testing.T) {
	requireSampleAddon(t)

	mgr := NewManager(testConfig(t))
	t.Cleanup(func() { stopManager(t, mgr) })
	apply := func(spec Spec) {
		t.Helper()
		if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
			t.Fatalf("apply: %v", err)
		}
	}
	runnerOf := func() *runner {
		mgr.mu.Lock()
		defer mgr.mu.Unlock()
		return mgr.runners["sample"]
	}

	spec := Spec{
		ID:         "sample",
		Version:    "0.1.0",
		BinaryPath: sampleAddonBin(),
		ConfigJSON: []byte(`{"message":"hi"}`),
		Resources:  Resources{MemoryMaxBytes: 64 << 20, TasksMax: 16, Slice: "example.slice"},
	}
	apply(spec)
	refused := runnerOf()
	select {
	case <-refused.done:
	case <-time.After(15 * time.Second):
		t.Fatal("the supervisor keeps trying to start an add-on it cannot limit")
	}

	status := refused.snapshot()
	if status.State != StateUnhealthy || status.RestartCount != 0 || !status.LastStartedAt.IsZero() {
		t.Fatalf("the add-on was started or restarted: %+v", status)
	}
	reported := ToProtoStatuses([]Status{status})[0].GetLastError()
	if !strings.Contains(reported, "resource_limit_unenforceable:memory_max_bytes,tasks_max") {
		t.Fatalf("last_error %q does not name the limits", reported)
	}

	apply(spec)
	if runnerOf() != refused {
		t.Fatal("an unchanged assignment was tried again")
	}

	spec.Resources = Resources{Slice: "example.slice"}
	apply(spec)
	waitForState(t, mgr, "sample", 15*time.Second)
}
