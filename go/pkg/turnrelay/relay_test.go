package turnrelay

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/internal/turnclient"
)

func TestRelayCarriesMediaBothWays(t *testing.T) {
	for name, open := range map[string]func(*fixture, turnclient.Config) *turnclient.Client{
		"udp": func(f *fixture, c turnclient.Config) *turnclient.Client { return f.viewer(c) },
		"tcp": func(f *fixture, c turnclient.Config) *turnclient.Client { return f.streamViewer(0, c) },
		"tls": func(f *fixture, c turnclient.Config) *turnclient.Client { return f.streamViewer(1, c) },
	} {
		t.Run(name, func(t *testing.T) {
			f := startRelay(t, withTLS(t))
			media, mediaAddr := f.pod(2, testMediaPortMin)

			played := make(chan string, 1)
			config := f.credential("viewer", time.Hour)
			config.OnData = func(payload []byte) { played <- string(payload) }
			viewer := open(f, config)

			relayed, err := viewer.Allocate(f.ctx)
			require.NoError(t, err)
			require.Equal(t, loopback(1), relayed.Addr())
			require.True(t, f.config.RelayPorts.contains(relayed.Port()))
			require.NoError(t, viewer.Bind(f.ctx, testChannel, mediaAddr))

			_, err = media.WriteToUDPAddrPort([]byte("frame"), relayed)
			require.NoError(t, err)
			require.Equal(t, "frame", <-played)

			require.NoError(t, viewer.SendChannel(testChannel, []byte("feedback")))
			payload, from := receive(t, media)
			require.Equal(t, "feedback", payload)
			require.Equal(t, relayed, from, "the media pod sees the relay address, not the viewer")

			status := f.settled(viewer)
			require.Equal(t, 1, status.Allocations)
			require.Equal(t, 1, status.RelayPorts.InUse)
			require.EqualValues(t, 1, status.RelayUDP.PacketsIn)
			require.EqualValues(t, len("frame"), status.RelayUDP.BytesIn)
			require.EqualValues(t, 1, status.RelayUDP.PacketsOut)
			require.EqualValues(t, len("feedback"), status.RelayUDP.BytesOut)
		})
	}
}

// The library asks about addresses only, for both ways to get a permission.
func TestPermissionsOnlyForMediaPods(t *testing.T) {
	f := startRelay(t, nil)
	viewer := f.viewer(f.credential("viewer", time.Hour))

	_, err := viewer.Allocate(f.ctx)
	require.NoError(t, err)

	mapped := netip.AddrFrom16(loopback(2).As16())
	require.True(t, mapped.Is4In6())

	refused := map[string]netip.Addr{
		"another pod":              loopback(3),
		"the relay itself":         loopback(1),
		"private address":          netip.MustParseAddr("10.0.0.10"),
		"cloud metadata":           netip.MustParseAddr("169.254.169.254"),
		"public address":           netip.MustParseAddr("192.0.2.10"),
		"mapped media pod address": mapped,
	}

	channel := uint16(testChannel)

	for name, addr := range refused {
		peer := netip.AddrPortFrom(addr, testMediaPortMin)

		requireCode(t, viewer.Permit(f.ctx, peer), codeForbidden)
		// The library answers a refused channel with 401.
		requireCode(t, viewer.Bind(f.ctx, channel, peer), codeUnauthorized)
		require.Zero(t, f.Status().RelayUDP.PacketsOut, name)

		channel++
	}

	require.EqualValues(t, 2*len(refused), f.Status().PermissionsRefused)
	require.NoError(t, viewer.Permit(f.ctx, netip.AddrPortFrom(loopback(2), testMediaPortMin)))
}

// A permission covers every port of a pod, so ports are checked per datagram.
func TestDatagramsOnlyBetweenMediaPorts(t *testing.T) {
	f := startRelay(t, nil)
	media, mediaAddr := f.pod(2, testMediaPortMax)
	database, databaseAddr := f.pod(2, testMediaPortMax+1)

	played := make(chan string, 1)
	config := f.credential("viewer", time.Hour)
	config.OnData = func(payload []byte) { played <- string(payload) }
	viewer := f.viewer(config)

	relayed, err := viewer.Allocate(f.ctx)
	require.NoError(t, err)
	require.NoError(t, viewer.Bind(f.ctx, testChannel, mediaAddr))
	require.NoError(t, viewer.Bind(f.ctx, testChannel+1, databaseAddr))

	mapped := netip.AddrPortFrom(netip.AddrFrom16(mediaAddr.Addr().As16()), mediaAddr.Port())

	require.NoError(t, viewer.SendIndication(databaseAddr, []byte("query")))
	require.NoError(t, viewer.SendChannel(testChannel+1, []byte("query")))
	require.NoError(t, viewer.SendIndication(mapped, []byte("mapped")))
	require.NoError(t, viewer.SendChannel(testChannel, []byte("feedback")))

	// One reader handles one viewer in order, so the refused ones came first.
	payload, _ := receive(t, media)
	require.Equal(t, "feedback", payload)
	requireSilent(t, database)

	_, err = database.WriteToUDPAddrPort([]byte("rows"), relayed)
	require.NoError(t, err)
	_, err = media.WriteToUDPAddrPort([]byte("frame"), relayed)
	require.NoError(t, err)
	require.Equal(t, "frame", <-played)

	status := f.settled(viewer).RelayUDP
	require.EqualValues(t, 3, status.DeniedOut)
	require.EqualValues(t, 1, status.PacketsOut)
	require.EqualValues(t, 1, status.DeniedIn)
	require.EqualValues(t, 1, status.PacketsIn)
}

func TestReplacedMediaPod(t *testing.T) {
	f := startRelay(t, nil)
	oldPod, oldAddr := f.pod(2, testMediaPortMin)
	newPod, newAddr := f.pod(3, testMediaPortMin)
	viewer := f.viewer(f.credential("viewer", time.Hour))

	_, err := viewer.Allocate(f.ctx)
	require.NoError(t, err)
	require.NoError(t, viewer.Bind(f.ctx, testChannel, oldAddr))
	requireCode(t, viewer.Permit(f.ctx, newAddr), codeForbidden)

	f.setMedia(newAddr.Addr())
	require.NoError(t, f.destinations.refresh(f.ctx))

	require.NoError(t, viewer.Bind(f.ctx, testChannel+1, newAddr))
	requireCode(t, viewer.Permit(f.ctx, oldAddr), codeForbidden)

	require.NoError(t, viewer.SendChannel(testChannel, []byte("to the old address")))
	require.NoError(t, viewer.SendChannel(testChannel+1, []byte("to the new address")))

	payload, _ := receive(t, newPod)
	require.Equal(t, "to the new address", payload)
	requireSilent(t, oldPod)
}

func TestStatusDocument(t *testing.T) {
	f := startRelay(t, nil)

	response := httptest.NewRecorder()
	f.handler().ServeHTTP(response, httptest.NewRequestWithContext(f.ctx, http.MethodGet, "/status", http.NoBody))
	require.Equal(t, http.StatusOK, response.Code)

	var document map[string]any
	require.NoError(t, json.Unmarshal(response.Body.Bytes(), &document))

	// These names are the contract with core's collector.
	for _, name := range []string{
		"instance", "started_at", "ready", "draining", "allocations", "auth_rejected", "permissions_refused", "cpu",
	} {
		require.Contains(t, document, name)
	}

	hostname, err := os.Hostname()
	require.NoError(t, err)
	require.NotEmpty(t, hostname)
	require.Equal(t, hostname, document["instance"])

	for _, name := range []string{"client_udp", "relay_udp"} {
		class, ok := document[name].(map[string]any)
		require.True(t, ok, name)

		for _, field := range []string{
			"receive_drops", "packets_in", "bytes_in", "packets_out", "bytes_out",
			"send_errors", "denied_in", "denied_out", "sockets",
		} {
			require.Contains(t, class, field)
		}

		for _, buffer := range []string{"receive_buffer", "send_buffer"} {
			require.Contains(t, class[buffer], "granted_bytes")
			require.Contains(t, class[buffer], "requested_bytes")
		}
	}

	ports, ok := document["relay_ports"].(map[string]any)
	require.True(t, ok)
	require.Contains(t, ports, "in_use")
	require.Contains(t, ports, "capacity")

	for _, reason := range []string{"quota", "ports", "draining"} {
		require.Contains(t, ports["refused_allocations"], reason)
	}

	for _, name := range []string{"connections", "max_connections", "refused_connections", "bytes_in", "bytes_out"} {
		require.Contains(t, document["client_tcp"], name)
	}

	for _, name := range []string{"addresses", "stale", "lookup_failures"} {
		require.Contains(t, document["media"], name)
	}
}

func TestReadyAfterTheFirstResolution(t *testing.T) {
	config := testConfig(t)
	f := &fixture{t: t, ctx: t.Context()}

	server, err := newServer(f.ctx, config, discardLog(), environment{
		lookup: f.lookup, usable: netip.Addr.IsLoopback, now: time.Now,
	})
	require.NoError(t, err)
	t.Cleanup(func() { _ = server.turn.Close() })

	probe := func(path string) int {
		response := httptest.NewRecorder()
		server.handler().ServeHTTP(response, httptest.NewRequestWithContext(f.ctx, http.MethodGet, path, http.NoBody))

		return response.Code
	}

	require.Error(t, server.destinations.refresh(f.ctx))
	require.Equal(t, http.StatusServiceUnavailable, probe("/readyz"))
	require.Equal(t, http.StatusOK, probe("/healthz"))

	f.setMedia(loopback(2))
	require.NoError(t, server.destinations.refresh(f.ctx))
	require.Equal(t, http.StatusOK, probe("/readyz"))

	f.media.Store(nil)
	require.Error(t, server.destinations.refresh(f.ctx))
	require.Equal(t, http.StatusOK, probe("/readyz"), "running viewers outlive a DNS fault")
}
