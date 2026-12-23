package turnrelay

import (
	"errors"
	"log/slog"
	"net"
	"sync"
	"time"

	"github.com/pion/turn/v5"
)

const (
	// idleGrace is how long a TCP or TLS connection may exist without an
	// allocation. It covers the TLS handshake and the two Allocate requests.
	idleGrace = 30 * time.Second
	// maxChannels bounds the channels of one allocation. A viewer binds one per
	// remote candidate; the library searches channels one by one per datagram.
	maxChannels = 64
	// acceptRetry is the pause after a failed accept, such as when the process
	// has no free file descriptor.
	acceptRetry = 100 * time.Millisecond
)

// clientKey names a client the way both the permission callback and the
// library's events can: listener port and client address.
type clientKey struct {
	network string
	port    string
	client  string
}

func keyOf(listener, client net.Addr) clientKey {
	_, port, _ := net.SplitHostPort(listener.String())
	return clientKey{network: listener.Network(), port: port, client: client.String()}
}

// clients enforces the limits the library does not have: a cap on TCP
// connections, an end for connections without an allocation, and a cap on
// channels per allocation.
type clients struct {
	maxConns int
	log      *slog.Logger

	mu       sync.Mutex
	conns    map[clientKey]*clientConn
	channels map[clientKey]int
	refused  uint64
	traffic  socketCounters
}

func newClients(maxConns int, log *slog.Logger) *clients {
	return &clients{
		maxConns: maxConns,
		log:      log,
		conns:    make(map[clientKey]*clientConn),
		channels: make(map[clientKey]int),
	}
}

func (c *clients) events() turn.EventHandler {
	return turn.EventHandler{
		OnAllocationCreated: func(client, listener net.Addr, _, _, _ string, _ net.Addr, _ int) {
			c.hold(keyOf(listener, client))
		},
		OnAllocationDeleted: func(client, listener net.Addr, _, _, _ string) {
			c.expire(keyOf(listener, client))
		},
		OnChannelCreated: func(client, listener net.Addr, _, _, _ string, _, _ net.Addr, _ uint16) {
			c.countChannel(keyOf(listener, client), 1)
		},
		OnChannelDeleted: func(client, listener net.Addr, _, _, _ string, _, _ net.Addr, _ uint16) {
			c.countChannel(keyOf(listener, client), -1)
		},
	}
}

func (c *clients) countChannel(key clientKey, delta int) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if c.channels[key] += delta; c.channels[key] <= 0 {
		delete(c.channels, key)
	}
}

// mayAddChannel is asked before every permission and channel request.
func (c *clients) mayAddChannel(key clientKey) bool {
	c.mu.Lock()
	defer c.mu.Unlock()

	return c.channels[key] < maxChannels
}

// hold stops the idle timer: the allocation's lifetime now bounds the
// connection.
func (c *clients) hold(key clientKey) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if conn := c.conns[key]; conn != nil {
		conn.idle.Stop()
	}
}

func (c *clients) expire(key clientKey) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if conn := c.conns[key]; conn != nil {
		conn.idle.Reset(idleGrace)
	}
}

// admit registers a new connection, or returns nil when the relay is full.
func (c *clients) admit(conn net.Conn) *clientConn {
	c.mu.Lock()
	defer c.mu.Unlock()

	if len(c.conns) >= c.maxConns {
		c.refused++
		return nil
	}

	admitted := &clientConn{Conn: conn, key: keyOf(conn.LocalAddr(), conn.RemoteAddr()), owner: c}
	// Closing, and not a read deadline: the library leaves a connection open
	// when its TLS handshake fails.
	admitted.idle = time.AfterFunc(idleGrace, func() { _ = admitted.Close() })
	c.conns[admitted.key] = admitted

	return admitted
}

func (c *clients) forget(conn *clientConn) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if c.conns[conn.key] == conn {
		delete(c.conns, conn.key)
	}
}

// tcpStatus is the TCP and TLS part of the status document. Bytes include TLS
// overhead. The kernel drops nothing here; it slows the sender down.
type tcpStatus struct {
	Connections    int    `json:"connections"`
	MaxConnections int    `json:"max_connections"`
	Refused        uint64 `json:"refused_connections"`
	BytesIn        uint64 `json:"bytes_in"`
	BytesOut       uint64 `json:"bytes_out"`
}

func (c *clients) status() tcpStatus {
	c.mu.Lock()
	defer c.mu.Unlock()

	return tcpStatus{
		Connections:    len(c.conns),
		MaxConnections: c.maxConns,
		Refused:        c.refused,
		BytesIn:        c.traffic.in.bytes.Load(),
		BytesOut:       c.traffic.out.bytes.Load(),
	}
}

// clientListener hands admitted connections to the library.
type clientListener struct {
	net.Listener

	clients *clients
}

// Accept implements net.Listener. It returns an error only when the listener is
// closed, because the library stops accepting for good after any error.
func (l *clientListener) Accept() (net.Conn, error) {
	for {
		conn, err := l.Listener.Accept()
		if errors.Is(err, net.ErrClosed) {
			return nil, err
		}

		if err != nil {
			l.clients.log.Warn("accept failed", "error", err)
			time.Sleep(acceptRetry)

			continue
		}

		if admitted := l.clients.admit(conn); admitted != nil {
			return admitted, nil
		}

		_ = conn.Close()
	}
}

// clientConn is one TCP connection of a client.
type clientConn struct {
	net.Conn

	key   clientKey
	owner *clients
	idle  *time.Timer
}

func (c *clientConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	c.owner.traffic.in.add(n)

	return n, err
}

func (c *clientConn) Write(p []byte) (int, error) {
	n, err := c.Conn.Write(p)
	c.owner.traffic.out.add(n)

	return n, err
}

// Close frees the connection's slot.
func (c *clientConn) Close() error {
	c.owner.forget(c)
	c.idle.Stop()

	return c.Conn.Close()
}
