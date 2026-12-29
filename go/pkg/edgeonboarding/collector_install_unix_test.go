//go:build unix

package edgeonboarding

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"syscall"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestCollectorServiceCanReadPrivateAssetsAfterEnrollment(t *testing.T) {
	uid, gid := os.Geteuid(), os.Getegid()
	if uid == 0 {
		uid, gid = 65534, 65534
	}
	owner := fileOwner{assign: true, uid: uid, gid: gid}
	dir := t.TempDir()
	material := []byte("synthetic-material")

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
		require.NoError(t, owner.writeFile(dest, material, tc.mode))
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

func TestCollectorRefusesReadOnlyDestinationsBeforeSendingToken(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can bypass directory write permissions")
	}
	for _, target := range []string{"config", "creds", "certs"} {
		t.Run(target, func(t *testing.T) {
			root := t.TempDir()
			dir := filepath.Join(root, target)
			require.NoError(t, os.Mkdir(dir, 0o700))
			keep := filepath.Join(dir, "preserve-me")
			require.NoError(t, os.WriteFile(keep, []byte("original"), 0o600))
			require.NoError(t, os.Chmod(dir, 0o555))
			t.Cleanup(func() { require.NoError(t, os.Chmod(dir, 0o700)) })

			var requests atomic.Int32
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				requests.Add(1)
				w.WriteHeader(http.StatusGone)
			}))
			defer server.Close()
			opts := CollectorEnrollOptions{
				Token: signedInstallToken(t, server.URL, "trapd.json"), HTTPClient: server.Client(),
				ConfigDir: filepath.Join(root, "config"), CertsDir: filepath.Join(root, "certs"),
				CredsDir: filepath.Join(root, "creds"),
			}
			for _, skip := range []bool{false, true} {
				opts.SkipOverwrite = skip
				err := EnrollCollectorFromToken(t.Context(), opts)
				require.Zero(t, requests.Load(), "a read-only destination spent a single-use token")
				require.ErrorIs(t, err, errCollectorDestinationInvalid)
			}
			data, err := os.ReadFile(keep)
			require.NoError(t, err)
			require.Equal(t, "original", string(data))
		})
	}
}
