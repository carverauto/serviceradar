/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package main

import (
	"fmt"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"strings"
)

const (
	defaultAllowedStoreRoot = "/var/lib/serviceradar/addons/nats-leaf"
	runtimeDirMode          = 0o700
	runtimeFileMode         = 0o600
	storeDirMode            = 0o750
)

func ensureStoreDir(storeDir string, allowedRoots []string) error {
	if !filepath.IsAbs(storeDir) {
		return fmt.Errorf("store_dir %q must be absolute", storeDir)
	}
	cleanDir := filepath.Clean(storeDir)
	if len(allowedRoots) == 0 {
		allowedRoots = []string{defaultAllowedStoreRoot}
	}

	var matchedRoot string
	for _, root := range allowedRoots {
		cleanRoot := filepath.Clean(root)
		if isWithinRoot(cleanDir, cleanRoot) {
			matchedRoot = cleanRoot
			break
		}
	}
	if matchedRoot == "" {
		return fmt.Errorf("store_dir %q is outside allowed state root", cleanDir)
	}

	// Refuse symlinks at the allowed root boundary or any descendant component
	// along storeDir, even before creating missing directories.
	if err := rejectSymlinksBetween(matchedRoot, cleanDir); err != nil {
		return err
	}

	if err := os.MkdirAll(cleanDir, storeDirMode); err != nil {
		return fmt.Errorf("failed to create store_dir %q: %w", cleanDir, err)
	}

	info, err := os.Lstat(cleanDir)
	if err != nil {
		return fmt.Errorf("failed to stat store_dir %q: %w", cleanDir, err)
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("store_dir %q must not be a symlink", cleanDir)
	}
	if !info.IsDir() {
		return fmt.Errorf("store_dir %q is not a directory", cleanDir)
	}
	// Reject group-writable or world-accessible store directories.
	if info.Mode().Perm()&0o027 != 0 {
		return fmt.Errorf("store_dir %q permissions %o are too permissive (require 0750 or stricter)", cleanDir, info.Mode().Perm())
	}

	resolvedRoot, err := filepath.EvalSymlinks(matchedRoot)
	if err == nil {
		resolvedDir, err := filepath.EvalSymlinks(cleanDir)
		if err != nil {
			return fmt.Errorf("failed to resolve store_dir %q: %w", cleanDir, err)
		}
		if !isWithinRoot(resolvedDir, resolvedRoot) {
			return fmt.Errorf("store_dir %q resolves outside allowed state root", cleanDir)
		}
	}
	return nil
}

func rejectSymlinksBetween(root, target string) error {
	rel, err := filepath.Rel(root, target)
	if err != nil {
		return fmt.Errorf("store_dir %q is outside allowed state root", target)
	}
	if rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return fmt.Errorf("store_dir %q is outside allowed state root", target)
	}

	cur := root
	if info, err := os.Lstat(cur); err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("store_dir root %q must not be a symlink", cur)
		}
	} else if !os.IsNotExist(err) {
		return fmt.Errorf("failed to inspect store_dir root %q: %w", cur, err)
	}

	if rel == "." {
		return nil
	}
	for _, part := range strings.Split(rel, string(filepath.Separator)) {
		cur = filepath.Join(cur, part)
		info, err := os.Lstat(cur)
		if os.IsNotExist(err) {
			return nil
		}
		if err != nil {
			return fmt.Errorf("failed to inspect store_dir path %q: %w", cur, err)
		}
		if info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("store_dir path %q must not contain symlinks", cur)
		}
	}
	return nil
}

func isWithinRoot(path, root string) bool {
	if path == root {
		return true
	}
	sep := string(filepath.Separator)
	if !strings.HasSuffix(root, sep) {
		root += sep
	}
	return strings.HasPrefix(path, root)
}

func ensurePrivateDir(dir string) error {
	if err := os.MkdirAll(dir, runtimeDirMode); err != nil {
		return err
	}
	if err := os.Chmod(dir, runtimeDirMode); err != nil {
		return err
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return fmt.Errorf("runtime directory %q must be a real directory", dir)
	}
	return nil
}

func writeFileAtomic(path string, data []byte) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if err := tmp.Chmod(runtimeFileMode); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

type materializedFile struct {
	name string
	data []byte
}

// buildRuntimePlan computes the file paths referenced by nats-leaf.conf and the
// inline secret/config files to write atomically inside targetDir.
func buildRuntimePlan(targetDir string, cfg *Config) (*runtimePaths, []materializedFile) {
	rt := &runtimePaths{
		ConfigPath: filepath.Join(targetDir, "nats-leaf.conf"),
	}
	var files []materializedFile

	if cfg.CredsContent != "" {
		rt.CredsPath = filepath.Join(targetDir, "account.creds")
		files = append(files, materializedFile{name: "account.creds", data: []byte(cfg.CredsContent)})
	} else if cfg.CredsFile != "" {
		rt.CredsPath = cfg.CredsFile
	}

	if cfg.LocalTLS != nil {
		switch {
		case cfg.LocalTLS.CAPEM != "":
			rt.LocalCAFile = filepath.Join(targetDir, "local-ca.pem")
			files = append(files, materializedFile{name: "local-ca.pem", data: []byte(cfg.LocalTLS.CAPEM)})
		case cfg.LocalTLS.CAFile != "":
			rt.LocalCAFile = cfg.LocalTLS.CAFile
		}
		switch {
		case cfg.LocalTLS.CertPEM != "":
			rt.LocalCertFile = filepath.Join(targetDir, "local-cert.pem")
			files = append(files, materializedFile{name: "local-cert.pem", data: []byte(cfg.LocalTLS.CertPEM)})
		case cfg.LocalTLS.CertFile != "":
			rt.LocalCertFile = cfg.LocalTLS.CertFile
		}
		switch {
		case cfg.LocalTLS.KeyPEM != "":
			rt.LocalKeyFile = filepath.Join(targetDir, "local-key.pem")
			files = append(files, materializedFile{name: "local-key.pem", data: []byte(cfg.LocalTLS.KeyPEM)})
		case cfg.LocalTLS.KeyFile != "":
			rt.LocalKeyFile = cfg.LocalTLS.KeyFile
		}
	}

	if cfg.UpstreamTLS != nil {
		switch {
		case cfg.UpstreamTLS.CAPEM != "":
			rt.UpstreamCAFile = filepath.Join(targetDir, "upstream-ca.pem")
			files = append(files, materializedFile{name: "upstream-ca.pem", data: []byte(cfg.UpstreamTLS.CAPEM)})
		case cfg.UpstreamTLS.CAFile != "":
			rt.UpstreamCAFile = cfg.UpstreamTLS.CAFile
		}
		switch {
		case cfg.UpstreamTLS.CertPEM != "":
			rt.UpstreamCertFile = filepath.Join(targetDir, "upstream-cert.pem")
			files = append(files, materializedFile{name: "upstream-cert.pem", data: []byte(cfg.UpstreamTLS.CertPEM)})
		case cfg.UpstreamTLS.CertFile != "":
			rt.UpstreamCertFile = cfg.UpstreamTLS.CertFile
		}
		switch {
		case cfg.UpstreamTLS.KeyPEM != "":
			rt.UpstreamKeyFile = filepath.Join(targetDir, "upstream-key.pem")
			files = append(files, materializedFile{name: "upstream-key.pem", data: []byte(cfg.UpstreamTLS.KeyPEM)})
		case cfg.UpstreamTLS.KeyFile != "":
			rt.UpstreamKeyFile = cfg.UpstreamTLS.KeyFile
		}
	}

	conf := renderConfig(cfg, rt)
	files = append(files, materializedFile{name: "nats-leaf.conf", data: []byte(conf)})
	return rt, files
}

func materializeFiles(dir string, files []materializedFile) error {
	if err := ensurePrivateDir(dir); err != nil {
		return err
	}
	expected := make(map[string]struct{}, len(files))
	for _, f := range files {
		expected[f.name] = struct{}{}
		if err := writeFileAtomic(filepath.Join(dir, f.name), f.data); err != nil {
			return err
		}
	}
	// Remove stale inline files that are no longer part of the active config.
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		if _, keep := expected[entry.Name()]; !keep {
			_ = os.Remove(filepath.Join(dir, entry.Name()))
		}
	}
	return nil
}

func checkPortAvailable(label, addr string) error {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return fmt.Errorf("port conflict on %s listener %s: %w (stop legacy serviceradar-nats.service or choose another port)", label, addr, err)
	}
	_ = ln.Close()
	return nil
}

func dirSizeBytes(root string) int64 {
	var total int64
	_ = filepath.WalkDir(root, func(_ string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		info, err := d.Info()
		if err != nil || !info.Mode().IsRegular() {
			return nil
		}
		total += info.Size()
		return nil
	})
	return total
}
