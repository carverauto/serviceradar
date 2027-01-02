/*
 * Copyright 2025 Carver Automation Corporation.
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
	"bytes"
	"encoding/base64"
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"
)

func formatMACAddress(mac []byte) string {
	if len(mac) != defaultByteLength {
		return ""
	}

	return fmt.Sprintf("%02x:%02x:%02x:%02x:%02x:%02x",
		mac[0], mac[1], mac[2], mac[3], mac[4], mac[5])
}

func usableMACFromPDUValue(value interface{}) string {
	bytes, ok := value.([]byte)
	if !ok {
		return ""
	}

	formatted := formatMACAddress(bytes)
	if !usableHardwareMAC(formatted) {
		return ""
	}

	return formatted
}

const (
	defaultByteLength = 6
	lldpBinaryIDTag   = "base64:"
)

// Preserve the legacy six-byte MAC fallback for agents omitting subtypes.
// An explicit interface name or locally assigned ID always stays literal.
func formatLLDPID(raw string, subtype, macSubtype int32) (id string, literal bool) {
	mayBeMAC := subtype == macSubtype || subtype == 0
	if len(raw) == defaultByteLength && mayBeMAC {
		return formatMACAddress([]byte(raw)), false
	}
	published := raw
	if mayBeMAC {
		published = strings.TrimSpace(raw)
	}
	if !utf8.ValidString(raw) || strings.ContainsRune(raw, 0) || strings.HasPrefix(published, lldpBinaryIDTag) {
		return lldpBinaryIDTag + base64.StdEncoding.EncodeToString([]byte(raw)), true
	}
	return raw, !mayBeMAC
}

func formatCDPOctetString(raw []byte) string {
	if len(raw) == 0 {
		return ""
	}

	trimmed := bytes.TrimRight(raw, "\x00")
	if len(trimmed) == 0 {
		return ""
	}

	if isPrintableUTF8(trimmed) {
		return strings.TrimSpace(string(trimmed))
	}

	if len(raw) == defaultByteLength {
		return formatMACAddress(raw)
	}

	return formatColonHex(raw)
}

func isPrintableUTF8(raw []byte) bool {
	if !utf8.Valid(raw) {
		return false
	}

	for _, r := range string(raw) {
		if !unicode.IsPrint(r) {
			return false
		}
	}

	return true
}

func formatColonHex(raw []byte) string {
	if len(raw) == 0 {
		return ""
	}

	parts := make([]string, len(raw))
	for i, b := range raw {
		parts[i] = fmt.Sprintf("%02x", b)
	}

	return strings.Join(parts, ":")
}
