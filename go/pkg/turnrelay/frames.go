package turnrelay

import (
	"bufio"
	"encoding/binary"
	"errors"
	"io"
	"net"

	"github.com/pion/stun/v4"
)

const (
	// maxFrameBytes is the largest message a client may send, over any
	// transport.
	maxFrameBytes = 1600
	// maxNonceBytes is the longest nonce this relay issues: 16 bytes in base 36.
	maxNonceBytes = 25

	stunHeaderBytes    = 20
	channelHeaderBytes = 4
	attributeHeader    = 4
	cookieEnd          = 8
	magicCookie        = 0x2112A442
	paddingMask        = 3
	streamBufferBytes  = 2048

	// noOperation is a STUN Binding indication, which has no effect and no
	// answer.
	noOperation = "\x00\x11\x00\x00\x21\x12\xa4\x42" + "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
	// smallestFrame is the shortest message a Read returns.
	smallestFrame = 9
)

var (
	errFrameTooLarge = errors.New("frame is larger than 1600 bytes")
	errInvalidFrame  = errors.New("neither a STUN message nor ChannelData")
)

// framedConn is a client's TCP or TLS stream. Each Read returns one complete
// frame, and any error ends the connection. With TLS, the first
// Read does the handshake, so a slow client holds up nobody else.
type framedConn struct {
	net.Conn

	stream *bufio.Reader
}

func newFramedConn(conn net.Conn) *framedConn {
	return &framedConn{Conn: conn, stream: bufio.NewReaderSize(conn, streamBufferBytes)}
}

func (c *framedConn) Read(p []byte) (int, error) {
	if len(p) < maxFrameBytes {
		return 0, io.ErrShortBuffer
	}

	for {
		size, err := c.frameSize()
		if err != nil {
			return 0, err
		}

		if _, err := io.ReadFull(c.stream, p[:size]); err != nil {
			return 0, err
		}

		if hasOversizedNonce(p[:size]) {
			continue
		}

		// Shorter ChannelData is filled up to smallestFrame, so that it is
		// relayed at once. Browsers send none that short.
		if size < smallestFrame {
			size += copy(p[size:], noOperation)
		}

		return size, nil
	}
}

// frameSize waits for the next frame's header and returns the size of the
// frame with its padding.
func (c *framedConn) frameSize() (int, error) {
	header, err := c.stream.Peek(channelHeaderBytes)
	if err != nil {
		return 0, err
	}

	size := int(binary.BigEndian.Uint16(header[2:]))
	channelData := isChannelData(header)

	switch {
	case channelData:
		size = channelHeaderBytes + padded(size)
	case header[0]>>6 == 0:
		size += stunHeaderBytes
	default:
		return 0, errInvalidFrame
	}

	if size > maxFrameBytes {
		return 0, errFrameTooLarge
	}

	if size < cookieEnd {
		return size, nil
	}

	if header, err = c.stream.Peek(cookieEnd); err != nil {
		return 0, err
	}

	// STUN has the cookie and ChannelData does not. No WebRTC payload starts
	// with it.
	if hasCookie := binary.BigEndian.Uint32(header[4:]) == magicCookie; hasCookie == channelData {
		return 0, errInvalidFrame
	}

	return size, nil
}

// isChannelData tells media from STUN by the first two bits.
func isChannelData(message []byte) bool { return len(message) > 0 && message[0]>>6 == 1 }

func padded(length int) int { return (length + paddingMask) &^ paddingMask }

// hasOversizedNonce reports a STUN message with a nonce this relay cannot have
// issued. It does not judge malformed messages.
func hasOversizedNonce(message []byte) bool {
	if isChannelData(message) || len(message) < stunHeaderBytes {
		return false
	}

	attributes := message[stunHeaderBytes:]
	attributes = attributes[:min(len(attributes), int(binary.BigEndian.Uint16(message[2:])))]

	for len(attributes) >= attributeHeader {
		length := int(binary.BigEndian.Uint16(attributes[2:]))
		if stun.AttrType(binary.BigEndian.Uint16(attributes)) == stun.AttrNonce && length > maxNonceBytes {
			return true
		}

		next := attributeHeader + padded(length)
		if next > len(attributes) {
			return false
		}

		attributes = attributes[next:]
	}

	return false
}
