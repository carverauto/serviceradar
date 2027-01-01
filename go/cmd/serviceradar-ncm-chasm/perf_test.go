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
	"unicode/utf8"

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

func TestJournalRecoversValidSidecarAcrossMetadataPersistCrash(t *testing.T) {
	dir := t.TempDir()
	j1, _, err := openExecutionJournal(dir)
	if err != nil {
		t.Fatalf("openExecutionJournal: %v", err)
	}
	if dup, err := j1.admit(commandRequest{
		ReturnID:     "ret-crash-1",
		Operation:    "script",
		DeviceUID:    "sr:edge-2",
		ConfigKind:   "running",
		VendorSyntax: "juniper_junos",
	}); err != nil || dup {
		t.Fatalf("admit: dup=%v err=%v", dup, err)
	}

	// Block returns-journal.json metadata persistence so markCompleted writes
	// the valid sidecar and fails before updating returns-journal.json.
	blocker := filepath.Join(dir, "returns-journal.json.tmp")
	if err := os.Mkdir(blocker, 0o700); err != nil {
		t.Fatalf("mkdir blocker: %v", err)
	}
	expected := executionResult{
		ReturnID:      "ret-crash-1",
		Operation:     "script",
		DeviceUID:     "sr:edge-2",
		ConfigKind:    "running",
		VendorSyntax:  "juniper_junos",
		Status:        testSucceeded,
		Body:          "commit complete\n",
		TraceRedacted: "configure\ncommit and-quit\n",
	}
	if err := j1.markCompleted(expected); err == nil {
		t.Fatal("expected markCompleted to fail while journal metadata persistence is blocked")
	}
	if err := os.Remove(blocker); err != nil {
		t.Fatalf("remove blocker: %v", err)
	}

	// Reopening must recover the succeeded sidecar rather than overwriting it
	// with interrupted_during_execution_ambiguous_outcome.
	_, recovered, err := openExecutionJournal(dir)
	if err != nil {
		t.Fatalf("reopen journal: %v", err)
	}
	if len(recovered) != 1 || recovered[0].Status != testSucceeded || recovered[0].Body != expected.Body {
		t.Fatalf("expected valid succeeded sidecar recovered, got %+v", recovered)
	}
}

func TestJournalRejectsMismatchedCompletedSidecarAndInlineResult(t *testing.T) {
	dir := t.TempDir()
	j1, _, err := openExecutionJournal(dir)
	if err != nil {
		t.Fatalf("openExecutionJournal: %v", err)
	}
	if dup, err := j1.admit(commandRequest{
		ReturnID:     "ret-comp-a",
		Operation:    "backup",
		DeviceUID:    "sr:edge-a",
		ConfigKind:   "running",
		VendorSyntax: "cisco_ios",
	}); err != nil || dup {
		t.Fatalf("admit: dup=%v err=%v", dup, err)
	}
	if err := j1.markCompleted(executionResult{
		ReturnID:     "ret-comp-a",
		Operation:    "backup",
		DeviceUID:    "sr:edge-a",
		ConfigKind:   "running",
		VendorSyntax: "cisco_ios",
		Status:       testSucceeded,
		Body:         "hostname edge-a\n",
	}); err != nil {
		t.Fatalf("markCompleted: %v", err)
	}

	// Overwrite sidecar with valid JSON belonging to a different return identity.
	wrong := executionResult{
		ReturnID:     "ret-comp-other",
		Operation:    "backup",
		DeviceUID:    "sr:edge-other",
		ConfigKind:   "running",
		VendorSyntax: "cisco_ios",
		Status:       testSucceeded,
		Body:         "hostname other\n",
	}
	if err := atomicWriteJSON(j1.sidecarPath("ret-comp-a"), wrong); err != nil {
		t.Fatalf("write wrong sidecar: %v", err)
	}
	if _, _, err := openExecutionJournal(dir); !errors.Is(err, errJournalCorrupt) {
		t.Fatalf("expected errJournalCorrupt for mismatched completed sidecar, got %v", err)
	}

	// Legacy inline Result with mismatched ReturnID must also fail closed.
	dir2 := t.TempDir()
	legacy := journalFile{
		Entries: map[string]*journalEntry{
			"ret-inline-a": {
				ReturnID:     "ret-inline-a",
				Operation:    "backup",
				DeviceUID:    "sr:edge-a",
				ConfigKind:   "running",
				VendorSyntax: "cisco_ios",
				State:        journalStateCompleted,
				Result:       &wrong,
			},
		},
	}
	if err := atomicWriteJSON(filepath.Join(dir2, "returns-journal.json"), legacy); err != nil {
		t.Fatalf("write legacy journal: %v", err)
	}
	if _, _, err := openExecutionJournal(dir2); !errors.Is(err, errJournalCorrupt) {
		t.Fatalf("expected errJournalCorrupt for mismatched inline result, got %v", err)
	}
}

func TestFitTraceForJSONMatchesStdlibMarshalBudget(t *testing.T) {
	sizer := newTraceSizer()
	cases := []string{
		"",
		"plain ascii trace",
		strings.Repeat("a\"b\\c\nd\re\tf<g>h&i\x00\x08\x0c\x1f\u2028\u2029é🚀", 500),
		strings.Repeat("\b\f", 128),
		strings.Repeat("\xff\xfeinvalid", 2000),
		strings.Repeat("\xff\xfe\xfd", 200),
	}
	for _, tc := range cases {
		for _, budget := range []int{2, 8, 16, 64, 128, 1024, maxTraceJSONBytes} {
			got := sizer.fitTraceForJSON(tc, budget)
			enc, err := json.Marshal(got)
			if err != nil {
				t.Fatalf("json.Marshal failed: %v", err)
			}
			if len(enc) > budget {
				t.Fatalf("budget=%d exceeded: len(enc)=%d got=%q", budget, len(enc), got)
			}
			if !strings.HasSuffix(tc, got) {
				t.Fatalf("fitTraceForJSON did not return a suffix for budget=%d", budget)
			}
			if len(got) < len(tc) {
				prefixLen := len(tc) - len(got)
				_, prevSize := utf8.DecodeLastRuneInString(tc[:prefixLen])
				extended := tc[prefixLen-prevSize:]
				extEnc, err := json.Marshal(extended)
				if err != nil {
					t.Fatalf("json.Marshal(extended) failed: %v", err)
				}
				if len(extEnc) <= budget {
					t.Fatalf("budget=%d underutilized: extended len(enc)=%d <= %d (got=%q)", budget, len(extEnc), budget, got)
				}
			}
		}
	}
	short := "hello <world> & \"friends\"\b\f\n"
	if got := sizer.fitTraceForJSON(short, maxTraceJSONBytes); got != short {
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
	s := newSpool(1, nil)
	hash := s.sha256HexString(res.Body)
	trace := s.traceSizer.fitTraceForJSON(res.TraceRedacted, maxTraceJSONBytes)
	b.ReportAllocs()
	b.SetBytes(int64(len(body)))
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		payloads, err := s.buildChunkPayloads(res, res.Body, hash, trace, defaultRawChunkBytes)
		if err != nil || len(payloads) == 0 || len(payloads[0]) > addon.MaxAddonRecordPayloadBytes {
			b.Fatalf("buildChunkPayloads failed: n=%d err=%v", len(payloads), err)
		}
	}
}

func BenchmarkFitTraceForJSON(b *testing.B) {
	sizer := newTraceSizer()
	trace := strings.Repeat("ok <cfg> & line \"1\"\x00\n", 200_000) // ~4.4 MiB
	b.ReportAllocs()
	b.SetBytes(int64(len(trace)))
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		got := sizer.fitTraceForJSON(trace, maxTraceJSONBytes)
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
