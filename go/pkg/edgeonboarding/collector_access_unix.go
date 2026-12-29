//go:build unix

package edgeonboarding

import (
	"os"
	"path/filepath"
	"slices"
	"syscall"
)

// srctl can run under sudo while the packaged collector runs as serviceradar.
// Check the service user's read bit and search permission on both the installed
// path and the target of a provisioned certificate symlink.
func (owner fileOwner) canReadCert(path string, info os.FileInfo) bool {
	if !owner.assign {
		return true
	}
	if !owner.hasPermission(info, 0o4) || !owner.canTraverseDir(filepath.Dir(path)) {
		return false
	}
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		return false
	}
	dir := filepath.Dir(resolved)
	return dir == filepath.Dir(path) || owner.canTraverse(dir)
}

func (owner fileOwner) canTraverseDir(dir string) bool {
	if !owner.assign {
		return true
	}
	clean := filepath.Clean(dir)
	if !owner.canTraverse(clean) {
		return false
	}
	resolved, err := filepath.EvalSymlinks(clean)
	if err != nil {
		return false
	}
	return resolved == clean || owner.canTraverse(resolved)
}

func (owner fileOwner) canTraverse(dir string) bool {
	for {
		info, err := os.Stat(dir)
		if err != nil || !info.IsDir() || !owner.hasPermission(info, 0o1) {
			return false
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return true
		}
		dir = parent
	}
}

func (owner fileOwner) hasPermission(info os.FileInfo, bit os.FileMode) bool {
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return false
	}
	switch {
	case owner.uid == int(st.Uid):
		bit <<= 6
	case owner.gid == int(st.Gid) || slices.Contains(owner.groups, int(st.Gid)):
		bit <<= 3
	}
	return info.Mode().Perm()&bit != 0
}
