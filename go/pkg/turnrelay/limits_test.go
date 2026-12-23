package turnrelay

import (
	"net/netip"
	"testing"
	"time"

	"github.com/pion/stun/v4"
	"github.com/pion/turn/v5"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/internal/turnclient"
)

func TestAllocationQuotaPerCredential(t *testing.T) {
	f := startRelay(t, nil) // two allocations per credential
	shared := f.credential("shared", time.Hour)

	first := f.viewer(shared)
	_, err := first.Allocate(f.ctx)
	require.NoError(t, err)
	_, err = f.viewer(shared).Allocate(f.ctx)
	require.NoError(t, err)

	third := f.viewer(shared)
	_, err = third.Allocate(f.ctx)
	requireCode(t, err, codeQuota)

	_, err = f.viewer(f.credential("someone else", time.Hour)).Allocate(f.ctx)
	require.NoError(t, err)
	require.EqualValues(t, 1, f.Status().RelayPorts.Refused.Quota)

	require.NoError(t, first.Refresh(f.ctx, 0))

	_, err = third.Allocate(f.ctx)
	require.NoError(t, err, "a released allocation frees its quota")
}

// hasQuota only picks the error code. Two readers can pass it together, so the
// step that counts must refuse as well.
func TestQuotaHoldsWithoutTheEarlyAnswer(t *testing.T) {
	f := startRelay(t, nil)
	request := turn.AllocateListenerConfig{Network: networkUDP4, UserID: "1:viewer"}

	for range f.config.MaxAllocationsPerCredential {
		conn, _, err := f.relay.AllocatePacketConn(request)
		require.NoError(t, err)
		t.Cleanup(func() { _ = conn.Close() })
	}

	_, _, err := f.relay.AllocatePacketConn(request)
	require.ErrorIs(t, err, errAllocationQuota)
}

func TestRelayPortsAreBounded(t *testing.T) {
	f := startRelay(t, func(c *Config) { c.RelayPorts = PortRange{Min: 20000, Max: 20001} })

	first := f.viewer(f.credential("a", time.Hour))
	one, err := first.Allocate(f.ctx)
	require.NoError(t, err)
	two, err := f.viewer(f.credential("b", time.Hour)).Allocate(f.ctx)
	require.NoError(t, err)
	require.ElementsMatch(t, []uint16{20000, 20001}, []uint16{one.Port(), two.Port()})

	third := f.viewer(f.credential("c", time.Hour))
	_, err = third.Allocate(f.ctx)
	requireCode(t, err, codeCapacity)

	status := f.Status().RelayPorts
	require.Equal(t, 2, status.InUse)
	require.Equal(t, 2, status.Capacity)
	require.EqualValues(t, 1, status.Refused.Ports)

	require.NoError(t, first.Refresh(f.ctx, 0))
	again, err := third.Allocate(f.ctx)
	require.NoError(t, err)
	require.Equal(t, one.Port(), again.Port())
}

func TestCredentialChecks(t *testing.T) {
	f := startRelay(t, nil)

	forged := f.credential("viewer", time.Hour)
	forged.Password = restPassword("another-"+testSecret, forged.Username)
	_, err := f.viewer(forged).Allocate(f.ctx)
	requireCode(t, err, codeUnauthorized)

	_, err = f.viewer(f.credential("viewer", 0)).Allocate(f.ctx)
	requireCode(t, err, codeUnauthorized)
	require.Zero(t, f.Status().RelayPorts.InUse)
}

// A viewer plays longer than its credential lives.
func TestExpiryStopsOnlyNewAllocations(t *testing.T) {
	f := startRelay(t, nil)
	_, mediaAddr := f.pod(2, testMediaPorts.Min)
	credential := f.credential("viewer", time.Minute)

	viewer := f.viewer(credential)
	_, err := viewer.Allocate(f.ctx)
	require.NoError(t, err)

	f.advance(time.Hour)
	require.NoError(t, f.destinations.refresh(f.ctx))

	require.NoError(t, viewer.Refresh(f.ctx, 10*time.Minute))
	require.NoError(t, viewer.Permit(f.ctx, mediaAddr))
	require.NoError(t, viewer.Bind(f.ctx, testChannel, mediaAddr))

	_, err = f.viewer(credential).Allocate(f.ctx)
	requireCode(t, err, codeUnauthorized)
}

func TestTCPRelayingIsNotOffered(t *testing.T) {
	f := startRelay(t, nil)
	viewer := f.viewer(f.credential("viewer", time.Hour))
	require.NoError(t, viewer.Challenge(f.ctx))

	_, err := viewer.Do(f.ctx, stun.MethodAllocate, turnclient.RequestedTransport(turnclient.ProtocolTCP))
	requireCode(t, err, codeCapacity)
	require.Zero(t, f.Status().Allocations)

	// RFC 6062 Connect on a UDP allocation, to a listener that would accept it.
	listener := listenTCP(t, netip.AddrPortFrom(loopback(2), testMediaPorts.Min))

	_, err = viewer.Allocate(f.ctx)
	require.NoError(t, err)
	_, err = viewer.Do(f.ctx, stun.MethodConnect, turnclient.PeerAddress(listener))
	requireCode(t, err, codeConnectFailed)
}

// EVEN-PORT would make the library open extra ports outside any quota.
func TestPortReservationIsNotOffered(t *testing.T) {
	f := startRelay(t, nil)

	_, err := f.viewer(f.credential("viewer", time.Hour)).Allocate(f.ctx, turnclient.EvenPort())
	requireCode(t, err, codeCapacity)
	require.Zero(t, f.Status().Allocations)
}

func TestDrainingRefusesNewAllocationsOnly(t *testing.T) {
	f := startRelay(t, nil)
	media, mediaAddr := f.pod(2, testMediaPorts.Min)
	viewer := f.viewer(f.credential("viewer", time.Hour))

	_, err := viewer.Allocate(f.ctx)
	require.NoError(t, err)

	f.relay.draining.Store(true)

	_, err = f.viewer(f.credential("late", time.Hour)).Allocate(f.ctx)
	requireCode(t, err, codeCapacity)

	require.NoError(t, viewer.Refresh(f.ctx, 10*time.Minute))
	require.NoError(t, viewer.Bind(f.ctx, testChannel, mediaAddr))
	require.NoError(t, viewer.SendChannel(testChannel, []byte("feedback")))

	payload, _ := receive(t, media)
	require.Equal(t, "feedback", payload)

	status := f.Status()
	require.True(t, status.Draining)
	require.True(t, status.Ready)
	require.EqualValues(t, 1, status.RelayPorts.Refused.Draining)
}

func TestChannelsPerAllocationAreBounded(t *testing.T) {
	f := startRelay(t, nil)
	greedy := f.viewer(f.credential("greedy", time.Hour))

	_, err := greedy.Allocate(f.ctx)
	require.NoError(t, err)

	peer := func(i int) netip.AddrPort {
		return netip.AddrPortFrom(loopback(2), testMediaPorts.Min+uint16(i))
	}

	for i := range maxChannels {
		require.NoError(t, greedy.Bind(f.ctx, testChannel+uint16(i), peer(i)))
	}

	requireCode(t, greedy.Bind(f.ctx, testChannel+maxChannels, peer(maxChannels)), codeUnauthorized)

	other := f.viewer(f.credential("other", time.Hour))
	_, err = other.Allocate(f.ctx)
	require.NoError(t, err)
	require.NoError(t, other.Bind(f.ctx, testChannel, peer(0)), "the limit is per allocation")
}
