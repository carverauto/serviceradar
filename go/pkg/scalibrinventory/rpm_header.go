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

package scalibrinventory

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"

	"github.com/erikvarga/go-rpmdb/pkg/bdb"
	rpmdbi "github.com/erikvarga/go-rpmdb/pkg/db"
	"github.com/erikvarga/go-rpmdb/pkg/ndb"
	"github.com/erikvarga/go-rpmdb/pkg/sqlite3"
)

// Header tags of an installed rpm package. go-rpmdb does not read the packager,
// and reads the signing key only from the signature that covers the payload with
// fixed offsets, so the origin is read from the header itself.
const (
	rpmTagSigPGP    = 259
	rpmTagSigGPG    = 262
	rpmTagDSAHeader = 267
	rpmTagRSAHeader = 268
	rpmTagName      = 1000
	rpmTagVersion   = 1001
	rpmTagRelease   = 1002
	rpmTagVendor    = 1011
	rpmTagPackager  = 1015
	rpmTagArch      = 1022

	rpmTypeString     = 6
	rpmTypeBinary     = 7
	rpmTypeI18NString = 9

	rpmHeaderEntrySize = 16
	rpmHeaderMaxBytes  = 256 << 20
)

var (
	errRPMHeaderTruncated = errors.New("rpm header is truncated")
	errRPMHeaderRange     = errors.New("rpm header entry is outside the header")
)

// rpmHeader is what the origin of an installed rpm package is read from.
type rpmHeader struct {
	name       string
	version    string
	release    string
	arch       string
	vendor     string
	packager   string
	signingKey openPGPKey
}

// readRPMHeaders calls found with every package header of the rpm database at
// path, which is in any of the formats that rpm has used.
func readRPMHeaders(ctx context.Context, path string, found func(rpmHeader)) error {
	database, err := openRPMDatabase(path)
	if err != nil {
		return err
	}
	defer func() { _ = database.Close() }()

	readCtx, cancel := context.WithCancel(ctx)
	entries := database.Read(readCtx)
	// The reader sends until it is drained, also after the context ends.
	defer func() {
		cancel()
		for range entries {
		}
	}()

	for entry := range entries {
		if entry.Err != nil {
			return entry.Err
		}
		header, err := parseRPMHeader(entry.Value)
		if err != nil {
			return err
		}
		found(header)
	}

	return ctx.Err()
}

// openRPMDatabase opens the database as go-rpmdb does: SQLite, then NDB, then
// Berkeley DB.
func openRPMDatabase(path string) (rpmdbi.RpmDBInterface, error) {
	sqlite, err := sqlite3.Open(path)
	if err != nil && !errors.Is(err, sqlite3.ErrorInvalidSQLite3) {
		return nil, err
	}
	if sqlite != nil {
		return sqlite, nil
	}

	native, err := ndb.Open(path)
	if err != nil && !errors.Is(err, ndb.ErrorInvalidNDB) {
		return nil, err
	}
	if native != nil {
		return native, nil
	}

	return bdb.Open(path)
}

// parseRPMHeader reads the tags of the origin from a header blob: the number of
// index entries and the size of the data, both big-endian, then the entries
// (tag, type, offset, count), then the data the offsets point into.
func parseRPMHeader(blob []byte) (rpmHeader, error) {
	if len(blob) < 8 {
		return rpmHeader{}, errRPMHeaderTruncated
	}
	entries := int64(binary.BigEndian.Uint32(blob[0:4]))
	dataSize := int64(binary.BigEndian.Uint32(blob[4:8]))
	dataStart := 8 + entries*rpmHeaderEntrySize
	dataEnd := dataStart + dataSize
	if dataEnd > rpmHeaderMaxBytes || dataEnd > int64(len(blob)) {
		return rpmHeader{}, errRPMHeaderTruncated
	}
	data := blob[dataStart:dataEnd]

	var (
		header     rpmHeader
		signatures = map[uint32][]byte{}
	)
	for index := range entries {
		entry := blob[8+index*rpmHeaderEntrySize : 8+(index+1)*rpmHeaderEntrySize]
		tag := binary.BigEndian.Uint32(entry[0:4])
		kind := binary.BigEndian.Uint32(entry[4:8])
		// rpm stores the offset as a signed 32-bit number.
		offset := int64(int32(binary.BigEndian.Uint32(entry[8:12])))
		count := int64(binary.BigEndian.Uint32(entry[12:16]))

		target := rpmStringTarget(&header, tag)
		switch {
		case target != nil && (kind == rpmTypeString || kind == rpmTypeI18NString):
			value, err := rpmString(data, offset)
			if err != nil {
				return rpmHeader{}, fmt.Errorf("tag %d: %w", tag, err)
			}
			*target = value
		case isRPMSignatureTag(tag) && kind == rpmTypeBinary:
			if offset < 0 || count < 0 || offset+count > int64(len(data)) {
				return rpmHeader{}, fmt.Errorf("tag %d: %w", tag, errRPMHeaderRange)
			}
			signatures[tag] = data[offset : offset+count]
		}
	}

	// The header-only signatures first, then those over header and payload. They are
	// made with the same key.
	for _, tag := range []uint32{rpmTagRSAHeader, rpmTagDSAHeader, rpmTagSigPGP, rpmTagSigGPG} {
		if key := openPGPSigningKey(signatures[tag]); key.id != "" {
			header.signingKey = key
			break
		}
	}

	return header, nil
}

func rpmStringTarget(header *rpmHeader, tag uint32) *string {
	switch tag {
	case rpmTagName:
		return &header.name
	case rpmTagVersion:
		return &header.version
	case rpmTagRelease:
		return &header.release
	case rpmTagArch:
		return &header.arch
	case rpmTagVendor:
		return &header.vendor
	case rpmTagPackager:
		return &header.packager
	default:
		return nil
	}
}

func isRPMSignatureTag(tag uint32) bool {
	switch tag {
	case rpmTagSigPGP, rpmTagSigGPG, rpmTagDSAHeader, rpmTagRSAHeader:
		return true
	default:
		return false
	}
}

// rpmString returns the NUL-terminated string at offset. An I18N string holds one
// string per language; the first is the default.
func rpmString(data []byte, offset int64) (string, error) {
	if offset < 0 || offset >= int64(len(data)) {
		return "", errRPMHeaderRange
	}
	end := bytes.IndexByte(data[offset:], 0)
	if end < 0 {
		return "", errRPMHeaderRange
	}

	return string(data[offset : offset+int64(end)]), nil
}

// OpenPGP signature subpackets that name the signing key (RFC 9580 5.2.3.7).
const (
	openPGPSubpacketIssuerKeyID       = 16
	openPGPSubpacketIssuerFingerprint = 33
	openPGPTagSignature               = 2
)

// openPGPKey names the key that made a signature: its long key id as 16
// upper-case hex digits, and its full fingerprint in upper-case hex when the
// signature carries an issuer fingerprint.
type openPGPKey struct {
	id          string
	fingerprint string
}

// openPGPSigningKey returns the key that made an OpenPGP signature packet, or
// the zero key when the packet names none.
func openPGPSigningKey(packet []byte) openPGPKey {
	body, ok := openPGPSignatureBody(packet)
	if !ok || len(body) == 0 {
		return openPGPKey{}
	}

	switch version := body[0]; version {
	case 3:
		// version, hashed length 5, type, time (4), key id (8)
		if len(body) < 15 {
			return openPGPKey{}
		}
		return openPGPKey{id: upperHex(body[7:15])}
	case 4, 5, 6:
		return openPGPSubpacketKey(body, version)
	default:
		return openPGPKey{}
	}
}

func upperHex(value []byte) string {
	return strings.ToUpper(hex.EncodeToString(value))
}

// openPGPSignatureBody returns the body of a signature packet in the old or the
// new packet format.
func openPGPSignatureBody(packet []byte) ([]byte, bool) {
	if len(packet) < 2 || packet[0]&0x80 == 0 {
		return nil, false
	}

	var tag byte
	var rest []byte
	if packet[0]&0x40 != 0 {
		tag = packet[0] & 0x3f
		length, consumed, ok := openPGPLength(packet[1:])
		if !ok {
			return nil, false
		}
		rest = boundedBody(packet[1+consumed:], length)
	} else {
		tag = (packet[0] >> 2) & 0x0f
		sizes := map[byte]int{0: 1, 1: 2, 2: 4}
		size, known := sizes[packet[0]&0x03]
		if !known {
			// An indeterminate length runs to the end of the data.
			rest = packet[1:]
		} else {
			if len(packet) < 1+size {
				return nil, false
			}
			length := 0
			for _, b := range packet[1 : 1+size] {
				length = length<<8 | int(b)
			}
			rest = boundedBody(packet[1+size:], length)
		}
	}

	return rest, tag == openPGPTagSignature
}

func boundedBody(rest []byte, length int) []byte {
	if length < len(rest) {
		return rest[:length]
	}

	return rest
}

// openPGPLength decodes a new-format length or a subpacket length and returns it
// with the number of bytes it took.
func openPGPLength(data []byte) (length, consumed int, ok bool) {
	if len(data) == 0 {
		return 0, 0, false
	}
	switch first := int(data[0]); {
	case first < 192:
		return first, 1, true
	case first < 255:
		if len(data) < 2 {
			return 0, 0, false
		}
		return (first-192)<<8 + int(data[1]) + 192, 2, true
	default:
		if len(data) < 5 {
			return 0, 0, false
		}
		return int(binary.BigEndian.Uint32(data[1:5])), 5, true
	}
}

// openPGPSubpacketKey reads the issuer of a version 4, 5 or 6 signature from its
// hashed, then its unhashed subpackets. Version 6 counts the subpacket areas
// with 4 bytes instead of 2. Without an issuer key id subpacket, the key id is
// the one the issuer fingerprint gives: the last 8 bytes of a version 4
// fingerprint, the first 8 of a later one.
func openPGPSubpacketKey(body []byte, version byte) openPGPKey {
	countSize := 2
	if version == 6 {
		countSize = 4
	}

	var (
		key         openPGPKey
		fingerprint []byte
	)
	position := 4 // version, type, public key algorithm, hash algorithm
	for range 2 {
		if len(body) < position+countSize {
			break
		}
		size := 0
		for _, b := range body[position : position+countSize] {
			size = size<<8 | int(b)
		}
		position += countSize
		if size < 0 || len(body) < position+size {
			break
		}
		keyID, issuerFingerprint := openPGPSubpacketsIssuer(body[position : position+size])
		if key.id == "" {
			key.id = keyID
		}
		if fingerprint == nil {
			fingerprint = issuerFingerprint
		}
		position += size
	}

	switch {
	case len(fingerprint) == 21 && fingerprint[0] == 4:
		key.fingerprint = upperHex(fingerprint[1:])
		if key.id == "" {
			key.id = upperHex(fingerprint[13:21])
		}
	case len(fingerprint) == 33 && fingerprint[0] >= 5:
		key.fingerprint = upperHex(fingerprint[1:])
		if key.id == "" {
			key.id = upperHex(fingerprint[1:9])
		}
	}

	return key
}

// openPGPSubpacketsIssuer returns the issuer key id of a subpacket area in
// upper-case hex, and the value of its issuer fingerprint subpacket: the key
// version followed by the fingerprint.
func openPGPSubpacketsIssuer(area []byte) (keyID string, fingerprint []byte) {
	for len(area) > 0 {
		length, consumed, ok := openPGPLength(area)
		if !ok || length < 1 || len(area) < consumed+length {
			return keyID, fingerprint
		}
		subpacket := area[consumed : consumed+length]
		area = area[consumed+length:]

		value := subpacket[1:]
		switch subpacket[0] & 0x7f {
		case openPGPSubpacketIssuerKeyID:
			if len(value) == 8 {
				keyID = upperHex(value)
			}
		case openPGPSubpacketIssuerFingerprint:
			fingerprint = value
		}
	}

	return keyID, fingerprint
}
