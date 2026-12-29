package edgeonboarding

import (
	"context"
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
	return signedCollectorToken(t, baseURL, "collector-unit", "fixture-only", config)
}

const (
	nativeJSONSettings   = `{"nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds"}`
	otelLauncherSettings = `[flowgger]
enabled = false
config_file = "/etc/serviceradar/flowgger.toml"
[otel]
enabled = true
config_file = "/etc/serviceradar/otel.toml"`
)

func nativeLogSettings(primary string) (string, string) {
	if primary == collectorSyslogConfig {
		return flowggerSettings, launcherSettings
	}
	return otelSettings, otelLauncherSettings
}

func assertInstalledCollectorConfig(t *testing.T, opts CollectorEnrollOptions, primary, file string) {
	t.Helper()
	creds := filepath.Join(opts.CredsDir, defaultCollectorNATSCredsName)
	switch file {
	case collectorSyslogConfig:
		assertInstalledSetting(t, opts.ConfigDir, file, creds, "output", "nats_creds_file")
	case collectorOTELConfig:
		assertInstalledSetting(t, opts.ConfigDir, file, creds, "nats", "creds_file")
	case "log-collector.toml":
		if primary == collectorSyslogConfig {
			assertInstalledSetting(t, opts.ConfigDir, file, creds, "rules", "nats", "creds_file")
		} else {
			assertInstalledSetting(t, opts.ConfigDir, file, filepath.Join(opts.ConfigDir, primary), "otel", "config_file")
		}
	default:
		assertInstalledSetting(t, opts.ConfigDir, file, creds, "nats_creds_file")
	}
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
				"config/" + tt.signed:     nativeJSONSettings,
				"certs/collector.pem":     "example-cert",
				"certs/collector-key.pem": "example-key",
				"certs/ca-chain.pem":      "example-ca",
				"creds/nats.creds":        "example-creds",
			}
			if tt.signed == "flowgger.toml" || tt.signed == "otel.toml" {
				files["config/"+tt.signed], files["config/log-collector.toml"] = nativeLogSettings(tt.signed)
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
			assertInstalledCollectorConfig(t, opts, tt.signed, tt.installed)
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

func TestCollectorRequiresSupportedSignedTargetBeforeRedemption(t *testing.T) {
	for _, tt := range []struct{ signed, override string }{
		{"otel.toml", "flowgger.toml"},
		{"flowgger.toml", "otel.toml"},
		{"trapd.json", "log-collector.toml"},
		{"otel.toml", "../otel.toml"},
		{"", "flowgger.toml"},
		{"falcosidekick.yaml", ""},
		{"falcosidekick.yaml", "falcosidekick.yaml"},
	} {
		for _, skip := range []bool{false, true} {
			mode := "force"
			if skip {
				mode = "skip"
			}
			t.Run(tt.signed+"/"+tt.override+"/"+mode, func(t *testing.T) {
				var requests atomic.Int32
				server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
					requests.Add(1)
					w.WriteHeader(http.StatusGone)
				}))
				defer server.Close()
				dir := t.TempDir()
				err := EnrollCollectorFromToken(t.Context(), CollectorEnrollOptions{
					Token: signedInstallToken(t, server.URL, tt.signed), HTTPClient: server.Client(),
					ConfigDir: dir, CredsDir: dir, CertsDir: dir, ConfigFile: tt.override, SkipOverwrite: skip,
				})
				require.Zero(t, requests.Load(), "unsupported selection attempted to spend the one-use token")
				require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
				files, err := os.ReadDir(dir)
				require.NoError(t, err)
				require.Empty(t, files)
			})
		}
	}
}

func TestCollectorOverrideAcceptsSignedPrimaryOrLauncher(t *testing.T) {
	for _, primary := range []string{"flowgger.toml", "otel.toml"} {
		for _, override := range []string{primary, "log-collector.toml"} {
			t.Run(primary+"/"+override, func(t *testing.T) {
				dir := t.TempDir()
				input, launcher := nativeLogSettings(primary)
				bundle := buildCollectorTarball(t, map[string]string{
					"config/" + primary:         input,
					"config/log-collector.toml": launcher,
					"certs/collector.pem":       "example-cert",
					"certs/collector-key.pem":   "example-key",
					"certs/ca-chain.pem":        "example-ca",
					"creds/nats.creds":          "example-creds",
				})
				server, consumed := newSingleUseCollectorServer(t, bundle, true)
				opts := CollectorEnrollOptions{
					Token: signedInstallToken(t, server.URL, primary), HTTPClient: server.Client(),
					ConfigDir: dir, CredsDir: dir, CertsDir: dir, ConfigFile: override, SkipOverwrite: true,
				}
				require.NoError(t, EnrollCollectorFromToken(t.Context(), opts))
				require.True(t, consumed.Load())
				assertInstalledCollectorConfig(t, opts, primary, primary)
				assertInstalledCollectorConfig(t, opts, primary, "log-collector.toml")
			})
		}
	}
}

func TestCollectorAcceptsNativeLauncherDefaultsAtCanonicalPaths(t *testing.T) {
	for _, tc := range []struct{ path, config string }{
		{"/etc/serviceradar/otel.toml", "[flowgger]\nenabled = false"},
		{"/etc/serviceradar/flowgger.toml", `[otel]
enabled = false
[rules.nats]
creds_file = "/etc/serviceradar/creds/nats-collector.creds"`},
	} {
		require.NoError(t, validateCollectorConfig(tc.path, "log-collector.toml", []byte(tc.config), collectorCredsPath))
	}
}

func TestCollectorRejectsUnusableDestinationsBeforeRedemption(t *testing.T) {
	setup := func(t *testing.T, kind string) (CollectorEnrollOptions, string) {
		t.Helper()
		root := t.TempDir()
		cfgDir := filepath.Join(root, "config")
		certsDir := filepath.Join(root, "certs")
		credsDir := filepath.Join(root, "creds")
		for _, dir := range []string{cfgDir, certsDir, credsDir} {
			require.NoError(t, os.MkdirAll(dir, 0o755))
		}
		sentinel := filepath.Join(credsDir, defaultCollectorNATSCredsName)
		switch kind {
		case "config-dir-file":
			cfgDir = filepath.Join(root, "config-file")
			require.NoError(t, os.WriteFile(cfgDir, []byte("keep"), 0o600))
			require.NoError(t, os.WriteFile(sentinel, []byte("existing-creds"), 0o600))
		case "config-dir-nested-under-file":
			blocker := filepath.Join(root, "blocker")
			require.NoError(t, os.WriteFile(blocker, []byte("keep"), 0o600))
			cfgDir = filepath.Join(blocker, "nested")
		case "certs-dir-file":
			certsDir = filepath.Join(root, "certs-file")
			require.NoError(t, os.WriteFile(certsDir, []byte("keep"), 0o600))
		case "creds-dir-file":
			credsDir = filepath.Join(root, "creds-file")
			require.NoError(t, os.WriteFile(credsDir, []byte("keep"), 0o600))
			sentinel = ""
		case "config-target-dir":
			require.NoError(t, os.MkdirAll(filepath.Join(cfgDir, "flowgger.toml"), 0o755))
		case "launcher-target-dir":
			require.NoError(t, os.MkdirAll(filepath.Join(cfgDir, "log-collector.toml"), 0o755))
		case "creds-target-dir":
			require.NoError(t, os.MkdirAll(filepath.Join(credsDir, defaultCollectorNATSCredsName), 0o755))
			sentinel = ""
		case "cert-target-dir":
			require.NoError(t, os.MkdirAll(filepath.Join(certsDir, "collector.pem"), 0o755))
		}
		return CollectorEnrollOptions{ConfigDir: cfgDir, CertsDir: certsDir, CredsDir: credsDir}, sentinel
	}

	source := t.TempDir()
	for name, data := range map[string]string{
		"config/flowgger.toml":      flowggerSettings,
		"config/log-collector.toml": launcherSettings,
		"creds/nats.creds":          "incoming-creds",
		"certs/collector.pem":       "incoming-cert",
		"certs/collector-key.pem":   "incoming-key",
		"certs/ca-chain.pem":        "incoming-ca",
	} {
		target := filepath.Join(source, name)
		require.NoError(t, os.MkdirAll(filepath.Dir(target), 0o700))
		require.NoError(t, os.WriteFile(target, []byte(data), 0o600))
	}

	kinds := []string{
		"config-dir-file", "config-dir-nested-under-file",
		"certs-dir-file", "creds-dir-file",
		"config-target-dir", "launcher-target-dir",
		"creds-target-dir", "cert-target-dir",
	}
	for _, kind := range kinds {
		for _, skip := range []bool{false, true} {
			mode := "force"
			if skip {
				mode = "skip"
			}
			t.Run(kind+"/"+mode, func(t *testing.T) {
				var requests atomic.Int32
				server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
					requests.Add(1)
					w.WriteHeader(http.StatusGone)
				}))
				defer server.Close()

				opts, sentinel := setup(t, kind)
				opts.SkipOverwrite = skip
				opts.HTTPClient = server.Client()
				opts.Token = signedInstallToken(t, server.URL, "flowgger.toml")
				err := EnrollCollectorFromToken(t.Context(), opts)
				require.ErrorIs(t, err, errCollectorDestinationInvalid)
				require.Zero(t, requests.Load(), "unusable destination redeemed one-time token")

				opts.Token = ""
				opts.HTTPClient = nil
				opts.ConfigFile = "flowgger.toml"
				err = InstallCollectorBundle(source, opts)
				require.ErrorIs(t, err, errCollectorDestinationInvalid)

				if kind == "config-dir-file" && sentinel != "" {
					data, readErr := os.ReadFile(sentinel)
					require.NoError(t, readErr)
					require.Equal(t, "existing-creds", string(data))
				}
			})
		}
	}
}

func TestTrapdRequiresExactCredentialKey(t *testing.T) {
	data := []byte(`{"NATS_CREDS_FILE":"/etc/serviceradar/creds/nats-collector.creds"}`)
	err := validateCollectorConfig("trapd.json", "trapd.json", data, collectorCredsPath)
	require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
}

func TestCollectorChecksOnlyTheActiveCredentialKey(t *testing.T) {
	data := []byte(`{"x_note":1,"nats_creds_file":"/etc/serviceradar/creds/nats-collector.creds","x_note":2}`)
	for _, name := range []string{"trapd.json", "flow-collector.json"} {
		require.NoError(t, validateCollectorConfig(name, name, data, collectorCredsPath))
	}
}
