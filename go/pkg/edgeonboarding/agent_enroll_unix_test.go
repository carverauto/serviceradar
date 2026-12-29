//go:build unix

package edgeonboarding

import (
	"encoding/json"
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
