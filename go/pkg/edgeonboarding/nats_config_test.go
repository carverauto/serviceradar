package edgeonboarding

import (
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestFlowggerCollectorMayPublishNormalizedLogs(t *testing.T) {
	publish, subscribe := GenerateCollectorPermissions("edge01", "flowgger")

	require.ElementsMatch(t, []string{"edge01.logs.syslog.>", "edge01.logs.normalized.>"}, publish)
	require.Empty(t, subscribe)

	otherPublish, _ := GenerateCollectorPermissions("edge01", "trapd")
	require.NotContains(t, otherPublish, "edge01.logs.normalized.>")
}

func TestGenerateNATSConfigMQTTListener(t *testing.T) {
	base := func() *NATSServerConfig {
		cfg := DefaultNATSServerConfig()
		cfg.SystemAccountPublicKey = "ASYNTHETICSYSTEMACCOUNTKEY000000000000000000000000000000"
		return cfg
	}

	t.Run("disabled by default", func(t *testing.T) {
		out, err := GenerateNATSConfig(base())
		require.NoError(t, err)
		require.NotContains(t, string(out), "mqtt {")
	})

	t.Run("enabled with TLS by default", func(t *testing.T) {
		cfg := base()
		cfg.MQTTEnabled = true
		out, err := GenerateNATSConfig(cfg)
		require.NoError(t, err)
		rendered := string(out)
		require.Contains(t, rendered, "mqtt {")
		require.Contains(t, rendered, "port: 8883")
		require.Contains(t, rendered, "cert_file: /etc/nats/server.pem")
		require.Contains(t, rendered, "verify: false")
	})

	t.Run("refuses plaintext without explicit lab opt-in", func(t *testing.T) {
		cfg := base()
		cfg.MQTTEnabled = true
		cfg.MQTTTLSEnabled = false
		_, err := GenerateNATSConfig(cfg)
		require.ErrorIs(t, err, ErrMQTTTLSRequired)
	})

	t.Run("allows plaintext only with explicit opt-in", func(t *testing.T) {
		cfg := base()
		cfg.MQTTEnabled = true
		cfg.MQTTPort = 1883
		cfg.MQTTTLSEnabled = false
		cfg.MQTTAllowInsecurePlaintext = true
		out, err := GenerateNATSConfig(cfg)
		require.NoError(t, err)
		rendered := string(out)
		require.Contains(t, rendered, "mqtt {\n  port: 1883\n}")
		require.False(t, strings.Contains(rendered[strings.Index(rendered, "mqtt {"):], "tls {"))
	})

	t.Run("requires JetStream when MQTT is enabled", func(t *testing.T) {
		cfg := base()
		cfg.MQTTEnabled = true
		cfg.JetStreamEnabled = false
		_, err := GenerateNATSConfig(cfg)
		require.ErrorIs(t, err, ErrMQTTRequiresJetStream)
	})
}
