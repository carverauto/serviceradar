package edgeonboarding

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// The zero value preserves the caller's ownership on newly created files.
// When set, publish only after the service account can read the replacement.
type fileOwner struct {
	uid, gid int
	assign   bool
}

func writeFileAtomic(path string, data []byte, mode os.FileMode) error {
	return (fileOwner{}).writeFile(path, data, mode)
}

func (owner fileOwner) writeFile(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0755); err != nil {
		return fmt.Errorf("create dir %s: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return fmt.Errorf("create temp file: %w", err)
	}

	tmpName := tmp.Name()
	defer func() { _ = os.Remove(tmpName) }()

	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp file: %w", err)
	}
	if owner.assign {
		if err := os.Lchown(tmpName, owner.uid, owner.gid); err != nil {
			return fmt.Errorf("assign service ownership to %s: %w", path, err)
		}
	}
	if err := os.Chmod(tmpName, mode); err != nil {
		return fmt.Errorf("chmod temp file: %w", err)
	}
	if err := os.Rename(tmpName, path); err != nil {
		return fmt.Errorf("rename temp file: %w", err)
	}

	return nil
}

func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func existingDestinationDir(dir string, invalid error) (string, error) {
	for cur := filepath.Clean(dir); ; cur = filepath.Dir(cur) {
		info, err := os.Stat(cur)
		if err == nil {
			if !info.IsDir() {
				return "", fmt.Errorf("%w: %s is not a directory", invalid, cur)
			}
			return cur, nil
		}
		if !errors.Is(err, os.ErrNotExist) {
			return "", fmt.Errorf("%w: check directory %s: %w", invalid, dir, err)
		}
		if _, lerr := os.Lstat(cur); lerr == nil {
			return "", fmt.Errorf("%w: %s is not a directory", invalid, cur)
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return "", fmt.Errorf("%w: check directory %s: %w", invalid, dir, err)
		}
	}
}

func probeDestinationDir(existingDir, requestedDir string, invalid error) error {
	// Probe the nearest existing directory with the same operation
	// as writeFile. Mode bits alone miss read-only mounts.
	file, err := os.CreateTemp(existingDir, ".srctl-check-*")
	if err == nil {
		err = errors.Join(file.Close(), os.Remove(file.Name()))
	}
	if err != nil {
		return fmt.Errorf("%w: write directory %s: %w", invalid, requestedDir, err)
	}
	return nil
}

func checkDestinationDir(dir string, probe bool, invalid error) error {
	cur, err := existingDestinationDir(dir, invalid)
	if err != nil || !probe {
		return err
	}
	return probeDestinationDir(cur, dir, invalid)
}

func checkDestinationTarget(target string, conflict, invalid error, skipOverwrite bool) error {
	info, err := os.Lstat(target)
	switch {
	case errors.Is(err, os.ErrNotExist):
		return nil
	case err != nil:
		return fmt.Errorf("%w: check destination %s: %w", invalid, target, err)
	case info.IsDir():
		return fmt.Errorf("%w: %s is a directory", invalid, target)
	case skipOverwrite && conflict != nil:
		return fmt.Errorf("%w: %s. Review and back up installed files before using --force to replace them", conflict, target)
	default:
		return nil
	}
}

func lookupUserIDs(name string) (int, int, bool, error) {
	data, err := os.ReadFile("/etc/passwd")
	if err != nil {
		return 0, 0, false, fmt.Errorf("read /etc/passwd: %w", err)
	}

	for _, line := range strings.Split(string(data), "\n") {
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Split(line, ":")
		if len(fields) < 4 || fields[0] != name {
			continue
		}
		uid, err := strconv.Atoi(fields[2])
		if err != nil {
			return 0, 0, false, fmt.Errorf("parse uid for %s: %w", name, err)
		}
		gid, err := strconv.Atoi(fields[3])
		if err != nil {
			return 0, 0, false, fmt.Errorf("parse gid for %s: %w", name, err)
		}
		return uid, gid, true, nil
	}

	return 0, 0, false, nil
}
