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

package spool

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"

	"github.com/carverauto/serviceradar/go/pkg/durablefs"
)

// Unresolved returns, in sequence order, every committed record with sequence
// greater than the resolved watermark.
func (s *Spool) Unresolved() ([]Record, error) {
	var out []Record
	err := s.ScanFrom(0, func(rec Record) bool {
		out = append(out, rec)
		return true
	})
	return out, err
}

// Resolve advances the durable resolved watermark to through (inclusive),
// persisting it. Records at or below the watermark are considered handled and
// are excluded from Unresolved. The watermark only advances, and never past the
// highest allocated sequence: a watermark beyond the high-water would hide frames
// that were never spooled (permanent loss), so it is rejected.
func (s *Spool) Resolve(through uint64) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.requireNoRecoveryHold(); err != nil {
		return err
	}
	if err := s.requireCurrentLayout(); err != nil {
		return err
	}
	if through <= s.resolved {
		return nil
	}
	highWater := s.nextSeq - 1 // nextSeq starts at 1, so 0 means nothing appended
	if through > highWater {
		return fmt.Errorf("%w: through=%d high-water=%d", ErrResolveBeyondHighWater, through, highWater)
	}
	if err := s.writeResolved(through); err != nil {
		return err
	}
	s.resolved = through
	return nil
}

// ResolveWithEvidence persists the caller's validated terminal acknowledgement
// before advancing the local resolved prefix. Evidence is retained for every
// advancement; a remote watermark alone is not durable local disposition proof.
// A durable resolution survives deferred cleanup (see ReclaimResolved).
func (s *Spool) ResolveWithEvidence(through uint64, evidence []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.requireNoRecoveryHold(); err != nil {
		return err
	}
	if err := s.requireCurrentLayout(); err != nil {
		return err
	}
	if through <= s.resolved {
		return s.reclaimLocked(false)
	}
	if through >= s.nextSeq {
		return ErrResolveBeyondHighWater
	}
	if len(evidence) == 0 {
		return ErrTerminalEvidenceRequired
	}
	if s.failErr != nil {
		return s.failErr
	}
	// The records this resolves prepaid their evidence when they were committed,
	// so only evidence beyond that allowance needs new admission. A full spool can
	// therefore always record the acknowledgement that lets it reclaim.
	cost := uint64(len(evidence) + 16)
	prepaid := (through - s.resolved) * terminalEvidenceAllowance
	var charged uint64
	if s.alloc != nil && cost > prepaid {
		charged = cost - prepaid
		if err := s.alloc.admit(s.dir, charged); err != nil {
			return err
		}
	}
	err := s.persistResolution(through, evidence)
	if s.alloc != nil {
		// Settle even when the prepaid credit covered the evidence: a failed
		// write must still stop admission for every lane sharing the allocator.
		s.alloc.settle(charged, err)
	}
	if err != nil {
		s.failErr = asFailStop(err)
		return s.failErr
	}
	s.resolved = through
	return s.reclaimLocked(true)
}

func (s *Spool) persistResolution(through uint64, evidence []byte) error {
	path := filepath.Join(s.dir, fmt.Sprintf("terminal-%020d.pb", through))
	if err := os.WriteFile(path, evidence, filePerm); err != nil {
		return err
	}
	if err := fsyncFile(path); err != nil {
		return err
	}
	if err := fsyncDir(s.dir); err != nil {
		return err
	}
	return s.writeResolved(through)
}

// ScanFrom streams COMMITTED records whose sequence is greater than both the
// resolved watermark and after, in sequence order, invoking visit for each until
// visit returns false (e.g. the sender's credit window is exhausted) or the
// allocated sequences end. Ambiguous, lost, and in-flight slots are never visited, so
// the visited sequences can have gaps. Ordinary acknowledgements cannot cross
// those gaps; the agent recovery coordinator must establish rollover coverage.
// Reaching the end adopts slots another handle on the same
// directory has allocated since, so a sender sees a producer that appends through its
// own handle. Record bodies are read one at a time, but they are located through an
// index that holds an entry for every allocated sequence (see Open). A closed spool
// stays readable over the slots it has indexed: its scan opens its own segment handle
// for the scan's duration.
func (s *Spool) ScanFrom(after uint64, visit func(Record) bool) error {
	s.mu.Lock()
	if s.seg != nil {
		if err := s.refreshLayout(); err != nil {
			s.mu.Unlock()
			return err
		}
	}
	seq := max(s.resolved, after)
	s.mu.Unlock()

	var own *os.File
	defer func() {
		if own != nil {
			_ = own.Close()
		}
	}()
	refreshed := false
	for {
		seq++
		s.mu.Lock()
		if seq >= s.nextSeq && !refreshed && s.seg != nil {
			refreshed = true
			if err := s.refreshLocked(); err != nil {
				s.mu.Unlock()
				return err
			}
		}
		if seq >= s.nextSeq {
			s.mu.Unlock()
			return nil
		}
		seq = max(seq, s.baseSeq+1)
		if seq >= s.nextSeq {
			s.mu.Unlock()
			return nil
		}
		loc := s.slots[seq-s.baseSeq-1]
		seg := s.seg
		if !loc.committed {
			s.mu.Unlock()
			continue
		}
		if seg == nil {
			if own == nil {
				f, err := os.Open(s.segmentPath())
				if err != nil {
					s.mu.Unlock()
					return fmt.Errorf("spool: open for scan: %w", err)
				}
				own = f
			}
			seg = own
		}
		rec, err := readRecordAt(seg, loc)
		s.mu.Unlock()
		if err != nil {
			return err
		}
		if rec.Sequence != seq {
			return fmt.Errorf("%w: slot %d holds sequence %d", ErrCorruptHeader, seq, rec.Sequence)
		}
		if !visit(rec) {
			return nil
		}
	}
}

// NextSequence returns the sequence the next Append will assign.
func (s *Spool) NextSequence() uint64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.nextSeq
}

// Resolved returns the durable resolved watermark: every sequence at or below
// it is excluded from Unresolved/ScanFrom. A sender opening a new lane session
// reports Resolved()+1 as its first unresolved sequence.
func (s *Spool) Resolved() uint64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.resolved
}

// RestartResolution returns how every allocated slot resolved when the spool was
// opened. Slots that did not resolve COMMITTED are what rollover coverage must
// account for.
func (s *Spool) RestartResolution() Resolution {
	s.mu.Lock()
	defer s.mu.Unlock()
	r := s.restart
	r.Slots = append([]SlotResolution(nil), r.Slots...)
	r.Discarded = append([]SlotResolution(nil), r.Discarded...)
	return r
}

// Close closes the segment and evidence files.
func (s *Spool) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.closeFiles()
}

func (s *Spool) closeFiles() error {
	var errs []error
	if s.seg != nil {
		errs = append(errs, s.seg.Close())
		s.seg = nil
	}
	for c, f := range s.evidence {
		if f != nil {
			errs = append(errs, f.Close())
			s.evidence[c] = nil
		}
	}
	return errors.Join(errs...)
}

// --- record framing ---

func encodeRecord(seq uint64, eventID, body []byte) []byte {
	total := headerLen + headerCRC + len(body) + bodyCRCLen
	buf := make([]byte, total)

	binary.LittleEndian.PutUint32(buf[0:], recordMagic)
	buf[4] = recordVersion
	buf[5] = 0 // flags
	binary.LittleEndian.PutUint64(buf[6:], seq)
	copy(buf[14:30], eventID)
	binary.LittleEndian.PutUint32(buf[30:], uint32(len(body)))
	binary.LittleEndian.PutUint32(buf[headerLen:], crc32.Checksum(buf[:headerLen], crcTable))

	off := headerLen + headerCRC
	copy(buf[off:], body)
	binary.LittleEndian.PutUint32(buf[off+len(body):], crc32.Checksum(body, crcTable))
	return buf
}

type recordHeader struct {
	seq     uint64
	eventID [16]byte
	bodyLen uint32
}

// parseHeader validates a headerLen+headerCRC byte header.
func parseHeader(header []byte) (recordHeader, bool) {
	if binary.LittleEndian.Uint32(header[0:]) != recordMagic ||
		binary.LittleEndian.Uint32(header[headerLen:]) != crc32.Checksum(header[:headerLen], crcTable) {
		return recordHeader{}, false
	}
	h := recordHeader{
		seq:     binary.LittleEndian.Uint64(header[6:]),
		bodyLen: binary.LittleEndian.Uint32(header[30:]),
	}
	copy(h.eventID[:], header[14:30])
	return h, true
}

// readRecord reads one record. A cleanly-torn or absent tail returns io.EOF /
// io.ErrUnexpectedEOF; a present-but-invalid header returns ErrCorruptHeader.
func readRecord(r *bufio.Reader) (Record, int, error) {
	header := make([]byte, headerLen+headerCRC)
	_, err := io.ReadFull(r, header)
	if err != nil {
		return Record{}, 0, err
	}
	h, ok := parseHeader(header)
	if !ok {
		return Record{}, 0, ErrCorruptHeader
	}

	body := make([]byte, h.bodyLen)
	if _, err := io.ReadFull(r, body); err != nil {
		if errors.Is(err, io.EOF) {
			err = io.ErrUnexpectedEOF
		}
		return Record{}, 0, err
	}
	crcBuf := make([]byte, bodyCRCLen)
	if _, err := io.ReadFull(r, crcBuf); err != nil {
		if errors.Is(err, io.EOF) {
			err = io.ErrUnexpectedEOF
		}
		return Record{}, 0, err
	}
	if binary.LittleEndian.Uint32(crcBuf) != crc32.Checksum(body, crcTable) {
		// Header, body, and CRC were all fully present but the CRC does not match:
		// this is committed-record corruption, not a torn (short) tail.
		return Record{}, 0, &CorruptBodyError{Sequence: h.seq}
	}

	recLen := headerLen + headerCRC + int(h.bodyLen) + bodyCRCLen
	return Record{Sequence: h.seq, EventID: h.eventID[:], Body: body}, recLen, nil
}

func readRecordAt(f io.ReaderAt, loc slotLoc) (Record, error) {
	buf := make([]byte, loc.length)
	if _, err := f.ReadAt(buf, loc.offset); err != nil {
		if errors.Is(err, io.EOF) {
			err = io.ErrUnexpectedEOF
		}
		return Record{}, fmt.Errorf("spool: read record: %w", err)
	}
	rec, _, err := readRecord(bufio.NewReader(bytes.NewReader(buf)))
	return rec, err
}

// --- resolved watermark ---

func (s *Spool) writeResolved(v uint64) error {
	path := filepath.Join(s.dir, resolvedFile)
	tmp := path + ".tmp"
	var b [8]byte
	binary.LittleEndian.PutUint64(b[:], v)
	if err := os.WriteFile(tmp, b[:], filePerm); err != nil {
		return fmt.Errorf("spool: write resolved: %w", err)
	}
	if err := fsyncFile(tmp); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return fmt.Errorf("spool: rename resolved: %w", err)
	}
	return fsyncDir(s.dir)
}

func (s *Spool) readResolved() (uint64, error) {
	b, err := os.ReadFile(filepath.Join(s.dir, resolvedFile))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return 0, nil
		}
		return 0, fmt.Errorf("spool: read resolved: %w", err)
	}
	if len(b) != 8 {
		return 0, nil
	}
	return binary.LittleEndian.Uint64(b), nil
}

// --- fsync helpers ---

func fsyncFile(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	return f.Sync()
}

func fsyncDir(dir string) error {
	return durablefs.Sync(dir)
}
