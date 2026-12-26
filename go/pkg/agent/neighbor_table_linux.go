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
	"encoding/binary"
	"errors"
	"fmt"
	"net/netip"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const (
	// neighborLearnedStates are the states of an entry whose MAC came from ARP.
	// STALE, DELAY and PROBE are included because confirmedAt decides whether the
	// entry is recent enough.
	neighborLearnedStates = unix.NUD_REACHABLE | unix.NUD_STALE | unix.NUD_DELAY | unix.NUD_PROBE
	// neighborConfiguredStates are entries an administrator or a driver set. They
	// can contradict a learned MAC but are not proof of one.
	neighborConfiguredStates = unix.NUD_PERMANENT | unix.NUD_NOARP

	// neighborClockTick is the unit of struct nda_cacheinfo ages: USER_HZ is 100 on
	// every Linux port Go supports.
	neighborClockTick = 10 * time.Millisecond

	// neighborAttrTypeMask drops the NLA_F_* flag bits from an attribute type.
	neighborAttrTypeMask = 0x3fff
)

var errNeighborDump = errors.New("malformed neighbor table dump")

// readKernelNeighbors dumps the kernel's IPv4 neighbor table over netlink, which
// needs no privilege. /proc/net/arp is not used because it shows neither an entry's
// state nor when it was confirmed.
func readKernelNeighbors(now time.Time) (neighborTable, error) {
	dump, err := syscall.NetlinkRIB(unix.RTM_GETNEIGH, unix.AF_INET)
	if err != nil {
		return nil, fmt.Errorf("dump neighbor table: %w", err)
	}
	return parseNeighborDump(dump, now)
}

// parseNeighborDump reads the RTM_NEWNEIGH messages of a dump taken at now.
func parseNeighborDump(dump []byte, now time.Time) (neighborTable, error) {
	messages, err := syscall.ParseNetlinkMessage(dump)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", errNeighborDump, err)
	}

	table := make(neighborTable, len(messages))
	for i := range messages {
		if messages[i].Header.Type != unix.RTM_NEWNEIGH {
			continue
		}
		if err := table.addMessage(messages[i].Data, now); err != nil {
			return nil, err
		}
	}
	return table, nil
}

// addMessage adds one entry: a struct ndmsg followed by its attributes.
func (t neighborTable) addMessage(data []byte, now time.Time) error {
	if len(data) < unix.SizeofNdMsg {
		return fmt.Errorf("%w: %d byte entry", errNeighborDump, len(data))
	}
	state := binary.NativeEndian.Uint16(data[8:10])
	if state&(neighborLearnedStates|neighborConfiguredStates) == 0 {
		// Incomplete and failed entries hold no MAC that answers.
		return nil
	}

	var (
		addr        netip.Addr
		mac         neighborMAC
		confirmedAt time.Time
	)
	for attrs := data[unix.SizeofNdMsg:]; len(attrs) >= unix.SizeofRtAttr; {
		size := int(binary.NativeEndian.Uint16(attrs[0:2]))
		if size < unix.SizeofRtAttr || size > len(attrs) {
			return fmt.Errorf("%w: attribute length %d", errNeighborDump, size)
		}
		value := attrs[unix.SizeofRtAttr:size]
		switch binary.NativeEndian.Uint16(attrs[2:4]) & neighborAttrTypeMask {
		case unix.NDA_DST:
			addr, _ = netip.AddrFromSlice(value)
		case unix.NDA_LLADDR:
			if len(value) == len(mac) {
				copy(mac[:], value)
			}
		case unix.NDA_CACHEINFO:
			// ndm_confirmed is the first field of struct nda_cacheinfo.
			if state&neighborLearnedStates != 0 && len(value) >= 4 {
				age := time.Duration(binary.NativeEndian.Uint32(value)) * neighborClockTick
				confirmedAt = now.Add(-age)
			}
		}
		attrs = attrs[min((size+unix.RTA_ALIGNTO-1)&^(unix.RTA_ALIGNTO-1), len(attrs)):]
	}

	if addr.Is4() && mac.usable() {
		t.add(addr, mac, confirmedAt)
	}
	return nil
}

// add records mac for addr. The same address can be in the table once per interface.
func (t neighborTable) add(addr netip.Addr, mac neighborMAC, confirmedAt time.Time) {
	entry, seen := t[addr]
	switch {
	case !seen:
		entry = neighborEntry{mac: mac, confirmedAt: confirmedAt}
	case entry.mac != mac:
		entry.ambiguous = true
	case confirmedAt.After(entry.confirmedAt):
		entry.confirmedAt = confirmedAt
	}
	t[addr] = entry
}
