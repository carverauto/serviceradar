//go:build unix

package edgeonboarding

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"syscall"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestEnrollAgentRefusesUnwritableDestinationsBeforeSendingToken(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can bypass file and directory permissions")
	}
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	agentWithConfig := func(t *testing.T, root string) (EnrollOptions, string, string) {
		t.Helper()
		config := filepath.Join(root, "agent.json")
		const prior = `{"agent_id":"prior"}`
		require.NoError(t, os.WriteFile(config, []byte(prior), 0o600))
		return EnrollOptions{ConfigPath: config, CertDir: filepath.Join(root, "certs")}, config, prior
	}
	cases := []struct {
		name  string
		setup func(t *testing.T, root string) (EnrollOptions, string, string)
	}{
		{
			name: "read-only config dir",
			setup: func(t *testing.T, root string) (EnrollOptions, string, string) {
				t.Helper()
				cfgDir := filepath.Join(root, "config")
				require.NoError(t, os.Mkdir(cfgDir, 0o700))
				cfgPath := filepath.Join(cfgDir, "agent.json")
				require.NoError(t, os.WriteFile(cfgPath, []byte(`{"agent_id":"prior"}`), 0o600))
				require.NoError(t, os.Chmod(cfgDir, 0o555))
				t.Cleanup(func() { require.NoError(t, os.Chmod(cfgDir, 0o700)) })
				return EnrollOptions{ConfigPath: cfgPath, CertDir: filepath.Join(root, "certs")}, cfgPath, `{"agent_id":"prior"}`
			},
		},
		{
			name: "read-only host trust under writable config",
			setup: func(t *testing.T, root string) (EnrollOptions, string, string) {
				t.Helper()
				trust := filepath.Join(root, "host-trust")
				require.NoError(t, os.Mkdir(trust, 0o555))
				return agentWithConfig(t, root)
			},
		},
		{
			name: "omitted cert dir",
			setup: func(t *testing.T, root string) (EnrollOptions, string, string) {
				t.Helper()
				const writeAccess = 2
				for dir := "/etc/serviceradar/certs"; ; dir = filepath.Dir(dir) {
					if err := syscall.Access(dir, writeAccess); !os.IsNotExist(err) {
						if err == nil {
							t.Skip("requires a protected default certificate directory")
						}
						break
					}
				}
				opts, config, prior := agentWithConfig(t, root)
				opts.CertDir = ""
				return opts, config, prior
			},
		},
		{
			name: "read-only cert dir",
			setup: func(t *testing.T, root string) (EnrollOptions, string, string) {
				t.Helper()
				certDir := filepath.Join(root, "certs")
				require.NoError(t, os.Mkdir(certDir, 0o700))
				keep := filepath.Join(certDir, "collector.pem")
				require.NoError(t, os.WriteFile(keep, []byte("collector-cert"), 0o600))
				require.NoError(t, os.Chmod(certDir, 0o555))
				t.Cleanup(func() { require.NoError(t, os.Chmod(certDir, 0o700)) })
				return EnrollOptions{ConfigPath: filepath.Join(root, "agent.json"), CertDir: certDir}, keep, "collector-cert"
			},
		},
		{
			name: "read-only cert snapshot parent",
			setup: func(t *testing.T, root string) (EnrollOptions, string, string) {
				t.Helper()
				parent := filepath.Join(root, "mount")
				certDir := filepath.Join(parent, "certs")
				require.NoError(t, os.MkdirAll(certDir, 0o700))
				keep := filepath.Join(certDir, "component.pem")
				require.NoError(t, os.WriteFile(keep, []byte("prior-cert"), 0o600))
				require.NoError(t, os.Chmod(parent, 0o555))
				t.Cleanup(func() { require.NoError(t, os.Chmod(parent, 0o700)) })
				return EnrollOptions{ConfigPath: filepath.Join(root, "agent.json"), CertDir: certDir}, keep, "prior-cert"
			},
		},
		{
			name: "unreadable existing cert key",
			setup: func(t *testing.T, root string) (EnrollOptions, string, string) {
				t.Helper()
				certDir := filepath.Join(root, "certs")
				require.NoError(t, os.Mkdir(certDir, 0o700))
				key := filepath.Join(certDir, "component-key.pem")
				require.NoError(t, os.WriteFile(key, []byte("prior-key"), 0o000))
				t.Cleanup(func() { require.NoError(t, os.Chmod(key, 0o600)) })
				cfgPath := filepath.Join(root, "agent.json")
				require.NoError(t, os.WriteFile(cfgPath, []byte(`{"agent_id":"prior"}`), 0o600))
				return EnrollOptions{ConfigPath: cfgPath, CertDir: certDir}, cfgPath, `{"agent_id":"prior"}`
			},
		},
		{
			name: "read-only legacy creds dir",
			setup: func(t *testing.T, root string) (EnrollOptions, string, string) {
				t.Helper()
				credsDir := filepath.Join(root, "creds")
				require.NoError(t, os.Mkdir(credsDir, 0o700))
				credsPath := filepath.Join(credsDir, "nats-agent.creds")
				require.NoError(t, os.WriteFile(credsPath, []byte("prior-creds"), 0o600))
				require.NoError(t, os.Chmod(credsDir, 0o555))
				t.Cleanup(func() { require.NoError(t, os.Chmod(credsDir, 0o700)) })
				cfgPath := filepath.Join(root, "agent.json")
				rawCfg, err := json.Marshal(map[string]string{"agent_id": "prior", "nats_creds_file": credsPath})
				require.NoError(t, err)
				require.NoError(t, os.WriteFile(cfgPath, rawCfg, 0o600))
				return EnrollOptions{ConfigPath: cfgPath, CertDir: filepath.Join(root, "certs")}, credsPath, "prior-creds"
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			opts, keepPath, keepWant := tc.setup(t, root)

			var requests atomic.Int32
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				requests.Add(1)
				w.WriteHeader(http.StatusGone)
			}))
			defer server.Close()

			token, err := EncodeToken("pkg-preflight", "download-token", server.URL)
			require.NoError(t, err)
			opts.Token = token
			opts.HTTPClient = server.Client()
			opts.RestartService = noopRestartService

			err = EnrollAgentFromToken(t.Context(), opts)
			require.ErrorIs(t, err, errAgentDestinationInvalid)
			require.Zero(t, requests.Load(), "unwritable agent destination spent a single-use token")

			got, readErr := os.ReadFile(keepPath)
			require.NoError(t, readErr)
			require.Equal(t, keepWant, string(got))
		})
	}
}

func TestEnrollAgentRejectsBlockedHostTrustBeforeRedemption(t *testing.T) {
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)
	var requests atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests.Add(1)
		w.WriteHeader(http.StatusGone)
	}))
	defer server.Close()
	token, err := EncodeToken("pkg-host-trust", "download-token", server.URL)
	require.NoError(t, err)

	for _, path := range []string{"host-trust", "host-trust/identity.json", "host-trust/ca.pem"} {
		t.Run(path, func(t *testing.T) {
			dir := t.TempDir()
			blocked := filepath.Join(dir, path)
			if path == "host-trust" {
				require.NoError(t, os.WriteFile(blocked, []byte("keep"), 0o600))
			} else {
				require.NoError(t, os.MkdirAll(blocked, 0o700))
			}
			config := filepath.Join(dir, "agent.json")
			err := EnrollAgentFromToken(t.Context(), EnrollOptions{
				Token: token, HTTPClient: server.Client(), ConfigPath: config,
				CertDir: filepath.Join(dir, "certs"), RestartService: noopRestartService,
			})
			require.ErrorIs(t, err, errAgentDestinationInvalid)
			require.Zero(t, requests.Load())
			require.NoFileExists(t, config)
			require.NoDirExists(t, filepath.Join(dir, "certs"))
		})
	}
}

func TestEnrollAgentRelativeCertDirMatchesPreflightAndSnapshot(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can bypass directory write permissions")
	}
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	root := t.TempDir()
	parent := filepath.Join(root, "mount")
	certDir := filepath.Join(parent, "certs")
	require.NoError(t, os.MkdirAll(certDir, 0o700))
	require.NoError(t, os.WriteFile(filepath.Join(certDir, "component.pem"), []byte("prior-cert"), 0o600))
	for _, ts := range []string{
		"20260101-000001", "20260101-000002", "20260101-000003",
		"20260101-000004", "20260101-000005", "20260101-000006",
	} {
		require.NoError(t, os.Mkdir(certDir+".bak."+ts, 0o700))
	}
	bundle, err := io.ReadAll(testAgentBundle(t, ""))
	require.NoError(t, err)

	var requests atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests.Add(1)
		if _, err := w.Write(bundle); err != nil {
			t.Errorf("write agent bundle: %v", err)
		}
	}))
	defer server.Close()

	token, err := EncodeToken("pkg-relative", "download-token", server.URL)
	require.NoError(t, err)
	opts := EnrollOptions{
		Token:          token,
		ConfigPath:     filepath.Join(root, "agent.json"),
		CertDir:        ".",
		HTTPClient:     server.Client(),
		RestartService: noopRestartService,
	}

	t.Chdir(certDir)
	require.NoError(t, os.Chmod(parent, 0o555))
	t.Cleanup(func() { require.NoError(t, os.Chmod(parent, 0o700)) })

	err = EnrollAgentFromToken(t.Context(), opts)
	require.ErrorIs(t, err, errAgentDestinationInvalid)
	require.Zero(t, requests.Load(), "read-only snapshot parent for '.' spent a single-use token")

	require.NoError(t, os.Chmod(parent, 0o700))
	require.NoError(t, EnrollAgentFromToken(t.Context(), opts))
	require.EqualValues(t, 1, requests.Load())

	inPlace, err := filepath.Glob(filepath.Join(certDir, "..bak.*"))
	require.NoError(t, err)
	require.Empty(t, inPlace)

	backups, err := filepath.Glob(certDir + ".bak.*")
	require.NoError(t, err)
	require.Len(t, backups, maxAgentAssetBackups)
	require.NoDirExists(t, certDir+".bak.20260101-000001")
	require.NoDirExists(t, certDir+".bak.20260101-000002")
	require.DirExists(t, certDir+".bak.20260101-000003")

	latest, err := os.ReadFile(filepath.Join(backups[len(backups)-1], "component.pem"))
	require.NoError(t, err)
	require.Equal(t, "prior-cert", string(latest))
}

func TestEnrollAgentIgnoresUnusedReadOnlyOverridesPath(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can bypass directory write permissions")
	}
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	root := t.TempDir()
	overridesDir := filepath.Join(root, "readonly-overrides")
	require.NoError(t, os.Mkdir(overridesDir, 0o555))
	t.Cleanup(func() { require.NoError(t, os.Chmod(overridesDir, 0o700)) })

	bundle, err := io.ReadAll(testAgentBundle(t, ""))
	require.NoError(t, err)
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if _, err := w.Write(bundle); err != nil {
			t.Errorf("write agent bundle: %v", err)
		}
	}))
	defer server.Close()

	token, err := EncodeToken("pkg-overrides", "download-token", server.URL)
	require.NoError(t, err)
	configPath := filepath.Join(root, "agent.json")
	certDir := filepath.Join(root, "certs")
	require.NoError(t, EnrollAgentFromToken(t.Context(), EnrollOptions{
		Token:          token,
		ConfigPath:     configPath,
		CertDir:        certDir,
		OverridesPath:  filepath.Join(overridesDir, "kv-overrides.env"),
		HTTPClient:     server.Client(),
		RestartService: noopRestartService,
	}))
	require.FileExists(t, configPath)
	require.FileExists(t, filepath.Join(certDir, "component.pem"))
}

func TestEnrollAgentResolvesConfigPathConsistentlyAcrossPreflightAndInstall(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can bypass directory write permissions")
	}
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	root := t.TempDir()
	roCwd := filepath.Join(root, "ro-cwd")
	cfgDir := filepath.Join(root, "config")
	credsDir := filepath.Join(root, "creds")
	certDir := filepath.Join(root, "certs")
	for _, dir := range []string{roCwd, cfgDir, credsDir} {
		require.NoError(t, os.Mkdir(dir, 0o700))
	}
	configPath := filepath.Join(cfgDir, "agent.json")
	credsPath := filepath.Join(credsDir, "nats-agent.creds")
	require.NoError(t, os.WriteFile(credsPath, []byte("prior-creds"), 0o600))
	priorCfg, err := json.Marshal(map[string]string{"agent_id": "prior", "nats_creds_file": credsPath})
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(configPath, priorCfg, 0o600))

	bundle, err := io.ReadAll(testAgentBundleWith(t,
		withAgentConfig(`{"agent_id":"agent-enrolled","partition":"edge-a","host_ip":"203.0.113.10"}`),
		withCAChain([]byte("synthetic-ca")),
	))
	require.NoError(t, err)

	var requests atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests.Add(1)
		if _, err := w.Write(bundle); err != nil {
			t.Errorf("write agent bundle: %v", err)
		}
	}))
	defer server.Close()

	token, err := EncodeToken("pkg-whitespace", "download-token", server.URL)
	require.NoError(t, err)

	t.Chdir(roCwd)
	require.NoError(t, os.Chmod(roCwd, 0o555))
	t.Cleanup(func() { require.NoError(t, os.Chmod(roCwd, 0o700)) })

	opts := EnrollOptions{
		Token:          token,
		ConfigPath:     " " + configPath + " ",
		CertDir:        certDir,
		HTTPClient:     server.Client(),
		RestartService: noopRestartService,
	}

	require.NoError(t, os.Chmod(cfgDir, 0o555))
	t.Cleanup(func() { require.NoError(t, os.Chmod(cfgDir, 0o700)) })
	err = EnrollAgentFromToken(t.Context(), opts)
	require.ErrorIs(t, err, errAgentDestinationInvalid)
	require.Zero(t, requests.Load())

	require.NoError(t, os.Chmod(cfgDir, 0o700))
	require.NoError(t, EnrollAgentFromToken(t.Context(), opts))
	require.EqualValues(t, 1, requests.Load())

	cfgBackups, err := filepath.Glob(configPath + ".bak.*")
	require.NoError(t, err)
	require.Len(t, cfgBackups, 1)
	credsBackups, err := filepath.Glob(credsPath + ".bak.*")
	require.NoError(t, err)
	require.Len(t, credsBackups, 1)
	require.FileExists(t, filepath.Join(cfgDir, "host-trust", "identity.json"))
	require.FileExists(t, filepath.Join(cfgDir, "host-trust", "ca.pem"))
	entries, err := os.ReadDir(roCwd)
	require.NoError(t, err)
	require.Empty(t, entries)
}

func TestEnrollAgentRejectsInvalidLegacyCredsCandidates(t *testing.T) {
	t.Setenv(onboardingTokenPrivateKeyEnv, testOnboardingTokenPrivateKey)
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	var requests atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests.Add(1)
		w.WriteHeader(http.StatusGone)
	}))
	defer server.Close()
	token, err := EncodeToken("pkg-legacy-creds", "download-token", server.URL)
	require.NoError(t, err)

	bundle := &bundlePayload{
		ConfigJSON:    []byte(`{"agent_id":"agent-enrolled","partition":"edge-a","host_ip":"192.0.2.10"}`),
		ComponentCert: []byte("cert"), ComponentKey: []byte("key"), CAChain: []byte("ca"),
	}
	setupKind := func(t *testing.T, name, dir string) (string, error, string, string, string, func()) {
		t.Helper()
		switch name {
		case "non-directory parent":
			blocker := filepath.Join(dir, "blocker")
			require.NoError(t, os.WriteFile(blocker, []byte("keep-blocker"), 0o600))
			return filepath.Join(blocker, "nats-agent.creds"), syscall.ENOTDIR, "", blocker, "keep-blocker", func() {}
		case "directory candidate":
			target := filepath.Join(dir, "creds-dir")
			sentinel := filepath.Join(target, "keep")
			require.NoError(t, os.Mkdir(target, 0o700))
			require.NoError(t, os.WriteFile(sentinel, []byte("keep-dir"), 0o600))
			return target, nil, "is a directory", sentinel, "keep-dir", func() {}
		default:
			if os.Geteuid() == 0 {
				t.Skip("root can bypass directory search permissions")
			}
			locked := filepath.Join(dir, "locked")
			target := filepath.Join(locked, "nats-agent.creds")
			require.NoError(t, os.Mkdir(locked, 0o700))
			require.NoError(t, os.WriteFile(target, []byte("prior-creds"), 0o600))
			require.NoError(t, os.Chmod(locked, 0o000))
			t.Cleanup(func() { _ = os.Chmod(locked, 0o700) })
			return target, os.ErrPermission, "", target, "prior-creds", func() { require.NoError(t, os.Chmod(locked, 0o700)) }
		}
	}

	for _, source := range []string{"configured", "live-config"} {
		for _, kind := range []string{"non-directory parent", "directory candidate", "unsearchable parent"} {
			t.Run(source+"/"+kind, func(t *testing.T) {
				dir := t.TempDir()
				target, wantErr, wantMsg, keepPath, keepWant, unlock := setupKind(t, kind, dir)
				configPath := filepath.Join(dir, "agent.json")
				opts := EnrollOptions{
					Token: token, ConfigPath: configPath, CertDir: filepath.Join(dir, "certs"),
					NATSCredsPath: filepath.Join(dir, "missing", "nats-agent.creds"),
					HTTPClient:    server.Client(), RestartService: noopRestartService,
				}
				cfg := map[string]string{"agent_id": "prior"}
				if source == "configured" {
					opts.NATSCredsPath = target
				} else {
					cfg["nats_creds_file"] = target
				}
				priorCfg, marshalErr := json.Marshal(cfg)
				require.NoError(t, marshalErr)
				require.NoError(t, os.WriteFile(configPath, priorCfg, 0o600))

				for _, runErr := range []error{
					EnrollAgentFromToken(t.Context(), opts),
					publishAgentBundle(t.Context(), opts, bundle),
				} {
					require.ErrorIs(t, runErr, errAgentDestinationInvalid)
					require.ErrorContains(t, runErr, target)
					if wantErr != nil {
						require.ErrorIs(t, runErr, wantErr)
					}
					if wantMsg != "" {
						require.ErrorContains(t, runErr, wantMsg)
					}
				}
				require.Zero(t, requests.Load())
				gotCfg, readErr := os.ReadFile(configPath)
				require.NoError(t, readErr)
				require.JSONEq(t, string(priorCfg), string(gotCfg))
				unlock()
				gotKeep, readErr := os.ReadFile(keepPath)
				require.NoError(t, readErr)
				require.Equal(t, keepWant, string(gotKeep))
				backups, globErr := filepath.Glob(target + ".bak.*")
				require.NoError(t, globErr)
				require.Empty(t, backups)
			})
		}
	}
}
