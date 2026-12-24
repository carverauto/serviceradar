package turnrelay

import (
	"context"
	"errors"
	"fmt"
	"math/rand/v2"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"syscall"

	"github.com/pion/turn/v5"
)

var (
	errDraining          = errors.New("relay is draining")
	errPortReservation   = errors.New("port reservation is not offered")
	errAddressFamily     = errors.New("relay has no address of the requested family")
	errAllocationQuota   = errors.New("allocation quota of the credential is used up")
	errNoRelayPort       = errors.New("no free relay port")
	errTCPRelay          = errors.New("TCP relaying (RFC 6062) is not offered")
	errDestinationDenied = errors.New("destination is not a media pod on a media port")
)

// relayPorts opens and accounts for the relay sockets. It is the library's
// RelayAddressGenerator, so every relayed datagram crosses a relaySocket.
type relayPorts struct {
	address       netip.Addr
	network       string // "udp4" or "udp6"
	ports         PortRange
	perCredential int
	receive, send int
	destinations  *destinations

	draining atomic.Bool

	mu           sync.Mutex
	open         map[uint16]*relaySocket
	byCredential map[string]int
	closed       socketTotals
	granted      socketMemory
	refused      refusals
}

// refusals counts refused allocations by reason.
type refusals struct {
	Quota    uint64 `json:"quota"`
	Ports    uint64 `json:"ports"`
	Draining uint64 `json:"draining"`
}

// Validate implements turn.RelayAddressGenerator.
func (*relayPorts) Validate() error { return nil }

// hasQuota lets the library answer 486 (Allocation Quota Reached). The limit
// itself is enforced in AllocatePacketConn, where check and count are one step.
func (r *relayPorts) hasQuota(credential, _ string, _ net.Addr) bool {
	r.mu.Lock()
	defer r.mu.Unlock()

	if r.byCredential[credential] >= r.perCredential {
		r.refused.Quota++
		return false
	}

	return true
}

// AllocatePacketConn implements turn.RelayAddressGenerator.
func (r *relayPorts) AllocatePacketConn(request turn.AllocateListenerConfig) (net.PacketConn, net.Addr, error) {
	r.mu.Lock()
	defer r.mu.Unlock()

	switch {
	case r.draining.Load():
		r.refused.Draining++
		return nil, nil, errDraining
	case request.UserID == "" || request.RequestedPort != 0:
		// EVEN-PORT is not offered.
		return nil, nil, errPortReservation
	case request.Network != r.network:
		return nil, nil, errAddressFamily
	case r.byCredential[request.UserID] >= r.perCredential:
		r.refused.Quota++
		return nil, nil, errAllocationQuota
	}

	conn, port, err := r.bind()
	if err != nil {
		r.refused.Ports++
		return nil, nil, err
	}

	if memory, err := memoryOf(conn); err == nil {
		r.granted = memory
	}

	socket := &relaySocket{conn: conn, port: port, credential: request.UserID, owner: r}
	r.open[port] = socket
	r.byCredential[request.UserID]++

	return socket, net.UDPAddrFromAddrPort(netip.AddrPortFrom(r.address, port)), nil
}

// bind takes the first free port after a random one.
func (r *relayPorts) bind() (*net.UDPConn, uint16, error) {
	size := r.ports.size()
	start := rand.IntN(size)

	for offset := range size {
		port := r.ports.Min + uint16((start+offset)%size)
		if _, used := r.open[port]; used {
			continue
		}

		conn, err := openUDP(context.Background(), net.ListenConfig{}, r.network,
			netip.AddrPortFrom(r.address, port), r.receive, r.send)
		if errors.Is(err, syscall.EADDRINUSE) {
			continue
		}

		if err != nil {
			return nil, 0, fmt.Errorf("relay port: %w", err)
		}

		return conn, port, nil
	}

	return nil, 0, errNoRelayPort
}

// AllocateListener implements turn.RelayAddressGenerator.
func (*relayPorts) AllocateListener(turn.AllocateListenerConfig) (net.Listener, net.Addr, error) {
	return nil, nil, errTCPRelay
}

// AllocateConn implements turn.RelayAddressGenerator.
func (*relayPorts) AllocateConn(turn.AllocateConnConfig) (net.Conn, error) {
	return nil, errTCPRelay
}

// close ends one socket and moves its counters to the closed total in one step,
// so totals never go backwards.
func (r *relayPorts) close(s *relaySocket) error {
	r.mu.Lock()
	defer r.mu.Unlock()

	r.closed.add(&s.counters, s.drops())

	err := s.conn.Close()

	delete(r.open, s.port)

	if r.byCredential[s.credential]--; r.byCredential[s.credential] == 0 {
		delete(r.byCredential, s.credential)
	}

	return err
}

// closeUnless closes the sockets of all credentials that may not continue. The
// library ends an allocation when its socket is closed.
func (r *relayPorts) closeUnless(mayContinue func(credential string) bool) {
	var ended []*relaySocket

	r.mu.Lock()

	for _, socket := range r.open {
		if !mayContinue(socket.credential) {
			ended = append(ended, socket)
		}
	}

	r.mu.Unlock()

	for _, socket := range ended {
		_ = socket.Close()
	}
}

// relayPortStatus is the port and allocation part of the status document.
type relayPortStatus struct {
	InUse    int      `json:"in_use"`
	Capacity int      `json:"capacity"`
	Refused  refusals `json:"refused_allocations"`
}

func (r *relayPorts) status() (relayPortStatus, socketTotals, socketMemory) {
	r.mu.Lock()
	defer r.mu.Unlock()

	totals := r.closed
	for _, socket := range r.open {
		totals.add(&socket.counters, socket.drops())
	}

	return relayPortStatus{InUse: len(r.open), Capacity: r.ports.size(), Refused: r.refused}, totals, r.granted
}
