package edgeonboarding

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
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
cert_dir = "/etc/serviceradar/certs"
cert_file = "/etc/serviceradar/certs/collector.pem"
key_file = "/etc/serviceradar/certs/collector-key.pem"
ca_file = "/etc/serviceradar/certs/ca-chain.pem"`,
		"config/log-collector.toml": launcherSettings + `
[rules.nats.tls]
cert_file = "/etc/serviceradar/certs/collector.pem"
key_file = "/etc/serviceradar/certs/collector-key.pem"
ca_file = "/etc/serviceradar/certs/ca-chain.pem"`,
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
	assertInstalledSetting(t, dir, "log-collector.toml", filepath.Join(dir, "otel.toml"), "otel", "config_file")
	assertInstalledSetting(t, dir, "log-collector.toml", filepath.Join(certs, "collector.pem"), "rules", "nats", "tls", "cert_file")
	assertInstalledSetting(t, dir, "log-collector.toml", filepath.Join(certs, "collector-key.pem"), "rules", "nats", "tls", "key_file")
	assertInstalledSetting(t, dir, "log-collector.toml", filepath.Join(certs, "ca-chain.pem"), "rules", "nats", "tls", "ca_file")
	assertInstalledSetting(t, dir, "flowgger.toml", filepath.Join(certs, "ca-chain.pem"), "output", "nats_tls_ca_file")
	assertInstalledSetting(t, dir, "flowgger.toml", filepath.Join(certs, "collector.pem"), "output", "nats_tls_cert")
	assertInstalledSetting(t, dir, "flowgger.toml", filepath.Join(certs, "collector-key.pem"), "output", "nats_tls_key")
	assertInstalledSetting(t, dir, "flowgger.toml", certs, "grpc", "cert_dir")
	assertInstalledSetting(t, dir, "flowgger.toml", filepath.Join(certs, "collector.pem"), "grpc", "cert_file")
	assertInstalledSetting(t, dir, "flowgger.toml", filepath.Join(certs, "collector-key.pem"), "grpc", "key_file")
	assertInstalledSetting(t, dir, "flowgger.toml", filepath.Join(certs, "ca-chain.pem"), "grpc", "ca_file")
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
	for name, body := range map[string]string{
		"config/trapd.json":   nativeJSONSettings,
		"creds/nats.creds":    "incoming-creds",
		"certs/collector.pem": "incoming-cert",
	} {
		require.NoError(t, os.WriteFile(filepath.Join(source, name), []byte(body), 0o600))
	}
	opts := CollectorEnrollOptions{ConfigDir: dir, CredsDir: dir, CertsDir: dir}
	for _, name := range []string{"", "trapd.json", "log-collector.toml", "../trapd.json", "agent.json"} {
		opts.ConfigFile = name
		err := InstallCollectorBundle(source, opts)
		require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
		if name == "trapd.json" {
			require.ErrorContains(t, err, "partial bundled certificates")
		} else {
			require.ErrorContains(t, err, "native collector input")
		}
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
	type settingCheck struct {
		file string
		want func(configDir, certsDir, credsDir string) string
		keys []string
	}
	certPath := func(name string) func(string, string, string) string {
		return func(_, certsDir, _ string) string { return filepath.Join(certsDir, name) }
	}
	credsPath := func(_, _, credsDir string) string { return filepath.Join(credsDir, defaultCollectorNATSCredsName) }
	certsRoot := func(_, certsDir, _ string) string { return certsDir }
	configPath := func(name string) func(string, string, string) string {
		return func(configDir, _, _ string) string { return filepath.Join(configDir, name) }
	}
	literal := func(v string) func(string, string, string) string {
		return func(string, string, string) string { return v }
	}

	for _, tc := range []struct {
		file    string
		content string
		checks  []settingCheck
	}{
		{
			file: "trapd.json",
			content: `{
				"nats_creds_file": "/etc/serviceradar/creds/nats-collector.creds",
				"nats_security": {
					"cert_file": "/etc/serviceradar/certs/collector.pem",
					"key_file": "/etc/serviceradar/certs/collector-key.pem",
					"ca_file": "/etc/serviceradar/certs/ca-chain.pem"
				},
				"grpc_security": {
					"cert_dir": "/etc/serviceradar/certs",
					"cert_file": "/etc/serviceradar/certs/collector.pem",
					"key_file": "/etc/serviceradar/certs/collector-key.pem",
					"ca_file": "/etc/serviceradar/certs/ca-chain.pem"
				},
				"partition": "/etc/serviceradar/certs/collector.pem"
			}`,
			checks: []settingCheck{
				{"trapd.json", credsPath, []string{"nats_creds_file"}},
				{"trapd.json", certPath("collector.pem"), []string{"nats_security", "cert_file"}},
				{"trapd.json", certPath("collector-key.pem"), []string{"nats_security", "key_file"}},
				{"trapd.json", certPath("ca-chain.pem"), []string{"nats_security", "ca_file"}},
				{"trapd.json", certsRoot, []string{"grpc_security", "cert_dir"}},
				{"trapd.json", certPath("collector.pem"), []string{"grpc_security", "cert_file"}},
				{"trapd.json", certPath("collector-key.pem"), []string{"grpc_security", "key_file"}},
				{"trapd.json", certPath("ca-chain.pem"), []string{"grpc_security", "ca_file"}},
				{"trapd.json", literal("/etc/serviceradar/certs/collector.pem"), []string{"partition"}},
			},
		},
		{
			file: "flow-collector.json",
			content: `{
				"nats_creds_file": "/etc/serviceradar/creds/nats-collector.creds",
				"security": {
					"tls": {
						"cert_file": "/etc/serviceradar/certs/collector.pem",
						"key_file": "/etc/serviceradar/certs/collector-key.pem",
						"ca_file": "/etc/serviceradar/certs/ca-chain.pem"
					}
				},
				"partition": "/etc/serviceradar/creds/nats-collector.creds"
			}`,
			checks: []settingCheck{
				{"flow-collector.json", credsPath, []string{"nats_creds_file"}},
				{"flow-collector.json", certPath("collector.pem"), []string{"security", "tls", "cert_file"}},
				{"flow-collector.json", certPath("collector-key.pem"), []string{"security", "tls", "key_file"}},
				{"flow-collector.json", certPath("ca-chain.pem"), []string{"security", "tls", "ca_file"}},
				{"flow-collector.json", literal("/etc/serviceradar/creds/nats-collector.creds"), []string{"partition"}},
			},
		},
		{
			file:    "otel.toml",
			content: otelSettings,
			checks: []settingCheck{
				{"otel.toml", credsPath, []string{"nats", "creds_file"}},
				{"otel.toml", certPath("collector.pem"), []string{"nats", "tls", "cert_file"}},
				{"otel.toml", certPath("collector-key.pem"), []string{"nats", "tls", "key_file"}},
				{"otel.toml", certPath("ca-chain.pem"), []string{"nats", "tls", "ca_file"}},
				{"otel.toml", certPath("collector.pem"), []string{"grpc_tls", "cert_file"}},
				{"otel.toml", certPath("collector-key.pem"), []string{"grpc_tls", "key_file"}},
				{"otel.toml", certPath("ca-chain.pem"), []string{"grpc_tls", "ca_file"}},
				{"log-collector.toml", configPath("flowgger.toml"), []string{"flowgger", "config_file"}},
				{"log-collector.toml", configPath("otel.toml"), []string{"otel", "config_file"}},
			},
		},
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
				entries["config/log-collector.toml"] = otelLauncherSettings
			}
			for name, data := range entries {
				target := filepath.Join(source, name)
				require.NoError(t, os.MkdirAll(filepath.Dir(target), 0o700))
				require.NoError(t, os.WriteFile(target, []byte(data), 0o600))
			}

			if filepath.Separator == '/' {
				dir = filepath.Join(dir, `custom "quoted" path`)
			}
			credsDir := filepath.Join(dir, `collector\credentials`)
			certsDir := filepath.Join(dir, `collector\tls`)
			configDir := filepath.Join(dir, `collector\config`)
			err := InstallCollectorBundle(source, CollectorEnrollOptions{
				ConfigDir: configDir, CredsDir: credsDir, CertsDir: certsDir, ConfigFile: tc.file,
			})
			require.NoError(t, err)
			require.FileExists(t, filepath.Join(credsDir, defaultCollectorNATSCredsName))
			for _, cert := range collectorCertNames() {
				require.FileExists(t, filepath.Join(certsDir, cert))
			}
			require.FileExists(t, filepath.Join(configDir, tc.file))
			for _, check := range tc.checks {
				assertInstalledSetting(t, configDir, check.file, check.want(configDir, certsDir, credsDir), check.keys...)
			}
		})
	}
}

func TestCollectorRequiresScopedCredentialsAtActiveSetting(t *testing.T) {
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	type testCase struct {
		name    string
		primary string
		configs map[string]string
	}

	launcher := func(name, primary, config string) testCase {
		input, _ := nativeLogSettings(primary)
		return testCase{name, primary, map[string]string{
			"config/" + primary: input, "config/log-collector.toml": config,
		}}
	}
	cases := []testCase{
		launcher("otel-other-file", collectorOTELConfig, strings.Replace(otelLauncherSettings, "/otel.toml", "/other.toml", 1)),
		launcher("syslog-other-file", collectorSyslogConfig, strings.Replace(launcherSettings, "/flowgger.toml", "/other.toml", 1)),
		launcher("otel-both-enabled", collectorOTELConfig, strings.Replace(otelLauncherSettings, "enabled = false", "", 1)),
		launcher("syslog-disabled", collectorSyslogConfig, strings.Replace(launcherSettings, "enabled = true", "enabled = false", 1)),
		launcher("otel-missing-path-custom-dir", collectorOTELConfig, "[flowgger]\nenabled = false"),
		launcher("otel-wrong-enabled-type", collectorOTELConfig, strings.Replace(otelLauncherSettings, "enabled = false", "enabled = 0", 1)),
		{
			name: "flowgger-wrong-case", primary: "flowgger.toml",
			configs: map[string]string{
				"config/flowgger.toml": `[OUTPUT]
nats_creds_file = "/etc/serviceradar/creds/nats-collector.creds"`,
				"config/log-collector.toml": launcherSettings,
			},
		},
		{
			name: "flowgger-disabled-section", primary: "flowgger.toml",
			configs: map[string]string{
				"config/flowgger.toml": `[input]
nats_creds_file = "/etc/serviceradar/creds/nats-collector.creds"`,
				"config/log-collector.toml": launcherSettings,
			},
		},
		{
			name: "syslog-launcher-missing-rules", primary: "flowgger.toml",
			configs: map[string]string{
				"config/flowgger.toml":      flowggerSettings,
				"config/log-collector.toml": syslogLauncher,
			},
		},
		{
			name: "otel-wrong-table", primary: "otel.toml",
			configs: map[string]string{
				"config/otel.toml": `[server]
creds_file = "/etc/serviceradar/creds/nats-collector.creds"`,
				"config/log-collector.toml": otelLauncherSettings,
			},
		},
		{
			name: "trapd-missing", primary: "trapd.json",
			configs: map[string]string{"config/trapd.json": `{}`},
		},
		{
			name: "flow-nested", primary: "flow-collector.json",
			configs: map[string]string{"config/flow-collector.json": `{"security":{"nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds"}}`},
		},
		{
			name:    "flowgger-legacy-shared",
			primary: "flowgger.toml",
			configs: map[string]string{
				"config/flowgger.toml":      "[output]\nnats_creds_file = \"/etc/serviceradar/creds/nats.creds\"\n",
				"config/log-collector.toml": launcherSettings,
			},
		},
		{
			name:    "launcher-legacy-shared",
			primary: "flowgger.toml",
			configs: map[string]string{
				"config/flowgger.toml":      flowggerSettings,
				"config/log-collector.toml": syslogLauncher + "[rules.nats]\ncreds_file = \"/etc/serviceradar/creds/nats.creds\"\n",
			},
		},
		{
			name:    "otel-legacy-shared",
			primary: "otel.toml",
			configs: map[string]string{
				"config/otel.toml":          "[nats]\ncreds_file = \"/etc/serviceradar/creds/nats.creds\"\n",
				"config/log-collector.toml": otelLauncherSettings,
			},
		},
		{
			name:    "trapd-legacy-shared",
			primary: "trapd.json",
			configs: map[string]string{
				"config/trapd.json": `{"nats_creds_file":"/etc/serviceradar/creds/nats.creds"}`,
			},
		},
		{
			name:    "flow-legacy-shared",
			primary: "flow-collector.json",
			configs: map[string]string{
				"config/flow-collector.json": `{"nats_creds_file":"/etc/serviceradar/creds/nats.creds"}`,
			},
		},
		{
			name:    "flow-duplicate-legacy-then-scoped",
			primary: "flow-collector.json",
			configs: map[string]string{
				"config/flow-collector.json": `{"nats_creds_file":"/etc/serviceradar/creds/nats.creds","nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds"}`,
			},
		},
		{
			name:    "trapd-duplicate-legacy-then-scoped",
			primary: "trapd.json",
			configs: map[string]string{
				"config/trapd.json": `{"nats_creds_file":"/etc/serviceradar/creds/nats.creds","nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds"}`,
			},
		},
		{
			name:    "flow-duplicate-scoped",
			primary: "flow-collector.json",
			configs: map[string]string{
				"config/flow-collector.json": `{"nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds","nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds"}`,
			},
		},
		{
			name:    "trapd-duplicate-scoped",
			primary: "trapd.json",
			configs: map[string]string{
				"config/trapd.json": `{"nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds","nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds"}`,
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			files := map[string]string{
				"creds/nats.creds":        "incoming-creds",
				"certs/collector.pem":     "incoming-cert",
				"certs/collector-key.pem": "incoming-key",
				"certs/ca-chain.pem":      "incoming-ca",
			}
			for k, v := range tc.configs {
				files[k] = v
			}

			source, offlineDir := t.TempDir(), t.TempDir()
			for name, data := range files {
				target := filepath.Join(source, name)
				require.NoError(t, os.MkdirAll(filepath.Dir(target), 0o700))
				require.NoError(t, os.WriteFile(target, []byte(data), 0o600))
			}

			offlineOpts := CollectorEnrollOptions{
				ConfigDir:  filepath.Join(offlineDir, "config"),
				CertsDir:   filepath.Join(offlineDir, "certs"),
				CredsDir:   filepath.Join(offlineDir, "creds"),
				ConfigFile: tc.primary,
			}
			require.ErrorIs(t, InstallCollectorBundle(source, offlineOpts), ErrCollectorBundleIncomplete)
			require.NoFileExists(t, filepath.Join(offlineOpts.CredsDir, defaultCollectorNATSCredsName))
			require.NoFileExists(t, filepath.Join(offlineOpts.CertsDir, "collector.pem"))
			require.NoFileExists(t, filepath.Join(offlineOpts.ConfigDir, tc.primary))

			bundle := buildCollectorTarball(t, files)
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = w.Write(bundle)
			}))
			defer server.Close()

			onlineDir := t.TempDir()
			onlineOpts := CollectorEnrollOptions{
				Token:      signedCollectorToken(t, server.URL, "legacy-pkg", "synthetic-secret", tc.primary),
				ConfigDir:  filepath.Join(onlineDir, "config"),
				CertsDir:   filepath.Join(onlineDir, "certs"),
				CredsDir:   filepath.Join(onlineDir, "creds"),
				HTTPClient: server.Client(),
			}
			require.ErrorIs(t, EnrollCollectorFromToken(context.Background(), onlineOpts), ErrCollectorBundleIncomplete)
			require.NoFileExists(t, filepath.Join(onlineOpts.CredsDir, defaultCollectorNATSCredsName))
			require.NoFileExists(t, filepath.Join(onlineOpts.CertsDir, "collector.pem"))
			require.NoFileExists(t, filepath.Join(onlineOpts.ConfigDir, tc.primary))
		})
	}
}
