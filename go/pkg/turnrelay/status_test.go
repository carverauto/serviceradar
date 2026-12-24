package turnrelay

import (
	"bufio"
	"io"
	"net"
	"net/http"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"
)

// pipeListener accepts in-memory connections, so that a fake clock can run.
type pipeListener struct {
	conns  chan net.Conn
	closed chan struct{}
}

func (l *pipeListener) Accept() (net.Conn, error) {
	select {
	case conn := <-l.conns:
		return conn, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *pipeListener) Close() error {
	close(l.closed)
	return nil
}

func (*pipeListener) Addr() net.Addr { return &net.TCPAddr{} }

func startStatusServer() (*http.Server, *pipeListener) {
	listener := &pipeListener{conns: make(chan net.Conn), closed: make(chan struct{})}
	server := (&Server{log: discardLog()}).statusServer()

	go func() { _ = serveStatus(server, listener) }()

	return server, listener
}

func TestIdleStatusConnectionIsClosed(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		server, listener := startStatusServer()
		defer func() { _ = server.Close() }()

		client, accepted := net.Pipe()
		listener.conns <- accepted

		_, err := io.WriteString(client, "GET /healthz HTTP/1.1\r\nHost: relay.example.com\r\n\r\n")
		require.NoError(t, err)

		answers := bufio.NewReader(client)
		response, err := http.ReadResponse(answers, nil)
		require.NoError(t, err)
		require.NoError(t, response.Body.Close())
		require.Equal(t, http.StatusOK, response.StatusCode)

		answered := time.Now()
		_, err = answers.ReadByte()
		require.ErrorIs(t, err, io.EOF)
		require.Equal(t, statusIdleTimeout, time.Since(answered))
	})
}

func TestStatusConnectionsAreBounded(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		server, listener := startStatusServer()
		defer func() { _ = server.Close() }()

		offer := func() (net.Conn, bool) {
			client, accepted := net.Pipe()

			synctest.Wait()

			select {
			case listener.conns <- accepted:
				return client, true
			default:
				return nil, false
			}
		}

		first, ok := offer()
		require.True(t, ok)

		for range maxStatusConns - 1 {
			_, ok := offer()
			require.True(t, ok)
		}

		_, ok = offer()
		require.False(t, ok)

		require.NoError(t, first.Close())
		_, ok = offer()
		require.True(t, ok, "a closed connection frees its place")
	})
}
