package turnrelay

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"syscall"

	"golang.org/x/sys/unix"
)

var errNotUDP = errors.New("listener is not a UDP socket")

// socketMemory is the kernel's view of one socket.
type socketMemory struct {
	receiveBuffer int
	sendBuffer    int
	drops         uint64
}

func reusePort(_, _ string, conn syscall.RawConn) error {
	var sockErr error

	err := conn.Control(func(fd uintptr) {
		sockErr = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_REUSEPORT, 1)
	})

	return errors.Join(err, sockErr)
}

// openUDP binds one UDP socket and asks for the configured buffers. The kernel
// silently limits them to net.core.rmem_max and wmem_max; memoryOf tells.
func openUDP(
	ctx context.Context, lc net.ListenConfig, network string, addr netip.AddrPort, receive, send int,
) (*net.UDPConn, error) {
	packetConn, err := lc.ListenPacket(ctx, network, addr.String())
	if err != nil {
		return nil, err
	}

	conn, ok := packetConn.(*net.UDPConn)
	if !ok {
		return nil, errors.Join(errNotUDP, packetConn.Close())
	}

	if err := errors.Join(conn.SetReadBuffer(receive), conn.SetWriteBuffer(send)); err != nil {
		return nil, errors.Join(fmt.Errorf("socket buffers: %w", err), conn.Close())
	}

	return conn, nil
}

// clientSocket is one SO_REUSEPORT socket on the client port.
type clientSocket struct {
	*net.UDPConn

	counters socketCounters
}

// ReadFrom implements net.PacketConn.
func (s *clientSocket) ReadFrom(p []byte) (int, net.Addr, error) {
	for {
		n, addr, err := s.UDPConn.ReadFrom(p)
		if err != nil {
			return n, addr, err
		}

		if hasOversizedNonce(p[:n]) {
			s.counters.deniedIn.Add(1)
			continue
		}

		s.counters.in.add(n)

		return n, addr, nil
	}
}

// WriteTo implements net.PacketConn.
func (s *clientSocket) WriteTo(p []byte, addr net.Addr) (int, error) {
	n, err := s.UDPConn.WriteTo(p, addr)
	if err != nil {
		s.counters.sendErrors.Add(1)
		return n, err
	}

	s.counters.out.add(n)

	return n, nil
}

// openClientSockets binds count sockets to one port. The kernel spreads client
// flows over them by address and port, and each has its own reader.
func openClientSockets(ctx context.Context, addr netip.AddrPort, count, receive, send int) ([]*clientSocket, error) {
	lc := net.ListenConfig{Control: reusePort}
	sockets := make([]*clientSocket, 0, count)

	for range count {
		conn, err := openUDP(ctx, lc, "udp", addr, receive, send)
		if err != nil {
			for _, open := range sockets {
				err = errors.Join(err, open.Close())
			}

			return nil, fmt.Errorf("client port: %w", err)
		}

		sockets = append(sockets, &clientSocket{UDPConn: conn})
		// All sockets share the port the first one got.
		addr = netip.AddrPortFrom(addr.Addr(), addrPortOf(conn.LocalAddr()).Port())
	}

	return sockets, nil
}
