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

package mapper

import (
	"encoding/hex"
	"errors"
	"net/netip"
	"strconv"
	"strings"

	"github.com/gosnmp/gosnmp"
)

const hexLowerDigits = "0123456789abcdef"

// cutOIDPrefix strips baseOID (with or without a leading ".") and the
// separating "." from oid with zero allocations.
func cutOIDPrefix(oid, baseOID string) (string, bool) {
	o := oid
	if len(o) > 0 && o[0] == '.' {
		o = o[1:]
	}
	b := baseOID
	if len(b) > 0 && b[0] == '.' {
		b = b[1:]
	}
	if len(o) <= len(b)+1 || o[len(b)] != '.' || !strings.HasPrefix(o, b) {
		return "", false
	}
	return o[len(b)+1:], true
}

// nextOIDUint parses the next decimal sub-identifier from s, returning the
// value, the remaining suffix after '.', and ok. Zero allocations.
func nextOIDUint(s string) (uint64, string, bool) {
	if s == "" {
		return 0, "", false
	}
	var val uint64
	i := 0
	for i < len(s) {
		c := s[i]
		if c == '.' {
			if i == 0 {
				return 0, "", false
			}
			return val, s[i+1:], true
		}
		if c < '0' || c > '9' {
			return 0, "", false
		}
		d := uint64(c - '0')
		if val > (^uint64(0)-d)/10 {
			return 0, "", false
		}
		val = val*10 + d
		i++
	}
	return val, "", true
}

// formatMAC6 formats a 6-byte MAC address as lowercase colon-delimited hex
// using a stack [17]byte buffer (no fmt.Sprintf, no post-hoc canonicalizeMAC).
func formatMAC6(b [6]byte) string {
	var buf [17]byte
	for i := 0; i < 6; i++ {
		off := i * 3
		buf[off] = hexLowerDigits[b[i]>>4]
		buf[off+1] = hexLowerDigits[b[i]&0x0f]
		if i < 5 {
			buf[off+2] = ':'
		}
	}
	return string(buf[:])
}

// canonicalizeMAC formats a MAC address as lowercase colon-delimited hex
// (aa:bb:cc:dd:ee:ff) so mapper, core, and SRQL agree on one representation.
func canonicalizeMAC(raw string) string {
	norm := NormalizeMAC(raw)
	if len(norm) != 12 {
		return ""
	}
	return norm[0:2] + ":" + norm[2:4] + ":" + norm[4:6] + ":" +
		norm[6:8] + ":" + norm[8:10] + ":" + norm[10:12]
}

func formatBridgeID(raw []byte) string {
	if len(raw) == 0 {
		return ""
	}
	if len(raw) == 8 {
		priority := int(raw[0])<<8 | int(raw[1])
		var mac [6]byte
		copy(mac[:], raw[2:8])
		return strconv.Itoa(priority) + ":" + formatMAC6(mac)
	}
	return strings.ToLower(hex.EncodeToString(raw))
}

// bridgeIDMatchesMAC compares bridgeID against an already-canonical lowercase
// colon-delimited MAC (aa:bb:cc:dd:ee:ff).
func bridgeIDMatchesMAC(bridgeID, canonBridgeMAC string) bool {
	if bridgeID == "" || canonBridgeMAC == "" {
		return false
	}
	if len(bridgeID) < len(canonBridgeMAC) {
		return false
	}
	tail := bridgeID[len(bridgeID)-len(canonBridgeMAC):]
	return strings.EqualFold(tail, canonBridgeMAC)
}

func deriveSTPPortRole(portState, designatedBridge, canonBridgeMAC string) string {
	if portState == snmpStateDisabled {
		return snmpStateDisabled
	}
	if designatedBridge == "" || canonBridgeMAC == "" {
		return snmpStateUnknown
	}
	if bridgeIDMatchesMAC(designatedBridge, canonBridgeMAC) {
		return "designated"
	}
	switch portState {
	case "forwarding", "learning", "listening":
		return "root"
	case "blocking":
		return "alternate"
	default:
		return snmpStateUnknown
	}
}

// walkPortBitmap invokes fn for each 1-indexed bridge port set in a Q-BRIDGE-MIB
// PortList OCTET STRING without allocating an intermediate slice.
func walkPortBitmap(raw []byte, fn func(port int32)) {
	for byteIdx, b := range raw {
		if b == 0 {
			continue
		}
		base := byteIdx * 8
		for bit := 0; bit < 8; bit++ {
			if (b & (0x80 >> bit)) != 0 {
				fn(safeInt32(base + bit + 1))
			}
		}
	}
}

// decodePortBitmap returns 1-indexed bridge port numbers set in a Q-BRIDGE-MIB
// PortList OCTET STRING (MSB of byte 0 is port 1).
func decodePortBitmap(raw []byte) []int32 {
	if len(raw) == 0 {
		return nil
	}
	ports := make([]int32, 0, len(raw)*2)
	walkPortBitmap(raw, func(port int32) {
		ports = append(ports, port)
	})
	return ports
}

func parseMAC6Bytes(s string) ([6]byte, string, bool) {
	var mac [6]byte
	rest := s
	for i := 0; i < 6; i++ {
		v, next, ok := nextOIDUint(rest)
		if !ok || v > 255 {
			return mac, "", false
		}
		mac[i] = byte(v)
		rest = next
	}
	return mac, rest, true
}

func macFromFDBOIDBytes(oidName, baseOID string) ([6]byte, bool) {
	rest, ok := cutOIDPrefix(oidName, baseOID)
	if !ok {
		return [6]byte{}, false
	}
	mac, _, ok := parseMAC6Bytes(rest)
	return mac, ok
}

func macFromDot1qFDBOIDBytes(oidName, baseOID string) ([6]byte, int32, bool) {
	rest, ok := cutOIDPrefix(oidName, baseOID)
	if !ok {
		return [6]byte{}, 0, false
	}
	vid, afterVID, ok := nextOIDUint(rest)
	if !ok || vid > 0x7fffffff {
		return [6]byte{}, 0, false
	}
	mac, tail, ok := parseMAC6Bytes(afterVID)
	if !ok || tail != "" {
		return [6]byte{}, 0, false
	}
	return mac, int32(vid), true
}

func parseIPv4OIDBytes(s string) ([4]byte, string, bool) {
	var buf [4]byte
	rest := s
	for i := 0; i < 4; i++ {
		v, next, ok := nextOIDUint(rest)
		if !ok || v > 255 {
			return buf, "", false
		}
		buf[i] = byte(v)
		rest = next
	}
	return buf, rest, true
}

func parseIPv6OIDBytes(s string) ([16]byte, string, bool) {
	var buf [16]byte
	rest := s
	for i := 0; i < 16; i++ {
		v, next, ok := nextOIDUint(rest)
		if !ok || v > 255 {
			return buf, "", false
		}
		buf[i] = byte(v)
		rest = next
	}
	return buf, rest, true
}

// parseIPToPhysicalEntry decodes IP-MIB::ipNetToPhysical* OID indices for both
// IPv4 (inetAddressType = 1) and IPv6 (inetAddressType = 2) without splitting strings.
func parseIPToPhysicalEntry(oidName, baseOID string) (int32, string, int, bool) {
	rest, ok := cutOIDPrefix(oidName, baseOID)
	if !ok {
		return 0, "", 0, false
	}
	ifIndexVal, afterIf, ok := nextOIDUint(rest)
	if !ok || ifIndexVal == 0 || ifIndexVal > 0x7fffffff {
		return 0, "", 0, false
	}
	addrType, afterType, ok := nextOIDUint(afterIf)
	if !ok {
		return 0, "", 0, false
	}
	switch addrType {
	case 1:
		if b, tail, ok := parseIPv4OIDBytes(afterType); ok && tail == "" {
			return int32(ifIndexVal), netip.AddrFrom4(b).String(), 4, true
		}
		l, afterLen, ok := nextOIDUint(afterType)
		if !ok || l != 4 {
			return 0, "", 0, false
		}
		b, _, ok := parseIPv4OIDBytes(afterLen)
		if !ok {
			return 0, "", 0, false
		}
		return int32(ifIndexVal), netip.AddrFrom4(b).String(), 4, true
	case 2:
		if b, tail, ok := parseIPv6OIDBytes(afterType); ok && tail == "" {
			return int32(ifIndexVal), netip.AddrFrom16(b).String(), 6, true
		}
		l, afterLen, ok := nextOIDUint(afterType)
		if !ok || l != 16 {
			return 0, "", 0, false
		}
		b, _, ok := parseIPv6OIDBytes(afterLen)
		if !ok {
			return 0, "", 0, false
		}
		return int32(ifIndexVal), netip.AddrFrom16(b).String(), 6, true
	default:
		return 0, "", 0, false
	}
}

func parseIPToMediaSuffixWithBase(oidName, baseOID string) (int32, string, bool) {
	rest, ok := cutOIDPrefix(oidName, baseOID)
	if !ok {
		return 0, "", false
	}
	ifIdx, afterIf, ok := nextOIDUint(rest)
	if !ok || ifIdx == 0 || ifIdx > 0x7fffffff {
		return 0, "", false
	}
	b, _, ok := parseIPv4OIDBytes(afterIf)
	if !ok {
		return 0, "", false
	}
	return int32(ifIdx), netip.AddrFrom4(b).String(), true
}

// parseIfStackOID extracts (higherIfIndex, lowerIfIndex) from an
// IF-MIB::ifStackStatus.<higher>.<lower> OID.
func parseIfStackOID(oid string) (int32, int32, bool) {
	rest, ok := cutOIDPrefix(oid, oidIfStackStatus)
	if !ok {
		return 0, 0, false
	}
	higher, afterHigher, ok := nextOIDUint(rest)
	if !ok || higher == 0 || higher > 0x7fffffff {
		return 0, 0, false
	}
	lower, _, ok := nextOIDUint(afterHigher)
	if !ok || lower == 0 || lower > 0x7fffffff {
		return 0, 0, false
	}
	return int32(higher), int32(lower), true
}

func parseDot3adAggPortOID(oid string) (int32, bool) {
	return parseDot3adPortIndexFromBase(oid, oidDot3adAggPortSelectedAgg)
}

func parseDot3adPortIndexFromBase(oid, base string) (int32, bool) {
	rest, ok := cutOIDPrefix(oid, base)
	if !ok {
		return 0, false
	}
	ifIdx, _, ok := nextOIDUint(rest)
	if !ok || ifIdx == 0 || ifIdx > 0x7fffffff {
		return 0, false
	}
	return int32(ifIdx), true
}

func pduToInt32(pdu gosnmp.SnmpPDU) (int32, bool) {
	switch v := pdu.Value.(type) {
	case int:
		return safeInt32(v), true
	case int32:
		return v, true
	case int64:
		return int32(v), true
	case uint:
		return safeInt32(int(v)), true
	case uint32:
		return int32(v), true
	case uint64:
		return int32(v), true
	default:
		return 0, false
	}
}

func boundedBulkWalk(client *gosnmp.GoSNMP, rootOID string, fn func(gosnmp.SnmpPDU) error) (bool, error) {
	err := client.BulkWalk(rootOID, fn)
	if errors.Is(err, errWalkCapReached) {
		return true, nil
	}
	return false, err
}

func boundedCollectPDUs(client *gosnmp.GoSNMP, rootOID string, maxEntries int) ([]gosnmp.SnmpPDU, bool, error) {
	pdus := make([]gosnmp.SnmpPDU, 0)
	truncated, err := boundedBulkWalk(client, rootOID, func(pdu gosnmp.SnmpPDU) error {
		if maxEntries > 0 && len(pdus) >= maxEntries {
			return errWalkCapReached
		}
		pdus = append(pdus, pdu)
		return nil
	})
	return pdus, truncated, err
}
