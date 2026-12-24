package turnrelay

import (
	"bytes"
	"io"
	"net"
	"net/netip"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/pion/stun/v4"
	"github.com/pion/turn/v5"
	"github.com/stretchr/testify/require"
)

// fuzzSecret is invented.
const fuzzSecret = "fuzz-fuzz-fuzz-fuzz-fuzz-fuzz-fuzz"

// Everything a client controls that our own code interprets: the username, the
// peer address, the framing of a stream and the nonce. The secret file and cpu.stat are read from the pod. Each
// target has its own Bazel test that generates inputs in CI.

func FuzzUsername(f *testing.F) {
	f.Add("1893456000:0123456789abcdef0123456789abcdef")
	f.Add("1893456000:actor:session:viewer")
	f.Add("-1:x")
	f.Add("9223372036854775807:x")

	checker := &credentials{secret: fuzzSecret, realm: "turn.example.com", now: func() time.Time { return time.Unix(1<<40, 0) }}

	f.Fuzz(func(t *testing.T, username string) {
		expiry, ok := parseUsername(username)

		user, key, accepted := checker.authenticate(&turn.RequestAttributes{Username: username})
		require.Equal(t, ok && expiry > 1<<40, accepted)

		_, _, continues := checker.authenticate(&turn.RequestAttributes{Username: username, Method: stun.MethodRefresh})
		require.Equal(t, ok && expiry > 1<<40-int64(maxContinuation/time.Second), continues)

		if accepted {
			digits, _, _ := strings.Cut(username, ":")
			require.Empty(t, strings.Trim(digits, "0123456789"))
			require.Equal(t, username, user)
			require.Len(t, key, 16)
		}
	})
}

// pieces is a connection that delivers its data a few bytes at a time.
type pieces struct {
	net.Conn

	data []byte
	size int
}

func (*pieces) RemoteAddr() net.Addr { return &net.TCPAddr{} }

func (c *pieces) Read(p []byte) (int, error) {
	if len(c.data) == 0 {
		return 0, io.EOF
	}

	n := copy(p, c.data[:min(c.size, len(c.data))])
	c.data = c.data[n:]

	return n, nil
}

type countedReads struct {
	net.Conn

	reads int
}

func (c *countedReads) Read(p []byte) (int, error) {
	c.reads++
	return c.Conn.Read(p)
}

// FuzzFrames checks the framing through the reader the relay uses: it needs at
// most one Read per frame, and the frames do not depend on how they arrive.
func FuzzFrames(f *testing.F) {
	f.Add([]byte("\x40\x01\x00\x00\x40\x01\x00\x01a\x00\x00\x00\x40\x01\x00\x05abcde\x00\x00\x00"+noOperation), uint8(0))
	f.Add([]byte("\x40\x01\x00\x08\x21\x12\xa4\x42abcd\x40\x01\xff\xff\x00\x00\x00\x00"), uint8(3))
	f.Add([]byte("\x00\x01\x00\x20\x21\x12\xa4\x42abcdefghijkl\x00\x15\x00\x1a"+strings.Repeat("Z", 28)+noOperation), uint8(7))

	f.Fuzz(func(t *testing.T, data []byte, size uint8) {
		read := func(size int) [][]byte {
			counted := &countedReads{Conn: newFramedConn(&pieces{data: data, size: size})}
			library := turn.NewSTUNConn(counted)

			for frames := [][]byte(nil); ; {
				counted.reads = 0
				buffer := make([]byte, maxFrameBytes)

				n, _, err := library.ReadFrom(buffer)
				require.LessOrEqual(t, counted.reads, 1)

				if err != nil {
					return frames
				}

				frames = append(frames, buffer[:n])
			}
		}

		frames := read(int(size) + 1)
		require.Equal(t, read(max(1, len(data))), frames)

		rest := data

		for _, frame := range frames {
			if string(frame) == noOperation && !bytes.HasPrefix(rest, frame) {
				continue // added after a short frame
			}

			// A dropped message may lie in between.
			at := bytes.Index(rest, frame)
			require.GreaterOrEqual(t, at, 0)

			rest = rest[at+len(frame):]
		}
	})
}

// FuzzNonceFilter compares the filter with the library's decoder.
func FuzzNonceFilter(f *testing.F) {
	for _, length := range []int{maxNonceBytes, maxNonceBytes + 1} {
		message, err := stun.Build(stun.TransactionID, stun.BindingRequest, stun.NewUsername("1:x"),
			stun.NewNonce(strings.Repeat("Z", length)), stun.NewShortTermIntegrity("invented"))
		require.NoError(f, err)
		f.Add(message.Raw)
	}

	f.Fuzz(func(t *testing.T, raw []byte) {
		dropped := hasOversizedNonce(raw)

		message := &stun.Message{Raw: bytes.Clone(raw)}
		if isChannelData(raw) || message.Decode() != nil {
			return
		}

		oversized := slices.ContainsFunc(message.Attributes, func(a stun.RawAttribute) bool {
			return a.Type == stun.AttrNonce && len(a.Value) > maxNonceBytes
		})

		// The decoder hides what follows the signature; the filter need not.
		if oversized || !message.Contains(stun.AttrMessageIntegrity) && !message.Contains(stun.AttrMessageIntegritySHA256) {
			require.Equal(t, oversized, dropped)
		}
	})
}

func FuzzPeerAddress(f *testing.F) {
	pod := netip.MustParseAddr("192.0.2.20")
	ports := PortRange{Min: 30000, Max: 30999}
	f.Add(pod.AsSlice(), 30000)
	f.Add(netip.AddrFrom16(pod.As16()).AsSlice(), 30000)
	f.Add([]byte{169, 254, 169, 254}, 80)
	f.Add([]byte{}, -1)
	f.Add(pod.AsSlice(), 30000+1<<16)

	allowed := &destinations{ports: ports, staleAfter: time.Hour, now: time.Now}
	allowed.current.Store(&mediaSet{addrs: map[netip.Addr]struct{}{pod: {}}, resolvedAt: time.Now()})

	f.Fuzz(func(t *testing.T, ip []byte, port int) {
		isPod := string(ip) == string(pod.AsSlice())

		require.Equal(t, isPod, allowed.allowPermission(addrFromIP(ip)))
		require.Equal(t, isPod && port >= int(ports.Min) && port <= int(ports.Max),
			allowed.allowDatagram(addrPortOf(&net.UDPAddr{IP: ip, Port: port})))
	})
}

func FuzzSecret(f *testing.F) {
	f.Add([]byte(fuzzSecret + "\r\n"))
	f.Add([]byte(strings.Repeat("a", maxSecretFileBytes+1)))

	f.Fuzz(func(t *testing.T, contents []byte) {
		secret, err := parseSecret(contents)
		if err != nil {
			require.Empty(t, secret)
			return
		}

		require.GreaterOrEqual(t, len(secret), minSecretBytes)
		require.LessOrEqual(t, len(secret), maxSecretBytes)
		require.False(t, strings.ContainsFunc(secret, func(r rune) bool { return r <= ' ' || r > '~' }))
		require.True(t, strings.HasPrefix(string(contents), secret))
	})
}

func FuzzCPUStat(f *testing.F) {
	f.Add([]byte("usage_usec 5000\nnr_periods 10\nnr_throttled 2\nthrottled_usec 300\n"))
	f.Add([]byte("usage_usec 5000\nuser_usec 4000\n"))
	f.Add([]byte("nr_throttled -1\n"))
	f.Add([]byte("nr_throttled\n"))

	f.Fuzz(func(t *testing.T, contents []byte) {
		status, err := parseCPUStat(contents)
		if err != nil {
			require.Zero(t, status)
		}
	})
}
