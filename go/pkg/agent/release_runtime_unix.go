//go:build !windows

package agent

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

const (
	releaseDirOpenFlags  = unix.O_RDONLY | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC
	releaseTempOpenFlags = unix.O_WRONLY | unix.O_CREAT | unix.O_EXCL | unix.O_NOFOLLOW | unix.O_CLOEXEC
	releaseTempMaxTries  = 16
	releaseFileMode      = 0o644
)

var errReleaseUpdaterOwnershipInvalid = errors.New("release updater must be owned by root")

type releaseRuntimeDir struct {
	fd int
}

func isSetuidRoot() bool {
	return os.Geteuid() == 0 && os.Getuid() != 0
}

func openReleaseRuntimeDir(runtimeRoot string, strictAncestors bool) (*releaseRuntimeDir, error) {
	if strictAncestors {
		if !filepath.IsAbs(runtimeRoot) {
			return nil, fmt.Errorf("%w: %q", errReleaseRuntimeRootUnsafe, runtimeRoot)
		}
		rel := strings.TrimPrefix(filepath.Clean(runtimeRoot), string(filepath.Separator))
		fd, err := openDirFromAnchorNoFollow(string(filepath.Separator), rel)
		if err != nil {
			return nil, err
		}
		return &releaseRuntimeDir{fd: fd}, nil
	}

	fd, err := openDirNoFollowExact(runtimeRoot)
	if err != nil {
		return nil, wrapUnsafeRuntimeRootErr(runtimeRoot, err)
	}
	return &releaseRuntimeDir{fd: fd}, nil
}

func openDirFromAnchorNoFollow(anchor, rel string) (int, error) {
	fd, err := openDirNoFollowExact(anchor)
	if err != nil {
		return -1, wrapUnsafeRuntimeRootErr(anchor, err)
	}

	trimmed := strings.Trim(rel, string(filepath.Separator))
	if trimmed == "" || trimmed == "." {
		return fd, nil
	}

	current := anchor
	for _, part := range strings.Split(trimmed, string(filepath.Separator)) {
		if !isSafeReleasePathSegment(part) {
			_ = unix.Close(fd)
			return -1, fmt.Errorf("%w: %q", errReleaseRuntimeRootUnsafe, part)
		}
		current = filepath.Join(current, part)
		next, err := openatNoEINTR(fd, part, releaseDirOpenFlags, 0)
		_ = unix.Close(fd)
		if err != nil {
			return -1, wrapUnsafeRuntimeRootErr(current, err)
		}
		fd = next
	}
	return fd, nil
}

func openDirNoFollowExact(path string) (int, error) {
	for {
		fd, err := unix.Open(path, releaseDirOpenFlags, 0)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		return fd, err
	}
}

func openatNoEINTR(dirfd int, name string, flags int, mode uint32) (int, error) {
	for {
		fd, err := unix.Openat(dirfd, name, flags, mode)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		return fd, err
	}
}

func unlinkAtNoEINTR(dirfd int, name string) error {
	for {
		err := unix.Unlinkat(dirfd, name, 0)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		return err
	}
}

func renameAtNoEINTR(fromFD int, from string, toFD int, to string) error {
	for {
		err := unix.Renameat(fromFD, from, toFD, to)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		return err
	}
}

func symlinkAtNoEINTR(target string, dirfd int, name string) error {
	for {
		err := unix.Symlinkat(target, dirfd, name)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		return err
	}
}

func wrapUnsafeRuntimeRootErr(path string, err error) error {
	if errors.Is(err, unix.ELOOP) || errors.Is(err, unix.ENOTDIR) {
		return fmt.Errorf("%w: %s: %w", errReleaseRuntimeRootUnsafe, path, err)
	}
	return fmt.Errorf("open release runtime dir %s: %w", path, err)
}

func (d *releaseRuntimeDir) Close() error {
	if d == nil || d.fd < 0 {
		return nil
	}
	fd := d.fd
	d.fd = -1
	return unix.Close(fd)
}

func (d *releaseRuntimeDir) verifyVersionDir(version string) error {
	if !isSafeReleasePathSegment(version) {
		return fmt.Errorf("%w: %q", errReleasePathSegmentInvalid, version)
	}
	versionsFD, err := openatNoEINTR(d.fd, releaseVersionsDirName, releaseDirOpenFlags, 0)
	if err != nil {
		return err
	}
	defer func() { _ = unix.Close(versionsFD) }()

	versionFD, err := openatNoEINTR(versionsFD, version, releaseDirOpenFlags, 0)
	if err != nil {
		return err
	}
	return unix.Close(versionFD)
}

func (d *releaseRuntimeDir) readCurrentLink() (string, error) {
	target, err := readlinkAt(d.fd, releaseCurrentLinkName)
	if err != nil {
		if errors.Is(err, unix.ENOENT) || errors.Is(err, os.ErrNotExist) {
			return "", errReleaseCurrentLinkMissing
		}
		return "", err
	}
	return target, nil
}

func readlinkAt(dirfd int, name string) (string, error) {
	for size := 256; size <= 64*1024; size *= 2 {
		buf := make([]byte, size)
		for {
			n, err := unix.Readlinkat(dirfd, name, buf)
			if errors.Is(err, unix.EINTR) {
				continue
			}
			if err != nil {
				return "", err
			}
			if n < len(buf) {
				return string(buf[:n]), nil
			}
			break
		}
	}
	return "", unix.ENAMETOOLONG
}

func (d *releaseRuntimeDir) writeJSONAtomically(name string, value interface{}) error {
	return writeJSONAtomicallyAt(d.fd, name, value)
}

func (d *releaseRuntimeDir) removeFileIfExists(name string) error {
	if !isSafeReleasePathSegment(name) {
		return fmt.Errorf("%w: %q", errReleasePathSegmentInvalid, name)
	}
	err := unlinkAtNoEINTR(d.fd, name)
	if errors.Is(err, unix.ENOENT) {
		return nil
	}
	return err
}

func (d *releaseRuntimeDir) switchCurrentSymlink(target string) error {
	normalizedTarget, err := normalizeReleaseSymlinkTarget(target)
	if err != nil {
		return err
	}

	tempName, err := createTempSymlinkAt(d.fd, normalizedTarget)
	if err != nil {
		return fmt.Errorf("create current release symlink: %w", err)
	}

	if err := renameAtNoEINTR(d.fd, tempName, d.fd, releaseCurrentLinkName); err != nil {
		_ = unlinkAtNoEINTR(d.fd, tempName)
		return fmt.Errorf("publish current release symlink: %w", err)
	}
	return nil
}

func createTempSymlinkAt(dirfd int, target string) (string, error) {
	for range releaseTempMaxTries {
		tempName, err := randomReleaseTempName(releaseCurrentLinkName, ".new")
		if err != nil {
			return "", err
		}
		err = symlinkAtNoEINTR(target, dirfd, tempName)
		if err == nil {
			return tempName, nil
		}
		if errors.Is(err, unix.EEXIST) {
			continue
		}
		return "", err
	}
	return "", errReleaseTempNameExhausted
}

func writeJSONAtomically(path string, value interface{}) error {
	dir := filepath.Dir(path)
	name := filepath.Base(path)
	if !isSafeReleasePathSegment(name) {
		return fmt.Errorf("%w: %q", errReleasePathSegmentInvalid, name)
	}

	dirFD, err := openDirCreateIfMissingNoFollow(dir)
	if err != nil {
		return err
	}
	defer func() { _ = unix.Close(dirFD) }()

	return writeJSONAtomicallyAt(dirFD, name, value)
}

func openDirCreateIfMissingNoFollow(dir string) (int, error) {
	fd, err := openDirNoFollowExact(dir)
	if errors.Is(err, unix.ENOENT) {
		if mkErr := os.MkdirAll(dir, 0o755); mkErr != nil {
			return -1, mkErr
		}
		fd, err = openDirNoFollowExact(dir)
	}
	if err != nil {
		return -1, err
	}
	return fd, nil
}

func writeJSONAtomicallyAt(dirfd int, name string, value interface{}) error {
	if !isSafeReleasePathSegment(name) {
		return fmt.Errorf("%w: %q", errReleasePathSegmentInvalid, name)
	}

	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}

	tempName, file, err := createTempFileAt(dirfd, name)
	if err != nil {
		return err
	}

	if err := writeSyncClose(file, data); err != nil {
		_ = unlinkAtNoEINTR(dirfd, tempName)
		return err
	}

	if err := renameAtNoEINTR(dirfd, tempName, dirfd, name); err != nil {
		_ = unlinkAtNoEINTR(dirfd, tempName)
		return err
	}
	return nil
}

func createTempFileAt(dirfd int, baseName string) (string, *os.File, error) {
	for range releaseTempMaxTries {
		tempName, err := randomReleaseTempName(baseName, ".tmp")
		if err != nil {
			return "", nil, err
		}
		fd, err := openatNoEINTR(dirfd, tempName, releaseTempOpenFlags, releaseFileMode)
		if err == nil {
			return tempName, os.NewFile(uintptr(fd), tempName), nil
		}
		if errors.Is(err, unix.EEXIST) {
			continue
		}
		return "", nil, err
	}
	return "", nil, errReleaseTempNameExhausted
}

func writeSyncClose(file *os.File, data []byte) error {
	if _, err := file.Write(data); err != nil {
		_ = file.Close()
		return err
	}
	if err := file.Sync(); err != nil {
		_ = file.Close()
		return err
	}
	return file.Close()
}

func validateRootOwnedFile(info os.FileInfo) error {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return errReleaseUpdaterOwnershipUnknown
	}
	if stat.Uid != 0 {
		return errReleaseUpdaterOwnershipInvalid
	}
	return nil
}

func fileDeviceInode(info os.FileInfo) string {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return "dev=?:ino=?"
	}

	return fmt.Sprintf("dev=%d:ino=%d", stat.Dev, stat.Ino)
}
