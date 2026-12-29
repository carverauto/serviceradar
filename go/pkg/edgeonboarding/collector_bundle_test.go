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
		"config/flowgger.toml": flowggerSettings + `
nats_tls_ca_file = "/etc/serviceradar/certs/ca-chain.pem"
nats_tls_cert = "/etc/serviceradar/certs/collector.pem"
nats_tls_key = "/etc/serviceradar/certs/collector-key.pem"
partition = "/etc/serviceradar/certs"
[grpc]
cert_dir = "/etc/serviceradar/certs"`,
		"config/log-collector.toml": launcherSettings + `
[rules.nats.tls]
key_file = "/etc/serviceradar/certs/collector-key.pem"
[flowgger]
config_file = "/etc/serviceradar/flowgger.toml"`,
		"certs/collector.pem":     "synthetic-cert",
		"certs/collector-key.pem": "synthetic-key",
		"certs/ca-chain.pem":      "synthetic-ca",
		"creds/nats.creds":        "synthetic-creds",
		"config/unrelated.toml":   "unselected",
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
	t.Chdir(dir)
	opts := CollectorEnrollOptions{
		ConfigDir: ".", CredsDir: "./creds", CertsDir: "./certs",
		ConfigFile: "flowgger.toml", SkipOverwrite: true,
	}
	require.NoError(t, os.MkdirAll(opts.CredsDir, 0o700))
	agent := filepath.Join(opts.CredsDir, "nats-agent.creds")
	collector := filepath.Join(dir, opts.CredsDir, defaultCollectorNATSCredsName)
	require.NoError(t, os.WriteFile(agent, []byte("synthetic-agent-identity"), 0o600))
	checkIdentities := func() {
		t.Helper()
		assertInstalledSetting(t, dir, "flowgger.toml", collector, "output", "nats_creds_file")
		assertInstalledSetting(t, dir, "log-collector.toml", collector, "rules", "nats", "creds_file")
		for path, want := range map[string]string{agent: "synthetic-agent-identity", collector: "synthetic-creds"} {
			data, err := os.ReadFile(path)
			require.NoError(t, err)
			require.Equal(t, want, string(data), path)
		}
	}

	require.NoError(t, InstallCollectorBundle(source, opts))
	checkIdentities()
	require.ErrorIs(t, InstallCollectorBundle(source, opts), ErrCollectorConfigExists)
	require.NoFileExists(t, filepath.Join(dir, "unrelated.toml"))
	require.NoFileExists(t, filepath.Join(dir, "creds/nats.creds"))

	opts.SkipOverwrite = false
	require.NoError(t, os.WriteFile(collector, []byte("expired-offline"), 0o600))
	require.NoError(t, InstallCollectorBundle(source, opts))
	checkIdentities()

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
	require.Equal(t, "synthetic-creds", installed["creds/nats-collector.creds"])

	require.NoError(t, os.WriteFile(collector, []byte("expired-online"), 0o600))
	opts.Token = signedCollectorToken(t, server.URL, "collector-pkg", "synthetic-secret", opts.ConfigFile)
	opts.HTTPClient = server.Client()
	require.NoError(t, EnrollCollectorFromToken(context.Background(), opts))
	checkIdentities()
	certs := filepath.Join(dir, "certs")
	assertInstalledSetting(t, dir, "log-collector.toml", filepath.Join(dir, "flowgger.toml"), "flowgger", "config_file")
	assertInstalledSetting(t, dir, "log-collector.toml", filepath.Join(certs, "collector-key.pem"), "rules", "nats", "tls", "key_file")
	assertInstalledSetting(t, dir, "flowgger.toml", filepath.Join(certs, "ca-chain.pem"), "output", "nats_tls_ca_file")
	assertInstalledSetting(t, dir, "flowgger.toml", filepath.Join(certs, "collector.pem"), "output", "nats_tls_cert")
	assertInstalledSetting(t, dir, "flowgger.toml", filepath.Join(certs, "collector-key.pem"), "output", "nats_tls_key")
	assertInstalledSetting(t, dir, "flowgger.toml", certs, "grpc", "cert_dir")
	assertInstalledSetting(t, dir, "flowgger.toml", "/etc/serviceradar/certs", "output", "partition")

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

func TestInstallCollectorBundleUsesSelectedDirectoriesAcrossCollectors(t *testing.T) {
	for _, tc := range []struct {
		file     string
		content  string
		certKeys []string
	}{
		{"trapd.json", `{"nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds",
            "nats_security": {"cert_file": "/etc/serviceradar/certs/collector.pem"},
            "partition": "/etc/serviceradar/certs/collector.pem"}`, []string{"nats_security", "cert_file"}},
		{"flow-collector.json", `{"nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds",
            "security": {"tls": {"cert_file":"/etc/serviceradar/certs/collector.pem"}}}`, []string{"security", "tls", "cert_file"}},
		{"otel.toml", otelSettings, []string{"nats", "tls", "cert_file"}},
	} {
		t.Run(tc.file, func(t *testing.T) {
			source, dir := t.TempDir(), t.TempDir()
			entries := map[string]string{
				"config/" + tc.file:       tc.content,
				"creds/nats.creds":        "synthetic-creds",
				"certs/collector.pem":     "synthetic-cert",
				"certs/collector-key.pem": "synthetic-key",
				"certs/ca-chain.pem":      "synthetic-ca",
			}
			if tc.file == collectorOTELConfig {
				entries["config/log-collector.toml"] = `[otel]
config_file = "/etc/serviceradar/otel.toml"`
			}
			for name, data := range entries {
				target := filepath.Join(source, name)
				require.NoError(t, os.MkdirAll(filepath.Dir(target), 0o700))
				require.NoError(t, os.WriteFile(target, []byte(data), 0o600))
			}

			credsDir := filepath.Join(dir, `collector\credentials`)
			certsDir := filepath.Join(dir, `collector\tls`)
			configDir := filepath.Join(dir, `collector\config`)
			err := InstallCollectorBundle(source, CollectorEnrollOptions{
				ConfigDir: configDir, CredsDir: credsDir, CertsDir: certsDir, ConfigFile: tc.file,
			})
			require.NoError(t, err)
			wantCreds := filepath.Join(credsDir, defaultCollectorNATSCredsName)
			wantCert := filepath.Join(certsDir, "collector.pem")
			require.FileExists(t, wantCreds)
			require.FileExists(t, wantCert)
			assertInstalledSetting(t, configDir, tc.file, wantCert, tc.certKeys...)
			if tc.file == collectorOTELConfig {
				assertInstalledSetting(t, configDir, tc.file, wantCreds, "nats", "creds_file")
				assertInstalledSetting(t, configDir, "log-collector.toml", filepath.Join(configDir, tc.file), "otel", "config_file")
			} else {
				assertInstalledSetting(t, configDir, tc.file, wantCreds, "nats_creds_file")
			}
			if tc.file == "trapd.json" {
				assertInstalledSetting(t, configDir, tc.file, "/etc/serviceradar/certs/collector.pem", "partition")
			}
		})
	}
}
