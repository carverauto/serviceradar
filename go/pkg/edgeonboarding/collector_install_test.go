package edgeonboarding

import (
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

	"github.com/stretchr/testify/require"
)

func signedInstallToken(t *testing.T, baseURL, config string) string {
	t.Helper()
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)
	seed, err := base64.StdEncoding.DecodeString(testOnboardingTokenPrivateKey)
	require.NoError(t, err)
	data, err := json.Marshal(collectorTokenPayload{
		BaseURL: baseURL, PackageID: "collector-unit", Secret: "fixture-only", ConfigFile: config,
	})
	require.NoError(t, err)
	signature := ed25519.Sign(ed25519.NewKeyFromSeed(seed), data)
	encode := base64.RawURLEncoding.EncodeToString
	return collectorTokenV2Prefix + encode(data) + onboardingTokenSignatureSep + encode(signature)
}

func TestCollectorPreflightPreservesOneTimeTokenAndPackagedSettings(t *testing.T) {
	for _, tt := range []struct{ signed, installed string }{
		{"flowgger.toml", "log-collector.toml"},
		{"otel.toml", "log-collector.toml"},
		{"otel.toml", "otel.toml"},
		{"flow-collector.json", "flow-collector.json"},
		{"trapd.json", "trapd.json"},
	} {
		t.Run(tt.signed+"-"+tt.installed, func(t *testing.T) {
			dir := t.TempDir()
			config := filepath.Join(dir, tt.installed)
			require.NoError(t, os.WriteFile(config, []byte("local-settings"), 0o644))
			files := map[string]string{
				"config/" + tt.signed:     "enrolled-input",
				"certs/collector.pem":     "example-cert",
				"certs/collector-key.pem": "example-key",
				"certs/ca-chain.pem":      "example-ca",
				"creds/nats.creds":        "example-creds",
			}
			if tt.signed == "flowgger.toml" || tt.signed == "otel.toml" {
				files["config/log-collector.toml"] = "enrolled-launcher"
			}
			bundle := buildCollectorTarball(t, files)
			var requests atomic.Int32
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				requests.Add(1)
				_, _ = w.Write(bundle)
			}))
			defer server.Close()
			opts := CollectorEnrollOptions{
				ConfigDir: dir, CertsDir: filepath.Join(dir, "certs"), CredsDir: filepath.Join(dir, "creds"),
				HTTPClient: server.Client(), Token: signedInstallToken(t, server.URL, tt.signed),
				SkipOverwrite: true,
			}
			err := EnrollCollectorFromToken(context.Background(), opts)
			require.ErrorIs(t, err, ErrCollectorConfigExists)
			require.Zero(t, requests.Load(), "the one-time token was already sent")
			require.ErrorContains(t, err, "--force")
			got, err := os.ReadFile(config)
			require.NoError(t, err)
			require.Equal(t, "local-settings", string(got))

			opts.SkipOverwrite = false
			require.NoError(t, EnrollCollectorFromToken(context.Background(), opts))
			require.EqualValues(t, 1, requests.Load())
			got, err = os.ReadFile(config)
			require.NoError(t, err)
			require.Equal(t, files["config/"+tt.installed], string(got))
			for _, file := range []string{
				filepath.Join(opts.CertsDir, "collector-key.pem"),
				filepath.Join(opts.CredsDir, defaultCollectorNATSCredsName),
			} {
				info, err := os.Stat(file)
				require.NoError(t, err)
				require.Equal(t, os.FileMode(0o600), info.Mode().Perm())
			}
		})
	}
}

func TestPreflightDoesNotRedeemTokenOverExistingCredentials(t *testing.T) {
	dir := t.TempDir()
	require.NoError(t, os.WriteFile(filepath.Join(dir, defaultCollectorNATSCredsName), []byte("original"), 0o600))
	var called atomic.Bool
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		called.Store(true)
		w.WriteHeader(http.StatusGone)
	}))
	defer server.Close()
	err := EnrollCollectorFromToken(context.Background(), CollectorEnrollOptions{
		ConfigDir: dir, CertsDir: dir, CredsDir: dir, HTTPClient: server.Client(),
		Token: signedInstallToken(t, server.URL, "flowgger.toml"), SkipOverwrite: true,
	})
	require.ErrorIs(t, err, ErrCollectorCredsExist)
	require.False(t, called.Load())
}
