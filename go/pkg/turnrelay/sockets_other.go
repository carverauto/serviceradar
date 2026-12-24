//go:build !linux

package turnrelay

import (
	"errors"
	"net"
)

// memoryOf has no counterpart outside Linux, where the relay runs.
func memoryOf(*net.UDPConn) (socketMemory, error) {
	return socketMemory{}, errors.ErrUnsupported
}
