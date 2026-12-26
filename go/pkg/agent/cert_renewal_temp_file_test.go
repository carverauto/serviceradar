package agent

import (
	"io"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

// An interrupted renewal leaves its temporary files behind, and another process may
// have them open. The next renewal must not write a private key into them.
func TestRenewalReplacesLeftoverTempFiles(t *testing.T) {
	dir := t.TempDir()
	key := []byte("synthetic-key")

	names := []string{".component-key.pem.tmp", ".component-bundle.pem.tmp"}
	open := make([]*os.File, 0, len(names))
	for _, name := range names {
		path := filepath.Join(dir, name)
		require.NoError(t, os.WriteFile(path, []byte("leftover"), 0o644))
		file, err := os.Open(path)
		require.NoError(t, err)
		t.Cleanup(func() { _ = file.Close() })
		open = append(open, file)
	}

	keyPath := filepath.Join(dir, "component-key.pem")
	require.NoError(t, WriteRenewedCertificateAtomically(
		filepath.Join(dir, "component.pem"), keyPath, []byte("synthetic-ca"), []byte("synthetic-cert"), key, CertRenewalWriteHooks{}))

	for _, file := range open {
		data, err := io.ReadAll(file)
		require.NoError(t, err)
		require.Equal(t, "leftover", string(data), file.Name())
	}
	written, err := os.ReadFile(keyPath)
	require.NoError(t, err)
	require.Equal(t, key, written)
}
