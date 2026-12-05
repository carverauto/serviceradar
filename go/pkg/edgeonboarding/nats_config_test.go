package edgeonboarding

import (
	"testing"

	"github.com/nats-io/nats-server/v2/conf"
	"github.com/stretchr/testify/require"
)

func TestGenerateNATSConfigProtectsRoutesAndLeafListeners(t *testing.T) {
	cfg := DefaultNATSServerConfig()
	cfg.SystemAccountPublicKey = "synthetic"
	cfg.ClusterEnabled, cfg.LeafNodeEnabled = true, true
	cfg.ClusterName, cfg.ClusterPort, cfg.LeafNodePort = "synthetic", 6222, 7422
	cfg.AllowClassicalLeafKex = true

	rendered, err := GenerateNATSConfig(cfg)
	require.NoError(t, err)
	props, err := conf.Parse(string(rendered))
	require.NoError(t, err)

	route := props["cluster"].(map[string]any)["tls"].(map[string]any)
	leaf := props["leafnodes"].(map[string]any)["tls"].(map[string]any)
	require.Equal(t, "1.3", route["min_version"])
	require.Equal(t, []any{"X25519MLKEM768"}, route["curve_preferences"])
	require.NotContains(t, leaf, "curve_preferences")
	for _, peer := range []map[string]any{route, leaf} {
		require.Equal(t, true, peer["verify"])
		require.Equal(t, cfg.TLSCAPath, peer["ca_file"])
	}
	require.NotContains(t, props["tls"], "curve_preferences")

	cfg.TLSCAPath = ""
	_, err = GenerateNATSConfig(cfg)
	require.ErrorContains(t, err, "require TLS certificate, private key, and CA paths")
}

func TestFlowggerCollectorMayPublishNormalizedLogs(t *testing.T) {
	publish, subscribe := GenerateCollectorPermissions("edge01", "flowgger")

	require.ElementsMatch(t, []string{"edge01.logs.syslog.>", "edge01.logs.normalized.>"}, publish)
	require.Empty(t, subscribe)

	otherPublish, _ := GenerateCollectorPermissions("edge01", "trapd")
	require.NotContains(t, otherPublish, "edge01.logs.normalized.>")
}
