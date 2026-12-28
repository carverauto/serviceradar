package edgeonboarding

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func buildCollectorTarball(t *testing.T, files map[string]string) []byte {
	t.Helper()

	var archive bytes.Buffer
	gzw := gzip.NewWriter(&archive)
	tw := tar.NewWriter(gzw)

	for name, body := range files {
		data := []byte(body)
		hdr := &tar.Header{
			Name: "collector-package/" + name,
			Size: int64(len(data)),
			Mode: 0o600,
		}
		require.NoError(t, tw.WriteHeader(hdr))
		_, err := tw.Write(data)
		require.NoError(t, err)
	}

	require.NoError(t, tw.Close())
	require.NoError(t, gzw.Close())
	return archive.Bytes()
}

func TestEnrollCollectorSendsSignedTokenAndInstallsAllConfigs(t *testing.T) {
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	dir := t.TempDir()
	configDir := filepath.Join(dir, "config")
	certsDir := filepath.Join(dir, "certs")
	credsDir := filepath.Join(dir, "creds")

	bundle := buildCollectorTarball(t, map[string]string{
		"config/flowgger.toml":      `nats_creds_file = "/etc/serviceradar/creds/nats.creds"`,
		"config/log-collector.toml": `creds_file = "/etc/serviceradar/creds/nats.creds"`,
		"certs/collector.pem":       "bundled-cert\n",
		"certs/collector-key.pem":   "bundled-key\n",
		"certs/ca-chain.pem":        "bundled-ca\n",
		"creds/nats.creds":          "collector-creds",
	})

	var receivedHeader string
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, http.MethodPost, r.Method)
		assert.Equal(t, "/api/collectors/flowgger-pkg/bundle", r.URL.Path)
		receivedHeader = r.Header.Get(downloadTokenHeader)
		_, _ = w.Write(bundle)
	}))
	defer server.Close()

	token := signedCollectorToken(t, server.URL, "flowgger-pkg", "raw-secret-only")
	err := EnrollCollectorFromToken(context.Background(), CollectorEnrollOptions{
		Token:      token,
		ConfigDir:  configDir,
		CertsDir:   certsDir,
		CredsDir:   credsDir,
		ConfigFile: "flowgger.toml",
		HTTPClient: server.Client(),
	})
	require.NoError(t, err)

	assert.Equal(t, token, receivedHeader)
	assert.NotEqual(t, "raw-secret-only", receivedHeader)

	scopedCredsPath := filepath.Join(credsDir, defaultCollectorNATSCredsName)
	for _, name := range []string{"flowgger.toml", "log-collector.toml"} {
		data, readErr := os.ReadFile(filepath.Join(configDir, name))
		require.NoError(t, readErr, "expected %s to be installed", name)
		assert.Contains(t, string(data), scopedCredsPath)
		assert.NotContains(t, string(data), legacySharedNATSCredsPath)
	}
}

func TestEnrollCollectorHostProvisionedCertsContract(t *testing.T) {
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	certFreeBundle := buildCollectorTarball(t, map[string]string{
		"config/otel.toml":          `creds_file = "/etc/serviceradar/creds/nats.creds"`,
		"config/log-collector.toml": `creds_file = "/etc/serviceradar/creds/nats.creds"`,
		"creds/nats.creds":          "otel-creds",
	})

	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(certFreeBundle)
	}))
	defer server.Close()

	token := signedCollectorToken(t, server.URL, "otel-pkg", "otel-secret")

	t.Run("rejects cert-free bundle when host certs are missing", func(t *testing.T) {
		dir := t.TempDir()
		configDir := filepath.Join(dir, "config")
		certsDir := filepath.Join(dir, "certs")
		credsDir := filepath.Join(dir, "creds")

		err := EnrollCollectorFromToken(context.Background(), CollectorEnrollOptions{
			Token:      token,
			ConfigDir:  configDir,
			CertsDir:   certsDir,
			CredsDir:   credsDir,
			HTTPClient: server.Client(),
		})
		require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
		assert.False(t, fileExists(filepath.Join(configDir, "otel.toml")))
		assert.False(t, fileExists(filepath.Join(configDir, "log-collector.toml")))
		assert.False(t, fileExists(filepath.Join(credsDir, defaultCollectorNATSCredsName)))
	})

	t.Run("accepts cert-free bundle when host certs are provisioned", func(t *testing.T) {
		dir := t.TempDir()
		configDir := filepath.Join(dir, "config")
		certsDir := filepath.Join(dir, "certs")
		credsDir := filepath.Join(dir, "creds")

		require.NoError(t, os.MkdirAll(certsDir, 0o755))
		require.NoError(t, os.WriteFile(filepath.Join(certsDir, "collector.pem"), []byte("host-cert\n"), 0o644))
		require.NoError(t, os.WriteFile(filepath.Join(certsDir, "collector-key.pem"), []byte("host-key\n"), 0o600))
		require.NoError(t, os.WriteFile(filepath.Join(certsDir, "ca-chain.pem"), []byte("host-ca\n"), 0o644))

		err := EnrollCollectorFromToken(context.Background(), CollectorEnrollOptions{
			Token:         token,
			ConfigDir:     configDir,
			CertsDir:      certsDir,
			CredsDir:      credsDir,
			SkipOverwrite: true,
			HTTPClient:    server.Client(),
		})
		require.NoError(t, err)

		certData, err := os.ReadFile(filepath.Join(certsDir, "collector.pem"))
		require.NoError(t, err)
		assert.Equal(t, "host-cert\n", string(certData))

		for _, name := range []string{"otel.toml", "log-collector.toml"} {
			assert.FileExists(t, filepath.Join(configDir, name))
		}
		assert.FileExists(t, filepath.Join(credsDir, defaultCollectorNATSCredsName))
	})

	t.Run("rejects partial bundled certs even when host certs exist", func(t *testing.T) {
		partialBundle := buildCollectorTarball(t, map[string]string{
			"config/otel.toml":    `creds_file = "/etc/serviceradar/creds/nats.creds"`,
			"certs/collector.pem": "only-cert\n",
			"creds/nats.creds":    "otel-creds",
		})
		partialServer := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = w.Write(partialBundle)
		}))
		defer partialServer.Close()

		dir := t.TempDir()
		configDir := filepath.Join(dir, "config")
		certsDir := filepath.Join(dir, "certs")
		credsDir := filepath.Join(dir, "creds")
		require.NoError(t, os.MkdirAll(certsDir, 0o755))
		require.NoError(t, os.WriteFile(filepath.Join(certsDir, "collector.pem"), []byte("host-cert\n"), 0o644))
		require.NoError(t, os.WriteFile(filepath.Join(certsDir, "collector-key.pem"), []byte("host-key\n"), 0o600))
		require.NoError(t, os.WriteFile(filepath.Join(certsDir, "ca-chain.pem"), []byte("host-ca\n"), 0o644))

		partialToken := signedCollectorToken(t, partialServer.URL, "otel-pkg", "otel-secret")
		err := EnrollCollectorFromToken(context.Background(), CollectorEnrollOptions{
			Token:      partialToken,
			ConfigDir:  configDir,
			CertsDir:   certsDir,
			CredsDir:   credsDir,
			HTTPClient: partialServer.Client(),
		})
		require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
		assert.False(t, fileExists(filepath.Join(configDir, "otel.toml")))
	})
}
