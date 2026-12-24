package turnrelay

import (
	"net/netip"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestLastKnownMediaPodsExpireForPermissions(t *testing.T) {
	f := startRelay(t, nil) // stale after a minute
	pod := loopback(2)

	f.media.Store(nil)
	f.advance(59 * time.Second)
	require.ErrorIs(t, f.destinations.refresh(f.ctx), errLookup)
	require.True(t, f.destinations.allowPermission(pod), "a short DNS fault changes nothing")

	f.advance(2 * time.Second)
	require.False(t, f.destinations.allowPermission(pod))
	require.True(t, f.destinations.allowDatagram(netip.AddrPortFrom(pod, testMediaPortMin)),
		"running viewers go on for a moment")
	require.True(t, f.destinations.status().Stale)

	f.advance(staleGrace)
	require.Error(t, f.destinations.refresh(f.ctx))
	require.False(t, f.destinations.allowDatagram(netip.AddrPortFrom(pod, testMediaPortMin)))
	require.True(t, f.destinations.status().Stale)
	require.True(t, f.ready())

	f.setMedia(pod)
	require.NoError(t, f.destinations.refresh(f.ctx))
	require.True(t, f.destinations.allowPermission(pod))
}

func TestAnEmptyAnswerKeepsTheLastKnownSet(t *testing.T) {
	f := startRelay(t, nil)

	f.setMedia()
	require.ErrorIs(t, f.destinations.refresh(f.ctx), errNoMediaAddress)
	require.True(t, f.destinations.allowPermission(loopback(2)))
	require.EqualValues(t, 1, f.destinations.status().LookupFailures)
}

// Whatever DNS answers, these can never be media pods.
func TestUnusableAnswersAreIgnored(t *testing.T) {
	f := startRelay(t, nil)
	f.destinations.usable = podAddress
	f.destinations.self = netip.MustParseAddr("192.0.2.10")

	pod := netip.MustParseAddr("192.0.2.20")
	answers := []netip.Addr{
		netip.MustParseAddr("127.0.0.1"), netip.MustParseAddr("::1"),
		netip.MustParseAddr("169.254.169.254"), netip.MustParseAddr("fe80::1"),
		netip.MustParseAddr("0.0.0.0"), netip.MustParseAddr("::"),
		netip.MustParseAddr("224.0.0.1"), netip.MustParseAddr("255.255.255.255"),
		netip.MustParseAddr("::ffff:127.0.0.1"), netip.MustParseAddr("0.1.2.3"),
		netip.MustParseAddr("2001:db8::20"), netip.MustParseAddr("2001:db8::20%eth0"),
		f.destinations.self, netip.AddrFrom16(f.destinations.self.As16()),
		netip.AddrFrom16(pod.As16()),
	}
	refused := answers[:len(answers)-1]

	f.setMedia(answers...)
	require.NoError(t, f.destinations.refresh(f.ctx))
	require.Equal(t, 1, f.destinations.status().Addresses)
	require.True(t, f.destinations.allowPermission(pod), "a mapped answer names an IPv4 pod")

	for _, addr := range refused {
		require.False(t, f.destinations.allowPermission(addr), addr)
	}

	f.destinations.network = lookupIPv6
	f.setMedia(netip.MustParseAddr("2001:db8::20%eth0"), netip.AddrFrom16(pod.As16()))
	require.ErrorIs(t, f.destinations.refresh(f.ctx), errNoMediaAddress)
}
