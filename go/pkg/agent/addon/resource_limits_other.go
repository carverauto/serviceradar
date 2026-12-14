// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//go:build !linux

package addon

import (
	"fmt"
	"os/exec"
	"strings"

	"github.com/rs/zerolog"
)

// applyResourceLimits applies nothing: only Linux has limits for add-ons
// (cgroup v2). It refuses an add-on that declares any, so that none runs
// without them. A systemd slice is not a limit and is ignored.
func applyResourceLimits(_ *exec.Cmd, _ string, res Resources, _ string, _ zerolog.Logger) (func(), string, error) {
	var declared []string
	if res.CPUMaxPercent != 0 {
		declared = append(declared, "cpu_max_percent")
	}
	if res.MemoryMaxBytes != 0 {
		declared = append(declared, "memory_max_bytes")
	}
	if res.MemoryHighBytes != 0 {
		declared = append(declared, "memory_high_bytes")
	}
	if res.TasksMax != 0 {
		declared = append(declared, "tasks_max")
	}
	if len(declared) > 0 {
		return nil, "", fmt.Errorf("%w:%s", errResourceLimitUnenforceable, strings.Join(declared, ","))
	}
	return func() {}, "", nil
}
