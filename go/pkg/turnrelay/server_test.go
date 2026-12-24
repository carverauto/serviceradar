package turnrelay

import (
	"context"
	"crypto/tls"
	"errors"
	"log/slog"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pion/turn/v5"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/internal/turnclient"
)

const (
	testSecret  = "test-test-test-test-test-test-test"
	testRealm   = "turn.example.com"
	testChannel = 0x4001
	// failAfter only bounds a failing test; no assertion waits for it to pass.
	failAfter = 20 * time.Second

	testMediaPortMin = 30000
	testMediaPortMax = 30999

	codeUnauthorized  = 401
	codeForbidden     = 403
	codeConnectFailed = 447
	codeQuota         = 486
	codeCapacity      = 508
)

var errLookup = errors.New("invented DNS failure")

// Loopback stands in for the pod network: one address per pod.
func loopback(last byte) netip.Addr { return netip.AddrFrom4([4]byte{127, 0, 0, last}) }

// fixture is a relay with injected DNS and clock.
type fixture struct {
	*Server

	t     *testing.T
	ctx   context.Context
	media atomic.Pointer[[]netip.Addr]
	skew  atomic.Int64
}

func (f *fixture) setMedia(addrs ...netip.Addr) { f.media.Store(&addrs) }

func (f *fixture) advance(d time.Duration) { f.skew.Add(int64(d)) }

func (f *fixture) lookup(context.Context, string, string) ([]netip.Addr, error) {
	if addrs := f.media.Load(); addrs != nil {
		return *addrs, nil
	}

	return nil, errLookup
}

func testConfig(t *testing.T) Config {
	t.Helper()

	secretFile := filepath.Join(t.TempDir(), "shared-secret")
	require.NoError(t, os.WriteFile(secretFile, []byte(testSecret+"\n"), 0o600))

	return Config{
		Realm: testRealm, SecretFile: secretFile,
		MediaHost: "media.example.com", MediaPorts: PortRange{Min: testMediaPortMin, Max: testMediaPortMax},
		MediaRefresh: time.Second, MediaStaleAfter: time.Minute,
		RelayAddress: loopback(1), RelayPorts: PortRange{Min: 20000, Max: 20099},
		UDPListeners: 2, ReceiveBuffer: minBufferBytes, SendBuffer: minBufferBytes,
		MaxAllocationsPerCredential: 2, MaxTCPConnections: 4,
		StatusAddress: "127.0.0.1:0",
	}
}

func withTLS(t *testing.T) func(*Config) {
	t.Helper()

	return func(c *Config) { c.TLSCertFile, c.TLSKeyFile = testKeyPair(t, t.TempDir()) }
}

// startRelay serves with 127.0.0.2 as the only media pod.
func startRelay(t *testing.T, change func(*Config)) *fixture {
	t.Helper()

	return startLoggingRelay(t, discardLog(), change)
}

func startLoggingRelay(t *testing.T, log *slog.Logger, change func(*Config)) *fixture {
	t.Helper()

	ctx, cancel := context.WithTimeout(t.Context(), failAfter)
	t.Cleanup(cancel)

	config := testConfig(t)
	if change != nil {
		change(&config)
	}

	f := &fixture{t: t, ctx: ctx}
	f.setMedia(loopback(2))

	server, err := newServer(ctx, config, log, environment{
		lookup: f.lookup,
		usable: netip.Addr.IsLoopback,
		now:    func() time.Time { return time.Now().Add(time.Duration(f.skew.Load())) },
	})
	require.NoError(t, err)
	t.Cleanup(func() {
		_ = server.turn.Close()
		_ = server.statusListener.Close()
	})

	f.Server = server
	require.NoError(t, server.destinations.refresh(ctx))

	return f
}

// credential mints like the static_secret backend of the ICE provider.
func (f *fixture) credential(subject string, ttl time.Duration) turnclient.Config {
	username := strconv.FormatInt(f.credentials.now().Add(ttl).Unix(), 10) + ":" + subject
	return turnclient.Config{Username: username, Password: restPassword(testSecret, username)}
}

func (f *fixture) serverAddr(port netip.AddrPort) net.Addr {
	return net.UDPAddrFromAddrPort(netip.AddrPortFrom(loopback(1), port.Port()))
}

// viewer opens a TURN client over UDP.
func (f *fixture) viewer(config turnclient.Config) *turnclient.Client {
	f.t.Helper()

	conn := f.listenUDP(f.anyPort())
	client := turnclient.New(conn, f.serverAddr(addrPortOf(f.clientSockets[0].LocalAddr())), config)
	f.t.Cleanup(func() { _ = client.Close() })

	return client
}

func (*fixture) anyPort() netip.AddrPort { return netip.AddrPortFrom(loopback(1), 0) }

// dialTCP connects to the TCP (0) or TLS (1) port.
func (f *fixture) dialTCP(listener int) net.Conn {
	f.t.Helper()

	_, port, err := net.SplitHostPort(f.clientListeners[listener].Addr().String())
	require.NoError(f.t, err)

	var dialer net.Dialer

	conn, err := dialer.DialContext(f.ctx, "tcp", net.JoinHostPort("127.0.0.1", port))
	require.NoError(f.t, err)
	f.t.Cleanup(func() { _ = conn.Close() })
	require.NoError(f.t, conn.SetDeadline(time.Now().Add(failAfter)))

	return conn
}

// dial is dialTCP with TLS on the TLS port.
func (f *fixture) dial(listener int) net.Conn {
	f.t.Helper()

	conn := f.dialTCP(listener)
	if listener == 1 {
		conn = tls.Client(conn, &tls.Config{ServerName: testRealm, RootCAs: testRoots(f.t, f.config.TLSCertFile)})
	}

	return conn
}

// streamViewer opens a TURN client over TCP (0) or TLS (1).
func (f *fixture) streamViewer(listener int, config turnclient.Config) *turnclient.Client {
	f.t.Helper()

	conn := f.dial(listener)
	client := turnclient.New(turn.NewSTUNConn(conn), conn.RemoteAddr(), config)
	f.t.Cleanup(func() { _ = client.Close() })

	return client
}

// settled returns the status after the relay has finished with everything the
// viewer sent. It counts a datagram after sending it, so the pod can have it
// first; but it handles one client's messages in order, and answers this one last.
func (f *fixture) settled(viewer *turnclient.Client) Status {
	f.t.Helper()

	require.NoError(f.t, viewer.Refresh(f.ctx, 10*time.Minute))

	return f.Status()
}

func (f *fixture) listenUDP(addr netip.AddrPort) *net.UDPConn {
	f.t.Helper()

	conn, err := openUDP(f.ctx, net.ListenConfig{}, networkUDP4, addr, minBufferBytes, minBufferBytes)
	require.NoError(f.t, err)
	f.t.Cleanup(func() { _ = conn.Close() })
	require.NoError(f.t, conn.SetReadDeadline(time.Now().Add(failAfter)))

	return conn
}

// pod is a socket of a pseudo pod.
func (f *fixture) pod(last byte, port uint16) (*net.UDPConn, netip.AddrPort) {
	f.t.Helper()

	addr := netip.AddrPortFrom(loopback(last), port)

	return f.listenUDP(addr), addr
}

func receive(t *testing.T, conn *net.UDPConn) (string, netip.AddrPort) {
	t.Helper()

	buffer := make([]byte, 2048)
	n, from, err := conn.ReadFromUDPAddrPort(buffer)
	require.NoError(t, err)

	return string(buffer[:n]), from
}

// requireSilent fails when a datagram is already queued. Callers first wait for
// a later datagram to arrive elsewhere.
func requireSilent(t *testing.T, conn *net.UDPConn) {
	t.Helper()

	require.NoError(t, conn.SetReadDeadline(time.Unix(1, 0)))

	_, _, err := conn.ReadFromUDPAddrPort(make([]byte, 1))
	require.ErrorIs(t, err, os.ErrDeadlineExceeded, "a denied datagram arrived")
}

func requireCode(t *testing.T, err error, code int) {
	t.Helper()

	var refused *turnclient.ResponseError

	require.ErrorAs(t, err, &refused)
	require.Equal(t, code, refused.Code)
}

func TestRunRefreshesMediaPodsAndStops(t *testing.T) {
	config := testConfig(t)
	config.MediaRefresh = time.Millisecond

	lookups := make(chan string)
	server, err := newServer(t.Context(), config, discardLog(), environment{
		lookup: func(ctx context.Context, network, host string) ([]netip.Addr, error) {
			select {
			case lookups <- network + " " + host:
			case <-ctx.Done():
			}

			return []netip.Addr{loopback(2)}, nil
		},
		usable: netip.Addr.IsLoopback, now: time.Now,
	})
	require.NoError(t, err)

	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan error, 1)

	go func() { done <- server.Run(ctx) }()

	require.Equal(t, "ip4 media.example.com", <-lookups)
	require.Equal(t, "ip4 media.example.com", <-lookups, "the media pods are resolved again")
	cancel()
	require.NoError(t, <-done)
	require.True(t, server.Status().Draining)
}

func TestRunEndsClientConnections(t *testing.T) {
	for name, test := range map[string]struct {
		end  func(f *fixture, cancel func())
		want string
	}{
		"asked to stop":        {end: func(_ *fixture, cancel func()) { cancel() }},
		"status server failed": {end: func(f *fixture, _ func()) { _ = f.statusListener.Close() }, want: "status server"},
	} {
		t.Run(name, func(t *testing.T) {
			f := startRelay(t, nil)
			viewer := f.streamViewer(0, f.credential("viewer", time.Hour))

			_, err := viewer.Allocate(f.ctx)
			require.NoError(t, err)

			ctx, cancel := context.WithCancel(f.ctx)
			defer cancel()

			done := make(chan error, 1)

			go func() { done <- f.Run(ctx) }()

			test.end(f, cancel)

			if err := <-done; test.want == "" {
				require.NoError(t, err)
			} else {
				require.ErrorContains(t, err, test.want)
			}

			require.Zero(t, f.Status().ClientTCP.Connections)
			require.Error(t, viewer.Refresh(f.ctx, time.Minute))
		})
	}
}

func TestNewReleasesPortsWhenStartupFails(t *testing.T) {
	config := testConfig(t)

	taken, err := new(net.ListenConfig).Listen(t.Context(), "tcp", "127.0.0.1:0")
	require.NoError(t, err)

	defer func() { _ = taken.Close() }()

	config.StatusAddress = taken.Addr().String()
	config.ClientPort = 20200

	_, err = New(t.Context(), config, discardLog())
	require.ErrorContains(t, err, "status port")

	conn, err := new(net.ListenConfig).ListenPacket(t.Context(), networkUDP4, "127.0.0.1:20200")
	require.NoError(t, err)
	require.NoError(t, conn.Close())
}

func TestSoleAddress(t *testing.T) {
	for name, test := range map[string]struct {
		interfaces []string
		want       string
	}{
		"one pod address":           {[]string{"127.0.0.1/8", "192.0.2.7/24", "fe80::1/64"}, "192.0.2.7"},
		"IPv4 before IPv6":          {[]string{"192.0.2.7/24", "2001:db8::7/64"}, "192.0.2.7"},
		"IPv6 only":                 {[]string{"::1/128", "2001:db8::7/64"}, "2001:db8::7"},
		"two networks are unclear":  {[]string{"192.0.2.7/24", "198.51.100.7/24"}, ""},
		"no address besides itself": {[]string{"127.0.0.1/8"}, ""},
	} {
		t.Run(name, func(t *testing.T) {
			got, err := soleAddress(func() ([]net.Addr, error) {
				addrs := make([]net.Addr, 0, len(test.interfaces))

				for _, cidr := range test.interfaces {
					ip, network, err := net.ParseCIDR(cidr)
					require.NoError(t, err)

					addrs = append(addrs, &net.IPNet{IP: ip, Mask: network.Mask})
				}

				return addrs, nil
			})

			if test.want == "" {
				require.ErrorIs(t, err, errRelayAddress)
				return
			}

			require.NoError(t, err)
			require.Equal(t, test.want, got.String())
		})
	}
}
