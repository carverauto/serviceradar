//go:build linux

package turnrelay

import (
	"encoding/binary"
	"net"
	"net/netip"
	"testing"

	"github.com/pion/turn/v5"
	"github.com/stretchr/testify/require"
	"golang.org/x/sys/unix"
)

// overflow sends numbered datagrams faster than it reads them until the numbers
// it reads have a gap, and returns the size of that gap. The kernel counted at
// least that many drops before it queued the datagram after the gap.
func overflow(t *testing.T, receiver net.PacketConn, target netip.AddrPort, sender *net.UDPConn) uint64 {
	t.Helper()

	datagram := make([]byte, 1000)
	next, expected := uint32(0), uint32(0)

	for {
		for range 64 {
			binary.BigEndian.PutUint32(datagram, next)
			next++

			_, err := sender.WriteToUDPAddrPort(datagram, target)
			require.NoError(t, err)
		}

		_, _, err := receiver.ReadFrom(datagram)
		require.NoError(t, err)

		if number := binary.BigEndian.Uint32(datagram); number != expected {
			return uint64(number - expected)
		}

		expected++
	}
}

func TestDropsPerSocketClass(t *testing.T) {
	f := startRelay(t, nil)
	media, _ := f.pod(2, testMediaPorts.Min)

	conn, addr, err := f.relay.AllocatePacketConn(turn.AllocateListenerConfig{Network: networkUDP4, UserID: "1:x"})
	require.NoError(t, err)

	lost := overflow(t, conn, addrPortOf(addr), media)
	open := f.Status()
	require.GreaterOrEqual(t, open.RelayUDP.ReceiveDrops, lost)
	require.Zero(t, open.ClientUDP.ReceiveDrops)

	require.NoError(t, conn.Close())

	closed := f.Status()
	require.Zero(t, closed.RelayPorts.InUse)
	require.GreaterOrEqual(t, closed.RelayUDP.ReceiveDrops, open.RelayUDP.ReceiveDrops,
		"drops of a finished viewer stay counted")
	require.Equal(t, open.RelayUDP.PacketsIn, closed.RelayUDP.PacketsIn)
}

func TestDropsOnTheClientPort(t *testing.T) {
	f := startRelay(t, nil)

	// The relay's own readers keep its real sockets empty, so this one has none.
	conn := f.listenUDP(netip.AddrPortFrom(loopback(1), 0))
	unread := &clientSocket{UDPConn: conn}
	f.clientSockets = append(f.clientSockets, unread)

	lost := overflow(t, unread, addrPortOf(conn.LocalAddr()), f.listenUDP(netip.AddrPortFrom(loopback(1), 0)))
	require.GreaterOrEqual(t, f.Status().ClientUDP.ReceiveDrops, lost)
}

func TestGrantedBuffersAreReported(t *testing.T) {
	f := startRelay(t, func(c *Config) { c.ReceiveBuffer = maxBufferBytes })

	raw, err := f.clientSockets[0].SyscallConn()
	require.NoError(t, err)

	var kernel int

	require.NoError(t, raw.Control(func(fd uintptr) {
		kernel, err = unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_RCVBUF)
	}))
	require.NoError(t, err)

	buffer := f.Status().ClientUDP.ReceiveBuffer
	require.Equal(t, maxBufferBytes, buffer.Requested)
	require.Equal(t, kernel/2, buffer.Granted)
}

// Without SO_REUSEPORT the second listener could not bind.
func TestClientPortHasSeveralSockets(t *testing.T) {
	f := startRelay(t, func(c *Config) { c.UDPListeners = 4 })

	require.Len(t, f.clientSockets, 4)

	for _, socket := range f.clientSockets {
		require.Equal(t, f.clientSockets[0].LocalAddr().String(), socket.LocalAddr().String())
	}

	require.Equal(t, 4, f.Status().ClientUDP.Sockets)
}
