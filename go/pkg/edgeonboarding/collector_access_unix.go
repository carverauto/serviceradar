//go:build unix

package edgeonboarding

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
)

const maxSymlinkHops = 255

// srctl can run under sudo while the packaged collector runs as serviceradar.
// Check the service user's read bit and search permission across every
// directory traversed, including intermediate symlink hops.
func (owner fileOwner) canReadCert(path string) bool {
	if !owner.assign {
		return true
	}
	info, ok := owner.resolveAccessible(path)
	return ok && info.Mode().IsRegular() && owner.hasPermission(info, 0o4)
}

func (owner fileOwner) canTraverseDir(dir string) bool {
	if !owner.assign {
		return true
	}
	info, ok := owner.resolveAccessible(dir)
	return ok && info.IsDir() && owner.hasPermission(info, 0o1)
}

func (owner fileOwner) resolveAccessible(path string) (os.FileInfo, bool) {
	if path == "" {
		return nil, false
	}
	cur := "."
	if strings.HasPrefix(path, "/") {
		cur = "/"
	}
	remaining := splitUnixPath(path)
	if len(remaining) == 0 {
		info, err := os.Lstat(cur)
		return info, err == nil
	}
	if !owner.isTraversableDir(cur) {
		return nil, false
	}
	for hops := 0; len(remaining) > 0; {
		part := remaining[0]
		remaining = remaining[1:]
		if part == "." {
			continue
		}
		if part == ".." {
			cur = filepath.Join(cur, "..")
			if !owner.isTraversableDir(cur) {
				return nil, false
			}
			continue
		}
		next := filepath.Join(cur, part)
		info, err := os.Lstat(next)
		if err != nil {
			return nil, false
		}
		if info.Mode()&os.ModeSymlink != 0 {
			hops++
			var ok bool
			cur, remaining, ok = owner.followSymlink(cur, next, remaining, hops)
			if !ok {
				return nil, false
			}
			continue
		}
		if len(remaining) == 0 {
			return info, true
		}
		if !info.IsDir() || !owner.hasPermission(info, 0o1) {
			return nil, false
		}
		cur = next
	}
	info, err := os.Lstat(cur)
	return info, err == nil
}

func (owner fileOwner) followSymlink(cur, link string, remaining []string, hops int) (string, []string, bool) {
	if hops > maxSymlinkHops {
		return "", nil, false
	}
	target, err := os.Readlink(link)
	if err != nil || target == "" {
		return "", nil, false
	}
	if strings.HasPrefix(target, "/") {
		cur = "/"
		if !owner.isTraversableDir(cur) {
			return "", nil, false
		}
	}
	return cur, append(splitUnixPath(target), remaining...), true
}

func (owner fileOwner) isTraversableDir(dir string) bool {
	info, err := os.Lstat(dir)
	return err == nil && info.IsDir() && owner.hasPermission(info, 0o1)
}

func splitUnixPath(path string) []string {
	var parts []string
	for _, part := range strings.Split(path, "/") {
		if part != "" {
			parts = append(parts, part)
		}
	}
	if len(parts) > 0 && strings.HasSuffix(path, "/") {
		parts = append(parts, ".")
	}
	return parts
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
