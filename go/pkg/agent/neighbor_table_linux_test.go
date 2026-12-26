//go:build linux

/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package agent

import (
	"bytes"
	"encoding/binary"
	"net/netip"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"golang.org/x/sys/unix"
)

// neighborMessage encodes one RTM_NEWNEIGH message as the kernel dumps it. A nil
// mac leaves the attribute out, as the kernel does for an unresolved entry.
func neighborMessage(ifindex uint32, state uint16, addr string, mac []byte, confirmedAge time.Duration) []byte {
	body := make([]byte, unix.SizeofNdMsg)
	body[0] = unix.AF_INET
	binary.NativeEndian.PutUint32(body[4:8], ifindex)
	binary.NativeEndian.PutUint16(body[8:10], state)

	attr := func(kind uint16, value []byte) {
		head := make([]byte, unix.SizeofRtAttr)
		binary.NativeEndian.PutUint16(head[0:2], uint16(unix.SizeofRtAttr+len(value)))
		binary.NativeEndian.PutUint16(head[2:4], kind)
		body = append(append(body, head...), value...)
		for len(body)%unix.RTA_ALIGNTO != 0 {
			body = append(body, 0)
		}
	}
	attr(unix.NDA_DST, netip.MustParseAddr(addr).AsSlice())
	if mac != nil {
		attr(unix.NDA_LLADDR, mac)
	}
	// struct nda_cacheinfo: confirmed, used, updated, refcnt; ages in 1/100 s.
	cache := make([]byte, 16)
	binary.NativeEndian.PutUint32(cache[0:4], uint32(confirmedAge/(10*time.Millisecond)))
	attr(unix.NDA_CACHEINFO, cache)

	message := make([]byte, unix.SizeofNlMsghdr, unix.SizeofNlMsghdr+len(body))
	binary.NativeEndian.PutUint32(message[0:4], uint32(unix.SizeofNlMsghdr+len(body)))
	binary.NativeEndian.PutUint16(message[4:6], unix.RTM_NEWNEIGH)
	return append(message, body...)
}

func TestParseNeighborDumpKeepsOnlyEntriesWithAUsableMAC(t *testing.T) {
	now := time.Unix(1_781_222_400, 0)
	first, second := testNeighborMAC(0x01), testNeighborMAC(0x02)
	zero := neighborMAC{}
	broadcast := neighborMAC{0xff, 0xff, 0xff, 0xff, 0xff, 0xff}
	multicast := neighborMAC{0x01, 0x00, 0x5e, 0x00, 0x53, 0x01}

	dump := bytes.Join([][]byte{
		neighborMessage(2, unix.NUD_REACHABLE, "192.0.2.1", first[:], 5*time.Second),
		neighborMessage(2, unix.NUD_STALE, "192.0.2.2", first[:], time.Hour),
		neighborMessage(2, unix.NUD_INCOMPLETE, "192.0.2.3", nil, 0),
		neighborMessage(2, unix.NUD_INCOMPLETE, "192.0.2.4", first[:], 0),
		neighborMessage(2, unix.NUD_FAILED, "192.0.2.5", first[:], 0),
		neighborMessage(2, unix.NUD_REACHABLE, "192.0.2.6", zero[:], 0),
		neighborMessage(2, unix.NUD_REACHABLE, "192.0.2.7", broadcast[:], 0),
		neighborMessage(2, unix.NUD_REACHABLE, "192.0.2.8", multicast[:], 0),
		// Set by an administrator: never confirmed by ARP.
		neighborMessage(2, unix.NUD_PERMANENT, "192.0.2.9", first[:], 0),
		// One address on two interfaces, with different MACs and with the same one.
		neighborMessage(2, unix.NUD_REACHABLE, "192.0.2.10", first[:], time.Second),
		neighborMessage(3, unix.NUD_STALE, "192.0.2.10", second[:], time.Hour),
		neighborMessage(2, unix.NUD_STALE, "192.0.2.11", second[:], time.Hour),
		neighborMessage(3, unix.NUD_REACHABLE, "192.0.2.11", second[:], time.Second),
	}, nil)

	table, err := parseNeighborDump(dump, now)
	require.NoError(t, err)
	require.Equal(t, neighborTable{
		netip.MustParseAddr("192.0.2.1"):  {mac: first, confirmedAt: now.Add(-5 * time.Second)},
		netip.MustParseAddr("192.0.2.2"):  {mac: first, confirmedAt: now.Add(-time.Hour)},
		netip.MustParseAddr("192.0.2.9"):  {mac: first},
		netip.MustParseAddr("192.0.2.10"): {mac: first, confirmedAt: now.Add(-time.Second), ambiguous: true},
		netip.MustParseAddr("192.0.2.11"): {mac: second, confirmedAt: now.Add(-time.Second)},
	}, table)
}

func TestParseNeighborDumpRefusesAMalformedAttribute(t *testing.T) {
	mac := testNeighborMAC(0x01)
	dump := neighborMessage(2, unix.NUD_REACHABLE, "192.0.2.1", mac[:], 0)
	// The first attribute claims more bytes than the message holds.
	binary.NativeEndian.PutUint16(dump[unix.SizeofNlMsghdr+unix.SizeofNdMsg:], 0xffff)

	_, err := parseNeighborDump(dump, time.Now())
	require.ErrorIs(t, err, errNeighborDump)
}

// The kernel accepts the dump request without privileges, whatever the table holds.
func TestReadKernelNeighborsIsAcceptedByTheKernel(t *testing.T) {
	_, err := readKernelNeighbors(time.Now())
	require.NoError(t, err)
}
