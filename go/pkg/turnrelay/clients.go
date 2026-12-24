package turnrelay

import (
	"crypto/tls"
	"errors"
	"log/slog"
	"maps"
	"net"
	"slices"
	"sync"
	"time"

	"github.com/pion/turn/v5"
)

const (
	// idleGrace is how long a TCP or TLS connection may exist without an
	// allocation. It covers the TLS handshake and the two Allocate requests.
	idleGrace = 10 * time.Second
	// writeTimeout ends a connection whose client takes no more data. The
	// kernel's send buffer is full by then.
	writeTimeout = 10 * time.Second
	// maxChannels bounds the channels of one allocation. A viewer binds one per
	// remote candidate, so this leaves ample room.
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

// clients enforces the relay's limits per client: a cap on TCP
// connections, of which those without an allocation get half, an end for
// connections without an allocation, and a cap on channels per allocation.
type clients struct {
	maxConns int
	log      *slog.Logger

	mu       sync.Mutex
	conns    map[clientKey]*clientConn
	open     int // connections not closed yet
	holding  int // those with an allocation
	closed   bool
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

	if conn := c.conns[key]; conn != nil && !conn.holding {
		conn.idle.Stop()
		conn.holding = true
		c.holding++
	}
}

func (c *clients) expire(key clientKey) {
	c.log.Debug("allocation ended", "client", key.client)

	c.mu.Lock()
	defer c.mu.Unlock()

	if conn := c.conns[key]; conn != nil {
		conn.idle.Reset(idleGrace)
		c.release(conn)
	}
}

// release takes a connection out of the holding count. The caller has the lock.
func (c *clients) release(conn *clientConn) {
	if conn.holding {
		conn.holding = false
		c.holding--
	}
}

func (c *clients) find(key clientKey) *clientConn {
	c.mu.Lock()
	defer c.mu.Unlock()

	return c.conns[key]
}

// admit registers a new connection, or returns nil when the relay is full. Each
// listener admits one connection at a time.
func (c *clients) admit(conn net.Conn) *clientConn {
	key := keyOf(conn.LocalAddr(), conn.RemoteAddr())

	// The client can only reuse its port when the earlier connection is dead.
	if replaced := c.find(key); replaced != nil {
		_ = replaced.Close()
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	if c.closed {
		return nil
	}

	if c.open >= c.maxConns || c.open-c.holding >= (c.maxConns+1)/2 {
		c.refused++
		return nil
	}

	admitted := &clientConn{Conn: conn, key: key, owner: c}
	admitted.idle = time.AfterFunc(idleGrace, func() { _ = admitted.Close() })
	c.conns[key] = admitted
	c.open++

	return admitted
}

// forget frees a connection's slot once.
func (c *clients) forget(conn *clientConn) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if conn.closed {
		return
	}

	conn.closed = true
	c.open--
	c.release(conn)

	if c.conns[conn.key] == conn {
		delete(c.conns, conn.key)
	}
}

// closeAll ends every connection and admits no more.
func (c *clients) closeAll() {
	c.mu.Lock()
	c.closed = true
	conns := slices.Collect(maps.Values(c.conns))
	c.mu.Unlock()

	for _, conn := range conns {
		_ = conn.Close()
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
		Connections:    c.open,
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
	tls     *tls.Config // nil for plain TCP
}

// Accept implements net.Listener. It retries after a failed accept and returns
// an error only when the listener is closed.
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
			if l.tls != nil {
				return newFramedConn(tls.Server(admitted, l.tls)), nil
			}

			return newFramedConn(admitted), nil
		}

		_ = conn.Close()
	}
}

// clientConn is one TCP connection of a client, below TLS.
type clientConn struct {
	net.Conn

	key   clientKey
	owner *clients
	idle  *time.Timer

	// Guarded by owner.mu.
	holding bool // has an allocation
	closed  bool
}

func (c *clientConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	c.owner.traffic.in.add(n)

	return n, err
}

// Write closes the connection on any error: after a partial write the client
// can no longer tell where the next frame starts.
func (c *clientConn) Write(p []byte) (int, error) {
	if err := c.SetWriteDeadline(time.Now().Add(writeTimeout)); err != nil {
		return 0, err
	}

	n, err := c.Conn.Write(p)
	c.owner.traffic.out.add(n)

	if err != nil {
		_ = c.Close()
	}

	return n, err
}

// Close frees the connection's slot.
func (c *clientConn) Close() error {
	c.owner.forget(c)
	c.idle.Stop()

	return c.Conn.Close()
}
