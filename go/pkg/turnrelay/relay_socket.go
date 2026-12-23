package turnrelay

import (
	"net"
	"net/netip"
	"sync"
	"time"
)

// relaySocket is the socket of one allocation. It holds the destination check:
// the library knows permissions by address only.
type relaySocket struct {
	conn       *net.UDPConn
	port       uint16
	credential string
	owner      *relayPorts
	counters   socketCounters
	closeOnce  sync.Once
	closeErr   error
}

// ReadFrom returns the next datagram from a media pod. Others are dropped here,
// before the library logs them one by one.
func (s *relaySocket) ReadFrom(p []byte) (int, net.Addr, error) {
	for {
		n, peer, err := s.conn.ReadFromUDPAddrPort(p)
		if err != nil {
			return 0, nil, err
		}

		peer = netip.AddrPortFrom(peer.Addr().Unmap(), peer.Port())
		if !s.owner.destinations.allowDatagram(peer) {
			s.counters.deniedIn.Add(1)
			continue
		}

		s.counters.in.add(n)

		return n, net.UDPAddrFromAddrPort(peer), nil
	}
}

// WriteTo sends one datagram if its destination is a media pod on a media port.
func (s *relaySocket) WriteTo(p []byte, addr net.Addr) (int, error) {
	peer := addrPortOf(addr)
	if !s.owner.destinations.allowDatagram(peer) {
		s.counters.deniedOut.Add(1)
		return 0, errDestinationDenied
	}

	n, err := s.conn.WriteToUDPAddrPort(p, peer)
	if err != nil {
		s.counters.sendErrors.Add(1)
		return n, err
	}

	s.counters.out.add(n)

	return n, nil
}

func (s *relaySocket) drops() uint64 {
	memory, err := memoryOf(s.conn)
	if err != nil {
		return 0
	}

	return memory.drops
}

// Close releases the port and the credential's quota once.
func (s *relaySocket) Close() error {
	s.closeOnce.Do(func() { s.closeErr = s.owner.close(s) })

	return s.closeErr
}

// LocalAddr implements net.PacketConn.
func (s *relaySocket) LocalAddr() net.Addr { return s.conn.LocalAddr() }

// SetDeadline implements net.PacketConn.
func (s *relaySocket) SetDeadline(t time.Time) error { return s.conn.SetDeadline(t) }

// SetReadDeadline implements net.PacketConn.
func (s *relaySocket) SetReadDeadline(t time.Time) error { return s.conn.SetReadDeadline(t) }

// SetWriteDeadline implements net.PacketConn.
func (s *relaySocket) SetWriteDeadline(t time.Time) error { return s.conn.SetWriteDeadline(t) }
