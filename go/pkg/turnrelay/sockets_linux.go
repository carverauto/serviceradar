//go:build linux

package turnrelay

import (
	"errors"
	"net"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

// Indexes into the array SO_MEMINFO returns, from linux/sock_diag.h.
const (
	memInfoReceiveBuffer = 1
	memInfoSendBuffer    = 3
	memInfoDrops         = 8
	memInfoLength        = 9
)

// memoryOf reads buffer sizes and receive drops of one socket. Unlike
// /proc/net/udp it needs no scan over all sockets, so a relay socket can be
// read once more when it closes.
func memoryOf(conn *net.UDPConn) (socketMemory, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return socketMemory{}, err
	}

	var (
		info  [memInfoLength]uint32
		errno syscall.Errno
	)

	size := uint32(unsafe.Sizeof(info))

	err = raw.Control(func(fd uintptr) {
		_, _, errno = unix.Syscall6(unix.SYS_GETSOCKOPT, fd, unix.SOL_SOCKET, unix.SO_MEMINFO,
			uintptr(unsafe.Pointer(&info)), uintptr(unsafe.Pointer(&size)), 0)
	})
	if errno != 0 {
		err = errors.Join(err, errno)
	}

	if err != nil {
		return socketMemory{}, err
	}

	// The kernel doubles a requested size to cover its own bookkeeping. Half of
	// it is comparable with the configured value.
	return socketMemory{
		receiveBuffer: int(info[memInfoReceiveBuffer] / 2),
		sendBuffer:    int(info[memInfoSendBuffer] / 2),
		drops:         uint64(info[memInfoDrops]),
	}, nil
}
