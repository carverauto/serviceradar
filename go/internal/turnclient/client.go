// Package turnclient is a small raw TURN client for the relay's tests and its
// benchmark. Unlike a real client it sends exactly what it is told, including
// requests a correct server must refuse.
package turnclient

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"time"

	"github.com/pion/stun/v4"
)

// Transport protocol numbers for Allocate.
const (
	ProtocolTCP = 6
	ProtocolUDP = 17
)

const (
	channelHeader  = 4
	channelPadding = 4
	maxDatagram    = 2048
	responseQueue  = 16
	staleNonce     = 438
	unauthorized   = 401
)

var (
	errUnexpectedSuccess = errors.New("unauthenticated allocate succeeded")
	errStopped           = errors.New("connection to the TURN server ended")
)

// ResponseError is a STUN error response.
type ResponseError struct {
	Code int
}

func (e *ResponseError) Error() string { return fmt.Sprintf("TURN error %d", e.Code) }

// Config describes one client.
type Config struct {
	// Username and Password are a TURN REST credential.
	Username, Password string
	// Retransmit repeats an unanswered request. Zero sends once.
	Retransmit time.Duration
	// OnData receives every relayed payload. It must not keep the slice.
	OnData func(payload []byte)
}

// Client is one TURN client on one connection. Requests must not overlap.
type Client struct {
	config       Config
	conn         net.PacketConn
	server       net.Addr
	realm, nonce string
	responses    chan *stun.Message
	stopped      chan struct{}
}

// New starts reading from conn. Wrap a TCP or TLS connection with
// turn.NewSTUNConn.
func New(conn net.PacketConn, server net.Addr, config Config) *Client {
	c := &Client{
		config: config, conn: conn, server: server,
		responses: make(chan *stun.Message, responseQueue), stopped: make(chan struct{}),
	}

	go c.read()

	return c
}

// Close ends the connection without releasing the allocation.
func (c *Client) Close() error { return c.conn.Close() }

// LocalAddr is the address the client sends from.
func (c *Client) LocalAddr() net.Addr { return c.conn.LocalAddr() }

func (c *Client) read() {
	defer close(c.stopped)

	buffer := make([]byte, maxDatagram)

	for {
		n, _, err := c.conn.ReadFrom(buffer)
		if err != nil {
			return
		}

		if n >= channelHeader && buffer[0]>>6 == 1 {
			length := int(binary.BigEndian.Uint16(buffer[2:channelHeader]))
			c.deliver(buffer[channelHeader:min(n, channelHeader+length)])

			continue
		}

		message := &stun.Message{Raw: append([]byte(nil), buffer[:n]...)}
		if message.Decode() != nil {
			continue
		}

		if message.Type.Class == stun.ClassIndication {
			if data, err := message.Get(stun.AttrData); err == nil {
				c.deliver(data)
			}

			continue
		}

		select {
		case c.responses <- message:
		default: // a late answer to a repeated request
		}
	}
}

func (c *Client) deliver(payload []byte) {
	if c.config.OnData != nil {
		c.config.OnData(payload)
	}
}

// Do sends one request and waits for its answer. It signs the request once the
// server has given a nonce.
func (c *Client) Do(ctx context.Context, method stun.Method, attributes ...stun.Setter) (*stun.Message, error) {
	answer, err := c.exchange(ctx, method, attributes)

	var refused *ResponseError
	if errors.As(err, &refused) && refused.Code == staleNonce {
		c.learnNonce(answer)
		return c.exchange(ctx, method, attributes)
	}

	return answer, err
}

func (c *Client) learnNonce(answer *stun.Message) {
	var (
		realm stun.Realm
		nonce stun.Nonce
	)

	if realm.GetFrom(answer) == nil && nonce.GetFrom(answer) == nil {
		c.realm, c.nonce = realm.String(), nonce.String()
	}
}

func (c *Client) exchange(
	ctx context.Context, method stun.Method, attributes []stun.Setter,
) (*stun.Message, error) {
	setters := append([]stun.Setter{stun.TransactionID, stun.NewType(method, stun.ClassRequest)}, attributes...)
	if c.nonce != "" {
		setters = append(setters, stun.NewUsername(c.config.Username), stun.NewRealm(c.realm), stun.NewNonce(c.nonce),
			stun.NewLongTermIntegrity(c.config.Username, c.realm, c.config.Password))
	}

	request, err := stun.Build(setters...)
	if err != nil {
		return nil, err
	}

	var retransmit <-chan time.Time

	if c.config.Retransmit > 0 {
		ticker := time.NewTicker(c.config.Retransmit)
		defer ticker.Stop()

		retransmit = ticker.C
	}

	for {
		if _, err := c.conn.WriteTo(request.Raw, c.server); err != nil {
			return nil, err
		}

		answer, err := c.await(ctx, request.TransactionID, retransmit)
		if answer != nil || err != nil {
			return answer, err
		}
	}
}

// await returns nil, nil when the request should be sent again.
func (c *Client) await(
	ctx context.Context, id [stun.TransactionIDSize]byte, retransmit <-chan time.Time,
) (*stun.Message, error) {
	for {
		select {
		case answer := <-c.responses:
			if answer.TransactionID != id {
				continue
			}

			if answer.Type.Class != stun.ClassErrorResponse {
				return answer, nil
			}

			var code stun.ErrorCodeAttribute
			if err := code.GetFrom(answer); err != nil {
				return answer, err
			}

			return answer, &ResponseError{Code: int(code.Code)}
		case <-retransmit:
			return nil, nil
		case <-c.stopped:
			return nil, errStopped
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
}

// Challenge fetches realm and nonce, which every signed request needs. It works
// once, because later requests are signed.
func (c *Client) Challenge(ctx context.Context) error {
	answer, err := c.Do(ctx, stun.MethodAllocate, RequestedTransport(ProtocolUDP))

	var refused *ResponseError
	if errors.As(err, &refused) && refused.Code == unauthorized {
		c.learnNonce(answer)
		return nil
	}

	if err == nil {
		return errUnexpectedSuccess
	}

	return err
}

// Allocate gets a UDP relay address, and first a nonce if there is none yet.
func (c *Client) Allocate(ctx context.Context, extra ...stun.Setter) (netip.AddrPort, error) {
	if c.nonce == "" {
		if err := c.Challenge(ctx); err != nil {
			return netip.AddrPort{}, err
		}
	}

	answer, err := c.Do(ctx, stun.MethodAllocate, append([]stun.Setter{RequestedTransport(ProtocolUDP)}, extra...)...)
	if err != nil {
		return netip.AddrPort{}, err
	}

	var relayed stun.XORMappedAddress
	if err := relayed.GetFromAs(answer, stun.AttrXORRelayedAddress); err != nil {
		return netip.AddrPort{}, err
	}

	addr, _ := netip.AddrFromSlice(relayed.IP)

	return netip.AddrPortFrom(addr.Unmap(), uint16(relayed.Port)), nil
}

// Permit asks for a permission.
func (c *Client) Permit(ctx context.Context, peer netip.AddrPort) error {
	_, err := c.Do(ctx, stun.MethodCreatePermission, PeerAddress(peer))
	return err
}

// Bind binds a channel to a peer.
func (c *Client) Bind(ctx context.Context, channel uint16, peer netip.AddrPort) error {
	_, err := c.Do(ctx, stun.MethodChannelBind,
		uint32Attribute{stun.AttrChannelNumber, uint32(channel) << 16}, PeerAddress(peer))

	return err
}

// Refresh changes the allocation's lifetime. Zero releases it.
func (c *Client) Refresh(ctx context.Context, lifetime time.Duration) error {
	_, err := c.Do(ctx, stun.MethodRefresh, Lifetime(lifetime))
	return err
}

// SendChannel sends payload over a bound channel. There is no answer.
func (c *Client) SendChannel(channel uint16, payload []byte) error {
	padded := (len(payload) + channelPadding - 1) / channelPadding * channelPadding
	frame := make([]byte, channelHeader+padded)
	binary.BigEndian.PutUint16(frame, channel)
	binary.BigEndian.PutUint16(frame[2:], uint16(len(payload)))
	copy(frame[channelHeader:], payload)

	_, err := c.conn.WriteTo(frame, c.server)

	return err
}

// SendIndication sends payload to any peer. There is no answer.
func (c *Client) SendIndication(peer netip.AddrPort, payload []byte) error {
	message, err := stun.Build(stun.TransactionID, stun.NewType(stun.MethodSend, stun.ClassIndication),
		PeerAddress(peer), rawAttribute{stun.AttrData, payload})
	if err != nil {
		return err
	}

	_, err = c.conn.WriteTo(message.Raw, c.server)

	return err
}
