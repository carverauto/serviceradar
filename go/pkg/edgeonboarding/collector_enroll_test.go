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
	"sync/atomic"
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

	token := signedCollectorToken(t, server.URL, "flowgger-pkg", "raw-secret-only", "flowgger.toml")
	err := EnrollCollectorFromToken(context.Background(), CollectorEnrollOptions{
		Token:      token,
		ConfigDir:  configDir,
		CertsDir:   certsDir,
		CredsDir:   credsDir,
		ConfigFile: "otel.toml",
		HTTPClient: server.Client(),
	})
	require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
	assert.Empty(t, receivedHeader)

	err = EnrollCollectorFromToken(context.Background(), CollectorEnrollOptions{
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
	assertInstalledSetting(t, configDir, "flowgger.toml", scopedCredsPath, "output", "nats_creds_file")
	assertInstalledSetting(t, configDir, "log-collector.toml", scopedCredsPath, "rules", "nats", "creds_file")
	assert.FileExists(t, scopedCredsPath)
}

func newSingleUseCollectorServer(t *testing.T, bundle []byte, hasBundledCerts bool) (*httptest.Server, *atomic.Bool) {
	t.Helper()
	var consumed atomic.Bool
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if consumed.Load() {
			w.WriteHeader(http.StatusConflict)
			_, _ = w.Write([]byte(`{"error":"package is not ready for download"}`))
			return
		}
		hostCerts := r.Header.Get(hostCertsHeader)
		skipOverwrite := r.Header.Get(skipOverwriteHeader) == "true"
		if !hasBundledCerts && hostCerts != "" && hostCerts != hostCertsComplete {
			w.Header().Set(preflightErrorHeader, preflightHostCertsRequired)
			w.WriteHeader(http.StatusPreconditionFailed)
			_, _ = w.Write([]byte(`{"error":"host TLS certificates are required before enrollment"}`))
			return
		}
		if hasBundledCerts && skipOverwrite && hostCerts != "" && hostCerts != hostCertsAbsent {
			w.Header().Set(preflightErrorHeader, preflightCertsExist)
			w.WriteHeader(http.StatusPreconditionFailed)
			_, _ = w.Write([]byte(`{"error":"collector certificates already exist"}`))
			return
		}
		consumed.Store(true)
		_, _ = w.Write(bundle)
	}))
	t.Cleanup(srv.Close)
	return srv, &consumed
}

func TestEnrollCollectorHostProvisionedCertsContract(t *testing.T) {
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	certFreeBundle := buildCollectorTarball(t, map[string]string{
		"config/otel.toml":          otelSettings,
		"config/log-collector.toml": otelLauncherSettings,
		"creds/nats.creds":          "otel-creds",
	})
	bundledCertsBundle := buildCollectorTarball(t, map[string]string{
		"config/otel.toml":          otelSettings,
		"config/log-collector.toml": otelLauncherSettings,
		"certs/collector.pem":       "bundled-cert\n",
		"certs/collector-key.pem":   "bundled-key\n",
		"certs/ca-chain.pem":        "bundled-ca\n",
		"creds/nats.creds":          "otel-creds",
	})

	t.Run("preserves single-use token when host certs are missing or partial under force", func(t *testing.T) {
		server, consumed := newSingleUseCollectorServer(t, certFreeBundle, false)
		token := signedCollectorToken(t, server.URL, "otel-pkg", "otel-secret", "otel.toml")

		dir := t.TempDir()
		configDir := filepath.Join(dir, "config")
		certsDir := filepath.Join(dir, "certs")
		credsDir := filepath.Join(dir, "creds")
		require.NoError(t, os.MkdirAll(configDir, 0o755))
		require.NoError(t, os.WriteFile(filepath.Join(configDir, "otel.toml"), []byte("packaged-default"), 0o644))

		opts := CollectorEnrollOptions{
			Token:      token,
			ConfigDir:  configDir,
			CertsDir:   certsDir,
			CredsDir:   credsDir,
			HTTPClient: server.Client(),
		}
		err := EnrollCollectorFromToken(context.Background(), opts)
		require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
		assert.False(t, consumed.Load())
		assert.False(t, fileExists(filepath.Join(configDir, "log-collector.toml")))
		assert.False(t, fileExists(filepath.Join(credsDir, defaultCollectorNATSCredsName)))

		require.NoError(t, os.MkdirAll(certsDir, 0o755))
		require.NoError(t, os.WriteFile(filepath.Join(certsDir, "collector.pem"), []byte("host-cert\n"), 0o644))
		err = EnrollCollectorFromToken(context.Background(), opts)
		require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
		assert.False(t, consumed.Load())

		require.NoError(t, os.WriteFile(filepath.Join(certsDir, "collector-key.pem"), []byte("host-key\n"), 0o600))
		require.NoError(t, os.WriteFile(filepath.Join(certsDir, "ca-chain.pem"), []byte("host-ca\n"), 0o644))
		require.NoError(t, EnrollCollectorFromToken(context.Background(), opts))
		assert.True(t, consumed.Load())

		scopedCredsPath := filepath.Join(credsDir, defaultCollectorNATSCredsName)
		assertInstalledSetting(t, configDir, "otel.toml", scopedCredsPath, "nats", "creds_file")
		assertInstalledSetting(t, configDir, "otel.toml", filepath.Join(certsDir, "ca-chain.pem"), "nats", "tls", "ca_file")
		assertInstalledSetting(t, configDir, "log-collector.toml", filepath.Join(configDir, "otel.toml"), "otel", "config_file")
	})

	t.Run("preserves single-use token when bundled certs conflict under skip-overwrite", func(t *testing.T) {
		server, consumed := newSingleUseCollectorServer(t, bundledCertsBundle, true)
		token := signedCollectorToken(t, server.URL, "otel-pkg", "otel-secret", "otel.toml")

		dir := t.TempDir()
		configDir := filepath.Join(dir, "config")
		certsDir := filepath.Join(dir, "certs")
		credsDir := filepath.Join(dir, "creds")
		require.NoError(t, os.MkdirAll(certsDir, 0o755))
		require.NoError(t, os.WriteFile(filepath.Join(certsDir, "collector.pem"), []byte("existing-cert\n"), 0o644))

		opts := CollectorEnrollOptions{
			Token:         token,
			ConfigDir:     configDir,
			CertsDir:      certsDir,
			CredsDir:      credsDir,
			SkipOverwrite: true,
			HTTPClient:    server.Client(),
		}
		err := EnrollCollectorFromToken(context.Background(), opts)
		require.ErrorIs(t, err, ErrCollectorCertsExist)
		assert.False(t, consumed.Load())
		assert.False(t, fileExists(filepath.Join(configDir, "otel.toml")))

		opts.SkipOverwrite = false
		require.NoError(t, EnrollCollectorFromToken(context.Background(), opts))
		assert.True(t, consumed.Load())
		certData, err := os.ReadFile(filepath.Join(certsDir, "collector.pem"))
		require.NoError(t, err)
		assert.Equal(t, "bundled-cert\n", string(certData))
	})

	t.Run("accepts cert-free bundle when host certs are provisioned", func(t *testing.T) {
		server, consumed := newSingleUseCollectorServer(t, certFreeBundle, false)
		token := signedCollectorToken(t, server.URL, "otel-pkg", "otel-secret", "otel.toml")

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
		assert.True(t, consumed.Load())

		certData, err := os.ReadFile(filepath.Join(certsDir, "collector.pem"))
		require.NoError(t, err)
		assert.Equal(t, "host-cert\n", string(certData))

		scopedCredsPath := filepath.Join(credsDir, defaultCollectorNATSCredsName)
		assertInstalledSetting(t, configDir, "otel.toml", scopedCredsPath, "nats", "creds_file")
		assertInstalledSetting(t, configDir, "log-collector.toml", filepath.Join(configDir, "otel.toml"), "otel", "config_file")
		assert.FileExists(t, scopedCredsPath)
	})

	t.Run("rejects partial bundled certs even when host certs exist", func(t *testing.T) {
		partialBundle := buildCollectorTarball(t, map[string]string{
			"config/otel.toml":          otelSettings,
			"config/log-collector.toml": otelLauncherSettings,
			"certs/collector.pem":       "only-cert\n",
			"creds/nats.creds":          "otel-creds",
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

		partialToken := signedCollectorToken(t, partialServer.URL, "otel-pkg", "otel-secret", "otel.toml")
		err := EnrollCollectorFromToken(context.Background(), CollectorEnrollOptions{
			Token:      partialToken,
			ConfigDir:  configDir,
			CertsDir:   certsDir,
			CredsDir:   credsDir,
			HTTPClient: partialServer.Client(),
		})
		require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
		require.ErrorContains(t, err, "partial bundled certificates")
		assert.False(t, fileExists(filepath.Join(configDir, "otel.toml")))
		assert.False(t, fileExists(filepath.Join(configDir, "log-collector.toml")))
		certData, err := os.ReadFile(filepath.Join(certsDir, "collector.pem"))
		require.NoError(t, err)
		assert.Equal(t, "host-cert\n", string(certData))
	})
}

const (
	flowggerSettings = `[output]
nats_creds_file = "/etc/serviceradar/creds/nats-collector.creds"`
	otelSettings = `[nats]
creds_file = "/etc/serviceradar/creds/nats-collector.creds"
[nats.tls]
cert_file = "/etc/serviceradar/certs/collector.pem"
key_file = "/etc/serviceradar/certs/collector-key.pem"
ca_file = "/etc/serviceradar/certs/ca-chain.pem"
[grpc_tls]
cert_file = "/etc/serviceradar/certs/collector.pem"
key_file = "/etc/serviceradar/certs/collector-key.pem"
ca_file = "/etc/serviceradar/certs/ca-chain.pem"`
	syslogLauncher = `[flowgger]
enabled = true
config_file = "/etc/serviceradar/flowgger.toml"
[otel]
enabled = false
config_file = "/etc/serviceradar/otel.toml"
`
	launcherSettings = syslogLauncher + `[rules.nats]
creds_file = "/etc/serviceradar/creds/nats-collector.creds"`
)

func assertInstalledSetting(t *testing.T, dir, name, want string, keys ...string) {
	t.Helper()
	var doc map[string]any
	data, err := os.ReadFile(filepath.Join(dir, name))
	require.NoError(t, err)
	if filepath.Ext(name) == ".json" {
		require.NoError(t, json.Unmarshal(data, &doc))
	} else {
		require.NoError(t, toml.Unmarshal(data, &doc))
	}
	var v any = doc
	for _, key := range keys {
		section, ok := v.(map[string]any)
		require.True(t, ok, "missing table for %s in %s", key, name)
		require.Contains(t, section, key, "missing setting in %s", name)
		v = section[key]
	}
	assert.Equal(t, want, v, "setting %v in %s", keys, name)
}

func TestEnrollCollectorInstallsRoleScopedNATSCredsAndRewritesConfig(t *testing.T) {
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	dir := t.TempDir()
	configDir := filepath.Join(dir, "config")
	certsDir := filepath.Join(dir, "certs")
	credsDir := filepath.Join(dir, "creds")

	bundle := buildCollectorTarball(t, map[string]string{
		"config/flowgger.toml":      flowggerSettings,
		"config/log-collector.toml": launcherSettings,
		"certs/collector.pem":       "cert",
		"certs/collector-key.pem":   "key",
		"certs/ca-chain.pem":        "ca",
		"creds/nats.creds":          "collector-creds",
	})
	var expectedToken string
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, "/api/collectors/collector-pkg/bundle", r.URL.Path)
		assert.Equal(t, expectedToken, r.Header.Get(downloadTokenHeader))
		_, err := w.Write(bundle)
		assert.NoError(t, err)
	}))
	defer server.Close()

	token := signedCollectorToken(t, server.URL, "collector-pkg", "collector-secret", "flowgger.toml")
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
	assert.False(t, fileExists(filepath.Join(credsDir, "nats.creds")))

	assertInstalledSetting(t, configDir, "flowgger.toml", scopedCredsPath, "output", "nats_creds_file")
	assertInstalledSetting(t, configDir, "log-collector.toml", scopedCredsPath, "rules", "nats", "creds_file")
}

func TestParseCollectorTokenRequiresHTTPS(t *testing.T) {
	token := signedCollectorToken(t, "http://demo.serviceradar.cloud", "pkg-1", "secret", "")
	_, err := parseCollectorToken(token, "")
	require.ErrorIs(t, err, ErrCoreAPIURLMustUseHTTPS)
}

func TestParseCollectorTokenExplicitBaseURLOverridesEmbeddedURL(t *testing.T) {
	token := signedCollectorToken(t, "https://stale.example.com", "pkg-1", "secret", "")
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

func signedCollectorToken(t *testing.T, baseURL, packageID, secret, config string) string {
	t.Helper()
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	seed, err := base64.StdEncoding.DecodeString(testOnboardingTokenPrivateKey)
	require.NoError(t, err)

	privateKey := ed25519.NewKeyFromSeed(seed)
	payload := collectorTokenPayload{BaseURL: baseURL, PackageID: packageID, Secret: secret, ConfigFile: config}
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
