package turnrelay

import (
	"crypto/tls"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"os"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/internal/turnclient"
)

func discardLog() *slog.Logger { return slog.New(slog.DiscardHandler) }

func listenTCP(t *testing.T, addr netip.AddrPort) netip.AddrPort {
	t.Helper()

	listener, err := new(net.ListenConfig).Listen(t.Context(), "tcp4", addr.String())
	require.NoError(t, err)
	t.Cleanup(func() { _ = listener.Close() })

	return addr
}

// Connections without an allocation leave half of the places to the others.
func TestTCPConnectionsAreBounded(t *testing.T) {
	f := startRelay(t, nil) // four connections

	connect := func(subject string) (*turnclient.Client, error) {
		viewer := f.streamViewer(0, f.credential(subject, time.Hour))
		return viewer, viewer.Challenge(f.ctx)
	}
	allocate := func(viewer *turnclient.Client) {
		_, err := viewer.Allocate(f.ctx)
		require.NoError(t, err)
	}

	first, err := connect("first")
	require.NoError(t, err)
	second, err := connect("second")
	require.NoError(t, err)
	_, err = connect("no place without an allocation")
	require.Error(t, err)

	allocate(first)
	allocate(second)

	third, err := connect("third")
	require.NoError(t, err)
	allocate(third)
	_, err = connect("fourth")
	require.NoError(t, err)
	_, err = connect("no place at all")
	require.Error(t, err)

	status := f.Status().ClientTCP
	require.Equal(t, 4, status.Connections)
	require.EqualValues(t, 2, status.Refused)
}

func TestFailedHandshakeEndsTheConnection(t *testing.T) {
	f := startRelay(t, withTLS(t))

	f.dialTCP(1) // says nothing, and must not hold up the next one
	conn := f.dialTCP(1)
	_, err := io.WriteString(conn, "this is not TLS")
	require.NoError(t, err)
	requireClosed(t, conn)
	require.LessOrEqual(t, f.Status().ClientTCP.Connections, 1)
}

// Both ends of a pipe have the same name, like a client that comes back from
// the same port.
func TestReplacedConnectionIsClosed(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		clients := newClients(4, discardLog())
		client, earlier := net.Pipe()
		require.NotNil(t, clients.admit(earlier))

		_, later := net.Pipe()
		current := clients.admit(later)
		require.NotNil(t, current)

		_, err := client.Read(make([]byte, 1))
		require.ErrorIs(t, err, io.EOF)
		require.Equal(t, 1, clients.status().Connections)

		require.NoError(t, current.Close())
		require.Zero(t, clients.status().Connections)
	})
}

// The client has an allocation but reads nothing.
func TestStalledClientIsClosed(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		clients := newClients(4, discardLog())
		client, server := net.Pipe()
		conn := clients.admit(server)
		clients.hold(conn.key)

		_, err := conn.Write([]byte("frame"))
		require.ErrorIs(t, err, os.ErrDeadlineExceeded)
		require.Zero(t, clients.status().Connections)

		_, err = client.Read(make([]byte, 1))
		require.ErrorIs(t, err, io.EOF)
	})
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
	f := startRelay(t, withTLS(t))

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
