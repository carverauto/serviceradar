package main

import (
	"context"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/datasvc"
	"github.com/carverauto/serviceradar/go/pkg/models"
)

func mapLookup(vals map[string]string) func(string) (string, bool) {
	return func(k string) (string, bool) {
		v, ok := vals[k]
		return v, ok
	}
}

func TestApplyEnvOverridesAndConfigResolution(t *testing.T) {
	t.Parallel()

	env := mapLookup(map[string]string{
		"CONFIG_PATH":                   "/custom/datasvc.json",
		"DATASVC_LISTEN_ADDR":           "0.0.0.0:55057",
		"NATS_URL":                      "nats://fallback:4222",
		"DATASVC_NATS_URL":              "tls://primary:4222",
		"NATS_CREDS_FILE":               "/creds/nats.creds",
		"DATASVC_BUCKET":                "custom-bucket",
		"DATASVC_DOMAIN":                "hub",
		"DATASVC_SECURITY_MODE":         "mtls",
		"DATASVC_DISABLE_NATS_SECURITY": "TRUE",
	})

	require.Equal(t, "/custom/datasvc.json", resolveConfigPath(defaultDatasvcConfigPath, false, env))
	require.Equal(t, "/explicit.json", resolveConfigPath("/explicit.json", true, env))

	cfg := &datasvc.Config{
		ListenAddr:   ":50057",
		NATSURL:      "nats://orig:4222",
		NATSSecurity: &models.SecurityConfig{Mode: models.SecurityMode("mtls")},
	}
	applyEnvOverrides(cfg, env)

	require.Equal(t, "0.0.0.0:55057", cfg.ListenAddr)
	require.Equal(t, "tls://primary:4222", cfg.NATSURL)
	require.Equal(t, "/creds/nats.creds", cfg.NATSCredsFile)
	require.Equal(t, "custom-bucket", cfg.Bucket)
	require.Equal(t, "hub", cfg.Domain)
	require.NotNil(t, cfg.Security)
	require.Equal(t, models.SecurityMode("mtls"), cfg.Security.Mode)
	require.Nil(t, cfg.NATSSecurity)
}

func TestResolveNATSWaitTargetAndTCPWait(t *testing.T) {
	t.Parallel()

	require.Equal(t, "nats:4222", resolveNATSWaitTarget(mapLookup(nil)))
	require.Equal(t, "serviceradar-nats:4222", resolveNATSWaitTarget(mapLookup(map[string]string{
		"KUBERNETES_SERVICE_HOST": "10.96.0.1",
	})))
	require.Equal(t, "custom-nats:5222", resolveNATSWaitTarget(mapLookup(map[string]string{
		"KUBERNETES_SERVICE_HOST": "10.96.0.1",
		"NATS_HOST":               "custom-nats",
		"NATS_PORT":               "5222",
	})))

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	defer func() { _ = ln.Close() }()

	require.NoError(t, waitForTCPPort(context.Background(), ln.Addr().String(), 3, 10*time.Millisecond, time.Second))

	cfgFile := filepath.Join(t.TempDir(), "datasvc.json")
	require.NoError(t, os.WriteFile(cfgFile, []byte(`{"listen_addr":"0.0.0.0:50057"}`), 0o600))
	require.Equal(t, "127.0.0.1:50057", healthcheckTargetAddr(cfgFile, mapLookup(nil)))
}
