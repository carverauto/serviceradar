package main

import (
	"context"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/config"
	cfgbootstrap "github.com/carverauto/serviceradar/go/pkg/config/bootstrap"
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

	// Padded spellings must not disable NATS TLS security.
	paddedCfg := &datasvc.Config{
		NATSSecurity: &models.SecurityConfig{Mode: models.SecurityMode("mtls")},
	}
	applyEnvOverrides(paddedCfg, mapLookup(map[string]string{
		"DATASVC_DISABLE_NATS_SECURITY": " true ",
	}))
	require.NotNil(t, paddedCfg.NATSSecurity)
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

	ln, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	require.NoError(t, err)
	defer func() { _ = ln.Close() }()

	require.NoError(t, waitForTCPPort(context.Background(), ln.Addr().String(), 3, 10*time.Millisecond, time.Second))
}

func TestConfigLoadAppliesEnvBeforeValidationAndPinnedLast(t *testing.T) {
	dir := t.TempDir()
	baseFile := filepath.Join(dir, "datasvc.json")
	require.NoError(t, os.WriteFile(baseFile, defaultConfig, 0o600))
	t.Setenv("PINNED_CONFIG_PATH", "")

	desc, ok := config.ServiceDescriptorFor("datasvc")
	require.True(t, ok)

	var withoutCreds datasvc.Config
	_, err := cfgbootstrap.Service(context.Background(), desc, &withoutCreds, serviceOptions(baseFile, mapLookup(nil)))
	require.Error(t, err)

	var withCreds datasvc.Config
	_, err = cfgbootstrap.Service(context.Background(), desc, &withCreds, serviceOptions(baseFile, mapLookup(map[string]string{
		"NATS_CREDS_FILE": "/etc/serviceradar/creds/datasvc.creds",
	})))
	require.NoError(t, err)
	require.Equal(t, "/etc/serviceradar/creds/datasvc.creds", withCreds.NATSCredsFile)

	domainFile := filepath.Join(dir, "datasvc-domain.json")
	require.NoError(t, os.WriteFile(domainFile, []byte(`{
		"listen_addr": ":50057",
		"nats_url": "nats://127.0.0.1:4222",
		"nats_creds_file": "/etc/serviceradar/creds/datasvc.creds",
		"domain": "hub",
		"security": {"mode": "none"}
	}`), 0o600))
	// Absent DATASVC_DOMAIN preserves the file's domain for packaged systemd callers.
	var fileDomain datasvc.Config
	_, err = cfgbootstrap.Service(context.Background(), desc, &fileDomain, serviceOptions(domainFile, mapLookup(nil)))
	require.NoError(t, err)
	require.Equal(t, "hub", fileDomain.Domain)

	// Explicit empty DATASVC_DOMAIN="" (supplied by the container image) clears the domain.
	var clearedDomain datasvc.Config
	_, err = cfgbootstrap.Service(context.Background(), desc, &clearedDomain, serviceOptions(domainFile, mapLookup(map[string]string{
		"DATASVC_DOMAIN": "",
	})))
	require.NoError(t, err)
	require.Empty(t, clearedDomain.Domain)

	pinnedFile := filepath.Join(dir, "pinned.json")
	require.NoError(t, os.WriteFile(pinnedFile, []byte(`{"listen_addr": ":55057", "domain": "edge", "security": {"mode": "none"}}`), 0o600))
	t.Setenv("PINNED_CONFIG_PATH", pinnedFile)

	env := mapLookup(map[string]string{
		"NATS_CREDS_FILE":       "/etc/serviceradar/creds/datasvc.creds",
		"DATASVC_LISTEN_ADDR":   ":56000",
		"DATASVC_DOMAIN":        "hub",
		"DATASVC_SECURITY_MODE": "mtls",
	})
	var pinned datasvc.Config
	_, err = cfgbootstrap.Service(context.Background(), desc, &pinned, serviceOptions(baseFile, env))
	require.NoError(t, err)
	require.Equal(t, ":55057", pinned.ListenAddr)
	require.Equal(t, "edge", pinned.Domain)
	require.Equal(t, models.SecurityMode("none"), pinned.Security.Mode)

	target, err := healthcheckTargetAddr(context.Background(), baseFile, env)
	require.NoError(t, err)
	require.Equal(t, "127.0.0.1:55057", target)

	_, err = healthcheckTargetAddr(context.Background(), filepath.Join(dir, "missing.json"), env)
	require.Error(t, err)
}
