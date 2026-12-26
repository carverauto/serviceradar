package grpc

import (
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/models"
)

// writeInterruptedRenewal fills dir as a renewal that stopped after writing the
// bundle leaves it: the key on disk does not match the certificate. It returns the
// security config that loads the pair and the key the bundle holds.
func writeInterruptedRenewal(t *testing.T, dir string) (*models.SecurityConfig, []byte) {
	t.Helper()

	caCert, caKey, caPEM := generateTestCAPEM(t)
	now := time.Now().UTC()
	certPEM, _ := generateTestLeafPEM(t, caCert, caKey, 4001, now.Add(-time.Hour), now.Add(2*time.Hour))
	newCertPEM, newKeyPEM := generateTestLeafPEM(t, caCert, caKey, 4002, now.Add(-time.Minute), now.Add(4*time.Hour))
	bundle := append(append([]byte{}, newCertPEM...), newKeyPEM...)

	for name, data := range map[string][]byte{
		"root.pem":             caPEM,
		"component.pem":        certPEM,
		"component-key.pem":    newKeyPEM,
		"component-bundle.pem": bundle,
	} {
		require.NoError(t, os.WriteFile(filepath.Join(dir, name), data, 0o600))
	}

	return &models.SecurityConfig{
		Mode:    SecurityModeMTLS,
		Role:    models.RoleAgent,
		CertDir: dir,
		TLS: models.TLSConfig{
			CertFile: "component.pem",
			KeyFile:  "component-key.pem",
			CAFile:   "root.pem",
		},
	}, newKeyPEM
}

// Another process may have a leftover temporary file open. Restoring the key from
// the bundle must not write it into that file.
func TestSelfHealReplacesLeftoverTempFile(t *testing.T) {
	dir := t.TempDir()
	cfg, key := writeInterruptedRenewal(t, dir)

	leftover := filepath.Join(dir, ".component-key.pem.tmp")
	require.NoError(t, os.WriteFile(leftover, []byte("leftover"), 0o644))
	file, err := os.Open(leftover)
	require.NoError(t, err)
	defer func() { _ = file.Close() }()

	provider, err := NewMTLSProvider(cfg, createTestLogger(t))
	require.NoError(t, err)
	defer func() { _ = provider.Close() }()

	data, err := io.ReadAll(file)
	require.NoError(t, err)
	require.Equal(t, "leftover", string(data))

	written, err := os.ReadFile(filepath.Join(dir, "component-key.pem"))
	require.NoError(t, err)
	require.Equal(t, key, written)
}
