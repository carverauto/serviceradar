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

package main

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"sync"
	"unicode/utf8"

	"github.com/carverauto/serviceradar/go/pkg/addon"
)

const (
	recordSchema         = "serviceradar.ncm_record.v1"
	defaultRawChunkBytes = 128 * 1024
	maxRawChunkBytes     = 160 * 1024
	maxTraceJSONBytes    = 32 * 1024
	maxTotalResultBytes  = 64 * 1024 * 1024
	spoolLimit           = 2048
	spoolReserveDigits   = 4 // len("2048")
)

var (
	errSpoolFull      = errors.New("spool_full")
	errResultTooLarge = errors.New("result_too_large")
	errEncodingFailed = errors.New("encoding_failed")
)

// Measure how the active JSON encoder escapes an invalid UTF-8 byte once per owner.
type traceSizer struct {
	invalidUTF8JSONBytes int
}

func newTraceSizer() traceSizer {
	b, err := json.Marshal("\xff")
	if err != nil {
		panic(err)
	}
	return traceSizer{invalidUTF8JSONBytes: len(b) - 2}
}

type relayChunk struct {
	IncludesImplicitDefaults bool            `json:"includes_implicit_defaults,omitempty"`
	YANGModels               []yangModelInfo `json:"yang_models,omitempty"`
	SupportedEncodings       []string        `json:"supported_encodings,omitempty"`
	ScopePaths               []gnmiScopePath `json:"scope_paths,omitempty"`
	Schema                   string          `json:"schema"`
	ReturnID                 string          `json:"return_id,omitempty"`
	Operation                string          `json:"operation"`
	DeviceUID                string          `json:"device_uid"`
	ConfigKind               string          `json:"config_kind"`
	VendorSyntax             string          `json:"vendor_syntax"`
	Status                   string          `json:"status"`
	Error                    string          `json:"error,omitempty"`
	HostKeySHA256            string          `json:"host_key_sha256,omitempty"`
	TraceRedacted            string          `json:"trace_redacted,omitempty"`
	TransportUsed            string          `json:"transport_used,omitempty"`
	ConfigFormat             string          `json:"config_format,omitempty"`
	GNMIVersion              string          `json:"gnmi_version,omitempty"`
	CapabilitiesJSON         string          `json:"capabilities_json,omitempty"`
	TotalSHA256              string          `json:"total_sha256"`
	DataB64                  string          `json:"data_b64"`
	ChunkIndex               int             `json:"chunk_index"`
	TotalChunks              int             `json:"total_chunks"`
	TotalBytes               int             `json:"total_bytes"`
}

type relayChunkHeader struct {
	YANGModels               []yangModelInfo `json:"yang_models,omitempty"`
	SupportedEncodings       []string        `json:"supported_encodings,omitempty"`
	ScopePaths               []gnmiScopePath `json:"scope_paths,omitempty"`
	Schema                   string          `json:"schema"`
	ReturnID                 string          `json:"return_id,omitempty"`
	Operation                string          `json:"operation"`
	DeviceUID                string          `json:"device_uid"`
	ConfigKind               string          `json:"config_kind"`
	VendorSyntax             string          `json:"vendor_syntax"`
	Status                   string          `json:"status"`
	Error                    string          `json:"error,omitempty"`
	HostKeySHA256            string          `json:"host_key_sha256,omitempty"`
	TransportUsed            string          `json:"transport_used,omitempty"`
	ConfigFormat             string          `json:"config_format,omitempty"`
	GNMIVersion              string          `json:"gnmi_version,omitempty"`
	TotalSHA256              string          `json:"total_sha256"`
	TotalBytes               int             `json:"total_bytes"`
	IncludesImplicitDefaults bool            `json:"includes_implicit_defaults,omitempty"`
}

type spoolEntry struct {
	frame     *addon.AddonRecordFrame
	onRelayed func(returnID string)
	returnID  string
	isFinal   bool
}

type spool struct {
	buffers    sync.Pool
	traceSizer traceSizer
	wake       chan struct{}
	spaceCh    chan struct{}
	onRelayed  func(returnID string)
	pending    []spoolEntry
	mu         sync.Mutex
	nextSeq    uint64
}

func newSpool(firstSeq uint64, onRelayed func(returnID string)) *spool {
	if firstSeq == 0 {
		firstSeq = 1
	}
	return &spool{
		buffers:    sync.Pool{New: func() any { return new([maxRawChunkBytes]byte) }},
		traceSizer: newTraceSizer(),
		nextSeq:    firstSeq,
		wake:       make(chan struct{}),
		spaceCh:    make(chan struct{}),
		onRelayed:  onRelayed,
	}
}

func terminalFailureResult(res executionResult, errCode string) executionResult {
	return executionResult{
		ReturnID:      res.ReturnID,
		Operation:     res.Operation,
		DeviceUID:     res.DeviceUID,
		ConfigKind:    res.ConfigKind,
		VendorSyntax:  res.VendorSyntax,
		Status:        "failed",
		Error:         errCode,
		HostKeySHA256: res.HostKeySHA256,
		TransportUsed: res.TransportUsed,
		ConfigFormat:  res.ConfigFormat,
		Body:          "",
		TraceRedacted: "",
	}
}

func (sp *spool) sha256HexString(s string) string {
	h := sha256.New()
	bp := sp.buffers.Get().(*[maxRawChunkBytes]byte)
	for off := 0; off < len(s); {
		n := copy(bp[:], s[off:])
		_, _ = h.Write(bp[:n])
		off += n
	}
	sp.buffers.Put(bp)
	var sum [sha256.Size]byte
	return hex.EncodeToString(h.Sum(sum[:0]))
}

// fitTraceForJSON returns the longest UTF-8-aligned suffix of trace whose
// encoding/json representation (with default escapeHTML=true) fits within
// maxJSONBytes, scanning backwards in O(min(len(trace), maxJSONBytes)) with
// zero allocations.
func (s traceSizer) fitTraceForJSON(trace string, maxJSONBytes int) string {
	if trace == "" || maxJSONBytes <= 2 {
		return ""
	}
	budget := maxJSONBytes - 2
	cost := 0
	i := len(trace)
	for i > 0 {
		r, size := utf8.DecodeLastRuneInString(trace[:i])
		var step int
		if r == utf8.RuneError && size == 1 {
			step = s.invalidUTF8JSONBytes
		} else {
			switch r {
			case '"', '\\', '\b', '\f', '\n', '\r', '\t':
				step = 2
			case '<', '>', '&', '\u2028', '\u2029':
				step = 6
			default:
				if r < 0x20 {
					step = 6
				} else {
					step = size
				}
			}
		}
		if cost+step > budget {
			return trace[i:]
		}
		cost += step
		i -= size
	}
	return trace
}

const (
	chunkIdxKey   = `,"chunk_index":`
	totalChunkKey = `,"total_chunks":`
	dataB64Key    = `,"data_b64":"`
	dataB64Close  = `"}`
	// Fixed JSON bytes excluding header, trace, digits, and base64 payload.
	chunkFixedJSONLen = len(chunkIdxKey) + len(totalChunkKey) + len(dataB64Key) + len(dataB64Close)
)

func (s *spool) buildChunkPayloads(res executionResult, body string, totalHash string, trace string, chunkSize int) ([][]byte, error) {
	hdr := relayChunkHeader{
		YANGModels:               res.YANGModels,
		SupportedEncodings:       res.SupportedEncodings,
		ScopePaths:               res.ScopePaths,
		Schema:                   recordSchema,
		ReturnID:                 res.ReturnID,
		Operation:                res.Operation,
		DeviceUID:                res.DeviceUID,
		ConfigKind:               res.ConfigKind,
		VendorSyntax:             res.VendorSyntax,
		Status:                   res.Status,
		Error:                    res.Error,
		HostKeySHA256:            res.HostKeySHA256,
		TransportUsed:            res.TransportUsed,
		ConfigFormat:             res.ConfigFormat,
		GNMIVersion:              res.GNMIVersion,
		TotalSHA256:              totalHash,
		TotalBytes:               len(body),
		IncludesImplicitDefaults: res.IncludesImplicitDefaults,
	}
	hdrBytes, err := json.Marshal(hdr)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", errEncodingFailed, err)
	}
	if len(hdrBytes) > addon.MaxAddonRecordPayloadBytes/2 && len(hdr.YANGModels) > 0 {
		hdr.YANGModels = nil
		hdrBytes, err = json.Marshal(hdr)
		if err != nil {
			return nil, fmt.Errorf("%w: %w", errEncodingFailed, err)
		}
	}
	// Strip trailing '}' so we append chunk_index, total_chunks, optional trace, and data_b64 directly.
	headerPrefix := hdrBytes[:len(hdrBytes)-1]

	var traceSuffix []byte
	if trace != "" {
		tb, err := json.Marshal(trace)
		if err != nil {
			return nil, fmt.Errorf("%w: %w", errEncodingFailed, err)
		}
		traceSuffix = make([]byte, 0, len(`,"trace_redacted":`)+len(tb))
		traceSuffix = append(traceSuffix, `,"trace_redacted":`...)
		traceSuffix = append(traceSuffix, tb...)
	}

	reserveFixed := len(headerPrefix) + chunkFixedJSONLen + 2*spoolReserveDigits
	if len(body) == 0 {
		useTrace := len(traceSuffix) > 0 && reserveFixed+len(traceSuffix) <= addon.MaxAddonRecordPayloadBytes
		if !useTrace && len(headerPrefix)+chunkFixedJSONLen+2 > addon.MaxAddonRecordPayloadBytes {
			return nil, errResultTooLarge
		}
		frame := encodeSingleChunkFrame(headerPrefix, traceSuffix, useTrace, 0, 1, nil)
		if len(frame) > addon.MaxAddonRecordPayloadBytes {
			return nil, errResultTooLarge
		}
		return [][]byte{frame}, nil
	}

	availN := addon.MaxAddonRecordPayloadBytes - reserveFixed
	if availN < 4 {
		return nil, errResultTooLarge
	}
	capN := min(chunkSize, (availN/4)*3)
	if capN <= 0 {
		return nil, errResultTooLarge
	}

	useTrace := len(traceSuffix) > 0
	cap0 := capN
	if useTrace {
		avail0 := availN - len(traceSuffix)
		maxRaw0 := (avail0 / 4) * 3
		if maxRaw0 <= 0 {
			useTrace = false
		} else {
			cap0 = min(chunkSize, maxRaw0)
		}
	}

	totalChunks := calcTotalChunks(len(body), cap0, capN)
	if useTrace && totalChunks > spoolLimit {
		useTrace = false
		cap0 = capN
		totalChunks = calcTotalChunks(len(body), cap0, capN)
	}
	if totalChunks > spoolLimit {
		return nil, errResultTooLarge
	}

	scratch := s.buffers.Get().(*[maxRawChunkBytes]byte)
	defer s.buffers.Put(scratch)

	payloads := make([][]byte, 0, totalChunks)
	offset := 0
	for idx := 0; idx < totalChunks; idx++ {
		limit := capN
		includeTrace := false
		if idx == 0 {
			limit = cap0
			includeTrace = useTrace
		}
		take := min(limit, len(body)-offset)
		n := copy(scratch[:take], body[offset:offset+take])
		frame := encodeSingleChunkFrame(headerPrefix, traceSuffix, includeTrace, idx, totalChunks, scratch[:n])
		if len(frame) > addon.MaxAddonRecordPayloadBytes {
			return nil, errResultTooLarge
		}
		payloads = append(payloads, frame)
		offset += n
	}
	return payloads, nil
}

func calcTotalChunks(totalLen, cap0, capN int) int {
	if totalLen <= cap0 {
		return 1
	}
	return 1 + (totalLen-cap0+capN-1)/capN
}

func encodeSingleChunkFrame(headerPrefix, traceSuffix []byte, includeTrace bool, idx, totalChunks int, piece []byte) []byte {
	var idxBuf [16]byte
	idxBytes := strconv.AppendInt(idxBuf[:0], int64(idx), 10)
	var totBuf [16]byte
	totBytes := strconv.AppendInt(totBuf[:0], int64(totalChunks), 10)

	b64Len := base64.StdEncoding.EncodedLen(len(piece))
	extra := len(headerPrefix) + chunkFixedJSONLen + len(idxBytes) + len(totBytes) + b64Len
	if includeTrace {
		extra += len(traceSuffix)
	}
	out := make([]byte, 0, extra)
	out = append(out, headerPrefix...)
	if includeTrace {
		out = append(out, traceSuffix...)
	}
	out = append(out, chunkIdxKey...)
	out = append(out, idxBytes...)
	out = append(out, totalChunkKey...)
	out = append(out, totBytes...)
	out = append(out, dataB64Key...)
	if b64Len > 0 {
		start := len(out)
		out = out[:start+b64Len]
		base64.StdEncoding.Encode(out[start:], piece)
	}
	out = append(out, dataB64Close...)
	return out
}

func (s *spool) prepareChunkPayloads(res executionResult, chunkSize int) ([][]byte, error) {
	if chunkSize <= 0 || chunkSize > maxRawChunkBytes {
		chunkSize = defaultRawChunkBytes
	}
	if len(res.Body) > maxTotalResultBytes {
		return nil, errResultTooLarge
	}
	totalHash := s.sha256HexString(res.Body)
	trace := s.traceSizer.fitTraceForJSON(res.TraceRedacted, maxTraceJSONBytes)
	return s.buildChunkPayloads(res, res.Body, totalHash, trace, chunkSize)
}

// enqueuePrepared appends pre-encoded frames atomically. When the spool is
// full it returns (spaceWaitCh, errSpoolFull) captured under s.mu so callers
// cannot miss an ack wakeup.
func (s *spool) enqueuePrepared(payloads [][]byte, returnID string, onRelayed func(string)) (<-chan struct{}, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.pending)+len(payloads) > spoolLimit {
		return s.spaceCh, errSpoolFull
	}
	for idx, payload := range payloads {
		s.pending = append(s.pending, spoolEntry{
			frame:     &addon.AddonRecordFrame{Seq: s.nextSeq, Payload: payload},
			returnID:  returnID,
			isFinal:   idx == len(payloads)-1,
			onRelayed: onRelayed,
		})
		s.nextSeq++
	}
	close(s.wake)
	s.wake = make(chan struct{})
	return nil, nil
}

func (s *spool) ack(watermark uint64) {
	type relayCompletion struct {
		cb       func(string)
		returnID string
	}
	s.mu.Lock()
	prevLen := len(s.pending)
	var completed []relayCompletion
	kept := s.pending[:0]
	for _, entry := range s.pending {
		if entry.frame.GetSeq() > watermark {
			kept = append(kept, entry)
		} else if entry.isFinal && entry.returnID != "" {
			cb := entry.onRelayed
			if cb == nil {
				cb = s.onRelayed
			}
			completed = append(completed, relayCompletion{returnID: entry.returnID, cb: cb})
		}
	}
	// Clear dead tail slots so acked AddonRecordFrame payloads are GC'd immediately.
	clear(s.pending[len(kept):])
	s.pending = kept
	if len(kept) < prevLen {
		close(s.spaceCh)
		s.spaceCh = make(chan struct{})
	}
	s.mu.Unlock()

	for _, item := range completed {
		if item.cb != nil {
			item.cb(item.returnID)
		}
	}
}

func (s *spool) after(sent uint64) ([]*addon.AddonRecordFrame, <-chan struct{}) {
	s.mu.Lock()
	defer s.mu.Unlock()
	start := sort.Search(len(s.pending), func(i int) bool {
		return s.pending[i].frame.GetSeq() > sent
	})
	if start >= len(s.pending) {
		return nil, s.wake
	}
	frames := make([]*addon.AddonRecordFrame, len(s.pending)-start)
	for i, entry := range s.pending[start:] {
		frames[i] = entry.frame
	}
	return frames, s.wake
}
