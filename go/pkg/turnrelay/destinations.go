package turnrelay

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"net"
	"net/netip"
	"sync/atomic"
	"time"
)

// staleGrace is how much longer than new permissions running viewers may use
// media pods that are no longer confirmed.
const staleGrace = time.Minute

var errNoMediaAddress = errors.New("media host has no usable address")

// lookupFunc is net.Resolver.LookupNetIP.
type lookupFunc func(ctx context.Context, network, host string) ([]netip.Addr, error)

// mediaSet is one resolved set of media pods. It is never changed.
type mediaSet struct {
	addrs      map[netip.Addr]struct{}
	resolvedAt time.Time
}

// destinations decides where the relay may send, and from where it accepts.
// It allows exactly the media pods on the media ports; there is no deny list
// to keep complete.
type destinations struct {
	host       string
	network    string     // "ip4" or "ip6"
	self       netip.Addr // the relay's own address
	ports      PortRange
	staleAfter time.Duration
	lookup     lookupFunc
	now        func() time.Time
	// usable rejects addresses no media pod can have, whatever DNS answers.
	usable func(netip.Addr) bool
	log    *slog.Logger

	current  atomic.Pointer[mediaSet]
	failures atomic.Uint64
	failing  atomic.Bool
}

// podAddress refuses loopback, link-local (and so the cloud metadata address),
// multicast and unspecified addresses, all of 0.0.0.0/8, and zones.
func podAddress(addr netip.Addr) bool {
	return addr.IsGlobalUnicast() && addr.Zone() == "" && (!addr.Is4() || addr.As4()[0] != 0)
}

// refresh resolves the media pods once. A failure keeps the last known set for
// a while; an empty answer counts as a failure, because a headless Service
// without ready pods looks the same as a DNS fault.
func (d *destinations) refresh(ctx context.Context) error {
	resolved, err := d.resolve(ctx)
	if err != nil {
		d.failures.Add(1)

		if !d.failing.Swap(true) {
			d.log.Warn("media pods cannot be resolved, keeping the last known set", "host", d.host, "error", err)
		}

		d.dropOutdated()

		return err
	}

	previous := d.current.Swap(&mediaSet{addrs: resolved, resolvedAt: d.now()})

	recovered := d.failing.Swap(false)
	if recovered || previous == nil || !maps.Equal(previous.addrs, resolved) {
		d.log.Info("media pods changed", "host", d.host, "count", len(resolved))
	}

	return nil
}

// dropOutdated ends the datagrams of running viewers once the set is staleGrace
// past staleAfter. Emptying the set here, and not comparing times in
// allowDatagram, keeps the clock out of the media path.
func (d *destinations) dropOutdated() {
	set := d.current.Load()
	if set == nil || len(set.addrs) == 0 || d.now().Sub(set.resolvedAt) <= d.staleAfter+staleGrace {
		return
	}

	d.current.Store(&mediaSet{resolvedAt: set.resolvedAt})
	d.log.Warn("last known media pods are too old, relaying stopped", "host", d.host)
}

func (d *destinations) resolve(ctx context.Context) (map[netip.Addr]struct{}, error) {
	answers, err := d.lookup(ctx, d.network, d.host)
	if err != nil {
		return nil, fmt.Errorf("resolve media host: %w", err)
	}

	addrs := make(map[netip.Addr]struct{}, len(answers))

	for _, answer := range answers {
		// Some resolvers return IPv4 answers in their IPv6-mapped form.
		addr := answer.Unmap()
		if addr != d.self && addr.Is4() == (d.network == lookupIPv4) && d.usable(addr) {
			addrs[addr] = struct{}{}
		}
	}

	if len(addrs) == 0 {
		return nil, errNoMediaAddress
	}

	return addrs, nil
}

// allowPermission decides on a new or renewed permission. It needs a set that
// was confirmed recently: after staleAfter without an answer an address may
// belong to another pod.
func (d *destinations) allowPermission(addr netip.Addr) bool {
	set := d.current.Load()
	if set == nil || d.now().Sub(set.resolvedAt) > d.staleAfter {
		return false
	}

	_, known := set.addrs[addr]

	return known
}

// allowDatagram decides on one datagram, by address and port. A DNS fault does
// not cut running viewers before dropOutdated empties the set.
func (d *destinations) allowDatagram(peer netip.AddrPort) bool {
	set := d.current.Load()
	if set == nil || !d.ports.contains(peer.Port()) {
		return false
	}

	_, known := set.addrs[peer.Addr()]

	return known
}

// mediaStatus is the media part of the status document.
type mediaStatus struct {
	Resolved       bool    `json:"resolved"`
	Addresses      int     `json:"addresses"`
	AgeSeconds     float64 `json:"age_seconds"`
	Stale          bool    `json:"stale"`
	LookupFailures uint64  `json:"lookup_failures"`
}

func (d *destinations) status() mediaStatus {
	status := mediaStatus{LookupFailures: d.failures.Load()}

	if set := d.current.Load(); set != nil {
		age := d.now().Sub(set.resolvedAt)
		status.Resolved = true
		status.Addresses = len(set.addrs)
		status.AgeSeconds = age.Seconds()
		status.Stale = age > d.staleAfter
	}

	return status
}

// addrFromIP keeps the difference between an IPv4 address and its IPv6-mapped
// form, which net.IP comparison hides. Only the plain form can match a media
// pod.
func addrFromIP(ip net.IP) netip.Addr {
	addr, _ := netip.AddrFromSlice(ip)
	return addr
}

// addrPortOf returns the zero AddrPort, which no rule allows, for anything but
// a valid UDP address.
func addrPortOf(addr net.Addr) netip.AddrPort {
	udp, ok := addr.(*net.UDPAddr)
	if !ok || udp.Port < 0 || udp.Port > highestPort {
		return netip.AddrPort{}
	}

	return netip.AddrPortFrom(addrFromIP(udp.IP), uint16(udp.Port))
}
