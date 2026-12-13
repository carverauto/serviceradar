//go:build linux

package main

import "golang.org/x/sys/unix"

func statfsAvailable(path string) (uint64, uint64, error) {
	var st unix.Statfs_t
	if err := unix.Statfs(path, &st); err != nil {
		return 0, 0, err
	}
	blockSize := st.Frsize
	if blockSize <= 0 {
		blockSize = st.Bsize
	}
	return st.Bavail, uint64(blockSize), nil
}
