// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package sysmon

import (
	"errors"
	"fmt"
	"path"
	"slices"
	"strings"
	"unicode/utf8"
)

const (
	// DefaultCgroupLimit caps matching cgroups per sample by default.
	DefaultCgroupLimit = 32
	// MaxCgroupLimit bounds per-sample series cardinality.
	MaxCgroupLimit = 128
	// MaxCgroupPathBytes bounds paths attached to every metric point.
	MaxCgroupPathBytes = 512

	cgroupMount        = "/sys/fs/cgroup"
	maxCgroupSelectors = 32
)

var (
	errInvalidCgroupConfig = errors.New("invalid cgroup configuration")
	errUnsupportedCgroups  = errors.New("cgroup v2 is unavailable")
)

// Callers can construct ParsedConfig directly or reuse it after Reconfigure.
// Own the selectors used by a collection cycle, including its scope limits.
func (c *ParsedConfig) snapshot() (*ParsedConfig, error) {
	config := *c
	config.CgroupRoots = slices.Clone(c.CgroupRoots)
	config.CgroupInclude = slices.Clone(c.CgroupInclude)
	config.CgroupExclude = slices.Clone(c.CgroupExclude)
	if err := config.validateCgroups(); err != nil {
		return nil, err
	}
	return &config, nil
}

func (c *ParsedConfig) validateCgroups() error {
	if c.CgroupLimit == 0 {
		c.CgroupLimit = DefaultCgroupLimit
	}
	if !c.CollectCgroups {
		return nil
	}
	if c.CgroupLimit < 1 || c.CgroupLimit > MaxCgroupLimit {
		return fmt.Errorf("%w: cgroup_limit must be between 1 and %d", errInvalidCgroupConfig, MaxCgroupLimit)
	}
	for field, selectors := range map[string][]string{
		"cgroup_roots": c.CgroupRoots, "cgroup_include": c.CgroupInclude, "cgroup_exclude": c.CgroupExclude,
	} {
		if len(selectors) > maxCgroupSelectors {
			return fmt.Errorf("%w: at most %d entries in %s", errInvalidCgroupConfig, maxCgroupSelectors, field)
		}
		for _, selector := range selectors {
			if !validCgroupSelector(selector, field == "cgroup_roots") {
				return fmt.Errorf("%w: invalid %s selector %q", errInvalidCgroupConfig, field, selector)
			}
		}
	}
	return nil
}

func validCgroupSelector(s string, root bool) bool {
	if !path.IsAbs(s) || path.Clean(s) != s || len(s) > MaxCgroupPathBytes || !utf8.ValidString(s) || strings.ContainsRune(s, 0) {
		return false
	}
	if root {
		return s == cgroupMount || strings.HasPrefix(s, cgroupMount+"/")
	}
	_, err := path.Match(s, "/")
	return err == nil
}
