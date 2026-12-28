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
	require.NoError(t, os.WriteFile(source, []byte("synthetic-private-material"), 0o600))
	for _, name := range []string{"collector-key.pem", defaultCollectorNATSCredsName} {
		dest := filepath.Join(dir, name)
		require.NoError(t, owner.copyPrivate(source, dest))
		info, err := os.Stat(dest)
		require.NoError(t, err)
		stat, ok := info.Sys().(*syscall.Stat_t)
		require.True(t, ok)
		require.EqualValues(t, uid, stat.Uid)
		require.EqualValues(t, gid, stat.Gid)
		require.Equal(t, os.FileMode(0o600), info.Mode().Perm())
	}
}
