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
	"sync"

	"github.com/carverauto/serviceradar/go/pkg/addon"
)

const (
	recordSchema         = "serviceradar.ncm_record.v1"
	defaultRawChunkBytes = 128 * 1024
	maxRawChunkBytes     = 160 * 1024
	spoolLimit           = 2048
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
	frame    *addon.AddonRecordFrame
	returnID string
	isFinal  bool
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

func (s *spool) enqueueChunked(res executionResult, chunkSize int) bool {
	if chunkSize <= 0 || chunkSize > maxRawChunkBytes {
		chunkSize = defaultRawChunkBytes
	}

	raw := []byte(res.Body)
	sum := sha256.Sum256(raw)
	totalHash := hex.EncodeToString(sum[:])

	totalChunks := 1
	if len(raw) > 0 {
		totalChunks = (len(raw) + chunkSize - 1) / chunkSize
	}

	trace := res.TraceRedacted
	const maxTraceBytes = 32 * 1024
	if len(trace) > maxTraceBytes {
		trace = trace[len(trace)-maxTraceBytes:]
	}

	payloads := make([][]byte, 0, totalChunks)
	for i := 0; i < totalChunks; i++ {
		start := i * chunkSize
		end := start + chunkSize
		if end > len(raw) {
			end = len(raw)
		}
		var piece []byte
		if len(raw) > 0 {
			piece = raw[start:end]
		}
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
			ChunkIndex:    i,
			TotalChunks:   totalChunks,
			TotalBytes:    len(raw),
			TotalSHA256:   totalHash,
			DataB64:       base64.StdEncoding.EncodeToString(piece),
		}
		if i == 0 {
			chunk.TraceRedacted = trace
		}
		encoded, err := json.Marshal(chunk)
		if err != nil || len(encoded) > addon.MaxAddonRecordPayloadBytes {
			return false
		}
		payloads = append(payloads, encoded)
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.pending)+len(payloads) > spoolLimit {
		return false
	}
	for idx, payload := range payloads {
		s.pending = append(s.pending, spoolEntry{
			frame:    &addon.AddonRecordFrame{Seq: s.nextSeq, Payload: payload},
			returnID: res.ReturnID,
			isFinal:  idx == len(payloads)-1,
		})
		s.nextSeq++
	}
	close(s.wake)
	s.wake = make(chan struct{})
	return true
}

func (s *spool) ack(watermark uint64) {
	s.mu.Lock()
	var completed []string
	kept := s.pending[:0]
	for _, entry := range s.pending {
		if entry.frame.GetSeq() > watermark {
			kept = append(kept, entry)
		} else if entry.isFinal && entry.returnID != "" {
			completed = append(completed, entry.returnID)
		}
	}
	s.pending = kept
	cb := s.onRelayed
	s.mu.Unlock()

	if cb != nil {
		for _, rid := range completed {
			cb(rid)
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
