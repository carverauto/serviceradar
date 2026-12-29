// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//go:build !linux

package sysmon

import "context"

func collectCgroups(context.Context, *ParsedConfig) ([]CgroupMetric, error) {
	return nil, errUnsupportedCgroups
}
