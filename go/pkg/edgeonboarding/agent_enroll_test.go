package edgeonboarding

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestMergeEnvOverridesPreservesExistingEntries(t *testing.T) {
	t.Parallel()
	text := string(mergeEnvOverrides([]byte("# existing config\nOTHER_SETTING=keep\n"), map[string]string{"SAFE_SETTING": "new-value"}))
	assert.Contains(t, text, "# existing config\n")
	assert.Contains(t, text, "OTHER_SETTING=keep\n")
	assert.Contains(t, text, "SAFE_SETTING=new-value\n")
}

func TestMergeEnvOverridesAddsSafeSettingToEmptyFile(t *testing.T) {
	t.Parallel()
	assert.Equal(t, "SAFE_SETTING=value\n", string(mergeEnvOverrides(nil, map[string]string{"SAFE_SETTING": "value"})))
}

func TestExtractBundleReadsOptionalOverridesFile(t *testing.T) {
	t.Parallel()
	payload, err := extractBundle(testAgentBundle(t, "SAFE_SETTING=test-key\n"))
	require.NoError(t, err)
	assert.Equal(t, "SAFE_SETTING=test-key\n", string(payload.EnvOverrides))
}

func TestExtractAgentBundleIgnoresCollectorCredentials(t *testing.T) {
	t.Parallel()

	plain, err := extractBundle(testAgentBundleWith(t))
	require.NoError(t, err)
	withExtra, err := extractBundle(testAgentBundleWith(t, withNATSCreds("collector-only")))
	require.NoError(t, err)
	require.Equal(t, plain, withExtra)
}

func TestResolveAgentNATSCredsPathFallsBackToDefault(t *testing.T) {
	t.Parallel()

	assert.Equal(t, defaultAgentNATSCredsPath, resolveAgentNATSCredsPath(""))
	assert.Equal(t, defaultAgentNATSCredsPath, resolveAgentNATSCredsPath("   "))
	assert.Equal(t, "/var/run/sr/nats.creds", resolveAgentNATSCredsPath("/var/run/sr/nats.creds"))
}

func TestEnrollAgentRemovesLegacyNATSConfigAndBacksUpCreds(t *testing.T) {
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	dir := t.TempDir()
	configPath := filepath.Join(dir, "agent.json")
	certDir := filepath.Join(dir, "certs")
	credsPath := filepath.Join(dir, "creds", "nats-agent.creds")

	require.NoError(t, os.MkdirAll(filepath.Dir(credsPath), 0o755))
	require.NoError(t, os.WriteFile(credsPath, []byte("existing-creds"), 0o600))
	require.NoError(t, os.WriteFile(configPath, []byte(`{
  "agent_id": "agent-1",
  "nats_url": "nats://existing:4222",
  "nats_creds_file": "`+credsPath+`"
}`), 0o644))

	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, "/api/edge-packages/pkg-1/bundle", r.URL.Path)
		// The bundle endpoint verifies the full edgepkg envelope, so the CLI must send the
		// raw token (signature + bindings), not the bare inner download token.
		assert.True(t, strings.HasPrefix(r.Header.Get(downloadTokenHeader), tokenV3Prefix),
			"bundle request must carry the full edgepkg envelope, got %q", r.Header.Get(downloadTokenHeader))
		_, err := testAgentBundle(t, "").WriteTo(w)
		if !assert.NoError(t, err) {
			return
		}
	}))
	defer server.Close()

	token, err := EncodeToken("pkg-1", "download-token", server.URL)
	require.NoError(t, err)

	err = EnrollAgentFromToken(context.Background(), EnrollOptions{
		Token:          token,
		ConfigPath:     configPath,
		CertDir:        certDir,
		NATSCredsPath:  credsPath,
		HTTPClient:     server.Client(),
		RestartService: noopRestartService,
	})
	require.NoError(t, err)

	var config map[string]interface{}
	data, err := os.ReadFile(configPath)
	require.NoError(t, err)
	require.NoError(t, json.Unmarshal(data, &config))

	assert.NotContains(t, config, "nats_url")
	assert.NotContains(t, config, "nats_creds_file")
	assert.False(t, fileExists(credsPath))

	backups, err := filepath.Glob(credsPath + ".bak.*")
	require.NoError(t, err)
	require.Len(t, backups, 1)
	creds, err := os.ReadFile(backups[0])
	require.NoError(t, err)
	assert.Equal(t, "existing-creds", string(creds))
}

func TestEnrollAgentIgnoresLegacyNATSCredsFromBundle(t *testing.T) {
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	dir := t.TempDir()
	configPath := filepath.Join(dir, "agent.json")
	certDir := filepath.Join(dir, "certs")
	credsPath := filepath.Join(dir, "creds", "nats-agent.creds")

	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, "/api/edge-packages/pkg-1/bundle", r.URL.Path)
		_, err := testAgentBundleWith(t, withNATSCreds("replacement-creds")).WriteTo(w)
		if !assert.NoError(t, err) {
			return
		}
	}))
	defer server.Close()

	token, err := EncodeToken("pkg-1", "download-token", server.URL)
	require.NoError(t, err)

	err = EnrollAgentFromToken(context.Background(), EnrollOptions{
		Token:          token,
		ConfigPath:     configPath,
		CertDir:        certDir,
		NATSCredsPath:  credsPath,
		HTTPClient:     server.Client(),
		RestartService: noopRestartService,
	})
	require.NoError(t, err)

	assert.False(t, fileExists(credsPath))

	var config map[string]interface{}
	data, err := os.ReadFile(configPath)
	require.NoError(t, err)
	require.NoError(t, json.Unmarshal(data, &config))
	assert.NotContains(t, config, "nats_creds_file")
	assert.NotContains(t, config, "nats_url")
}

func TestEnrollAgentPublishesRootTrustOutsideRenewableCerts(t *testing.T) {
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	readFile := func(t *testing.T, path string) string {
		t.Helper()
		data, err := os.ReadFile(path)
		require.NoError(t, err)
		return string(data)
	}
	ca := []byte("-----BEGIN CERTIFICATE-----\nU1lOVEhFVElD\n-----END CERTIFICATE-----\n")
	var requests atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		_, err := testAgentBundleWith(t, withAgentConfig(`{"agent_id":"agent-enrolled","partition":"edge-a","host_ip":"203.0.113.10"}`), withCAChain(ca)).WriteTo(w)
		assert.NoError(t, err)
	}))
	defer server.Close()
	token, err := EncodeToken("pkg-trust", "download-token", server.URL)
	require.NoError(t, err)

	t.Run("failed certificate backup keeps active config", func(t *testing.T) {
		dir := t.TempDir()
		config, certs := filepath.Join(dir, "agent.json"), filepath.Join(dir, "certs")
		creds := filepath.Join(dir, "creds", "nats-agent.creds")
		require.NoError(t, os.MkdirAll(filepath.Dir(creds), 0o700))
		require.NoError(t, os.WriteFile(creds, []byte("prior-creds"), 0o600))
		priorCfg, err := json.Marshal(map[string]string{"agent_id": "prior-agent", "nats_creds_file": creds})
		require.NoError(t, err)
		require.NoError(t, os.WriteFile(config, priorCfg, 0o600))
		require.NoError(t, os.MkdirAll(filepath.Join(certs, "component-key.pem"), 0o700))
		err = EnrollAgentFromToken(t.Context(), EnrollOptions{
			Token: token, ConfigPath: config, CertDir: certs, NATSCredsPath: creds, HTTPClient: server.Client(), RestartService: noopRestartService,
		})
		require.ErrorContains(t, err, "component-key.pem")
		require.Zero(t, requests.Load())
		require.JSONEq(t, string(priorCfg), readFile(t, config))
		require.Equal(t, "prior-creds", readFile(t, creds))

		bundleCfg, err := json.Marshal(map[string]any{"agent_id": "agent-enrolled", "gateway_security": map[string]string{"cert_dir": certs}})
		require.NoError(t, err)
		bundleServer := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, writeErr := testAgentBundleWith(t, withAgentConfig(string(bundleCfg)), withCAChain(ca)).WriteTo(w)
			assert.NoError(t, writeErr)
		}))
		defer bundleServer.Close()
		bundleToken, err := EncodeToken("pkg-bundle-cert", "download-token", bundleServer.URL)
		require.NoError(t, err)
		err = EnrollAgentFromToken(t.Context(), EnrollOptions{
			Token: bundleToken, ConfigPath: config, NATSCredsPath: creds, HTTPClient: bundleServer.Client(), RestartService: noopRestartService,
		})
		require.ErrorContains(t, err, "component-key.pem")
		require.JSONEq(t, string(priorCfg), readFile(t, config))
		require.Equal(t, "prior-creds", readFile(t, creds))
	})

	for mode, skip := range map[string]bool{"force": false, "skip-overwrite": true} {
		t.Run(mode, func(t *testing.T) {
			dir := t.TempDir()
			configPath, certDir := filepath.Join(dir, "agent.json"), filepath.Join(dir, "certs")
			collectorCreds := filepath.Join(dir, "creds", defaultCollectorNATSCredsName)
			require.NoError(t, os.MkdirAll(certDir, 0o755))
			require.NoError(t, os.MkdirAll(filepath.Dir(collectorCreds), 0o755))
			require.NoError(t, os.WriteFile(configPath, []byte(`{"agent_id":"prior-agent"}`), 0o644))
			require.NoError(t, os.WriteFile(collectorCreds, []byte("prior-collector-creds"), 0o600))
			for _, name := range []string{"component.pem", "component-key.pem", "ca-chain.pem", "collector.pem", "collector-key.pem"} {
				require.NoError(t, os.WriteFile(filepath.Join(certDir, name), []byte("prior-"+name), 0o600))
			}

			require.NoError(t, EnrollAgentFromToken(context.Background(), EnrollOptions{
				Token: token, SkipOverwrite: skip, ConfigPath: configPath, CertDir: certDir,
				HTTPClient: server.Client(), RestartService: noopRestartService,
			}))

			cfgBackups, err := filepath.Glob(configPath + ".bak.*")
			require.NoError(t, err)
			require.Len(t, cfgBackups, 1)
			assert.JSONEq(t, `{"agent_id":"prior-agent"}`, readFile(t, cfgBackups[0]))

			backups, err := filepath.Glob(certDir + ".bak.*")
			require.NoError(t, err)
			require.Len(t, backups, 1)
			for _, name := range []string{"component.pem", "component-key.pem", "ca-chain.pem"} {
				assert.Equal(t, "prior-"+name, readFile(t, filepath.Join(backups[0], name)))
			}
			for _, name := range []string{"collector.pem", "collector-key.pem"} {
				assert.Equal(t, "prior-"+name, readFile(t, filepath.Join(certDir, name)))
				assert.NoFileExists(t, filepath.Join(backups[0], name))
			}
			assert.Equal(t, "prior-collector-creds", readFile(t, collectorCreds))

			assert.JSONEq(t, `{"agent_id":"agent-enrolled","partition":"edge-a"}`, readFile(t, filepath.Join(dir, "host-trust", "identity.json")))
			assert.Equal(t, string(ca), readFile(t, filepath.Join(dir, "host-trust", "ca.pem")))
			assert.Equal(t, string(ca), readFile(t, filepath.Join(certDir, "ca-chain.pem")))
			assert.NoFileExists(t, filepath.Join(certDir, "root.pem"))

			require.NoError(t, os.WriteFile(configPath, []byte(`{"agent_id":"replaced","partition":"replaced"}`), 0o644))
			require.NoError(t, os.WriteFile(filepath.Join(certDir, "ca-chain.pem"), []byte("replaced-ca"), 0o644))
			require.NoError(t, os.WriteFile(filepath.Join(certDir, "component.pem"), []byte("renewed-cert"), 0o644))
			assert.JSONEq(t, `{"agent_id":"agent-enrolled","partition":"edge-a"}`, readFile(t, filepath.Join(dir, "host-trust", "identity.json")))
			assert.Equal(t, string(ca), readFile(t, filepath.Join(dir, "host-trust", "ca.pem")))

			info, err := os.Stat(filepath.Join(dir, "host-trust", "identity.json"))
			require.NoError(t, err)
			assert.Equal(t, os.FileMode(0o644), info.Mode().Perm())
			dirInfo, err := os.Stat(certDir)
			require.NoError(t, err)
			assert.True(t, dirInfo.IsDir())
			assert.NotEqual(t, os.FileMode(0), dirInfo.Mode().Perm()&0o200)
		})
	}
}

func TestEnrollAgentCoreHostOverridesEmbeddedTokenURL(t *testing.T) {
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	dir := t.TempDir()
	bundle := testAgentBundle(t, "")
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, "/api/edge-packages/pkg-override/bundle", r.URL.Path)
		if _, err := bundle.WriteTo(w); err != nil {
			t.Errorf("write agent bundle response: %v", err)
		}
	}))
	defer server.Close()

	token, err := EncodeToken("pkg-override", "download-token", "https://serviceradar-web-ng")
	require.NoError(t, err)

	err = EnrollAgentFromToken(context.Background(), EnrollOptions{
		Token:          token,
		CoreHost:       server.URL,
		ConfigPath:     filepath.Join(dir, "agent.json"),
		CertDir:        filepath.Join(dir, "certs"),
		HTTPClient:     server.Client(),
		RestartService: noopRestartService,
	})
	require.NoError(t, err)
}

func TestEnrollAgentValidatesExplicitCoreHostOverride(t *testing.T) {
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	token, err := EncodeToken("pkg-override", "download-token", "https://valid.example.com")
	require.NoError(t, err)

	err = EnrollAgentFromToken(context.Background(), EnrollOptions{
		Token:    token,
		CoreHost: "http://insecure.example.com",
	})
	require.ErrorIs(t, err, ErrCoreAPIURLMustUseHTTPS)
}

func TestExtractEnvOverridesRejectsProtectedKeys(t *testing.T) {
	t.Parallel()

	updates := extractEnvOverrides([]byte(strings.Join([]string{
		"SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY=test-key",
		"SERVICERADAR_AGENT_UPDATER=/tmp/evil",
		"SERVICERADAR_AGENT_RUNTIME_ROOT=/tmp/root",
		"SERVICERADAR_AGENT_SEED_BINARY=/tmp/seed",
		"SAFE_SETTING=allowed",
	}, "\n")))

	assert.Equal(t, map[string]string{"SAFE_SETTING": "allowed"}, updates)
}

func TestNormalizeCoreURLRequiresHTTPS(t *testing.T) {
	t.Parallel()

	normalized, err := normalizeCoreURL("demo.serviceradar.cloud")
	require.NoError(t, err)
	assert.Equal(t, "https://demo.serviceradar.cloud", normalized)

	_, err = normalizeCoreURL("http://demo.serviceradar.cloud")
	require.ErrorIs(t, err, ErrCoreAPIURLMustUseHTTPS)
}

// Keep enrollment tests independent of the host's service manager.
func noopRestartService(context.Context) error { return nil }

func testAgentBundle(t *testing.T, overrides string) *bytes.Reader {
	t.Helper()

	var opts []agentBundleOpt
	if overrides != "" {
		opts = append(opts, withOverrides(overrides))
	}

	return testAgentBundleWith(t, opts...)
}

// agentBundleOpt customizes the test tarball produced by
// testAgentBundleWith. Centralizing this avoids stamping out a parallel
// helper for each new optional bundle file.
type agentBundleOpt func(*agentBundleSpec)

type agentBundleSpec struct {
	config    string
	caChain   []byte
	overrides string
	natsCreds string
}

func withAgentConfig(body string) agentBundleOpt {
	return func(s *agentBundleSpec) { s.config = body }
}
func withOverrides(content string) agentBundleOpt {
	return func(s *agentBundleSpec) { s.overrides = content }
}
func withNATSCreds(content string) agentBundleOpt {
	return func(s *agentBundleSpec) { s.natsCreds = content }
}
func withCAChain(body []byte) agentBundleOpt { return func(s *agentBundleSpec) { s.caChain = body } }

func testAgentBundleWith(t *testing.T, options ...agentBundleOpt) *bytes.Reader {
	t.Helper()
	spec := &agentBundleSpec{}
	for _, opt := range options {
		opt(spec)
	}
	var archive bytes.Buffer
	gzw := gzip.NewWriter(&archive)
	tw := tar.NewWriter(gzw)
	writeBundleFile := func(name string, body []byte) {
		t.Helper()
		require.NoError(t, tw.WriteHeader(&tar.Header{Name: name, Size: int64(len(body)), Mode: 0o600}))
		_, err := tw.Write(body)
		require.NoError(t, err)
	}
	config := spec.config
	if config == "" {
		config = `{"agent_id":"agent-1"}`
	}
	writeBundleFile("edge-package-test/config/config.json", []byte(config))
	writeBundleFile("edge-package-test/certs/component.pem", []byte("cert"))
	writeBundleFile("edge-package-test/certs/component-key.pem", []byte("key"))
	caChain := spec.caChain
	if len(caChain) == 0 {
		caChain = []byte("ca")
	}
	writeBundleFile("edge-package-test/certs/ca-chain.pem", caChain)
	if spec.overrides != "" {
		writeBundleFile("edge-package-test/config/agent-env-overrides.env", []byte(spec.overrides))
	}
	if spec.natsCreds != "" {
		writeBundleFile("edge-package-test/creds/nats.creds", []byte(spec.natsCreds))
	}
	require.NoError(t, tw.Close())
	require.NoError(t, gzw.Close())
	return bytes.NewReader(archive.Bytes())
}

func TestAgentRestartCommandMatchesEachInstaller(t *testing.T) {
	cases := map[string][]string{
		"linux":   {"systemctl", "restart", "serviceradar-agent"},
		"darwin":  {"launchctl", "kickstart", "-k", "system/com.serviceradar.agent"},
		"windows": {"powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "Restart-Service -Name ServiceRadarAgent"},
		"plan9":   nil,
	}
	for goos, want := range cases {
		got := agentRestartCommand(goos)
		if strings.Join(got, " ") != strings.Join(want, " ") {
			t.Errorf("agentRestartCommand(%q) = %q, want %q", goos, got, want)
		}
	}
}

func TestAgentOverridesPathStaysBesideTheWindowsConfig(t *testing.T) {
	if got := agentOverridesPathFor("windows", "", `C:\ProgramData\ServiceRadar\config\agent.json`); got != `C:\ProgramData\ServiceRadar\config\kv-overrides.env` {
		t.Fatalf("windows overrides path = %q", got)
	}
	if got := agentOverridesPathFor("linux", "", "/etc/serviceradar/agent.json"); got != defaultAgentOverridesPath {
		t.Fatalf("linux overrides path = %q, want %q", got, defaultAgentOverridesPath)
	}
	if got := agentOverridesPathFor("windows", "  /custom/overrides.env ", `C:\x\agent.json`); got != "/custom/overrides.env" {
		t.Fatalf("explicit overrides path ignored: %q", got)
	}
}

func TestBackupPrunesOldBackupsKeepingLatestN(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	configPath, certDir := filepath.Join(dir, "agent.json"), filepath.Join(dir, "certs")

	for _, ts := range []string{
		"20260101-000001", "20260101-000002", "20260101-000003",
		"20260101-000004", "20260101-000005", "20260101-000006",
	} {
		require.NoError(t, os.WriteFile(configPath+".bak."+ts, []byte(ts), 0o644))
		bdir := certDir + ".bak." + ts
		require.NoError(t, os.MkdirAll(bdir, 0o755))
		require.NoError(t, os.WriteFile(filepath.Join(bdir, "component.pem"), []byte(ts), 0o600))
	}
	unrelated := configPath + ".bak.manual"
	require.NoError(t, os.WriteFile(unrelated, []byte("keep"), 0o644))

	require.NoError(t, os.WriteFile(configPath, []byte("current"), 0o644))
	backupPath, err := backupFile(configPath)
	require.NoError(t, err)
	assert.FileExists(t, backupPath)

	require.NoError(t, os.MkdirAll(certDir, 0o755))
	keyPath := filepath.Join(certDir, "component-key.pem")
	require.NoError(t, os.WriteFile(keyPath, []byte("current"), 0o644))
	backupDir, err := backupAgentCertificates(certDir)
	require.NoError(t, err)
	savedKey := filepath.Join(backupDir, "component-key.pem")
	info, err := os.Stat(savedKey)
	require.NoError(t, err)
	require.Equal(t, os.FileMode(0o600), info.Mode().Perm())
	require.NoError(t, os.WriteFile(keyPath, []byte("renewed"), 0o600))
	saved, err := os.ReadFile(savedKey)
	require.NoError(t, err)
	require.Equal(t, "current", string(saved), "renewing a certificate must leave the snapshot unchanged")

	assert.FileExists(t, unrelated)

	assert.NoFileExists(t, configPath+".bak.20260101-000001")
	assert.NoFileExists(t, configPath+".bak.20260101-000002")
	assert.FileExists(t, configPath+".bak.20260101-000003")

	assert.NoDirExists(t, certDir+".bak.20260101-000001")
	assert.NoDirExists(t, certDir+".bak.20260101-000002")
	assert.DirExists(t, certDir+".bak.20260101-000003")
}
