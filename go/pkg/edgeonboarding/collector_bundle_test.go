package edgeonboarding

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestDownloadedAndSignedCollectorInstallMatch(t *testing.T) {
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)
	files := map[string]string{
		"config/flowgger.toml":      flowggerSettings,
		"config/log-collector.toml": launcherSettings,
		"certs/collector.pem":       "synthetic-cert",
		"certs/collector-key.pem":   "synthetic-key",
		"certs/ca-chain.pem":        "synthetic-ca",
		"creds/nats.creds":          "synthetic-creds",
		"config/unrelated.toml":     "unselected",
	}
	bundle := buildCollectorTarball(t, files)
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(bundle)
	}))
	defer server.Close()

	source := t.TempDir()
	for name, data := range files {
		target := filepath.Join(source, name)
		require.NoError(t, os.MkdirAll(filepath.Dir(target), 0o700))
		require.NoError(t, os.WriteFile(target, []byte(data), 0o600))
	}
	dir := t.TempDir()
	opts := CollectorEnrollOptions{
		ConfigDir: dir, CredsDir: filepath.Join(dir, "creds"), CertsDir: filepath.Join(dir, "certs"),
		ConfigFile: "flowgger.toml", SkipOverwrite: true,
	}
	require.NoError(t, InstallCollectorBundle(source, opts))
	require.ErrorIs(t, InstallCollectorBundle(source, opts), ErrCollectorConfigExists)
	require.NoFileExists(t, filepath.Join(dir, "unrelated.toml"))
	require.NoFileExists(t, filepath.Join(dir, "creds/nats.creds"))

	expected := map[string]os.FileMode{
		"flowgger.toml": 0o644, "log-collector.toml": 0o644,
		"creds/nats-collector.creds": 0o600,
		"certs/collector.pem":        0o644, "certs/collector-key.pem": 0o600, "certs/ca-chain.pem": 0o644,
	}
	installed := make(map[string]string)
	for name, mode := range expected {
		target := filepath.Join(dir, name)
		data, err := os.ReadFile(target)
		require.NoError(t, err)
		info, err := os.Stat(target)
		require.NoError(t, err)
		require.Equal(t, mode, info.Mode().Perm())
		installed[name] = string(data)
		require.NoError(t, os.Remove(target))
	}
	require.Contains(t, installed["log-collector.toml"], filepath.Join(dir, "creds/nats-collector.creds"))
	require.Equal(t, "synthetic-creds", installed["creds/nats-collector.creds"])

	opts.Token = signedCollectorToken(t, server.URL, "collector-pkg", "synthetic-secret", opts.ConfigFile)
	opts.HTTPClient = server.Client()
	require.NoError(t, EnrollCollectorFromToken(context.Background(), opts))
	for name, want := range installed {
		data, err := os.ReadFile(filepath.Join(dir, name))
		require.NoError(t, err)
		require.Equal(t, want, string(data), name)
	}
	require.NoFileExists(t, filepath.Join(dir, "unrelated.toml"))
}

func TestIncompleteLocalBundleDoesNotReplaceInstalledFiles(t *testing.T) {
	source, dir := t.TempDir(), t.TempDir()
	for _, sub := range []string{"config", "creds", "certs"} {
		require.NoError(t, os.Mkdir(filepath.Join(source, sub), 0o700))
	}
	target := filepath.Join(dir, "trapd.json")
	require.NoError(t, os.WriteFile(target, []byte("original"), 0o600))
	for _, file := range []string{"config/trapd.json", "creds/nats.creds", "certs/collector.pem"} {
		require.NoError(t, os.WriteFile(filepath.Join(source, file), []byte("incoming"), 0o600))
	}
	opts := CollectorEnrollOptions{ConfigDir: dir, CredsDir: dir, CertsDir: dir}
	for _, name := range []string{"", "trapd.json", "log-collector.toml", "../trapd.json", "agent.json"} {
		opts.ConfigFile = name
		require.ErrorIs(t, InstallCollectorBundle(source, opts), ErrCollectorBundleIncomplete)
	}
	original, err := os.ReadFile(target)
	require.NoError(t, err)
	require.Equal(t, "original", string(original))
	require.NoFileExists(t, filepath.Join(dir, "nats-collector.creds"))
}

func TestBundleArchiveReadsOnlyRequestedPaths(t *testing.T) {
	wanted := []string{"config/trapd.json"}
	archive := buildCollectorTarball(t, map[string]string{
		"config/trapd.json":       "selected",
		"extra/config/trapd.json": "wrong subtree",
		"update.sh":               "ignored",
	})
	files, err := readBundleArchive(bytes.NewReader(archive), wanted)
	require.NoError(t, err)
	require.Equal(t, bundleFiles{"config/trapd.json": []byte("selected")}, files)

	archive = buildCollectorTarball(t, map[string]string{"../config/trapd.json": "outside"})
	_, err = readBundleArchive(bytes.NewReader(archive), wanted)
	require.ErrorIs(t, err, errInvalidBundle)
}
