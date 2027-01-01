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
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
)

type repeatReader struct {
	chunk []byte
	left  int
}

func (r *repeatReader) Read(p []byte) (int, error) {
	if r.left <= 0 {
		return 0, io.EOF
	}
	n := min(len(p), len(r.chunk), r.left)
	copy(p[:n], r.chunk[:n])
	r.left -= n
	return n, nil
}

func (r *repeatReader) Write(p []byte) (int, error) { return len(p), nil }

func TestSessionCaptureHardCapStopsRunawayOutput(t *testing.T) {
	src := &repeatReader{
		chunk: bytes.Repeat([]byte("A"), 64*1024),
		left:  maxCaptureBytes + 512*1024,
	}
	sc := newSessionCapture(src)
	buf := make([]byte, 64*1024)
	var hitErr error
	for {
		_, err := sc.Read(buf)
		if err != nil {
			hitErr = err
			break
		}
	}
	if !errors.Is(hitErr, errResultTooLarge) {
		t.Fatalf("expected errResultTooLarge on runaway capture, got %v", hitErr)
	}
	if !sc.overflowed() {
		t.Fatal("expected overflowed() to be true")
	}

	prevCap := sc.buf.Cap()
	sc.reset()
	if sc.overflowed() || sc.buf.Len() != 0 || sc.totalBytes != 0 {
		t.Fatalf("reset did not clear capture state: overflow=%v len=%d total=%d", sc.overflowed(), sc.buf.Len(), sc.totalBytes)
	}
	if sc.buf.Cap() < prevCap {
		t.Fatalf("expected reset to retain buffer capacity: got %d want >= %d", sc.buf.Cap(), prevCap)
	}
}

func TestSpoolAckClearsTailAndWakesBlockedProducer(t *testing.T) {
	s := newSpool(1, nil)
	filler := make([][]byte, spoolLimit)
	for i := range filler {
		filler[i] = []byte(`{"ok":true}`)
	}
	if _, err := s.enqueuePrepared(filler, "ret-fill", nil); err != nil {
		t.Fatalf("fill spool: %v", err)
	}

	waitCh, err := s.enqueuePrepared([][]byte{[]byte(`{"next":true}`)}, "ret-next", nil)
	if !errors.Is(err, errSpoolFull) || waitCh == nil {
		t.Fatalf("expected (waitCh, errSpoolFull), got waitCh=%v err=%v", waitCh, err)
	}

	enqueued := make(chan error, 1)
	go func() {
		<-waitCh
		_, err := s.enqueuePrepared([][]byte{[]byte(`{"next":true}`)}, "ret-next", nil)
		enqueued <- err
	}()

	// Ack half the spool: dead tail slots must be zeroed and waiter must wake promptly.
	s.ack(spoolLimit / 2)
	select {
	case err := <-enqueued:
		if err != nil {
			t.Fatalf("expected waiter enqueue to succeed after ack, got %v", err)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("blocked producer did not wake after spool.ack freed space")
	}

	s.mu.Lock()
	tail := s.pending[len(s.pending):cap(s.pending)]
	for i, entry := range tail {
		if entry.frame != nil || entry.returnID != "" || entry.onRelayed != nil || entry.isFinal {
			s.mu.Unlock()
			t.Fatalf("tail slot %d retained non-zero state after ack: %+v", i, entry)
		}
	}
	s.mu.Unlock()
}

func TestJournalSidecarPersistsRecoversTruncatesTraceAndUnlinksOnRelay(t *testing.T) {
	dir := t.TempDir()
	j1, _, err := openExecutionJournal(dir)
	if err != nil {
		t.Fatalf("openExecutionJournal: %v", err)
	}
	if dup, err := j1.admit(commandRequest{
		ReturnID:     "ret-sidecar-1",
		Operation:    "backup",
		DeviceUID:    "sr:edge-1",
		ConfigKind:   "running",
		VendorSyntax: "cisco_ios",
	}); err != nil || dup {
		t.Fatalf("admit: dup=%v err=%v", dup, err)
	}

	body := strings.Repeat("interface Ethernet1/1\n description synthetic\n!\n", 500)
	longTrace := strings.Repeat("x\x00<>&\n", 15_000)
	if err := j1.markCompleted(executionResult{
		ReturnID:      "ret-sidecar-1",
		Operation:     "backup",
		DeviceUID:     "sr:edge-1",
		ConfigKind:    "running",
		VendorSyntax:  "cisco_ios",
		Status:        testSucceeded,
		Body:          body,
		TraceRedacted: longTrace,
	}); err != nil {
		t.Fatalf("markCompleted: %v", err)
	}

	// returns-journal.json must stay metadata-only (no embedded body).
	metaRaw, err := os.ReadFile(j1.path)
	if err != nil {
		t.Fatalf("read journal metadata: %v", err)
	}
	if bytes.Contains(metaRaw, []byte("description synthetic")) {
		t.Fatal("expected result body to be stored in sidecar, not inline in returns-journal.json")
	}

	// Place an orphan sidecar to confirm reopen removes it.
	orphan := filepath.Join(j1.resultsDir, "deadbeef.json")
	if err := os.WriteFile(orphan, []byte(`{}`), 0o600); err != nil {
		t.Fatalf("write orphan: %v", err)
	}

	j2, recovered, err := openExecutionJournal(dir)
	if err != nil {
		t.Fatalf("reopen journal: %v", err)
	}
	if len(recovered) != 1 || recovered[0].ReturnID != "ret-sidecar-1" || recovered[0].Body != body {
		t.Fatalf("unexpected recovered result count/body: len=%d", len(recovered))
	}
	encodedTrace, _ := json.Marshal(recovered[0].TraceRedacted)
	if len(encodedTrace) > maxTraceJSONBytes {
		t.Fatalf("expected recovered trace JSON <= %d bytes, got %d", maxTraceJSONBytes, len(encodedTrace))
	}
	if _, err := os.Stat(orphan); !os.IsNotExist(err) {
		t.Fatalf("expected orphan sidecar removed on reopen, err=%v", err)
	}

	if err := j2.markRelayed("ret-sidecar-1"); err != nil {
		t.Fatalf("markRelayed: %v", err)
	}
	if _, err := os.Stat(j2.sidecarPath("ret-sidecar-1")); !os.IsNotExist(err) {
		t.Fatalf("expected sidecar removed after markRelayed, err=%v", err)
	}
}

func TestFitTraceForJSONMatchesStdlibMarshalBudget(t *testing.T) {
	cases := []string{
		"",
		"plain ascii trace",
		strings.Repeat("a\"b\\c\nd\re\tf<g>h&i\x00\x08\x0c\x1f\u2028\u2029é🚀", 500),
		strings.Repeat("\xff\xfeinvalid", 2000),
	}
	for _, tc := range cases {
		for _, budget := range []int{2, 16, 128, 1024, maxTraceJSONBytes} {
			got := fitTraceForJSON(tc, budget)
			enc, err := json.Marshal(got)
			if err != nil {
				t.Fatalf("json.Marshal failed: %v", err)
			}
			if len(enc) > budget {
				t.Fatalf("budget=%d exceeded: len(enc)=%d", budget, len(enc))
			}
			if !strings.HasSuffix(tc, got) {
				t.Fatalf("fitTraceForJSON did not return a suffix for budget=%d", budget)
			}
		}
	}
	// Verify full short string is returned intact.
	short := "hello <world> & \"friends\"\n"
	if got := fitTraceForJSON(short, maxTraceJSONBytes); got != short {
		t.Fatalf("expected intact short trace, got %q", got)
	}
}

func BenchmarkBuildChunkPayloads(b *testing.B) {
	body := strings.Repeat("interface Ethernet1/1\n description synthetic-benchmark-port\n switchport mode trunk\n!\n", 49_000) // ~4 MiB
	res := executionResult{
		ReturnID:      "ret-bench-1",
		Operation:     "backup",
		DeviceUID:     "sr:bench-1",
		ConfigKind:    "running",
		VendorSyntax:  "arista_eos",
		Status:        testSucceeded,
		HostKeySHA256: "SHA256:benchmarkSyntheticKey",
		Body:          body,
		TraceRedacted: strings.Repeat("show running-config\n", 1000),
	}
	hash := sha256HexString(res.Body)
	trace := fitTraceForJSON(res.TraceRedacted, maxTraceJSONBytes)
	b.ReportAllocs()
	b.SetBytes(int64(len(body)))
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		payloads, err := buildChunkPayloads(res, res.Body, hash, trace, defaultRawChunkBytes)
		if err != nil || len(payloads) == 0 || len(payloads[0]) > addon.MaxAddonRecordPayloadBytes {
			b.Fatalf("buildChunkPayloads failed: n=%d err=%v", len(payloads), err)
		}
	}
}

func BenchmarkFitTraceForJSON(b *testing.B) {
	trace := strings.Repeat("ok <cfg> & line \"1\"\x00\n", 200_000) // ~4.4 MiB
	b.ReportAllocs()
	b.SetBytes(int64(len(trace)))
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		got := fitTraceForJSON(trace, maxTraceJSONBytes)
		if got == "" {
			b.Fatal("unexpected empty trace")
		}
	}
}

func BenchmarkIsSetFormat(b *testing.B) {
	body := strings.Repeat("# synthetic comment line\n", 20) + "system {\n    host-name edge-01;\n}\n" + strings.Repeat("interfaces { ge-0/0/0 { unit 0 { family inet; } } }\n", 80_000)
	b.ReportAllocs()
	b.SetBytes(int64(len(body)))
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if isSetFormat(body) {
			b.Fatal("expected brace format")
		}
	}
}
