package turnrelay

import (
	"crypto/tls"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"
)

func discardLog() *slog.Logger { return slog.New(slog.DiscardHandler) }

func listenTCP(t *testing.T, addr netip.AddrPort) netip.AddrPort {
	t.Helper()

	listener, err := new(net.ListenConfig).Listen(t.Context(), "tcp4", addr.String())
	require.NoError(t, err)
	t.Cleanup(func() { _ = listener.Close() })

	return addr
}

func TestTCPConnectionsAreBounded(t *testing.T) {
	f := startRelay(t, func(c *Config) { c.MaxTCPConnections = 1 })
	first := f.streamViewer(0, f.credential("first", time.Hour))
	require.NoError(t, first.Challenge(f.ctx))

	require.Error(t, f.streamViewer(0, f.credential("second", time.Hour)).Challenge(f.ctx))

	status := f.Status().ClientTCP
	require.Equal(t, 1, status.Connections)
	require.EqualValues(t, 1, status.Refused)

	_, err := first.Allocate(f.ctx)
	require.NoError(t, err, "the admitted connection keeps working")
}

// A connection may exist only for as long as it has an allocation, plus a
// grace. The clock in the bubble is fake.
func TestConnectionWithoutAllocationIsClosed(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		clients := newClients(4, discardLog())
		client, server := net.Pipe()
		conn := clients.admit(server)

		clients.expire(conn.key)
		time.Sleep(idleGrace - time.Second)
		synctest.Wait()
		require.Equal(t, 1, clients.status().Connections)

		clients.hold(conn.key)
		time.Sleep(10 * idleGrace)
		synctest.Wait()
		require.Equal(t, 1, clients.status().Connections, "an allocation keeps the connection")

		clients.expire(conn.key)
		time.Sleep(idleGrace)
		synctest.Wait()
		require.Zero(t, clients.status().Connections)

		_, err := client.Read(make([]byte, 1))
		require.ErrorIs(t, err, io.EOF)
	})
}

func TestNewConnectionIsClosedAfterTheGrace(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		clients := newClients(4, discardLog())
		_, server := net.Pipe()
		require.NotNil(t, clients.admit(server))

		time.Sleep(idleGrace)
		synctest.Wait()
		require.Zero(t, clients.status().Connections)
	})
}

// The relay finds the connection of an allocation by what the library reports.
func TestAllocationHoldsItsConnection(t *testing.T) {
	f := startRelay(t, nil)
	viewer := f.streamViewer(0, f.credential("viewer", time.Hour))

	_, err := viewer.Allocate(f.ctx)
	require.NoError(t, err)

	f.clients.mu.Lock()
	defer f.clients.mu.Unlock()

	require.Len(t, f.clients.conns, 1)

	for _, conn := range f.clients.conns {
		require.False(t, conn.idle.Stop(), "the idle timer still runs")
	}
}

func TestTLSRefusesOldVersions(t *testing.T) {
	f := startRelay(t, func(c *Config) { c.TLSCertFile, c.TLSKeyFile = testKeyPair(t, t.TempDir()) })

	_, port, err := net.SplitHostPort(f.clientListeners[1].Addr().String())
	require.NoError(t, err)

	dialer := tls.Dialer{Config: &tls.Config{
		ServerName: testRealm, RootCAs: testRoots(t, f.config.TLSCertFile),
		MinVersion: tls.VersionTLS10, MaxVersion: tls.VersionTLS11,
	}}

	conn, err := dialer.DialContext(f.ctx, "tcp", net.JoinHostPort("127.0.0.1", port))
	if err == nil {
		_ = conn.Close()
	}

	require.ErrorContains(t, err, "protocol version")
}
