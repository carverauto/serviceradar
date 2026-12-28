package edgeonboarding

import (
	"testing"

	"github.com/nats-io/nats-server/v2/conf"
	"github.com/stretchr/testify/require"
)

func TestFlowggerCollectorMayPublishNormalizedLogs(t *testing.T) {
	publish, subscribe, err := GenerateCollectorPermissions("edge01", "flowgger", "")
	require.NoError(t, err)
	require.ElementsMatch(t, []string{"edge01.logs.normalized.syslog"}, publish)
	require.Equal(t, []string{"_INBOX.>"}, subscribe)

	trapPublish, trapSubscribe, err := GenerateCollectorPermissions("edge01", "trapd", "site01")
	require.NoError(t, err)
	require.ElementsMatch(t, []string{"edge01.traps.snmp.v1.site01.*", "edge01.metrics.trapd.*"}, trapPublish)
	require.Equal(t, []string{"_INBOX.>"}, trapSubscribe)

	encodedPublish, _, err := GenerateCollectorPermissions("edge01", "trapd", "site.east_*")
	require.NoError(t, err)
	require.ElementsMatch(t, []string{"edge01.traps.snmp.v1.site_2eeast_5f_2a.*", "edge01.metrics.trapd.*"}, encodedPublish)

	_, _, err = GenerateCollectorPermissions("edge01", "trapd", "")
	require.ErrorIs(t, err, ErrPartitionRequired)
	_, _, err = GenerateCollectorPermissions("edge01", "trapd", "   ")
	require.ErrorIs(t, err, ErrPartitionRequired)
}

func TestGenerateNATSConfigMQTTListener(t *testing.T) {
	base := func() *NATSServerConfig {
		cfg := DefaultNATSServerConfig()
		cfg.SystemAccountPublicKey = "ASYNTHETICSYSTEMACCOUNTKEY000000000000000000000000000000"
		return cfg
	}

	parse := func(t *testing.T, cfg *NATSServerConfig) map[string]any {
		t.Helper()
		out, err := GenerateNATSConfig(cfg)
		require.NoError(t, err)
		parsed, err := conf.Parse(string(out))
		require.NoError(t, err)
		return parsed
	}

	mqttBlock := func(t *testing.T, parsed map[string]any) map[string]any {
		t.Helper()
		block, ok := parsed["mqtt"].(map[string]any)
		require.True(t, ok, "generated config must contain an mqtt block")
		return block
	}

	t.Run("disabled by default", func(t *testing.T) {
		parsed := parse(t, base())
		require.NotContains(t, parsed, "mqtt")
	})

	t.Run("enabled with TLS by default on port 8883", func(t *testing.T) {
		cfg := base()
		cfg.MQTTEnabled = true
		cfg.MaxPingsOut = 5
		parsed := parse(t, cfg)
		mqtt := mqttBlock(t, parsed)

		require.Equal(t, int64(5), parsed["ping_max"])

		require.Equal(t, int64(8883), mqtt["port"])
		require.Equal(t, map[string]any{
			"cert_file": "/etc/nats/server.pem",
			"key_file":  "/etc/nats/server-key.pem",
			"ca_file":   "/etc/nats/ca.pem",
			"verify":    false,
		}, mqtt["tls"])
	})

	t.Run("opt-in mTLS renders a boolean verify on the MQTT listener", func(t *testing.T) {
		cfg := base()
		cfg.MQTTEnabled = true
		cfg.MQTTTLSVerify = true
		tls, ok := mqttBlock(t, parse(t, cfg))["tls"].(map[string]any)
		require.True(t, ok)
		require.Equal(t, true, tls["verify"])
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
		require.Equal(t, map[string]any{"port": int64(1883)}, mqttBlock(t, parse(t, cfg)))
	})

	t.Run("requires JetStream when MQTT is enabled", func(t *testing.T) {
		cfg := base()
		cfg.MQTTEnabled = true
		cfg.JetStreamEnabled = false
		_, err := GenerateNATSConfig(cfg)
		require.ErrorIs(t, err, ErrMQTTRequiresJetStream)
	})
}
