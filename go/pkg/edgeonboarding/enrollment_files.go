package edgeonboarding

import (
	"errors"
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"slices"
	"strconv"
)

// The zero value preserves the caller's ownership on newly created files.
// When set, publish only after the service account can read the replacement.
type fileOwner struct {
	uid, gid int
	assign   bool
	groups   []int
}

func writeFileAtomic(path string, data []byte, mode os.FileMode) error {
	return (fileOwner{}).writeFile(path, data, mode)
}

func (owner fileOwner) writeFile(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	if err := owner.createParents(dir); err != nil {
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

func existingDestinationFile(target string, invalid error) (bool, error) {
	info, err := os.Lstat(target)
	switch {
	case errors.Is(err, os.ErrNotExist):
		return false, nil
	case err != nil:
		return false, fmt.Errorf("%w: check destination %s: %w", invalid, target, err)
	case info.IsDir():
		return false, fmt.Errorf("%w: %s is a directory", invalid, target)
	default:
		return true, nil
	}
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

func checkDestinationDir(dir string, invalid error) error {
	cur, err := existingDestinationDir(dir, invalid)
	if err != nil {
		return err
	}
	return probeDestinationDir(cur, dir, invalid)
}

func checkDestinationTarget(target string, conflict, invalid error, skipOverwrite bool) error {
	exists, err := existingDestinationFile(target, invalid)
	if err != nil {
		return err
	}
	if exists && skipOverwrite && conflict != nil {
		return fmt.Errorf("%w: %s. Review and back up installed files before using --force to replace them", conflict, target)
	}
	return nil
}

// Resolve the identity once through the system account database. Only the
// collector preflight needs the supplementary groups.
func lookupServiceOwner() (fileOwner, *user.User, error) {
	account, err := user.Lookup("serviceradar")
	var unknown user.UnknownUserError
	if errors.As(err, &unknown) {
		return fileOwner{}, nil, nil
	}
	if err != nil {
		return fileOwner{}, nil, fmt.Errorf("look up service account: %w", err)
	}
	uid, err := strconv.Atoi(account.Uid)
	if err != nil {
		return fileOwner{}, nil, fmt.Errorf("parse service uid: %w", err)
	}
	gid, err := strconv.Atoi(account.Gid)
	if err != nil {
		return fileOwner{}, nil, fmt.Errorf("parse service gid: %w", err)
	}
	return fileOwner{uid: uid, gid: gid, assign: true}, account, nil
}

// The installing user keeps ownership. Give the service group read and
// search permission only on the directories this installation created.
func (owner fileOwner) setDirectoryAccess(path string) error {
	if err := os.Chown(path, -1, owner.gid); err != nil {
		return fmt.Errorf("assign service group to %s: %w", path, err)
	}
	if err := os.Chmod(path, 0o750); err != nil {
		return fmt.Errorf("grant service directory access to %s: %w", path, err)
	}
	return nil
}

func (owner fileOwner) createParents(dir string) error {
	if !owner.assign {
		return os.MkdirAll(dir, 0o755)
	}
	parent, err := existingDestinationDir(dir, errCollectorDestinationInvalid)
	if err != nil {
		return err
	}
	var missing []string
	for cur := filepath.Clean(dir); cur != parent; cur = filepath.Dir(cur) {
		missing = append(missing, cur)
	}
	for _, path := range slices.Backward(missing) {
		if err := os.Mkdir(path, 0o700); err != nil {
			return err
		}
		if err := owner.setDirectoryAccess(path); err != nil {
			return err
		}
	}
	return nil
}
