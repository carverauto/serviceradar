//go:build unix

package edgeonboarding

import (
	"os"
	"path/filepath"
	"syscall"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestCollectorServiceCanReadPrivateAssetsAfterEnrollment(t *testing.T) {
	uid, gid := os.Geteuid(), os.Getegid()
	if uid == 0 {
		uid, gid = 65534, 65534
	}
	owner := collectorFileOwner{assign: true, uid: uid, gid: gid}
	dir := t.TempDir()
	source := filepath.Join(dir, "input")
	require.NoError(t, os.WriteFile(source, []byte("synthetic-material"), 0o600))

	for _, tc := range []struct {
		name string
		mode os.FileMode
	}{
		{"collector-key.pem", 0o600},
		{defaultCollectorNATSCredsName, 0o600},
		{"collector.pem", 0o644},
		{"ca-chain.pem", 0o644},
	} {
		dest := filepath.Join(dir, tc.name)
		require.NoError(t, owner.copyFile(source, dest, tc.mode))
		assertOwnerAndMode(t, dest, uid, gid, tc.mode)
	}

	for _, name := range []string{"log-collector.toml", "flowgger.toml", "otel.toml"} {
		dest := filepath.Join(dir, name)
		require.NoError(t, os.WriteFile(dest, []byte("packaged-default"), 0o644))
		require.NoError(t, owner.writeFile(dest, []byte("enrolled-config"), 0o644))
		assertOwnerAndMode(t, dest, uid, gid, 0o644)
	}
}

func assertOwnerAndMode(t *testing.T, path string, uid, gid int, mode os.FileMode) {
	t.Helper()
	info, err := os.Stat(path)
	require.NoError(t, err)
	stat, ok := info.Sys().(*syscall.Stat_t)
	require.True(t, ok)
	require.EqualValues(t, uid, stat.Uid)
	require.EqualValues(t, gid, stat.Gid)
	require.Equal(t, mode, info.Mode().Perm())
}
