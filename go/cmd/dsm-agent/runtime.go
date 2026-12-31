// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//go:build !windows

package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

const (
	agentBinary = "serviceradar-agent"
	seedVersion = "seed-installed"
	currentLink = "current"
	versions    = "versions"
)

var (
	errMapping    = errors.New("stock agent runtime does not resolve to this DSM package")
	errDirectory  = errors.New("expected a real directory owned by the DSM package user")
	errExecutable = errors.New("expected a regular unprivileged executable without group or other write access")
	errCurrent    = errors.New("invalid agent release target")
)

func checkPrivate(dir, alias string) error {
	if err := checkDir(dir); err != nil {
		return err
	}
	mapped, err := os.Stat(alias)
	if err != nil {
		return err
	}
	info, err := os.Stat(dir)
	if err != nil {
		return err
	}
	if !os.SameFile(mapped, info) || info.Mode().Perm() != 0o700 {
		return errMapping
	}
	return nil
}

func checkDir(name string) error {
	info, err := os.Lstat(name)
	if err != nil {
		return err
	}
	owner, ok := info.Sys().(*syscall.Stat_t)
	if !ok || !info.IsDir() || int(owner.Uid) != os.Geteuid() || info.Mode().Perm()&0o022 != 0 {
		return fmt.Errorf("%w: %s", errDirectory, name)
	}
	return nil
}

func checkRuntime(root string) error {
	for _, dir := range []string{root, filepath.Join(root, "tmp"), filepath.Join(root, versions)} {
		if err := checkDir(dir); err != nil {
			return err
		}
	}
	return nil
}

func checkExecutable(name string) error {
	info, err := os.Lstat(name)
	if err != nil {
		return err
	}
	mode := info.Mode()
	if !mode.IsRegular() || mode&(os.ModeSetuid|os.ModeSetgid|0o022) != 0 || mode.Perm()&0o111 == 0 {
		return fmt.Errorf("%w: %s", errExecutable, name)
	}
	return nil
}

func current(root string) (string, error) {
	link, err := os.Readlink(filepath.Join(root, currentLink))
	if err != nil {
		return "", err
	}
	version := filepath.Base(link)
	if link != filepath.Join(versions, version) || version == ".." || version == "." {
		return "", errCurrent
	}
	return version, nil
}

func checkRelease(root, version string) error {
	if version == "" || version == "." || version == ".." || version != filepath.Base(version) {
		return errCurrent
	}
	dir := filepath.Join(root, versions, version)
	if err := checkDir(dir); err != nil {
		return err
	}
	return checkExecutable(filepath.Join(dir, agentBinary))
}

// Publish a complete first runtime in one rename. An existing release tree
// with missing files requires repair; it must never silently revert to seed.
func initialize(root, source string) error {
	if _, err := os.Lstat(root); !errors.Is(err, os.ErrNotExist) {
		if err != nil {
			return err
		}
		return checkRuntime(root)
	}
	if err := checkExecutable(source); err != nil {
		return err
	}
	stage, err := os.MkdirTemp(filepath.Dir(root), ".seed-*")
	if err != nil {
		return err
	}
	defer func() { _ = os.RemoveAll(stage) }()

	if err := os.Mkdir(filepath.Join(stage, "tmp"), 0o700); err != nil {
		return err
	}
	target := filepath.Join(versions, seedVersion)
	if err := os.MkdirAll(filepath.Join(stage, target), 0o700); err != nil {
		return err
	}
	if err := copySeed(source, filepath.Join(stage, target, agentBinary)); err != nil {
		return err
	}
	if err := os.Symlink(target, filepath.Join(stage, currentLink)); err != nil {
		return err
	}
	return os.Rename(stage, root)
}

func copySeed(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer func() { _ = in.Close() }()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o700)
	if err != nil {
		return err
	}
	_, err = io.Copy(out, in)
	return errors.Join(err, out.Close())
}
