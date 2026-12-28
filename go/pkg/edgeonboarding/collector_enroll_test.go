package edgeonboarding

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/BurntSushi/toml"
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
		"config/flowgger.toml":      flowggerSettings,
		"config/log-collector.toml": launcherSettings,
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
	assertInstalledCredentials(t, configDir, "flowgger.toml", scopedCredsPath, "output", "nats_creds_file")
	assertInstalledCredentials(t, configDir, "log-collector.toml", scopedCredsPath, "rules", "nats", "creds_file")
	assert.FileExists(t, scopedCredsPath)
}

func TestEnrollCollectorHostProvisionedCertsContract(t *testing.T) {
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	certFreeBundle := buildCollectorTarball(t, map[string]string{
		"config/otel.toml":          otelSettings,
		"config/log-collector.toml": launcherSettings,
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

		scopedCredsPath := filepath.Join(credsDir, defaultCollectorNATSCredsName)
		assertInstalledCredentials(t, configDir, "otel.toml", scopedCredsPath, "nats", "creds_file")
		assertInstalledCredentials(t, configDir, "log-collector.toml", scopedCredsPath, "rules", "nats", "creds_file")
		assert.FileExists(t, scopedCredsPath)
	})

	t.Run("rejects partial bundled certs even when host certs exist", func(t *testing.T) {
		partialBundle := buildCollectorTarball(t, map[string]string{
			"config/otel.toml":    otelSettings,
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

const (
	flowggerSettings = `[output]
nats_creds_file = "/etc/serviceradar/creds/nats.creds"`
	otelSettings = `[nats]
creds_file = "/etc/serviceradar/creds/nats.creds"`
	launcherSettings = `[rules.nats]
creds_file = "/etc/serviceradar/creds/nats.creds"`
)

func assertInstalledCredentials(t *testing.T, dir, name, want string, keys ...string) {
	t.Helper()
	var doc map[string]any
	_, err := toml.DecodeFile(filepath.Join(dir, name), &doc)
	require.NoError(t, err)
	var v any = doc
	for _, key := range keys {
		section, ok := v.(map[string]any)
		require.True(t, ok, "missing table for %s in %s", key, name)
		require.Contains(t, section, key, "missing setting in %s", name)
		v = section[key]
	}
	assert.Equal(t, want, v, "credential location for %s", name)
}

func TestEnrollCollectorInstallsRoleScopedNATSCredsAndRewritesConfig(t *testing.T) {
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	dir := t.TempDir()
	configDir := filepath.Join(dir, "config")
	certsDir := filepath.Join(dir, "certs")
	credsDir := filepath.Join(dir, "creds")

	bundle := buildCollectorTarball(t, map[string]string{
		"config/collector.toml":   flowggerSettings,
		"certs/collector.pem":     "cert",
		"certs/collector-key.pem": "key",
		"certs/ca-chain.pem":      "ca",
		"creds/nats.creds":        "collector-creds",
	})
	var expectedToken string
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, "/api/collectors/collector-pkg/bundle", r.URL.Path)
		assert.Equal(t, expectedToken, r.Header.Get(downloadTokenHeader))
		_, err := w.Write(bundle)
		assert.NoError(t, err)
	}))
	defer server.Close()

	token := signedCollectorToken(t, server.URL, "collector-pkg", "collector-secret")
	expectedToken = token
	err := EnrollCollectorFromToken(context.Background(), CollectorEnrollOptions{
		Token:      token,
		ConfigDir:  configDir,
		CertsDir:   certsDir,
		CredsDir:   credsDir,
		HTTPClient: server.Client(),
	})
	require.NoError(t, err)

	scopedCredsPath := filepath.Join(credsDir, defaultCollectorNATSCredsName)
	creds, err := os.ReadFile(scopedCredsPath)
	require.NoError(t, err)
	assert.Equal(t, "collector-creds", string(creds))
	assert.False(t, fileExists(filepath.Join(credsDir, bundleCollectorNATSCredsName)))

	assertInstalledCredentials(t, configDir, "collector.toml", scopedCredsPath, "output", "nats_creds_file")
}

func TestParseCollectorTokenRequiresHTTPS(t *testing.T) {
	token := signedCollectorToken(t, "http://demo.serviceradar.cloud", "pkg-1", "secret")
	_, err := parseCollectorToken(token, "")
	require.ErrorIs(t, err, ErrCoreAPIURLMustUseHTTPS)
}

func TestParseCollectorTokenExplicitBaseURLOverridesEmbeddedURL(t *testing.T) {
	token := signedCollectorToken(t, "https://stale.example.com", "pkg-1", "secret")
	payload, err := parseCollectorToken(token, "https://current.example.com/")
	require.NoError(t, err)
	require.Equal(t, "https://current.example.com", payload.BaseURL)
}

func TestParseCollectorTokenRejectsUnsignedFormats(t *testing.T) {
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	_, err := parseCollectorToken("collectorpkg-v1:abc", "https://demo.serviceradar.cloud")
	require.ErrorIs(t, err, ErrCollectorTokenInvalid)

	legacyRaw := base64.RawURLEncoding.EncodeToString([]byte(`{"u":"https://demo","p":"pkg-1","t":"secret"}`))
	_, err = parseCollectorToken(legacyRaw, "https://demo.serviceradar.cloud")
	require.ErrorIs(t, err, ErrCollectorTokenInvalid)
}

func signedCollectorToken(t *testing.T, baseURL, packageID, secret string) string {
	t.Helper()
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	seed, err := base64.StdEncoding.DecodeString(testOnboardingTokenPrivateKey)
	require.NoError(t, err)

	privateKey := ed25519.NewKeyFromSeed(seed)
	payload := map[string]any{
		"u": baseURL,
		"p": packageID,
		"t": secret,
	}

	data, err := json.Marshal(payload)
	require.NoError(t, err)

	signature := ed25519.Sign(privateKey, data)
	return collectorTokenV2Prefix +
		base64.RawURLEncoding.EncodeToString(data) +
		onboardingTokenSignatureSep +
		base64.RawURLEncoding.EncodeToString(signature)
}

func TestNewBundleDownloadRequestUsesPostAndHeader(t *testing.T) {
	t.Parallel()

	req, err := newBundleDownloadRequest(
		context.Background(),
		"https://demo.serviceradar.cloud/api/edge-packages/pkg-1/bundle",
		"token-123",
	)
	require.NoError(t, err)

	assert.Equal(t, http.MethodPost, req.Method)
	assert.Equal(
		t,
		"https://demo.serviceradar.cloud/api/edge-packages/pkg-1/bundle",
		req.URL.String(),
	)
	assert.Equal(t, "token-123", req.Header.Get(downloadTokenHeader))
}
