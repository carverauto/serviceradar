package turnclient

import (
	"encoding/binary"
	"net/netip"
	"time"

	"github.com/pion/stun/v4"
)

const (
	familyIPv4  = 1
	familyIPv6  = 2
	magicCookie = 0x2112A442
)

type rawAttribute struct {
	kind  stun.AttrType
	value []byte
}

func (a rawAttribute) AddTo(m *stun.Message) error {
	m.Add(a.kind, a.value)
	return nil
}

type uint32Attribute struct {
	kind  stun.AttrType
	value uint32
}

func (a uint32Attribute) AddTo(m *stun.Message) error {
	m.Add(a.kind, binary.BigEndian.AppendUint32(nil, a.value))
	return nil
}

// RequestedTransport is the REQUESTED-TRANSPORT attribute.
func RequestedTransport(protocol uint8) stun.Setter {
	return uint32Attribute{stun.AttrRequestedTransport, uint32(protocol) << 24}
}

// Lifetime is the LIFETIME attribute.
func Lifetime(d time.Duration) stun.Setter {
	return uint32Attribute{stun.AttrLifetime, uint32(d / time.Second)}
}

// EvenPort is the EVEN-PORT attribute, which also reserves the next port.
func EvenPort() stun.Setter {
	return rawAttribute{stun.AttrEvenPort, []byte{0x80}}
}

// PeerAddress is the XOR-PEER-ADDRESS attribute. An IPv4-mapped IPv6 address
// stays one on the wire, which the library's own encoder would undo.
func PeerAddress(peer netip.AddrPort) stun.Setter { return peerAddress(peer) }

type peerAddress netip.AddrPort

func (a peerAddress) AddTo(m *stun.Message) error {
	peer := netip.AddrPort(a)

	family := byte(familyIPv6)
	if peer.Addr().Is4() {
		family = familyIPv4
	}

	mask := binary.BigEndian.AppendUint32(nil, magicCookie)
	mask = append(mask, m.TransactionID[:]...)

	address := peer.Addr().AsSlice()
	for i := range address {
		address[i] ^= mask[i]
	}

	value := binary.BigEndian.AppendUint16([]byte{0, family}, peer.Port()^magicCookie>>16)
	m.Add(stun.AttrXORPeerAddress, append(value, address...))

	return nil
}
