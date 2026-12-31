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
)

var (
	errSpoolFull      = errors.New("spool_full")
	errResultTooLarge = errors.New("result_too_large")
	errEncodingFailed = errors.New("encoding_failed")
)

type relayChunk struct {
	Schema        string `json:"schema"`
	ReturnID      string `json:"return_id,omitempty"`
	Operation     string `json:"operation"`
	DeviceUID     string `json:"device_uid"`
	ConfigKind    string `json:"config_kind"`
	VendorSyntax  string `json:"vendor_syntax"`
	Status        string `json:"status"`
	Error         string `json:"error,omitempty"`
	HostKeySHA256 string `json:"host_key_sha256,omitempty"`
	TraceRedacted string `json:"trace_redacted,omitempty"`
	ChunkIndex    int    `json:"chunk_index"`
	TotalChunks   int    `json:"total_chunks"`
	TotalBytes    int    `json:"total_bytes"`
	TotalSHA256   string `json:"total_sha256"`
	DataB64       string `json:"data_b64"`
}

type spoolEntry struct {
	frame     *addon.AddonRecordFrame
	returnID  string
	isFinal   bool
	onRelayed func(returnID string)
}

type spool struct {
	mu        sync.Mutex
	nextSeq   uint64
	pending   []spoolEntry
	wake      chan struct{}
	onRelayed func(returnID string)
}

func newSpool(firstSeq uint64, onRelayed func(returnID string)) *spool {
	if firstSeq == 0 {
		firstSeq = 1
	}
	return &spool{nextSeq: firstSeq, wake: make(chan struct{}), onRelayed: onRelayed}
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
		Body:          "",
		TraceRedacted: "",
	}
}

func fitTraceForJSON(trace string, maxJSONBytes int) string {
	if trace == "" || maxJSONBytes <= 2 {
		return ""
	}
	if b, err := json.Marshal(trace); err == nil && len(b) <= maxJSONBytes {
		return trace
	}
	// Binary search the longest suffix starting on a valid UTF-8 boundary
	// whose JSON-encoded representation fits within maxJSONBytes.
	n := len(trace)
	lo, hi := 0, n
	best := n
	for lo <= hi {
		mid := lo + (hi-lo)/2
		start := mid
		for start < n && !utf8.RuneStart(trace[start]) {
			start++
		}
		b, err := json.Marshal(trace[start:])
		if err == nil && len(b) <= maxJSONBytes {
			best = start
			hi = mid - 1
		} else {
			lo = mid + 1
		}
	}
	return trace[best:]
}

func buildChunkPayloads(res executionResult, raw []byte, totalHash string, trace string, chunkSize int) ([][]byte, error) {
	marshalChunk := func(idx, totalChunks int, piece []byte, includeTrace bool, curTrace string) ([]byte, error) {
		chunk := relayChunk{
			Schema:        recordSchema,
			ReturnID:      res.ReturnID,
			Operation:     res.Operation,
			DeviceUID:     res.DeviceUID,
			ConfigKind:    res.ConfigKind,
			VendorSyntax:  res.VendorSyntax,
			Status:        res.Status,
			Error:         res.Error,
			HostKeySHA256: res.HostKeySHA256,
			ChunkIndex:    idx,
			TotalChunks:   totalChunks,
			TotalBytes:    len(raw),
			TotalSHA256:   totalHash,
			DataB64:       base64.StdEncoding.EncodeToString(piece),
		}
		if includeTrace {
			chunk.TraceRedacted = curTrace
		}
		return json.Marshal(chunk)
	}

	if len(raw) == 0 {
		encoded, err := marshalChunk(0, 1, nil, true, trace)
		if err != nil {
			return nil, fmt.Errorf("%w: %v", errEncodingFailed, err)
		}
		if len(encoded) > addon.MaxAddonRecordPayloadBytes {
			if trace != "" {
				encoded, err = marshalChunk(0, 1, nil, false, "")
				if err != nil {
					return nil, fmt.Errorf("%w: %v", errEncodingFailed, err)
				}
			}
			if len(encoded) > addon.MaxAddonRecordPayloadBytes {
				return nil, errResultTooLarge
			}
		}
		return [][]byte{encoded}, nil
	}

	// Reserve digit width for the maximum chunk index/total (spoolLimit = 2048).
	reserveTotal := spoolLimit
	emptyChunk0, err := marshalChunk(reserveTotal, reserveTotal, nil, trace != "", trace)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", errEncodingFailed, err)
	}
	if len(emptyChunk0) >= addon.MaxAddonRecordPayloadBytes && trace != "" {
		trace = ""
		emptyChunk0, err = marshalChunk(reserveTotal, reserveTotal, nil, false, "")
		if err != nil {
			return nil, fmt.Errorf("%w: %v", errEncodingFailed, err)
		}
	}
	if len(emptyChunk0) >= addon.MaxAddonRecordPayloadBytes {
		return nil, errResultTooLarge
	}
	emptyLater, err := marshalChunk(reserveTotal, reserveTotal, nil, false, "")
	if err != nil {
		return nil, fmt.Errorf("%w: %v", errEncodingFailed, err)
	}
	if len(emptyLater) >= addon.MaxAddonRecordPayloadBytes {
		return nil, errResultTooLarge
	}

	// Greedily pack raw slices so every marshaled JSON frame fits within
	// addon.MaxAddonRecordPayloadBytes even when metadata/escaping consumes budget.
	var pieces [][]byte
	offset := 0
	for offset < len(raw) {
		if len(pieces) >= spoolLimit {
			return nil, errResultTooLarge
		}
		idx := len(pieces)
		emptyLen := len(emptyLater)
		includeTrace := false
		curTrace := ""
		if idx == 0 {
			emptyLen = len(emptyChunk0)
			includeTrace = trace != ""
			curTrace = trace
		}
		availB64 := addon.MaxAddonRecordPayloadBytes - emptyLen
		maxRawForFrame := (availB64 / 4) * 3
		take := chunkSize
		if maxRawForFrame < take {
			take = maxRawForFrame
		}
		if remaining := len(raw) - offset; take > remaining {
			take = remaining
		}
		var fitted []byte
		for take > 0 {
			candidate := raw[offset : offset+take]
			encoded, err := marshalChunk(reserveTotal, reserveTotal, candidate, includeTrace, curTrace)
			if err != nil {
				return nil, fmt.Errorf("%w: %v", errEncodingFailed, err)
			}
			if len(encoded) <= addon.MaxAddonRecordPayloadBytes {
				fitted = candidate
				break
			}
			excess := len(encoded) - addon.MaxAddonRecordPayloadBytes
			shrink := (excess*3)/4 + 3
			if shrink >= take {
				take = take / 2
			} else {
				take -= shrink
			}
		}
		if len(fitted) == 0 {
			if idx == 0 && trace != "" {
				trace = ""
				emptyChunk0 = emptyLater
				continue
			}
			return nil, errResultTooLarge
		}
		pieces = append(pieces, fitted)
		offset += len(fitted)
	}

	totalChunks := len(pieces)
	payloads := make([][]byte, 0, totalChunks)
	for i, piece := range pieces {
		encoded, err := marshalChunk(i, totalChunks, piece, i == 0 && trace != "", trace)
		if err != nil {
			return nil, fmt.Errorf("%w: %v", errEncodingFailed, err)
		}
		if len(encoded) > addon.MaxAddonRecordPayloadBytes {
			return nil, errResultTooLarge
		}
		payloads = append(payloads, encoded)
	}
	return payloads, nil
}

func (s *spool) enqueueChunked(res executionResult, chunkSize int) error {
	return s.enqueueChunkedWithCallback(res, chunkSize, nil)
}

func (s *spool) enqueueChunkedWithCallback(res executionResult, chunkSize int, onRelayed func(string)) error {
	if chunkSize <= 0 || chunkSize > maxRawChunkBytes {
		chunkSize = defaultRawChunkBytes
	}

	raw := []byte(res.Body)
	if len(raw) > maxTotalResultBytes {
		return errResultTooLarge
	}
	sum := sha256.Sum256(raw)
	totalHash := hex.EncodeToString(sum[:])

	trace := fitTraceForJSON(res.TraceRedacted, maxTraceJSONBytes)
	payloads, err := buildChunkPayloads(res, raw, totalHash, trace, chunkSize)
	if err != nil {
		return err
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.pending)+len(payloads) > spoolLimit {
		return errSpoolFull
	}
	for idx, payload := range payloads {
		s.pending = append(s.pending, spoolEntry{
			frame:     &addon.AddonRecordFrame{Seq: s.nextSeq, Payload: payload},
			returnID:  res.ReturnID,
			isFinal:   idx == len(payloads)-1,
			onRelayed: onRelayed,
		})
		s.nextSeq++
	}
	close(s.wake)
	s.wake = make(chan struct{})
	return nil
}

func (s *spool) ack(watermark uint64) {
	type relayCompletion struct {
		returnID string
		cb       func(string)
	}
	s.mu.Lock()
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
	s.pending = kept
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
	var frames []*addon.AddonRecordFrame
	for _, entry := range s.pending {
		if entry.frame.GetSeq() > sent {
			frames = append(frames, entry.frame)
		}
	}
	return frames, s.wake
}
