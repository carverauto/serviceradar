package turnrelay

import (
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/pion/turn/v5"
	"github.com/stretchr/testify/require"
)

// fuzzSecret is invented.
const fuzzSecret = "fuzz-fuzz-fuzz-fuzz-fuzz-fuzz-fuzz"

// Everything a client controls that our own code interprets: the username and
// the peer address. The secret file and cpu.stat are read from the pod. Each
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

		if accepted {
			digits, _, _ := strings.Cut(username, ":")
			require.Empty(t, strings.Trim(digits, "0123456789"))
			require.Equal(t, username, user)
			require.Len(t, key, 16)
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
