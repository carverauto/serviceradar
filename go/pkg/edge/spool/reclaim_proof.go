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
	"bytes"
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	"google.golang.org/protobuf/proto"
)

type terminalReclaimProof struct {
	digest       [sha256.Size]byte
	permanent    []permanentSlot
	acceptedOnly bool
}

// terminalProof reports whether durable terminal evidence covers every retained
// record with an accepted or permanently rejected disposition, the digest of that
// evidence, and the permanently rejected records reclaim must quarantine first.
// An empty quarantine list does not prove acceptance: relocated records still
// require a recovery slot for reclaim.
func (s *Spool) terminalProof() (terminalReclaimProof, bool, error) {
	proof := terminalReclaimProof{acceptedOnly: true}
	entries, err := os.ReadDir(s.dir)
	if err != nil {
		return terminalReclaimProof{}, false, err
	}
	next := s.baseSeq + 1
	hash := sha256.New()
	for _, entry := range entries { // ReadDir sorts the zero-padded watermarks.
		through, ok := terminalSequence(entry.Name())
		if !ok || through < next || through > s.resolved {
			continue
		}
		b, err := os.ReadFile(filepath.Join(s.dir, entry.Name()))
		if err != nil {
			return terminalReclaimProof{}, false, err
		}
		var ack edgev1.EdgeDeliveryAckV1
		if proto.Unmarshal(b, &ack) != nil || ack.GetResolvedThroughSequence() != through {
			return terminalReclaimProof{}, false, nil
		}
		for _, d := range ack.GetDispositions() {
			seq := d.GetSequence()
			if seq < next {
				continue
			}
			if seq != next || seq > through {
				return terminalReclaimProof{}, false, nil
			}
			rejected := false
			switch d.GetKind() {
			case edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUTHORITATIVE,
				edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_AUDIT_ONLY,
				edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_ACCEPTED_QUARANTINE:
			case edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_REJECTED_PERMANENT:
				rejected = true
				proof.acceptedOnly = false
			case edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_UNSPECIFIED,
				edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_REJECTED_RETRYABLE:
				return terminalReclaimProof{}, false, nil
			default:
				return terminalReclaimProof{}, false, nil
			}
			loc := s.slots[seq-s.baseSeq-1]
			if !loc.committed {
				return terminalReclaimProof{}, false, nil
			}
			rec, err := readRecordAt(s.seg, loc)
			if err != nil {
				return terminalReclaimProof{}, false, err
			}
			if rec.Sequence != seq {
				return terminalReclaimProof{}, false, nil
			}
			if id := d.GetEventId(); len(id) == 0 {
				if !rejected {
					return terminalReclaimProof{}, false, nil
				}
			} else if !bytes.Equal(rec.EventID, id) {
				return terminalReclaimProof{}, false, nil
			}
			// A record resolved LATE_ADMISSION_REQUIRED was relocated to a late
			// generation before this resolution was persisted; it is not a rejection to
			// keep, so it does not take a slot in the evicting quarantine.
			if rejected && d.GetRejectionCode() != edgerecord.RejectionLateAdmissionRequired {
				disposition, err := proto.MarshalOptions{Deterministic: true}.Marshal(d)
				if err != nil {
					return terminalReclaimProof{}, false, err
				}
				proof.permanent = append(proof.permanent, permanentSlot{seq: seq, eventID: rec.EventID, loc: loc, disposition: disposition})
			}
			next++
		}
		if next != through+1 {
			return terminalReclaimProof{}, false, nil
		}
		_, _ = hash.Write(b)
	}
	copy(proof.digest[:], hash.Sum(nil))
	return proof, next == s.nextSeq, nil
}

func terminalSequence(name string) (uint64, bool) {
	if len(name) != len("terminal-")+20+len(".pb") || !strings.HasPrefix(name, "terminal-") || !strings.HasSuffix(name, ".pb") {
		return 0, false
	}
	v, err := strconv.ParseUint(strings.TrimSuffix(strings.TrimPrefix(name, "terminal-"), ".pb"), 10, 64)
	return v, err == nil && name == fmt.Sprintf("terminal-%020d.pb", v)
}
