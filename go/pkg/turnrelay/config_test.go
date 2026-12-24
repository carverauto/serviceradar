package turnrelay

import (
	"maps"
	"net/netip"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func minimalEnv() map[string]string {
	return map[string]string{
		"TURN_RELAY_REALM":              "turn.example.com",
		"TURN_RELAY_SHARED_SECRET_FILE": "/etc/example/shared-secret",
		"TURN_RELAY_MEDIA_HOST":         "media.example.com",
		"TURN_RELAY_MEDIA_PORT_MIN":     "50000",
		"TURN_RELAY_MEDIA_PORT_MAX":     "50199",
	}
}

func fromMap(env map[string]string) (Config, error) {
	return ConfigFromEnv(func(name string) string { return env[name] })
}

func TestConfigDefaults(t *testing.T) {
	config, err := fromMap(minimalEnv())
	require.NoError(t, err)
	require.Equal(t, Config{
		Realm: "turn.example.com", SecretFile: "/etc/example/shared-secret",
		MediaHost: "media.example.com", MediaPorts: PortRange{Min: 50000, Max: 50199},
		MediaRefresh: 5 * time.Second, MediaStaleAfter: 5 * time.Minute,
		RelayPorts: PortRange{Min: 49160, Max: 49359},
		ClientPort: 3478, TLSPort: 5349,
		ReceiveBuffer: 8 << 20, SendBuffer: 8 << 20,
		MaxAllocationsPerCredential: 12, MaxTCPConnections: 1024,
		StatusAddress: ":9478",
	}, config)
}

func TestConfigRequiredValues(t *testing.T) {
	for name := range minimalEnv() {
		env := minimalEnv()
		delete(env, name)

		_, err := fromMap(env)
		require.ErrorIs(t, err, errMissing)
		require.ErrorContains(t, err, name)
	}
}

func TestConfigOverridesAndRefusals(t *testing.T) {
	env := minimalEnv()
	maps.Copy(env, map[string]string{
		"TURN_RELAY_ADDRESS":                "192.0.2.7",
		"TURN_RELAY_PORT_MIN":               "40000",
		"TURN_RELAY_PORT_MAX":               "40099",
		"TURN_RELAY_UDP_LISTENERS":          "4",
		"TURN_RELAY_TLS_CERT_FILE":          "/etc/example/tls.crt",
		"TURN_RELAY_TLS_KEY_FILE":           "/etc/example/tls.key",
		"TURN_RELAY_MEDIA_REFRESH_INTERVAL": "2s",
	})

	config, err := fromMap(env)
	require.NoError(t, err)
	require.Equal(t, netip.MustParseAddr("192.0.2.7"), config.RelayAddress)
	require.Equal(t, PortRange{Min: 40000, Max: 40099}, config.RelayPorts)
	require.Equal(t, 4, config.UDPListeners)
	require.Equal(t, 2*time.Second, config.MediaRefresh)

	for name, value := range map[string]string{
		"TURN_RELAY_MEDIA_PORT_MIN":                 "50200", // above the maximum
		"TURN_RELAY_PORT_MIN":                       "53",
		"TURN_RELAY_PORT_MAX":                       "65536",
		"TURN_RELAY_ADDRESS":                        "0.0.0.0",
		"TURN_RELAY_UDP_LISTENERS":                  "-1",
		"TURN_RELAY_RECEIVE_BUFFER_BYTES":           "8MiB",
		"TURN_RELAY_MAX_ALLOCATIONS_PER_CREDENTIAL": "0",
		"TURN_RELAY_MEDIA_STALE_AFTER":              "1s", // shorter than one refresh
		"TURN_RELAY_TLS_CERT_FILE":                  "",
	} {
		refused := maps.Clone(env)
		refused[name] = value

		_, err := fromMap(refused)
		require.ErrorContains(t, err, name)
	}
}
