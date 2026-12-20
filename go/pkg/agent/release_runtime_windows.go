//go:build windows

package agent

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
)

type releaseRuntimeDir struct {
	root string
}

func isSetuidRoot() bool {
	return false
}

func openReleaseRuntimeDir(runtimeRoot string, _ bool) (*releaseRuntimeDir, error) {
	info, err := os.Lstat(runtimeRoot)
	if err != nil {
		return nil, fmt.Errorf("open release runtime dir %s: %w", runtimeRoot, err)
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return nil, fmt.Errorf("%w: %s", errReleaseRuntimeRootUnsafe, runtimeRoot)
	}
	return &releaseRuntimeDir{root: runtimeRoot}, nil
}

func (d *releaseRuntimeDir) Close() error {
	return nil
}

func (d *releaseRuntimeDir) verifyVersionDir(version string) error {
	if !isSafeReleasePathSegment(version) {
		return fmt.Errorf("%w: %q", errReleasePathSegmentInvalid, version)
	}
	versionsPath := filepath.Join(d.root, releaseVersionsDirName)
	versionsInfo, err := os.Lstat(versionsPath)
	if err != nil {
		return err
	}
	if versionsInfo.Mode()&os.ModeSymlink != 0 || !versionsInfo.IsDir() {
		return fmt.Errorf("%w: %s", errReleaseRuntimeRootUnsafe, versionsPath)
	}
	versionPath := filepath.Join(versionsPath, version)
	versionInfo, err := os.Lstat(versionPath)
	if err != nil {
		return err
	}
	if versionInfo.Mode()&os.ModeSymlink != 0 || !versionInfo.IsDir() {
		return fmt.Errorf("%w: %s", errReleaseRuntimeRootUnsafe, versionPath)
	}
	return nil
}

func (d *releaseRuntimeDir) readCurrentLink() (string, error) {
	target, err := os.Readlink(filepath.Join(d.root, releaseCurrentLinkName))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return "", errReleaseCurrentLinkMissing
		}
		return "", err
	}
	return target, nil
}

func (d *releaseRuntimeDir) writeJSONAtomically(name string, value interface{}) error {
	if !isSafeReleasePathSegment(name) {
		return fmt.Errorf("%w: %q", errReleasePathSegmentInvalid, name)
	}
	return writeJSONAtomically(filepath.Join(d.root, name), value)
}

func (d *releaseRuntimeDir) removeFileIfExists(name string) error {
	if !isSafeReleasePathSegment(name) {
		return fmt.Errorf("%w: %q", errReleasePathSegmentInvalid, name)
	}
	err := os.Remove(filepath.Join(d.root, name))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

func (d *releaseRuntimeDir) switchCurrentSymlink(target string) error {
	normalizedTarget, err := normalizeReleaseSymlinkTarget(target)
	if err != nil {
		return err
	}
	currentPath := filepath.Join(d.root, releaseCurrentLinkName)
	tempPath, err := createTempSymlinkWindows(d.root, normalizedTarget)
	if err != nil {
		return fmt.Errorf("create current release symlink: %w", err)
	}
	if err := os.Rename(tempPath, currentPath); err != nil {
		_ = os.Remove(tempPath)
		return fmt.Errorf("publish current release symlink: %w", err)
	}
	return nil
}

func createTempSymlinkWindows(root, target string) (string, error) {
	for range 16 {
		tempName, err := randomReleaseTempName(releaseCurrentLinkName, ".new")
		if err != nil {
			return "", err
		}
		candidate := filepath.Join(root, tempName)
		err = os.Symlink(target, candidate)
		if err == nil {
			return candidate, nil
		}
		if !errors.Is(err, os.ErrExist) {
			return "", err
		}
	}
	return "", errReleaseTempNameExhausted
}

func writeJSONAtomically(path string, value interface{}) error {
	dir := filepath.Dir(path)
	name := filepath.Base(path)
	if !isSafeReleasePathSegment(name) {
		return fmt.Errorf("%w: %q", errReleasePathSegmentInvalid, name)
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return fmt.Errorf("%w: %s", errReleaseRuntimeRootUnsafe, dir)
	}

	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}

	tempFile, err := os.CreateTemp(dir, "."+name+".*.tmp")
	if err != nil {
		return err
	}
	tempPath := tempFile.Name()
	if err := writeTempFileWindows(tempFile, data); err != nil {
		_ = os.Remove(tempPath)
		return err
	}
	if err := os.Rename(tempPath, path); err != nil {
		_ = os.Remove(tempPath)
		return err
	}
	return nil
}

func writeTempFileWindows(tempFile *os.File, data []byte) error {
	if err := tempFile.Chmod(0o644); err != nil {
		_ = tempFile.Close()
		return err
	}
	if _, err := tempFile.Write(data); err != nil {
		_ = tempFile.Close()
		return err
	}
	if err := tempFile.Sync(); err != nil {
		_ = tempFile.Close()
		return err
	}
	return tempFile.Close()
}

func validateRootOwnedFile(info os.FileInfo) error {
	return errReleaseUpdaterOwnershipUnknown
}

func fileDeviceInode(os.FileInfo) string {
	return "dev=?:ino=?"
}
