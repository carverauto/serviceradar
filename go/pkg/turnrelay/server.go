package turnrelay

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"os"
	"runtime"
	"sync/atomic"
	"time"

	"github.com/pion/turn/v5"
	"golang.org/x/net/netutil"
)

const (
	// minAutoListeners gives a one-CPU relay two sockets, and so twice the
	// receive buffer.
	minAutoListeners    = 2
	statusHeaderTimeout = 5 * time.Second
	statusReadTimeout   = 10 * time.Second
	statusWriteTimeout  = 10 * time.Second
	statusIdleTimeout   = 30 * time.Second
	// maxStatusConns covers the kubelet and core. More wait to be accepted.
	maxStatusConns = 32
	// permissionLifetime is what RFC 8656 sets. Channels get the same instead of
	// its 10 minutes, so both end together when a client may not renew them.
	permissionLifetime = 5 * time.Minute
	networkUDP4        = "udp4"
	networkUDP6        = "udp6"
	lookupIPv4         = "ip4"
	lookupIPv6         = "ip6"
)

var errRelayAddress = errors.New("set " + envRelayAddress + ": the host does not have exactly one usable address")

// Server is one running relay.
type Server struct {
	config    Config
	log       *slog.Logger
	instance  string
	startedAt time.Time

	credentials  *credentials
	destinations *destinations
	relay        *relayPorts
	clients      *clients
	certificate  *certificate // nil without TLS

	clientSockets      []*clientSocket
	clientListeners    []net.Listener // TCP and TLS
	statusListener     net.Listener
	turn               *turn.Server
	permissionsRefused atomic.Uint64
}

// New reads the secret and opens every port. The relay answers clients from
// here on, but grants no permission before Run has resolved the media pods.
func New(ctx context.Context, config Config, log *slog.Logger) (*Server, error) {
	return newServer(ctx, config, log, environment{
		lookup: net.DefaultResolver.LookupNetIP, usable: podAddress, now: time.Now,
	})
}

// environment is what the relay takes from outside its configuration.
type environment struct {
	lookup lookupFunc
	usable func(netip.Addr) bool
	now    func() time.Time
}

func newServer(ctx context.Context, config Config, log *slog.Logger, env environment) (*Server, error) {
	secret, err := loadSecret(config.SecretFile)
	if err != nil {
		return nil, err
	}

	instance, err := os.Hostname()
	if err != nil {
		return nil, fmt.Errorf("host name: %w", err)
	}

	if !config.RelayAddress.IsValid() {
		if config.RelayAddress, err = soleAddress(net.InterfaceAddrs); err != nil {
			return nil, err
		}
	}

	relayNetwork, lookupNetwork := networkUDP4, lookupIPv4
	if config.RelayAddress.Is6() {
		relayNetwork, lookupNetwork = networkUDP6, lookupIPv6
	}

	s := &Server{
		config:      config,
		log:         log,
		instance:    instance,
		startedAt:   env.now().UTC(),
		credentials: &credentials{secret: secret, realm: config.Realm, now: env.now},
		destinations: &destinations{
			host: config.MediaHost, network: lookupNetwork, self: config.RelayAddress, ports: config.MediaPorts,
			staleAfter: config.MediaStaleAfter, lookup: env.lookup, now: env.now, usable: env.usable, log: log,
		},
		clients: newClients(config.MaxTCPConnections, log),
	}
	s.relay = &relayPorts{
		address: config.RelayAddress, network: relayNetwork, ports: config.RelayPorts,
		perCredential: config.MaxAllocationsPerCredential,
		receive:       config.ReceiveBuffer, send: config.SendBuffer,
		destinations: s.destinations,
		open:         make(map[uint16]*relaySocket), byCredential: make(map[string]int),
	}

	if err := s.listen(ctx); err != nil {
		return nil, err
	}

	return s, nil
}

// soleAddress returns the only non-loopback IPv4 address of the host, or else
// the only IPv6 one. A relay with several networks must be told which to use.
func soleAddress(interfaces func() ([]net.Addr, error)) (netip.Addr, error) {
	addrs, err := interfaces()
	if err != nil {
		return netip.Addr{}, fmt.Errorf("host addresses: %w", err)
	}

	var ipv4, ipv6 []netip.Addr

	for _, addr := range addrs {
		prefix, err := netip.ParsePrefix(addr.String())
		if err != nil || !podAddress(prefix.Addr()) {
			continue
		}

		if prefix.Addr().Is4() {
			ipv4 = append(ipv4, prefix.Addr())
		} else {
			ipv6 = append(ipv6, prefix.Addr())
		}
	}

	switch {
	case len(ipv4) == 1:
		return ipv4[0], nil
	case len(ipv4) == 0 && len(ipv6) == 1:
		return ipv6[0], nil
	default:
		return netip.Addr{}, errRelayAddress
	}
}

func (s *Server) listen(ctx context.Context) (err error) {
	defer func() {
		if err == nil {
			return
		}

		for _, socket := range s.clientSockets {
			_ = socket.Close()
		}

		for _, listener := range s.clientListeners {
			_ = listener.Close()
		}

		if s.statusListener != nil {
			_ = s.statusListener.Close()
		}
	}()

	any4or6 := netip.IPv4Unspecified()
	if s.config.RelayAddress.Is6() {
		any4or6 = netip.IPv6Unspecified()
	}

	count := s.config.UDPListeners
	if count == 0 {
		count = max(minAutoListeners, runtime.GOMAXPROCS(0))
	}

	clientAddr := netip.AddrPortFrom(any4or6, s.config.ClientPort)

	s.clientSockets, err = openClientSockets(ctx, clientAddr, count, s.config.ReceiveBuffer, s.config.SendBuffer)
	if err != nil {
		return err
	}

	var lc net.ListenConfig

	tcp, err := lc.Listen(ctx, "tcp", clientAddr.String())
	if err != nil {
		return fmt.Errorf("client port: %w", err)
	}

	s.clientListeners = append(s.clientListeners, &clientListener{Listener: tcp, clients: s.clients})

	if s.config.TLSCertFile != "" {
		s.certificate = &certificate{certFile: s.config.TLSCertFile, keyFile: s.config.TLSKeyFile, log: s.log}
		if err := s.certificate.reload(); err != nil {
			return err
		}

		raw, err := lc.Listen(ctx, "tcp", netip.AddrPortFrom(any4or6, s.config.TLSPort).String())
		if err != nil {
			return fmt.Errorf("tls port: %w", err)
		}

		s.clientListeners = append(s.clientListeners,
			&clientListener{Listener: raw, clients: s.clients, tls: s.certificate.config()})
	}

	if s.statusListener, err = lc.Listen(ctx, "tcp", s.config.StatusAddress); err != nil {
		return fmt.Errorf("status port: %w", err)
	}

	return s.serve()
}

// serve starts the TURN library on the open sockets.
func (s *Server) serve() error {
	events := s.clients.events()
	events.OnAuth = s.credentials.countResult

	config := turn.ServerConfig{
		Realm:         s.config.Realm,
		AuthHandler:   s.credentials.authenticate,
		QuotaHandler:  s.relay.hasQuota,
		EventHandler:  events,
		LoggerFactory: libraryLog{log: s.log},
		// Without a requested family an IPv4 relay must not try IPv6.
		StrictAddressFamily: s.config.RelayAddress.Is4(),
		PermissionTimeout:   permissionLifetime,
		ChannelBindTimeout:  permissionLifetime,
		InboundMTU:          maxFrameBytes,
	}

	for _, socket := range s.clientSockets {
		config.PacketConnConfigs = append(config.PacketConnConfigs, turn.PacketConnConfig{
			PacketConn: socket, RelayAddressGenerator: s.relay, PermissionHandler: s.permissions(socket.LocalAddr()),
		})
	}

	for _, listener := range s.clientListeners {
		config.ListenerConfigs = append(config.ListenerConfigs, turn.ListenerConfig{
			Listener: listener, RelayAddressGenerator: s.relay, PermissionHandler: s.permissions(listener.Addr()),
		})
	}

	server, err := turn.NewServer(config)
	if err != nil {
		return fmt.Errorf("turn server: %w", err)
	}

	s.turn = server

	return nil
}

// permissions checks the peer address of every permission and channel request.
// The library passes no port; the relay socket checks that per datagram.
func (s *Server) permissions(listener net.Addr) turn.PermissionHandler {
	return func(client net.Addr, peer net.IP) bool {
		if s.destinations.allowPermission(addrFromIP(peer)) && s.clients.mayAddChannel(keyOf(listener, client)) {
			return true
		}

		s.permissionsRefused.Add(1)

		return false
	}
}

// Run serves until ctx ends, and then closes the relay.
func (s *Server) Run(ctx context.Context) error {
	s.logBuffers()

	status := s.statusServer()
	statusDone := make(chan error, 1)

	go func() { statusDone <- serveStatus(status, s.statusListener) }()

	ticker := time.NewTicker(s.config.MediaRefresh)
	defer ticker.Stop()

	s.maintain(ctx)

	for {
		select {
		case <-ticker.C:
			s.maintain(ctx)
		case err := <-statusDone:
			return errors.Join(fmt.Errorf("status server: %w", err), s.closeClients())
		case <-ctx.Done():
			// Refusing new allocations is all the drain there is so far. Slice 3
			// waits here, bounded, until Status().Allocations is zero.
			s.relay.draining.Store(true)

			return errors.Join(s.closeClients(), status.Close())
		}
	}
}

// closeClients closes the client ports, and then the accepted connections.
func (s *Server) closeClients() error {
	err := s.turn.Close()
	s.clients.closeAll()

	return err
}

func (s *Server) statusServer() *http.Server {
	return &http.Server{
		Handler:           s.handler(),
		ReadHeaderTimeout: statusHeaderTimeout,
		ReadTimeout:       statusReadTimeout,
		WriteTimeout:      statusWriteTimeout,
		IdleTimeout:       statusIdleTimeout,
	}
}

func serveStatus(server *http.Server, listener net.Listener) error {
	return server.Serve(netutil.LimitListener(listener, maxStatusConns))
}

// maintain does the periodic work. Failures are logged and counted where they
// happen, and the last good state stays in use.
func (s *Server) maintain(ctx context.Context) {
	s.relay.closeUnless(s.credentials.mayContinue)

	lookupCtx, cancel := context.WithTimeout(ctx, s.config.MediaRefresh)
	defer cancel()

	_ = s.destinations.refresh(lookupCtx)

	if s.certificate != nil {
		_ = s.certificate.reload()
	}
}

func (s *Server) logBuffers() {
	memory, err := memoryOf(s.clientSockets[0].UDPConn)
	if err != nil {
		s.log.Warn("socket buffers cannot be read", "error", err)
		return
	}

	level := slog.LevelInfo
	if memory.receiveBuffer < s.config.ReceiveBuffer {
		level = slog.LevelWarn
	}

	s.log.Log(context.Background(), level, "relay started",
		"relay_address", s.config.RelayAddress.String(),
		"udp_listeners", len(s.clientSockets),
		"receive_buffer_requested", s.config.ReceiveBuffer,
		"receive_buffer_granted", memory.receiveBuffer,
		"send_buffer_requested", s.config.SendBuffer,
		"send_buffer_granted", memory.sendBuffer)
}
