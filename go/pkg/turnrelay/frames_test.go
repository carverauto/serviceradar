package turnrelay

import (
	"encoding/binary"
	"io"
	"net"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/pion/stun/v4"
	"github.com/pion/turn/v5"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/internal/turnclient"
)

// requireClosed waits for the relay to end the connection. The deadline is
// shorter than the idle grace, which would close it as well.
func requireClosed(t *testing.T, conn net.Conn) {
	t.Helper()

	require.NoError(t, conn.SetReadDeadline(time.Now().Add(idleGrace/2)))

	// Closing with unread input resets the connection, so any other error is fine.
	_, err := io.Copy(io.Discard, conn)
	require.NotErrorIs(t, err, os.ErrDeadlineExceeded)
}

func allocateRequest(t *testing.T, extra ...stun.Setter) *stun.Message {
	t.Helper()

	message, err := stun.Build(append([]stun.Setter{
		stun.TransactionID, stun.NewType(stun.MethodAllocate, stun.ClassRequest),
		turnclient.RequestedTransport(turnclient.ProtocolUDP),
	}, extra...)...)
	require.NoError(t, err)

	return message
}

// requireAnswer reads one message and checks which request it answers.
func requireAnswer(t *testing.T, conn net.PacketConn, request *stun.Message, code stun.ErrorCode) {
	t.Helper()

	buffer := make([]byte, maxFrameBytes)
	n, _, err := conn.ReadFrom(buffer)
	require.NoError(t, err)

	answer := &stun.Message{Raw: buffer[:n]}
	require.NoError(t, answer.Decode())
	require.Equal(t, request.TransactionID, answer.TransactionID)

	var got stun.ErrorCodeAttribute
	require.NoError(t, got.GetFrom(answer))
	require.Equal(t, code, got.Code)
}

func TestFramesInAnyPieces(t *testing.T) {
	largest := make([]byte, maxFrameBytes)
	binary.BigEndian.PutUint16(largest, testChannel)
	binary.BigEndian.PutUint16(largest[2:], maxFrameBytes-channelHeaderBytes)

	for name, listener := range map[string]int{"tcp": 0, "tls": 1} {
		t.Run(name, func(t *testing.T) {
			f := startRelay(t, withTLS(t))
			conn := f.dial(listener)
			answers := turn.NewSTUNConn(conn)
			first, second, third := allocateRequest(t), allocateRequest(t), allocateRequest(t)

			for i := range first.Raw {
				_, err := conn.Write(first.Raw[i : i+1])
				require.NoError(t, err)
			}

			requireAnswer(t, answers, first, stun.CodeUnauthorized)

			_, err := conn.Write(slices.Concat(largest, second.Raw, third.Raw))
			require.NoError(t, err)
			requireAnswer(t, answers, second, stun.CodeUnauthorized)
			requireAnswer(t, answers, third, stun.CodeUnauthorized)
		})
	}
}

// The relay decides on the header alone; the announced body is never sent.
func TestInvalidFrameEndsTheConnection(t *testing.T) {
	for name, header := range map[string]string{
		"STUN over the limit":         "\x00\x03\x06\x2d",
		"largest STUN":                "\x00\x03\xff\xff",
		"ChannelData over the limit":  "\x40\x01\x06\x3d",
		"largest ChannelData":         "\x40\x01\xff\xff",
		"another protocol":            "\x80\x00\x00\x08",
		"STUN without the cookie":     "\x00\x03\x00\x08\x00\x00\x00\x00",
		"ChannelData with the cookie": "\x40\x01\x00\x08\x21\x12\xa4\x42",
	} {
		t.Run(name, func(t *testing.T) {
			f := startRelay(t, nil)
			conn := f.dial(0)

			_, err := io.WriteString(conn, header)
			require.NoError(t, err)
			requireClosed(t, conn)
			require.Zero(t, f.Status().ClientTCP.Connections)
		})
	}
}

// A payload arrives without waiting for the client's next frame.
func TestShortChannelDataOverTCP(t *testing.T) {
	f := startRelay(t, nil)
	media, mediaAddr := f.pod(2, testMediaPortMin)
	viewer := f.streamViewer(0, f.credential("viewer", time.Hour))

	_, err := viewer.Allocate(f.ctx)
	require.NoError(t, err)
	require.NoError(t, viewer.Bind(f.ctx, testChannel, mediaAddr))

	for _, sent := range []string{"", "1", "1234", "12345"} {
		require.NoError(t, viewer.SendChannel(testChannel, []byte(sent)))

		payload, _ := receive(t, media)
		require.Equal(t, sent, payload)
	}

	require.EqualValues(t, 4, f.settled(viewer).RelayUDP.PacketsOut)
}

func TestOversizedNonceIsDropped(t *testing.T) {
	signed := func(t *testing.T, nonceBytes int) *stun.Message {
		t.Helper()

		return allocateRequest(t, stun.NewUsername("1:viewer"), stun.NewRealm(testRealm),
			stun.NewNonce(strings.Repeat("Z", nonceBytes)), stun.NewLongTermIntegrity("1:viewer", testRealm, "invented"))
	}

	for _, transport := range []string{"udp", "tcp", "tls"} {
		t.Run(transport, func(t *testing.T) {
			f := startRelay(t, withTLS(t))

			var (
				conn   net.PacketConn
				server net.Addr
			)

			switch transport {
			case "udp":
				conn, server = f.listenUDP(f.anyPort()), f.serverAddr(addrPortOf(f.clientSockets[0].LocalAddr()))
			case "tcp":
				conn = turn.NewSTUNConn(f.dial(0))
			case "tls":
				conn = turn.NewSTUNConn(f.dial(1))
			}

			longest := signed(t, maxNonceBytes)

			for _, message := range []*stun.Message{signed(t, maxNonceBytes+1), signed(t, 700), longest} {
				_, err := conn.WriteTo(message.Raw, server)
				require.NoError(t, err)
			}

			// One reader handles one client in order.
			requireAnswer(t, conn, longest, stun.CodeStaleNonce)

			if transport == "udp" {
				require.EqualValues(t, 2, f.Status().ClientUDP.DeniedIn)
			}
		})
	}
}
